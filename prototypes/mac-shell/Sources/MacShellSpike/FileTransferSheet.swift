import PaneNavigation
import SwiftUI

struct FileTransfer: Identifiable {
    enum Kind: String { case copy = "Copy", move = "Move" }

    let id = UUID()
    let files: [FinderTransfer.File]
    let destination: Data
    let kind: Kind

    init(files: [FinderTransfer.File], destination: Data, kind: Kind = .copy) {
        self.files = files
        self.destination = destination
        self.kind = kind
    }

    static func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8: \(path.map { String(format: "%02x", $0) }.joined())]"
    }
}

@MainActor
final class FileTransferBatch: ObservableObject {
    enum Phase { case ready, running, stopping, finished }

    @Published private(set) var phase = Phase.ready
    @Published private(set) var messages: [String] = []
    private let worker = ListingWorker()

    func start(_ request: FileTransfer, keepBoth: Bool, recordUndo: Bool, onFinished: @escaping () -> Void) {
        guard phase == .ready, !request.files.isEmpty else { return }
        phase = .running
        transfer(request, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: onFinished)
    }

    func stopAfterCurrent() {
        if phase == .running { phase = .stopping }
    }

    private func transfer(_ request: FileTransfer, keepBoth: Bool, recordUndo: Bool, onFinished: @escaping () -> Void) {
        guard phase == .running, messages.count < request.files.count else {
            phase = .finished
            onFinished()
            return
        }
        let file = request.files[messages.count]
        let action = FileAction(kind: request.kind == .copy ? .copy : .move, source: file.path,
                                destinationFolder: request.destination, initialName: file.name)
        action.submit(name: file.name, keepBoth: keepBoth, recordUndo: recordUndo, on: worker) { result in
            let name = FileTransfer.display(file.path)
            switch result {
            case .success(let response):
                self.messages.append("\(response.status.capitalized) \(name) → \(response.path)")
            case .failure(let error):
                self.messages.append("\(name): \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                self.transfer(request, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: onFinished)
            }
        }
    }
}

struct FileTransferSheet: View {
    let request: FileTransfer
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var keepBoth = false
    @State private var recordUndo = true
    @StateObject private var batch = FileTransferBatch()

    private var running: Bool { batch.phase == .running || batch.phase == .stopping }

    private var undoDetail: String {
        guard recordUndo else { return "PairFinder cannot undo these changes." }
        switch request.kind {
        case .copy: return "Manual Change History can move unchanged copies to same-volume Recovery."
        case .move: return "Only same-volume regular-file moves can be undone."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(request.kind.rawValue) \(request.files.count) \(request.files.count == 1 ? "item" : "items")").font(.headline)
            Text("Destination folder").font(.caption)
            Text(FileTransfer.display(request.destination)).textSelection(.enabled)
            List {
                if batch.messages.isEmpty {
                    ForEach(request.files.indices, id: \.self) { index in
                        Text(FileTransfer.display(request.files[index].path))
                    }
                } else {
                    ForEach(batch.messages.indices, id: \.self) { index in
                        Text(batch.messages[index]).textSelection(.enabled)
                    }
                }
            }
            .frame(height: 160)
            Picker("If a name is taken", selection: $keepBoth) {
                Text("Skip").tag(false)
                Text("Keep both").tag(true)
            }
            .disabled(batch.phase != .ready)
            Toggle("Record undo for regular files", isOn: $recordUndo)
                .disabled(batch.phase != .ready)
            Text(undoDetail).foregroundStyle(.secondary)
            if running {
                ProgressView(value: Double(batch.messages.count), total: Double(request.files.count)) {
                    Text(batch.phase == .stopping ? "Stopping after the current item…" : "Processing item \(batch.messages.count + 1) of \(request.files.count)…")
                }
            } else if batch.phase == .finished {
                let remaining = request.files.count - batch.messages.count
                Text(remaining > 0 ? "Stopped. \(remaining) items were not processed." : "Processed all \(request.files.count) items. See results above.")
            }
            HStack {
                Spacer()
                if running {
                    Button("Stop After Current", action: batch.stopAfterCurrent)
                        .keyboardShortcut(.cancelAction)
                        .disabled(batch.phase == .stopping)
                } else {
                    Button(batch.phase == .ready ? "Cancel" : "Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                if batch.phase == .ready {
                    Button(request.kind.rawValue) {
                        batch.start(request, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: refresh)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 500)
        .interactiveDismissDisabled(running)
        .onDisappear(perform: batch.stopAfterCurrent)
    }
}
