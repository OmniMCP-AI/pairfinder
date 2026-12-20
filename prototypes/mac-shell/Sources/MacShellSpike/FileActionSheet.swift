import Foundation
import PaneNavigation
import SwiftUI

struct FileAction: Identifiable {
    enum Kind: String {
        case create, copy, move, rename

        var title: String {
            self == .create ? "New File" : rawValue.capitalized
        }
    }

    let id = UUID()
    let kind: Kind
    let source: Data?
    let destinationFolder: Data
    let initialName: Data

    func submit(
        name: Data, keepBoth: Bool, on worker: ListingWorker,
        completion: @escaping (Result<FileActionResult, Error>) -> Void
    ) {
        var destination = destinationFolder
        if destination.last != 47 { destination.append(47) }
        destination.append(name)
        var arguments = [Data(kind.rawValue.utf8), Data((keepBoth ? "--keep-both" : "--skip").utf8)]
        if let source { arguments.append(source) }
        arguments.append(destination)
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_FILEOPS"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-fileops").path
        worker.submit(executable: executable, arguments: arguments) { result in
            completion(Result { try JSONDecoder().decode(FileActionResult.self, from: result.get()) })
        }
    }
}

struct FileActionResult: Decodable {
    let status: String
    let path: String
}

struct FileActionSheet: View {
    let action: FileAction
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String?
    @State private var keepBoth = true
    @State private var running = false
    @State private var succeeded = false
    @State private var message: String?
    @State private var worker = ListingWorker()

    private var leaf: Data {
        name.map { Data($0.utf8) } ?? action.initialName
    }

    private var validName: Bool {
        !leaf.isEmpty && !leaf.contains(0) && !leaf.contains(47)
            && leaf != Data(".".utf8) && leaf != Data("..".utf8)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.kind.title).font(.headline)
            if let source = action.source {
                Text(display(source)).lineLimit(1).truncationMode(.middle)
            }
            Text("Destination folder").font(.caption)
            Text(display(action.destinationFolder)).lineLimit(1).truncationMode(.middle)
            TextField("Name", text: Binding(
                get: { name ?? display(action.initialName) },
                set: { name = $0 }
            ))
            .disabled(running || succeeded)
            Picker("If the name is taken", selection: $keepBoth) {
                Text("Keep both").tag(true)
                Text("Skip").tag(false)
            }
            .disabled(running || succeeded)
            Text("PairFinder cannot undo this operation yet.")
                .foregroundStyle(.secondary)
            if running { ProgressView("Working…") }
            if let message { Text(message).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.disabled(running)
                Button(action.kind.title, action: perform)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!validName || running || succeeded)
            }
        }
        .padding(16)
        .frame(minWidth: 430)
        .interactiveDismissDisabled(running)
    }

    private func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8: \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    private func perform() {
        guard validName && !running && !succeeded else { return }
        running = true
        message = nil
        action.submit(name: leaf, keepBoth: keepBoth, on: worker) { result in
            running = false
            refresh()
            do {
                let response = try result.get()
                message = "\(response.status.capitalized) \(response.path)"
                succeeded = response.status != "skipped"
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
