import Foundation
import PaneNavigation
import SwiftUI

final class SMBFileOperationApproval {
    struct MountChanged: LocalizedError {
        var errorDescription: String? {
            "The SMB share disconnected or changed. Reconnect and open a new file operation."
        }
    }

    private let lock = NSLock()
    private var matchesMount: (() -> Bool)?

    init(matchesMount: @escaping () -> Bool) {
        self.matchesMount = matchesMount
    }

    func invalidate() {
        lock.withLock { matchesMount = nil }
    }

    func validate() throws {
        guard lock.withLock({ matchesMount?() == true }) else { throw MountChanged() }
    }
}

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

        var undoDetail: String {
            switch self {
            case .move, .rename: "Undo same-volume file and folder changes in Manual Change History. Symbolic link changes are unrecorded."
            default: "Manual Change History can move this unchanged item to a same-volume Recovery folder."
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let source: Data?
    let destinationFolder: Data
    let initialName: Data
    var sourceIdentity: FinderTransfer.FileIdentity? = nil
    var sourceHost: String? = nil
    var copyReview: String? = nil
    var smbApprovals: [SMBFileOperationApproval] = []

    static func reviewCopy(
        source: Data, destinationFolder: Data, initialName: Data, sourceHost: String?,
        smbApprovals: [SMBFileOperationApproval] = [],
        journal: URL? = nil, on worker: ListingWorker,
        completion: @escaping (Result<FileAction, Error>) -> Void
    ) {
        do {
            try FileOperations.submit(worker: worker, arguments: [Data("review-copy".utf8), source, destinationFolder],
                                      withHistory: false, journal: journal, smbApprovals: smbApprovals) { result in
                completion(Result {
                    let review = try JSONDecoder().decode(String.self, from: result.get())
                    return FileAction(kind: .copy, source: source, destinationFolder: destinationFolder,
                                      initialName: initialName, sourceHost: sourceHost, copyReview: review,
                                      smbApprovals: smbApprovals)
                })
            }
        } catch {
            completion(.failure(error))
        }
    }

    static func isValidName(_ leaf: Data) -> Bool {
        !leaf.isEmpty && !leaf.contains(0) && !leaf.contains(47)
            && leaf != Data(".".utf8) && leaf != Data("..".utf8)
    }

    static func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8: \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    func submit(
        name: Data, keepBoth: Bool, recordUndo: Bool = false, journal: URL? = nil,
        batch: (id: UUID, step: Int)? = nil, cancelInput: Pipe? = nil, on worker: ListingWorker,
        onProgress: ((FileCopyProgress) -> Void)? = nil,
        completion: @escaping (Result<FileActionResult, Error>) -> Void
    ) {
        var arguments = [Data(kind.rawValue.utf8)]
        let progress = kind == .copy ? onProgress : nil
        if progress != nil { arguments.append(Data("--progress".utf8)) }
        if cancelInput != nil { arguments.append(Data("--cancel-stdin".utf8)) }
        if let copyReview { arguments += [Data("--reviewed".utf8), Data(copyReview.utf8)] }
        arguments.append(Data((keepBoth ? "--keep-both" : "--skip").utf8))
        if let source { arguments.append(source) }
        arguments.append(destination(named: name))
        let perform = { [arguments] in
            do {
                if let sourceIdentity, let source,
                   FinderTransfer.movableIdentity(at: source, includingSymbolicLinks: true) != sourceIdentity {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [
                        NSLocalizedDescriptionKey: "The source is missing or was replaced since the review opened."
                    ])
                }
                var stream = FileCopyOutput()
                let onData: ((Data) -> Void)? = progress.map { handler in
                    { stream.consume($0, onProgress: handler) }
                }
                try FileOperations.submit(worker: worker, arguments: arguments, withHistory: recordUndo,
                                          journal: journal, batch: batch, input: cancelInput,
                                          smbApprovals: smbApprovals, onData: onData) { result in
                    completion(Result {
                        let data = try result.get()
                        return try JSONDecoder().decode(FileActionResult.self, from: progress == nil ? data : stream.outcome)
                    })
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
        if sourceIdentity == nil { perform() }
        else { DispatchQueue.global(qos: .userInitiated).async { perform() } }
    }

    func destination(named name: Data) -> Data {
        var path = destinationFolder
        if path.last != 47 { path.append(47) }
        path.append(name)
        return path
    }
}

enum FileOperations {
    static func submit(
        worker: ListingWorker, arguments: [Data], withHistory: Bool = true, journal: URL? = nil,
        batch: (id: UUID, step: Int)? = nil, input: Pipe? = nil,
        smbApprovals: [SMBFileOperationApproval] = [],
        onData: ((Data) -> Void)? = nil,
        completion: @escaping (Result<Data, Error>) -> Void
    ) throws {
        let manager = FileManager.default
        let executable = AdapterLocator.executable("pairfinder-fileops", override: "PAIRFINDER_FILEOPS")
        let journal = try journal ?? journalURL()
        if withHistory {
            try manager.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let journalFlag = withHistory ? "--journal" : "--protect-journal"
        var prefix = [journalFlag, journal.path]
        if withHistory, let batch {
            prefix += ["--batch", batch.id.uuidString, String(batch.step)]
        }
        let beforeLaunch: (() throws -> Void)? = smbApprovals.isEmpty ? nil : {
            for approval in smbApprovals { try approval.validate() }
        }
        worker.submit(executable: executable, arguments: prefix.map { Data($0.utf8) } + arguments,
                      input: input, beforeLaunch: beforeLaunch, onData: onData, completion: completion)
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
    let pathBytes: [UInt8]?

    var displayPath: String { pathBytes.map { FileAction.display(Data($0)) } ?? path }
}

struct FileCopyProgress: Decodable {
    let bytesCopied: UInt64
    let totalBytes: UInt64
}

private struct FileCopyOutput {
    private let decoder = JSONDecoder()
    private var buffered = Data()
    private(set) var outcome = Data()

    mutating func consume(_ chunk: Data, onProgress: (FileCopyProgress) -> Void) {
        buffered.append(chunk)
        while let newline = buffered.firstIndex(of: 10) {
            let line = Data(buffered.prefix(upTo: newline))
            buffered.removeSubrange(...newline)
            if let progress = try? decoder.decode(FileCopyProgress.self, from: line) {
                onProgress(progress)
            } else {
                outcome = line
            }
        }
    }
}

private struct ReplacementReview: Decodable {
    let review: String
    let sourceBytes: [UInt8]
    let destinationBytes: [UInt8]
    let recoveryBytes: [UInt8]

    var arguments: [Data] {
        [Data("replace-copy".utf8), Data(recoveryBytes), Data(sourceBytes),
         Data(destinationBytes), Data(review.utf8)]
    }
}

struct FileActionSheet: View {
    private enum CollisionChoice: Hashable {
        case keepBoth, skip, replace
    }

    let action: FileAction
    let recoveryRoot: Data?
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String?
    @State private var collision = CollisionChoice.keepBoth
    @State private var replacementReview: ReplacementReview?
    @State private var confirmReplacement = false
    @State private var recordUndo = true
    @State private var running = false
    @State private var copyProgress: FileCopyProgress?
    @State private var cancelInput: Pipe?
    @State private var cancelling = false
    @State private var succeeded = false
    @State private var message: String?
    @State private var worker = ListingWorker()

    private var leaf: Data {
        name.map { Data($0.utf8) } ?? action.initialName
    }

    private var validName: Bool { FileAction.isValidName(leaf) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.kind.title).font(.headline)
            if let host = action.sourceHost {
                Label(host, systemImage: "network").font(.caption)
            }
            if let source = action.source {
                Text(FileAction.display(source)).lineLimit(1).truncationMode(.middle)
            }
            Text("Destination folder").font(.caption)
            Text(FileAction.display(action.destinationFolder)).lineLimit(1).truncationMode(.middle)
            TextField("Name", text: Binding(
                get: { name ?? FileAction.display(action.initialName) },
                set: { name = $0 }
            ))
            .disabled(running || succeeded)
            Picker("If the name is taken", selection: $collision) {
                Text("Keep both").tag(CollisionChoice.keepBoth)
                Text("Skip").tag(CollisionChoice.skip)
                if action.kind == .copy {
                    Text("Replace with Recovery").tag(CollisionChoice.replace)
                }
            }
            .disabled(running || succeeded)
            if collision == .replace {
                Text(recoveryRoot == nil
                    ? "Choose a private same-volume folder in Recovery before replacing a file."
                    : "PairFinder will save the existing file in Recovery before publishing the copy.")
                    .foregroundStyle(.secondary)
            } else {
                Toggle("Record undo", isOn: $recordUndo)
                    .disabled(running || succeeded)
                Text(recordUndo
                    ? action.kind.undoDetail
                    : "PairFinder cannot undo this operation.")
                    .foregroundStyle(.secondary)
            }
            if running {
                if cancelling {
                    ProgressView("Cancelling copy…")
                    Text("An unresponsive drive or share can delay cancellation.")
                        .foregroundStyle(.secondary)
                } else if let copyProgress {
                    if copyProgress.bytesCopied < copyProgress.totalBytes {
                        ProgressView(value: Double(copyProgress.bytesCopied), total: Double(copyProgress.totalBytes)) {
                            Text("\(copyProgress.bytesCopied.formatted()) of \(copyProgress.totalBytes.formatted()) bytes staged")
                        }
                    } else {
                        ProgressView("Finishing copy…")
                    }
                } else {
                    ProgressView(cancelInput == nil ? "Working…" : "Copying…")
                }
            }
            if let message { Text(message).textSelection(.enabled) }
            HStack {
                Spacer()
                if cancelInput != nil {
                    Button("Cancel Copy", action: cancelCopy)
                        .keyboardShortcut(.cancelAction)
                        .disabled(cancelling)
                } else {
                    Button("Close") { dismiss() }.disabled(running)
                }
                if collision == .replace {
                    Button("Review Replacement…", action: reviewReplacement)
                        .disabled(!validName || running || succeeded || recoveryRoot == nil)
                } else {
                    Button(action.kind.title, action: perform)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!validName || running || succeeded)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 430)
        .interactiveDismissDisabled(running)
        .onDisappear(perform: cancelCopy)
        .alert("Replace this file?", isPresented: $confirmReplacement, presenting: replacementReview) { preview in
            Button("Cancel", role: .cancel) {}
            Button("Replace File", role: .destructive) { replace(preview) }
        } message: { preview in
            Text("""
                Copy from \(FileAction.display(Data(preview.sourceBytes)))
                Replace \(FileAction.display(Data(preview.destinationBytes)))
                Save the original in \(FileAction.display(Data(preview.recoveryBytes)))

                Recovery stays on this volume. Undo requires the original and an unchanged copy.
                """)
        }
    }

    private func reviewReplacement() {
        guard validName, !running, !succeeded, let recoveryRoot, let source = action.source else { return }
        running = true
        message = nil
        do {
            try FileOperations.submit(worker: worker, arguments: [
                Data("review-replace".utf8), recoveryRoot, source, action.destination(named: leaf),
            ], smbApprovals: action.smbApprovals) { result in
                running = false
                do {
                    replacementReview = try JSONDecoder().decode(ReplacementReview.self, from: result.get())
                    confirmReplacement = true
                } catch {
                    message = error.localizedDescription
                }
            }
        } catch {
            running = false
            message = error.localizedDescription
        }
    }

    private func replace(_ preview: ReplacementReview) {
        running = true
        message = nil
        do {
            try FileOperations.submit(worker: worker, arguments: preview.arguments, smbApprovals: action.smbApprovals) { result in
                finish(Result { try JSONDecoder().decode(FileActionResult.self, from: result.get()) })
            }
        } catch {
            finish(.failure(error))
        }
    }

    private func perform() {
        guard validName && !running && !succeeded else { return }
        running = true
        message = nil
        copyProgress = nil
        cancelInput = action.kind == .copy ? Pipe() : nil
        action.submit(name: leaf, keepBoth: collision == .keepBoth, recordUndo: recordUndo,
                      cancelInput: cancelInput, on: worker, onProgress: { copyProgress = $0 }, completion: finish)
    }

    private func cancelCopy() {
        guard let cancelInput, !cancelling else { return }
        // Keep the writer open until the worker finishes so a request made before
        // launch also reaches the helper through its input pipe.
        try? cancelInput.fileHandleForWriting.write(contentsOf: Data([1]))
        cancelling = true
    }

    private func finish(_ result: Result<FileActionResult, Error>) {
        try? cancelInput?.fileHandleForWriting.close()
        cancelInput = nil
        copyProgress = nil
        cancelling = false
        running = false
        refresh()
        do {
            let response = try result.get()
            if response.status == "cancelled" {
                message = "Copy cancelled."
                return
            }
            message = "\(response.status.capitalized) \(response.displayPath)"
            succeeded = response.status != "skipped"
        } catch {
            message = error.localizedDescription
        }
    }
}
