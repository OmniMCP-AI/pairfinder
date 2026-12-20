import PaneNavigation
import SwiftUI

struct CleanupFolderGrowth {
    let change: DiskUsageHistory.Change
    let device: UInt64
    let inode: UInt64
    let revision: Int
}

struct CleanupAdviceSheet: View {
    let root: Data
    let folder: String
    let identity: CleaningPreviewSource.RootIdentity
    let entries: [CleaningReport.Entry]
    let limited: Bool
    let growth: DiskUsageHistory.Change?
    @ObservedObject var space: SpaceModel

    @Environment(\.dismiss) private var dismiss
    @AppStorage("PairFinder.cleanupChoices") private var savedChoices = Data()
    @State private var worker = ListingWorker()
    @State private var selected: Set<Data> = []
    @State private var groups: [CleanupAdvice.Group] = []
    @State private var scanMessage: String?
    @State private var scanning = false
    @State private var volumeID: String?

    private struct ScanRequest: Encodable {
        let device: UInt64
        let inode: UInt64
        let paths: [String]
    }

    private struct ScanResult: Decodable {
        let complete: Bool
        let groups: [CleanupAdvice.Group]
    }

    private struct SavedChoice: Codable {
        let folder: Data
        let device: UInt64
        let inode: UInt64
        let path: Data
        let choice: CleanupAdvice.Choice
        let revision: CleaningReport.Entry.Revision?

        func applicableChoice(for entry: CleaningReport.Entry) -> CleanupAdvice.Choice? {
            if choice == .replaceable && (revision == nil || revision != entry.revision) { return nil }
            return choice
        }
    }

    private var allChoices: [SavedChoice] { (try? JSONDecoder().decode([SavedChoice].self, from: savedChoices)) ?? [] }
    private func isInThisFolder(_ choice: SavedChoice) -> Bool {
        choice.folder == Data(folder.utf8) && choice.device == identity.device && choice.inode == identity.inode
    }

    private var advice: CleanupAdvice {
        let choices = Dictionary(allChoices.filter(isInThisFolder).map { ($0.path, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
        let items: [CleanupAdvice.Item] = entries.compactMap { entry in
            guard let size = entry.size, let bytes = UInt64(exactly: size), let filename = entry.path.last else { return nil }
            let relativePath = entry.path.joined(separator: "/")
            let path = folder == "/" ? "/" + relativePath : folder + "/" + relativePath
            let inDownloads = downloads.map { path.hasPrefix($0 + "/") } ?? false
            let role: CleanupAdvice.Role
            switch entry.status {
            case .preserve: role = .preservedOriginal
            case .archiveCandidate: role = .draft
            default: role = .init(filename: filename, inDownloads: inDownloads)
            }
            let choice = choices[CleanupAdvice.pathID(entry.path)]?.applicableChoice(for: entry)
            return .init(path: entry.path, bytes: bytes, role: role, choice: choice)
        }
        return CleanupAdvice(items: items, groups: groups)
    }

    var body: some View {
        let advice = advice
        let estimate = advice.candidateBytes(for: selected)
        VStack(alignment: .leading, spacing: 10) {
            Text("Cleanup Advice").font(.headline)
            Text(verbatim: folder).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            if let growth, case .increased(let bytes) = growth.allocated {
                Text("Disk Usage measured \(cleanupSize(bytes)) more allocated in this folder since \(growth.previousDate.formatted(date: .abbreviated, time: .shortened)).")
                    .help("The measurement compares total allocated size across two complete folder scans.")
            } else {
                Text("Open this review from Disk Usage to include measured folder growth.").foregroundStyle(.secondary)
            }
            HStack {
                if scanning {
                    ProgressView().controlSize(.small)
                    Text("Checking file contents…")
                    Button("Stop") {
                        worker.cancel()
                        scanning = false
                        scanMessage = "Verification stopped."
                    }
                } else {
                    Button(scanMessage == nil ? "Verify Exact Duplicates" : "Verify Again", action: scan)
                        .disabled(entries.count < 2)
                    if let scanMessage { Text(scanMessage).foregroundStyle(.secondary) }
                }
                Spacer()
                if allChoices.contains(where: isInThisFolder) {
                    Button("Forget Choices for This Folder") {
                        save(allChoices.filter { !isInThisFolder($0) })
                    }
                }
            }
            if limited { Text("Spring Cleaning reached its scan limit. Advice covers the reviewed files.").foregroundStyle(.secondary) }
            List {
                if advice.recommendations.isEmpty {
                    Text("No files available for advice.").foregroundStyle(.secondary)
                }
                ForEach(advice.recommendations.sorted {
                    $0.candidateBytes > 0 && $1.candidateBytes == 0
                }) { recommendation in
                    row(recommendation)
                }
            }
            Text("Selected estimate: \(cleanupSize(estimate)) logical. Free space may change by a different amount.")
                .foregroundStyle(.secondary)
            if let volumeID, let measurement = space.cleanupMeasurements[volumeID], measurement.folder == folder {
                Text("Baseline saved for \(cleanupSize(measurement.candidateBytes)) in selected candidates. After acting, return to Free Space to measure.").foregroundStyle(.secondary)
            } else if let volumeID, !space.volumes.contains(where: { $0.id == volumeID }) {
                Text("Add this volume in Free Space to measure before and after cleanup.").foregroundStyle(.secondary)
            } else if volumeID == nil {
                Text("A local volume reading is needed for a baseline.").foregroundStyle(.secondary)
            }
            HStack {
                Button("Measure Free Space Baseline") {
                    guard let volumeID else { return }
                    space.measureCleanupBaseline(volume: volumeID, folder: folder, candidateBytes: estimate)
                }
                .disabled(estimate == 0 || space.busy ||
                          !space.volumes.contains(where: { $0.id == volumeID && $0.reading != nil }))
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(minWidth: 675, minHeight: 500)
        .task {
            let folder = folder
            volumeID = await Task.detached(priority: .utility) { LocalSpaceVolume.id(containing: folder) }.value
        }
        .onDisappear { worker.cancel() }
    }

    private func row(_ recommendation: CleanupAdvice.Recommendation) -> some View {
        HStack(alignment: .top) {
            if recommendation.candidateBytes > 0 {
                Toggle("Include in estimate", isOn: Binding(
                    get: { selected.contains(recommendation.id) },
                    set: { include in
                        if include { selected.insert(recommendation.id) }
                        else { selected.remove(recommendation.id) }
                    }
                )).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(recommendation.item.path.joined(separator: "/")).textSelection(.enabled)
                Text("\(recommendation.kind.rawValue) · \(cleanupSize(recommendation.item.bytes))")
                    .font(.caption.weight(.semibold))
                Text(recommendation.reason).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu("Choice") {
                Button("Keep This Path") { choose(.keep, for: recommendation.id) }
                if recommendation.item.role != .preservedOriginal && recommendation.item.choice != .replaceable {
                    Button("I Can Replace This File") { choose(.replaceable, for: recommendation.id) }
                }
                Button("Dismiss Advice for This Path") { choose(.dismiss, for: recommendation.id) }
                if recommendation.item.choice != nil {
                    Button("Forget Choice for This Path") { choose(nil, for: recommendation.id) }
                }
            }.fixedSize()
        }
    }

    private func choose(_ choice: CleanupAdvice.Choice?, for path: Data) {
        let revision = choice == .replaceable
            ? entries.first(where: { CleanupAdvice.pathID($0.path) == path })?.revision
            : nil
        guard choice != .replaceable || revision != nil else { return }
        selected.remove(path)
        var remaining = allChoices.filter { !isInThisFolder($0) || $0.path != path }
        if let choice {
            remaining.insert(.init(folder: Data(folder.utf8), device: identity.device, inode: identity.inode,
                                   path: path, choice: choice, revision: revision), at: 0)
        }
        save(remaining)
    }

    private func save(_ choices: [SavedChoice]) {
        if let encoded = try? JSONEncoder().encode(Array(choices.prefix(1_000))) { savedChoices = encoded }
    }

    private func scan() {
        let paths = advice.recommendations.map { $0.item.path.joined(separator: "/") }
        let request = ScanRequest(device: identity.device, inode: identity.inode, paths: paths)
        guard let data = try? JSONEncoder().encode(request) else {
            scanMessage = "Could not start duplicate verification."
            return
        }
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting
        scanning = true
        groups = []
        selected = []
        let executable = AdapterLocator.executable("pairfinder-duplicates", override: "PAIRFINDER_DUPLICATES")
        worker.submit(executable: executable, arguments: [root, Data("--review".utf8)], input: pipe, onStart: {
            DispatchQueue.global(qos: .utility).async {
                try? writer.write(contentsOf: data)
                try? writer.close()
            }
        }) { result in
            scanning = false
            do {
                let report = try JSONDecoder().decode(ScanResult.self, from: result.get())
                groups = report.groups
                let coverage = report.complete ? "" : " Partial scan. Some files could not be checked."
                scanMessage = "\(groups.count) byte-for-byte matching groups." + coverage
            } catch {
                scanMessage = "Duplicate verification unavailable. \(error.localizedDescription)"
            }
        }
    }
}

func cleanupSize(_ bytes: UInt64) -> String {
    guard let count = Int64(exactly: bytes) else { return "\(bytes.formatted()) bytes" }
    return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}
