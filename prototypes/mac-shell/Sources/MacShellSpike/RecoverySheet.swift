import AppKit
import PaneNavigation
import SwiftUI

private struct RecoveryRecord: Decodable, Identifiable {
    let id: String
    let status: String
    let originalPath: String?
    let originalPathBytes: [UInt8]?
    let error: String?

    var destination: Data? {
        guard status == "ready", let originalPath else { return nil }
        if let originalPathBytes { return Data(originalPathBytes) }
        return Data(originalPath.utf8)
    }
}

private struct RecoveryReceipt: Decodable {
    let id: String
}

struct RecoverySheet: View {
    let selectedFile: Data?
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var visible = false
    @State private var historyOpen = false
    @State private var root: Data?
    @State private var records: [RecoveryRecord]?
    @State private var selectedID: String?
    @State private var alternate = ""
    @State private var progress: String?
    @State private var mutating = false
    @State private var confirmMove = false
    @State private var moved = false
    @State private var notice: String?
    @State private var mutationError: String?
    @State private var listingError: String?

    private var source: Data? {
        guard let selectedFile else { return nil }
        if selectedFile.first == 47 { return selectedFile }
        let currentDirectory = FileManager.default.currentDirectoryPath
        return Data((currentDirectory + "/").utf8) + selectedFile
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recovery").font(.headline)
            HStack {
                Button("Choose Recovery Folder…", action: chooseRoot)
                Button("Refresh", action: load).disabled(root == nil)
                Button("Manual Change History…") { historyOpen = true }
            }
            .disabled(progress != nil)
            if let root {
                Text(display(root)).textSelection(.enabled)
            } else {
                Text("Choose an existing private folder on the file’s volume.")
                    .foregroundStyle(.secondary)
            }
            if let source, !moved {
                HStack {
                    Text(display(source)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Move File to Recovery…") { confirmMove = true }
                        .disabled(records == nil || progress != nil)
                }
            }
            if let progress { ProgressView(progress) }
            if let notice { Text(notice).textSelection(.enabled) }
            if let mutationError { Text(mutationError).foregroundStyle(.red).textSelection(.enabled) }
            if let listingError { Text(listingError).foregroundStyle(.red).textSelection(.enabled) }
            if let records, !records.isEmpty {
                List(records, selection: $selectedID) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.destination.map(display) ?? record.id)
                            .lineLimit(1).truncationMode(.middle)
                        if let error = record.error {
                            Text("Damaged record. \(error)").font(.caption).foregroundStyle(.red)
                        }
                    }
                    .tag(record.id)
                }
                .disabled(progress != nil)
            } else {
                if records?.isEmpty == true {
                    Text("Recovery is empty.").foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let record = records?.first(where: { $0.id == selectedID }),
               let original = record.destination {
                VStack(alignment: .leading, spacing: 6) {
                    Button("Restore to Original Location") { restore(record.id, to: original) }
                    HStack {
                        TextField("Alternate absolute path", text: $alternate)
                            .accessibilityLabel("Alternate restore path")
                        Button("Restore to Alternate Path") {
                            restore(record.id, to: Data(alternate.utf8))
                        }
                        .disabled(!alternate.hasPrefix("/"))
                    }
                }
                .disabled(progress != nil)
            }
            HStack {
                Spacer()
                Button(progress != nil && !mutating ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(mutating)
            }
        }
        .padding(16)
        .frame(minWidth: 570, minHeight: 400)
        .interactiveDismissDisabled(mutating)
        .sheet(isPresented: $historyOpen) {
            ManualChangeHistorySheet(onFileChange: onFileChange)
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            if !mutating { worker.cancel() }
        }
        .onChange(of: selectedID) { _ in alternate = "" }
        .alert("Move this file to Recovery?", isPresented: $confirmMove) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Recovery") {
                guard let source else { return }
                change("move", arguments: [source])
            }
        } message: {
            if let source, let root {
                Text("\(display(source))\n\nIt will move to \(display(root)).")
            }
        }
    }

    private func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8 path \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.title = "Choose a private Recovery folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.begin { response in
            guard visible, response == .OK, let url = panel.url else { return }
            let path = url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { Data(bytes: $0, count: strlen($0)) }
            }
            guard let path else { return }
            root = path
            records = nil
            selectedID = nil
            notice = nil
            mutationError = nil
            load()
        }
    }

    private func submit(root: Data, _ arguments: [Data], completion: @escaping (Result<Data, Error>) -> Void) {
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_RECOVERY"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-recovery").path
        worker.submit(executable: executable, arguments: [root] + arguments, completion: completion)
    }

    private func load() {
        guard let root else { return }
        progress = "Reading Recovery…"
        listingError = nil
        submit(root: root, [Data("list".utf8)]) { result in
            guard visible else { return }
            progress = nil
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let loaded = try decoder.decode([RecoveryRecord].self, from: result.get())
                records = loaded
                if !loaded.contains(where: { $0.id == selectedID }) { selectedID = nil }
            } catch {
                records = nil
                selectedID = nil
                listingError = error.localizedDescription
            }
        }
    }

    private func restore(_ id: String, to destination: Data) {
        change("restore", arguments: [Data(id.utf8), destination])
    }

    private func change(_ action: String, arguments: [Data]) {
        guard let root, progress == nil else { return }
        let moving = action == "move"
        mutating = true
        progress = moving ? "Moving file to Recovery…" : "Restoring file…"
        notice = nil
        mutationError = nil
        submit(root: root, [Data(action.utf8)] + arguments) { result in
            guard visible else { return }
            mutating = false
            do {
                let receipt = try JSONDecoder().decode(RecoveryReceipt.self, from: result.get())
                if moving { moved = true }
                notice = moving ? "Moved to Recovery. ID \(receipt.id)." : "File restored."
            } catch {
                let location = moving ? "original file location" : "restore destination"
                mutationError = "\(error.localizedDescription)\nCheck Recovery and the \(location) before retrying."
            }
            onFileChange()
            load()
        }
    }
}
