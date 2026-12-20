import AppKit
import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct FreeSpaceReading {
    let volume: String
    let capacity: UInt64
    let free: UInt64

    func change(from earlier: Self) -> String {
        guard volume == earlier.volume, capacity == earlier.capacity else {
            return "The startup volume or its capacity changed. Take a new baseline."
        }
        guard free != earlier.free else { return "No measured change in startup volume free space." }
        let bytes = free > earlier.free ? free - earlier.free : earlier.free - free
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        let direction = free > earlier.free ? "more" : "less"
        return "Startup volume has \(formatted) \(direction) free since the baseline. This includes all volume activity."
    }
}

final class SpaceModel: ObservableObject {
    @Published var message = "Checking startup volume…"
    @Published var capacity = ""
    @Published var reserveGB = ""
    @Published private(set) var warning = false
    @Published private(set) var busy = false
    @Published private(set) var reading: FreeSpaceReading?
    private let queue = DispatchQueue(label: "pairfinder.space")
    private var timer: Timer?
    private var wake: NSObjectProtocol?
    private let state = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PairFinder/free-space.json")
    private let executable = ProcessInfo.processInfo.environment["PAIRFINDER_SPACE"] ??
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("target/debug/pairfinder-space").path
    private var samplePending = false

    private struct Response: Decodable {
        let warning: Bool
        let message: String
    }

    init() {
        sample()
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.sample() }
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.sample() }
    }

    deinit {
        timer?.invalidate()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
    }

    func sample() { perform("sample") }
    func action(_ action: String, value: UInt64? = nil) { perform(action, value: value) }
    func setReserve() {
        guard let value = Double(reserveGB), value.isFinite, value >= 0, value <= 1_000_000 else {
            message = "Enter a valid reserve in GB."
            return
        }
        action("reserve", value: UInt64(value * 1_000_000_000))
    }

    private func perform(_ action: String, value: UInt64? = nil) {
        if busy {
            if action == "sample" { samplePending = true }
            return
        }
        busy = true
        queue.async { [self] in
            do {
                let root = URL(fileURLWithPath: "/")
                let id = try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                guard let id, !id.isEmpty else { throw NSError(domain: "PairFinder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Volume identity unavailable"]) }
                let attributes = try FileManager.default.attributesOfFileSystem(forPath: "/")
                guard let total = attributes[.systemSize] as? NSNumber, let free = attributes[.systemFreeSize] as? NSNumber else {
                    throw NSError(domain: "PairFinder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Volume counters unavailable"])
                }
                try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
                let now = UInt64(Date().timeIntervalSince1970)
                var args = [state.path, action, id, String(now)]
                if action == "sample" { args += [total.stringValue, free.stringValue] }
                else if let value { args.append(String(value)) }
                args.append("--json")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = args
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    let output = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw NSError(domain: "PairFinder", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: output])
                }
                let result = try JSONDecoder().decode(Response.self, from: data)
                DispatchQueue.main.async {
                    self.capacity = String(format: "Startup volume: %.1f GB free of %.1f GB", free.doubleValue / 1e9, total.doubleValue / 1e9)
                    self.reading = FreeSpaceReading(volume: id, capacity: total.uint64Value, free: free.uint64Value)
                    self.message = result.message
                    self.warning = result.warning
                    self.finish()
                }
            } catch {
                DispatchQueue.main.async {
                    self.message = "Monitor unavailable: \(error.localizedDescription)"
                    self.warning = false
                    self.reading = nil
                    self.finish()
                }
            }
        }
    }

    private func finish() {
        busy = false
        if samplePending {
            samplePending = false
            sample()
        }
    }
}

struct FreeSpaceView: View {
    @ObservedObject var model: SpaceModel
    @AppStorage("PairFinder.rememberFreeSpaceReview") private var rememberReview = false
    @AppStorage("PairFinder.lastFreeSpaceReview") private var lastReview = ""
    @AppStorage("PairFinder.dismissedFreeSpaceReview") private var dismissedReview = ""
    @State private var baseline: FreeSpaceReading?
    @State private var savingBaseline = false
    @State private var selectingFolder = false
    @State private var reviewFolder: SpringCleaningRequest?
    @State private var reviewError: String?
    @State private var cleaningWorker = ListingWorker()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.capacity).font(.headline)
            Text(model.message).textSelection(.enabled)
            HStack {
                Text("Reserve (GB)")
                TextField("Reserve", text: $model.reserveGB).frame(width: 80)
                Button("Set reserve") { model.setReserve() }
            }.disabled(model.busy)
            HStack {
                Button("Refresh") { model.sample() }
                Button("Snooze 1 day") { model.action("snooze", value: UInt64(Date().timeIntervalSince1970) + 86400) }
                Button("Disable") { model.action("disable") }
                Button("Enable") { model.action("enable") }
                Button("Clear history") {
                    baseline = nil
                    clearReviewHistory()
                    model.action("clear")
                }
            }.disabled(model.busy)
            Toggle("Remember the last folder reviewed here", isOn: $rememberReview)
            if model.warning && rememberReview && !lastReview.isEmpty && lastReview != dismissedReview {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Folder from your last review")
                        Text(verbatim: lastReview).lineLimit(2).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Dismiss Suggestion") { dismissedReview = lastReview }
                }
            }
            if let baseline, let reading = model.reading, !model.busy {
                Text(reading.change(from: baseline)).textSelection(.enabled)
                Text("Moving files into Recovery on the same volume keeps them on that volume.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Review a Folder…") {
                    reviewError = nil
                    selectingFolder = true
                }
                Button(baseline == nil ? "Measure Free Space Baseline" : "Reset Free Space Baseline") {
                    savingBaseline = true
                    model.sample()
                }.disabled(model.busy)
            }
            if let reviewError { Text(reviewError).foregroundStyle(.secondary).textSelection(.enabled) }
        }.padding().frame(minWidth: 520, minHeight: 160)
        .onChange(of: model.busy) { busy in
            guard !busy, savingBaseline else { return }
            baseline = model.reading
            savingBaseline = false
        }
        .fileImporter(isPresented: $selectingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                guard let path = folder.withUnsafeFileSystemRepresentation({ $0.map { Data(bytes: $0, count: strlen($0)) } }) else {
                    throw CocoaError(.fileReadInvalidFileName)
                }
                reviewFolder = SpringCleaningRequest(root: path)
            } catch {
                reviewError = error.localizedDescription
            }
        }
        .sheet(item: $reviewFolder) { request in
            SpringCleaningSheet(request: request, worker: cleaningWorker, onChange: {
                model.sample()
            }, onReview: {
                if rememberReview, let folder = request.folder { lastReview = folder }
            })
        }
        .onChange(of: rememberReview) { enabled in
            if !enabled { clearReviewHistory() }
        }
    }

    private func clearReviewHistory() {
        lastReview = ""
        dismissedReview = ""
    }
}
