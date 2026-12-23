import PaneNavigation
import SwiftUI

struct FileTransfer: Identifiable {
    enum Kind: String { case copy = "Copy", move = "Move" }

    let id = UUID()
    let files: [FinderTransfer.File]
    let destination: Data
    let kind: Kind
    let reviewDirection: String?
    let smbApprovals: [SMBFileOperationApproval]

    init(files: [FinderTransfer.File], destination: Data, kind: Kind = .copy, reviewDirection: String? = nil,
         smbApprovals: [SMBFileOperationApproval] = []) {
        self.files = files
        self.destination = destination
        self.kind = kind
        self.reviewDirection = reviewDirection
        self.smbApprovals = smbApprovals
    }

    var actions: [FileAction] {
        files.map {
            FileAction(kind: kind == .copy ? .copy : .move, source: $0.path,
                       destinationFolder: destination, initialName: $0.name, sourceIdentity: $0.moveIdentity,
                       smbApprovals: smbApprovals)
        }
    }
}

@MainActor
final class FileActionBatch: ObservableObject {
    enum Phase { case ready, running, stopping, cancelling, finished }

    @Published private(set) var phase = Phase.ready
    @Published private(set) var messages: [String] = []
    private let worker = ListingWorker()
    private let journal: URL?
    private let id = UUID()
    private var cancelInput: Pipe?

    init(journal: URL? = nil) {
        self.journal = journal
    }

    var isRunning: Bool { phase == .running || phase == .stopping || phase == .cancelling }

    func start(_ actions: [FileAction], keepBoth: Bool, recordUndo: Bool, onFinished: @escaping () -> Void) {
        guard phase == .ready, !actions.isEmpty else { return }
        phase = .running
        process(actions, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: onFinished)
    }

    func stopAfterCurrent() {
        if phase == .running { phase = .stopping }
    }

    func cancelBatch() {
        guard phase == .running || phase == .stopping else { return }
        guard let cancelInput else {
            stopAfterCurrent()
            return
        }
        phase = .cancelling
        // Keep the writer open so requests made before the helper starts are delivered too.
        try? cancelInput.fileHandleForWriting.write(contentsOf: Data([1]))
    }

    private func process(_ actions: [FileAction], keepBoth: Bool, recordUndo: Bool, onFinished: @escaping () -> Void) {
        guard phase == .running, messages.count < actions.count else {
            phase = .finished
            onFinished()
            return
        }
        let action = actions[messages.count]
        cancelInput = action.kind == .copy ? Pipe() : nil
        action.submit(name: action.initialName, keepBoth: keepBoth, recordUndo: recordUndo, journal: journal,
                      batch: (id, messages.count), cancelInput: cancelInput, on: worker) { result in
            try? self.cancelInput?.fileHandleForWriting.close()
            self.cancelInput = nil
            let requested = FileAction.display(action.initialName)
            let name = action.source.map { FileAction.display($0) } ?? requested
            switch result {
            case .success(let response) where response.status == "cancelled":
                self.messages.append("Cancelled \(name)")
            case .success(let response):
                let status = action.kind == .rename && response.status == "moved" ? "Renamed" : response.status.capitalized
                let item = action.source == nil ? response.displayPath : "\(name) → \(response.displayPath)"
                self.messages.append("\(status) \(item)")
            case .failure(let error):
                let item = action.kind == .rename ? "\(name) → \(requested)" : name
                self.messages.append("\(item): \(error.localizedDescription)")
            }
            DispatchQueue.main.async {
                self.process(actions, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: onFinished)
            }
        }
    }
}

struct FileActionBatchProgress: View {
    @ObservedObject var batch: FileActionBatch
    let total: Int

    var body: some View {
        if batch.isRunning {
            ProgressView(value: Double(batch.messages.count), total: Double(total)) {
                let current = min(total, batch.messages.count + 1)
                switch batch.phase {
                case .cancelling: Text("Cancelling the current copy…")
                case .stopping: Text("Stopping after the current item…")
                default: Text("Processing item \(current) of \(total)…")
                }
            }
            if batch.phase == .cancelling {
                Text("An unresponsive drive or share can delay cancellation.")
                    .foregroundStyle(.secondary)
            }
        } else if batch.phase == .finished {
            let remaining = total - batch.messages.count
            if remaining > 0 {
                Text("\(remaining) \(remaining == 1 ? "item was" : "items were") not processed.")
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
    @StateObject private var batch = FileActionBatch()

    private var undoDetail: String {
        guard recordUndo else { return "PairFinder cannot undo these changes." }
        switch request.kind {
        case .copy: return "Manual Change History can move unchanged copies to same-volume Recovery."
        case .move: return "Undo same-volume file and folder moves in Manual Change History. Symbolic link changes are unrecorded."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(request.kind.rawValue) \(request.files.count) \(request.files.count == 1 ? "item" : "items")").font(.headline)
            if let direction = request.reviewDirection {
                Text(direction).font(.caption)
            } else {
                Text("Destination folder").font(.caption)
            }
            Text(FileAction.display(request.destination)).textSelection(.enabled)
            List {
                ForEach(request.files.indices, id: \.self) { index in
                    if index < batch.messages.count {
                        Text(batch.messages[index]).textSelection(.enabled)
                    } else {
                        let path = FileAction.display(request.files[index].path)
                        Text(batch.phase == .finished ? "Not processed \(path)" : path)
                    }
                }
            }
            .frame(height: 160)
            Picker("If a name is taken", selection: $keepBoth) {
                Text("Skip").tag(false)
                Text("Keep both").tag(true)
            }
            .disabled(batch.phase != .ready)
            Toggle("Record undo", isOn: $recordUndo)
                .disabled(batch.phase != .ready)
            Text(undoDetail).foregroundStyle(.secondary)
            FileActionBatchProgress(batch: batch, total: request.files.count)
            HStack {
                Spacer()
                if batch.isRunning {
                    if request.kind == .copy {
                        Button("Cancel Batch", action: batch.cancelBatch)
                            .disabled(batch.phase == .cancelling)
                    }
                    Button("Stop After Current", action: batch.stopAfterCurrent)
                        .keyboardShortcut(.cancelAction)
                        .disabled(batch.phase != .running)
                } else {
                    Button(batch.phase == .ready ? "Cancel" : "Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                if batch.phase == .ready {
                    Button(request.kind.rawValue) {
                        batch.start(request.actions, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: refresh)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 500)
        .interactiveDismissDisabled(batch.isRunning)
        .onDisappear(perform: batch.stopAfterCurrent)
    }
}
