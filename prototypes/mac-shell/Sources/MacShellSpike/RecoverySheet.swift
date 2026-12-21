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

private struct RecoverySelectionIdentity: Codable {
    let device: UInt64
    let inode: UInt64
    let kind: UInt32
    let birth: [Int]

    init(_ identity: FinderTransfer.FileIdentity) {
        device = UInt64(bitPattern: Int64(identity.device))
        inode = identity.inode
        kind = UInt32(identity.kind)
        birth = [identity.birthSeconds, identity.birthNanoseconds]
    }
}

struct RecoveryFolderChoice: Codable {
    private static let key = "PairFinder.verifiedRecoveryFolder"
    let path: Data
    private let identity: RecoverySelectionIdentity

    init?(path: Data) {
        guard path.first == 47, !path.contains(0), let identity = FinderTransfer.movableIdentity(at: path),
              identity.kind == S_IFDIR else { return nil }
        self.path = path
        self.identity = RecoverySelectionIdentity(identity)
    }

    static func remembered(in defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func remember(in defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key)
        }
    }

    func adapterArguments() throws -> [Data] {
        [Data("--root-identity".utf8), try JSONEncoder().encode(identity), path]
    }
}

struct RecoverySheet: View {
    let selectedItems: [Data]
    let paneDirectory: Data
    @Binding var root: Data?
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var visible = false
    @State private var historyOpen = false
    @State private var folderPath: Data?
    @State private var folderChoice: RecoveryFolderChoice?
    @State private var records: [RecoveryRecord]?
    @State private var selectedIDs = Set<String>()
    @State private var alternate = ""
    @State private var progress: String?
    @State private var mutating = false
    @State private var confirmMove = false
    @State private var stopRequested = false
    @State private var moved = Set<Data>()
    @State private var reviewedSelection: [Data: FinderTransfer.FileIdentity]?
    @State private var notice: String?
    @State private var results: [String] = []
    @State private var listingError: String?

    private var sources: [Data] {
        let currentDirectory = FileManager.default.currentDirectoryPath
        return selectedItems.map { $0.first == 47 ? $0 : Data((currentDirectory + "/").utf8) + $0 }
            .filter { !moved.contains($0) }
    }

    private var reviewedSources: [Data] { sources.filter { reviewedSelection?[$0] != nil } }

    private var restoreSteps: [RecoveryStep] {
        (records ?? []).compactMap { record in
            guard selectedIDs.contains(record.id), let destination = record.destination else { return nil }
            return RecoveryStep(path: destination, arguments: [Data(record.id.utf8), destination])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recovery").font(.headline)
            HStack {
                Button("Choose Recovery Folder…", action: chooseRoot)
                Button("Refresh") { load() }.disabled(folderPath == nil)
                Button("Manual Change History…") { historyOpen = true }
            }
            .disabled(progress != nil)
            if let folderPath {
                Text(display(folderPath)).textSelection(.enabled)
            } else {
                Text("Choose an existing private folder on the same volume as the items.")
                    .foregroundStyle(.secondary)
            }
            if !sources.isEmpty {
                HStack {
                    Text(sources.count == 1 ? display(sources[0]) : "\(sources.count) selected items")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(sources.count == 1 ? "Move Item to Recovery…" : "Move Selected Items to Recovery…") { confirmMove = true }
                        .disabled(records == nil || progress != nil || reviewedSources.isEmpty)
                }
                if reviewedSelection == nil {
                    Text("Checking the selected items…").foregroundStyle(.secondary)
                } else if reviewedSources.count < sources.count {
                    Text("\(sources.count - reviewedSources.count) unavailable or unsupported items will stay in place.")
                        .foregroundStyle(.secondary)
                }
                if sources.count > 1 {
                    DisclosureGroup("Review selected paths") {
                        ScrollView {
                            LazyVStack(alignment: .leading) {
                                ForEach(sources, id: \.self) { path in
                                    Text(display(path)).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 100)
                    }
                }
            }
            if let progress { ProgressView(progress) }
            if let notice { Text(notice).textSelection(.enabled) }
            if !results.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(results.indices, id: \.self) { index in
                            Text(results[index]).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 100)
                .accessibilityLabel("Recovery results")
            }
            if let listingError { Text(listingError).foregroundStyle(.red).textSelection(.enabled) }
            if let records, !records.isEmpty {
                List(records, selection: $selectedIDs) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.destination.map(display) ?? record.id)
                            .lineLimit(1).truncationMode(.middle)
                        if record.destination != nil {
                            Text("Record \(record.id)").font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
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
            if !restoreSteps.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button(restoreSteps.count == 1 ? "Restore to Original Location" : "Restore to Original Locations") {
                        change("restore", steps: restoreSteps)
                    }
                    if restoreSteps.count == 1 {
                        HStack {
                            TextField("Alternate absolute path", text: $alternate)
                                .accessibilityLabel("Alternate restore path")
                            Button("Restore to Alternate Path") {
                                let path = Data(alternate.utf8)
                                let id = restoreSteps[0].arguments[0]
                                change("restore", steps: [RecoveryStep(path: path, arguments: [id, path])])
                            }
                            .disabled(!alternate.hasPrefix("/"))
                        }
                    }
                }
                .disabled(progress != nil)
            }
            HStack {
                Spacer()
                if mutating {
                    Button("Stop After Current") {
                        stopRequested = true
                        progress = "Stopping after the current item…"
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(stopRequested)
                } else {
                    Button(progress != nil ? "Cancel" : "Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 570, minHeight: 400)
        .interactiveDismissDisabled(mutating)
        .sheet(isPresented: $historyOpen, onDismiss: {
            load()
        }) {
            ManualChangeHistorySheet(recoveryRoot: nil,
                                     verifiedRecoveryFolder: records == nil ? nil : folderChoice,
                                     onFileChange: onFileChange)
        }
        .onAppear {
            visible = true
            if folderPath == nil {
                let remembered = RecoveryFolderChoice.remembered()
                folderPath = root ?? remembered?.path
                if remembered?.path == folderPath { folderChoice = remembered }
            }
            load()
        }
        .task { await reviewSelection() }
        .onDisappear {
            visible = false
            if !mutating { worker.cancel() }
        }
        .onChange(of: selectedIDs) { _ in alternate = "" }
        .alert(reviewedSources.count == 1 ? "Move this item to Recovery?" : "Move \(reviewedSources.count) items to Recovery?", isPresented: $confirmMove) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Recovery", action: moveSelection)
        } message: {
            if let folderPath {
                Text("PairFinder will move the selected items and any folder contents to \(display(folderPath)). The contents stay on this volume, so moving them reclaims 0 bytes of their space.")
            }
        }
    }

    @MainActor
    private func reviewSelection() async {
        let paths = sources
        let review = Task.detached(priority: .userInitiated) {
            var snapshots: [Data: FinderTransfer.FileIdentity] = [:]
            for path in paths {
                guard !Task.isCancelled else { break }
                if let identity = FinderTransfer.movableIdentity(at: path) {
                    snapshots[path] = identity
                }
            }
            return snapshots
        }
        let snapshots = await withTaskCancellationHandler {
            await review.value
        } onCancel: {
            review.cancel()
        }
        if !Task.isCancelled { reviewedSelection = snapshots }
    }

    private func moveSelection() {
        let encoder = JSONEncoder()
        do {
            let steps: [RecoveryStep] = try sources.compactMap { path in
                guard let identity = reviewedSelection?[path] else { return nil }
                let snapshot = try encoder.encode(RecoverySelectionIdentity(identity))
                return RecoveryStep(path: path, arguments: [path, snapshot])
            }
            change("move-reviewed", steps: steps)
        } catch {
            notice = "The selected items could not be prepared for Recovery. Open Recovery again to review them."
        }
    }

    private func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8 path \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    static func startingDirectoryURL(for path: Data) -> URL? {
        guard path.first == 47, !path.contains(0) else { return nil }
        let bytes = path.map(CChar.init(bitPattern:)) + [0]
        return bytes.withUnsafeBufferPointer { buffer in
            guard let pointer = buffer.baseAddress else { return nil }
            var info = stat()
            guard stat(pointer, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            return URL(fileURLWithFileSystemRepresentation: pointer, isDirectory: true, relativeTo: nil)
        }
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.title = "Choose a private Recovery folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        if let directory = Self.startingDirectoryURL(for: paneDirectory) {
            panel.directoryURL = directory
        }
        panel.begin { response in
            guard visible, response == .OK, let url = panel.url else { return }
            let path = url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { Data(bytes: $0, count: strlen($0)) }
            }
            guard let path else { return }
            folderPath = path
            folderChoice = nil
            records = nil
            selectedIDs = []
            notice = nil
            results = []
            load(remember: true)
        }
    }

    private func submit(folder: RecoveryFolderChoice, _ arguments: [Data], completion: @escaping (Result<Data, Error>) -> Void) {
        let executable = AdapterLocator.executable("pairfinder-recovery", override: "PAIRFINDER_RECOVERY")
        do {
            let journal = try FileOperations.journalURL()
            let storage = journal.deletingLastPathComponent().appendingPathComponent("PairFinder", isDirectory: true)
            let protected = [Data("--protect".utf8), Data(journal.path.utf8),
                             Data("--protect".utf8), Data(storage.path.utf8)]
            worker.submit(executable: executable, arguments: protected + (try folder.adapterArguments()) + arguments,
                          completion: completion)
        } catch { completion(.failure(error)) }
    }

    private func load(remember: Bool = false) {
        guard let folderPath else { return }
        guard let choice = folderChoice ?? RecoveryFolderChoice(path: folderPath) else {
            listingError = "The Recovery folder is unavailable. Reconnect the volume or choose a private Recovery folder."
            progress = nil
            records = nil
            selectedIDs = []
            return
        }
        folderChoice = choice
        progress = "Reading Recovery…"
        listingError = nil
        submit(folder: choice, [Data("list".utf8)]) { result in
            guard visible else { return }
            progress = nil
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let loaded = try decoder.decode([RecoveryRecord].self, from: result.get())
                records = loaded
                selectedIDs.formIntersection(loaded.map(\.id))
                if remember {
                    choice.remember()
                    root = choice.path
                }
            } catch {
                records = nil
                selectedIDs = []
                listingError = error.localizedDescription
            }
        }
    }

    private struct RecoveryStep {
        let path: Data
        let arguments: [Data]
    }

    private func change(_ action: String, steps: [RecoveryStep]) {
        guard let folderChoice, progress == nil, records != nil, !steps.isEmpty else { return }
        mutating = true
        notice = nil
        results = []
        stopRequested = false
        changeNext(action, folder: folderChoice, steps: steps, index: 0)
    }

    private func changeNext(_ action: String, folder: RecoveryFolderChoice, steps: [RecoveryStep], index: Int) {
        guard visible else { return }
        guard !stopRequested, index < steps.count else {
            mutating = false
            let remaining = steps.count - index
            if remaining > 0 { notice = "Stopped. \(remaining) items were not processed." }
            onFileChange()
            load()
            return
        }
        let step = steps[index]
        let moving = action == "move-reviewed"
        progress = "\(moving ? "Moving to Recovery" : "Restoring"): \(index + 1) of \(steps.count)…"
        submit(folder: folder, [Data(action.utf8)] + step.arguments) { result in
            guard visible else { return }
            do {
                let receipt = try JSONDecoder().decode(RecoveryReceipt.self, from: result.get())
                if moving { moved.insert(step.path) }
                results.append(moving ? "Moved \(display(step.path)) to Recovery. ID \(receipt.id)." : "Restored \(display(step.path)).")
            } catch {
                results.append("\(display(step.path)): \(error.localizedDescription) Check Recovery and this path before retrying.")
            }
            DispatchQueue.main.async {
                changeNext(action, folder: folder, steps: steps, index: index + 1)
            }
        }
    }
}
