import Foundation
import PaneNavigation
import SwiftUI

struct FileAction: Identifiable {
    enum Kind: String {
        case create, copy, move, rename
        case createFolder = "create-folder"

        var title: String {
            switch self {
            case .create: "New File"
            case .createFolder: "New Folder"
            default: rawValue.capitalized
            }
        }

        var undoLabel: String {
            switch self {
            case .move, .rename: "Record undo for regular files"
            default: "Record undo"
            }
        }

        var undoDetail: String {
            switch self {
            case .move, .rename: "Undo same-volume regular-file changes in Manual Change History."
            default: "Manual Change History can move this unchanged item to a same-volume Recovery folder."
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let source: Data?
    let destinationFolder: Data
    let initialName: Data

    func submit(
        name: Data, keepBoth: Bool, recordUndo: Bool = false, on worker: ListingWorker,
        completion: @escaping (Result<FileActionResult, Error>) -> Void
    ) {
        var destination = destinationFolder
        if destination.last != 47 { destination.append(47) }
        destination.append(name)
        var arguments = [Data(kind.rawValue.utf8), Data((keepBoth ? "--keep-both" : "--skip").utf8)]
        if let source { arguments.append(source) }
        arguments.append(destination)
        do {
            try FileOperations.submit(worker: worker, arguments: arguments, withHistory: recordUndo) { result in
                completion(Result { try JSONDecoder().decode(FileActionResult.self, from: result.get()) })
            }
        } catch {
            completion(.failure(error))
        }
    }
}

enum FileOperations {
    static func submit(
        worker: ListingWorker, arguments: [Data], withHistory: Bool = true,
        completion: @escaping (Result<Data, Error>) -> Void
    ) throws {
        let manager = FileManager.default
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_FILEOPS"]
            ?? URL(fileURLWithPath: manager.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-fileops").path
        let journal = try journalURL()
        if withHistory {
            try manager.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let journalFlag = withHistory ? "--journal" : "--protect-journal"
        var arguments = arguments
        arguments.insert(contentsOf: [Data(journalFlag.utf8), Data(journal.path.utf8)], at: 0)
        worker.submit(executable: executable, arguments: arguments, completion: completion)
    }

    static func journalURL() throws -> URL {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return support.appendingPathComponent("PairFinder Manual Changes", isDirectory: true)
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
    @State private var recordUndo = true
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
            if action.kind != .copy {
                Toggle(action.kind.undoLabel, isOn: $recordUndo)
                    .disabled(running || succeeded)
                Text(recordUndo
                    ? action.kind.undoDetail
                    : "PairFinder cannot undo this operation.")
                    .foregroundStyle(.secondary)
            } else {
                Text("PairFinder cannot undo this operation yet.")
                    .foregroundStyle(.secondary)
            }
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
        action.submit(name: leaf, keepBoth: keepBoth, recordUndo: action.kind != .copy && recordUndo, on: worker) { result in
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
