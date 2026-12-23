import AppKit
import Darwin
import PaneNavigation
import SwiftUI

final class SpaceModel: ObservableObject {
    struct Volume: Identifiable {
        let id: String
        let name: String
        let startup: Bool
        let reading: LocalSpaceVolume.Counters?
        let warning: Bool
        let message: String

        var pickerLabel: String {
            if reading == nil { return "\(name) (Unavailable)" }
            return warning ? "\(name) (Warning)" : name
        }

        func comparison(since baseline: LocalSpaceVolume.Counters, estimate: UInt64 = 0,
                        sameVolumeRecovery: Bool = false) -> CleanupSpaceComparison? {
            guard let reading else { return nil }
            return CleanupSpaceComparison(
                estimate: estimate,
                before: .init(volume: id, capacity: baseline.capacity, free: baseline.free),
                after: .init(volume: id, capacity: reading.capacity, free: reading.free),
                sameVolumeRecovery: sameVolumeRecovery
            )
        }
    }

    @Published var selectedID: String?
    @Published var reserveGB = ""
    @Published private(set) var volumes: [Volume] = []
    @Published private(set) var available: [LocalSpaceVolume] = []
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private var baselines: [String: LocalSpaceVolume.Counters] = [:]
    struct CleanupMeasurement {
        let folder: String
        let candidateBytes: UInt64
        var comparison: CleanupSpaceComparison?
    }

    @Published private(set) var cleanupMeasurements: [String: CleanupMeasurement] = [:]
    private static let selectionKey = "PairFinder.freeSpaceVolumes"
    private let queue = DispatchQueue(label: "pairfinder.space")
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private let state = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PairFinder/free-space.json")
    private let executable = AdapterLocator.executable("pairfinder-space", override: "PAIRFINDER_SPACE")
    private var samplePending = false
    private var lastReserve: UInt64?
    private var mountPaths: [String: String] = [:]
    private var unmountedPaths: Set<String> = []

    private struct Request: Encodable {
        let observations: [String: LocalSpaceVolume.Counters?]
        let reset: [String]
        let action: String?
        let value: UInt64?
    }

    private struct Response: Decodable {
        struct Notice: Decodable {
            let warning: Bool
            let message: String
        }

        let reserve: UInt64
        let volumes: [String: Notice]
    }

    init() {
        NativeStartupTrace.mark("app.space.init.begin")
        perform(tracingInitialSample: NativeStartupTrace.enabled)
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.sample() }
        let notifications = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                guard let self else { return }
                if name == NSWorkspace.didUnmountNotification,
                   let url = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                    self.unmountedPaths.insert(url.path)
                }
                self.sample()
            })
        }
        NativeStartupTrace.mark("app.space.init.end")
    }

    deinit {
        timer?.invalidate()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    var selected: Volume? { volumes.first { $0.id == selectedID } }
    var warning: Bool { warningMessage != nil }

    var warningMessage: String? {
        let warnings = volumes.filter(\.warning)
        if warnings.count > 1 { return "Free-space warnings on \(warnings.count) volumes" }
        return warnings.first.map { "\($0.name) — \($0.message)" }
    }

    var message: String { error ?? warningMessage ?? volumes.first?.message ?? "Checking volumes…" }

    func selectWarningVolume() {
        if selected?.warning != true, let volume = volumes.first(where: \.warning) {
            selectedID = volume.id
        }
    }

    var canAdd: Bool { selections.count < 31 }
    var hasBaseline: Bool { selectedID.flatMap { baselines[$0] } != nil }

    var selectedCleanupMeasurement: CleanupMeasurement? {
        selectedID.flatMap { cleanupMeasurements[$0] }
    }

    var baselineComparison: CleanupSpaceComparison? {
        guard let volume = selected, let baseline = baselines[volume.id] else { return nil }
        return volume.comparison(since: baseline)
    }

    private var selections: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: Self.selectionKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.selectionKey) }
    }

    func sample() { perform() }
    func action(_ action: String, value: UInt64? = nil) { perform(action: action, value: value) }
    func measureBaseline() { perform(measuring: selectedID) }

    func measureCleanupBaseline(volume: String, folder: String, candidateBytes: UInt64) {
        guard !busy, candidateBytes > 0, volumes.contains(where: { $0.id == volume && $0.reading != nil }) else { return }
        perform(measuring: volume, selecting: volume,
                cleanup: CleanupMeasurement(folder: folder, candidateBytes: candidateBytes))
    }

    func compareCleanup(sameVolumeRecovery: Bool) {
        guard let id = selectedID, cleanupMeasurements[id] != nil else { return }
        perform(comparing: (id, sameVolumeRecovery))
    }

    func add(_ volume: LocalSpaceVolume) {
        guard !busy, canAdd else { return }
        selections[volume.id] = volume.name
        perform(selecting: volume.id)
    }

    func remove(_ id: String) {
        guard !busy else { return }
        selections.removeValue(forKey: id)
        baselines.removeValue(forKey: id)
        cleanupMeasurements.removeValue(forKey: id)
        sample()
    }

    func setReserve() {
        guard let value = Double(reserveGB), value.isFinite, value >= 0, value <= 1_000_000 else {
            error = "Enter a valid reserve in GB."
            return
        }
        action("reserve", value: UInt64(value * 1_000_000_000))
    }

    private func perform(
        action: String? = nil, value: UInt64? = nil, measuring: String? = nil, selecting: String? = nil,
        cleanup: CleanupMeasurement? = nil, comparing: (id: String, sameVolumeRecovery: Bool)? = nil,
        tracingInitialSample: Bool = false
    ) {
        if busy {
            if action == nil { samplePending = true }
            return
        }
        busy = true
        let selections = self.selections
        let previousMountPaths = mountPaths
        let unmountedPaths = self.unmountedPaths
        self.unmountedPaths.removeAll()
        queue.async { [self] in
            let mounted = LocalSpaceVolume.mounted()
            let byID = Dictionary(uniqueKeysWithValues: mounted.additional.map { ($0.id, $0) })
            let mountPaths = byID.mapValues { $0.url.path }
            let reset = Set(previousMountPaths.filter { unmountedPaths.contains($0.value) }.keys)
                .union(mountPaths.filter { unmountedPaths.contains($0.value) }.keys)
            var observations: [String: LocalSpaceVolume.Counters?] = [:]
            for id in selections.keys { observations[id] = .some(byID[id]?.counters()) }
            if let startup = mounted.startup { observations[startup.id] = .some(startup.counters()) }
            do {
                let response = try run(Request(observations: observations, reset: Array(reset), action: action, value: value))
                let startup = Self.volumeStatus(
                    id: mounted.startup?.id ?? "startup", name: "Startup volume", startup: true,
                    observations: observations, response: response
                )
                let added = selections.filter { $0.key != startup.id }.map { id, name in
                    Self.volumeStatus(id: id, name: byID[id]?.name ?? name, startup: false,
                                      observations: observations, response: response)
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                let volumes = [startup] + added
                let available = mounted.additional.filter { selections[$0.id] == nil }
                if tracingInitialSample { NativeStartupTrace.mark("app.space.result.success") }
                DispatchQueue.main.async {
                    if tracingInitialSample { NativeStartupTrace.mark("app.space.publish.begin") }
                    self.error = nil
                    self.volumes = volumes
                    self.available = available
                    self.mountPaths = mountPaths
                    if self.lastReserve != response.reserve {
                        self.lastReserve = response.reserve
                        self.reserveGB = String(Double(response.reserve) / 1e9)
                    }
                    if action == "clear" { self.baselines.removeAll() }
                    self.baselines = self.baselines.filter { id, baseline in
                        !reset.contains(id) && volumes.first { $0.id == id }?.reading?.capacity == baseline.capacity
                    }
                    if let measuring {
                        let reading = volumes.first { $0.id == measuring }?.reading
                        self.baselines[measuring] = reading
                        self.cleanupMeasurements[measuring] = reading == nil ? nil : cleanup
                    }
                    self.cleanupMeasurements = self.cleanupMeasurements.filter { self.baselines[$0.key] != nil }
                    if let comparing, let before = self.baselines[comparing.id],
                       let volume = volumes.first(where: { $0.id == comparing.id }),
                       let measurement = self.cleanupMeasurements[comparing.id] {
                        self.cleanupMeasurements[comparing.id]?.comparison = volume.comparison(
                            since: before,
                            estimate: measurement.candidateBytes,
                            sameVolumeRecovery: comparing.sameVolumeRecovery
                        )
                    }
                    if let selecting { self.selectedID = selecting }
                    if self.selected == nil { self.selectedID = startup.id }
                    self.finish()
                    if tracingInitialSample { NativeStartupTrace.mark("app.space.publish.end") }
                }
            } catch {
                if tracingInitialSample { NativeStartupTrace.mark("app.space.result.failure") }
                DispatchQueue.main.async {
                    if tracingInitialSample { NativeStartupTrace.mark("app.space.publish.begin") }
                    self.error = "Monitor unavailable. \(error.localizedDescription)"
                    self.unmountedPaths.formUnion(unmountedPaths)
                    self.baselines.removeAll()
                    self.cleanupMeasurements.removeAll()
                    self.volumes = self.volumes.map { volume in
                        Volume(id: volume.id, name: volume.name, startup: volume.startup, reading: nil,
                               warning: false, message: "Volume reading unavailable.")
                    }
                    self.finish()
                    if tracingInitialSample { NativeStartupTrace.mark("app.space.publish.end") }
                }
            }
        }
    }

    private static func volumeStatus(id: String, name: String, startup: Bool,
                                     observations: [String: LocalSpaceVolume.Counters?], response: Response) -> Volume {
        guard let reading = observations[id] ?? nil else {
            return Volume(id: id, name: name, startup: startup, reading: nil, warning: false,
                          message: "Volume unavailable. Check that it is mounted and accessible.")
        }
        let notice = response.volumes[id]
        return Volume(id: id, name: name, startup: startup, reading: reading, warning: notice?.warning ?? false,
                      message: notice?.message ?? "No recent reading")
    }

    private func run(_ request: Request) throws -> Response {
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(request)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [state.path, "batch", String(UInt64(Date().timeIntervalSince1970))]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try process.run()
        try? input.fileHandleForReading.close()
        var writeError: Error?
        do { try input.fileHandleForWriting.write(contentsOf: data) }
        catch { writeError = error }
        try? input.fileHandleForWriting.close()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: result, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "PairFinder", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message])
        }
        if let writeError { throw writeError }
        return try JSONDecoder().decode(Response.self, from: result)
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
    @AppStorage("PairFinder.freeSpaceReviewSource") private var savedHistory = Data()
    @AppStorage("PairFinder.dismissedFreeSpaceReview") private var legacyDismissal = ""
    @State private var availableReview: ReviewCheck?
    @State private var chosenReview: (source: TagCollectionSource, volume: String)?
    @State private var reviewFolder: SpringCleaningRequest?
    @State private var reviewError: String?
    @State private var choosingFolder = false
    @State private var cleaningWorker = ListingWorker()

    private var candidate: ReviewCheck? {
        guard rememberReview, !model.busy, let volume = model.selected, volume.warning,
              let source = reviewHistory.suggestion(on: volume.id) else { return nil }
        return ReviewCheck(source: source, volume: volume.id)
    }

    private var reviewHistory: FreeSpaceReviewHistory {
        FreeSpaceReviewHistory(stored: savedHistory, legacyDismissal: legacyDismissal)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Volume", selection: $model.selectedID) {
                    ForEach(model.volumes) { volume in
                        Text(volume.pickerLabel).tag(Optional(volume.id))
                    }
                }
                .disabled(model.volumes.isEmpty)
                Menu("Add Volume") {
                    ForEach(model.available) { volume in
                        Button("\(volume.name) (\(volume.url.path))") { model.add(volume) }
                    }
                }
                .disabled(model.busy || model.available.isEmpty || !model.canAdd)
                if let volume = model.selected, !volume.startup {
                    Button("Remove Volume") { model.remove(volume.id) }.disabled(model.busy)
                }
            }
            if let volume = model.selected {
                if let reading = volume.reading {
                    Text(String(format: "%.1f GB free of %.1f GB", Double(reading.free) / 1e9, Double(reading.capacity) / 1e9))
                        .font(.headline)
                }
                Text(volume.message).textSelection(.enabled)
            }
            if let error = model.error { Text(error).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack {
                Text("Reserve (GB)")
                TextField("Reserve", text: $model.reserveGB).frame(width: 80)
                Button("Set reserve") { model.setReserve() }
            }.disabled(model.busy)
            HStack {
                Button("Refresh") { model.sample() }
                Button("Snooze 1 day") { model.action("snooze", value: UInt64(Date().timeIntervalSince1970) + 86400) }
                Button("Disable Alerts") { model.action("disable") }
                Button("Enable Alerts") { model.action("enable") }
                Button("Clear history") {
                    clearReviewHistory()
                    model.action("clear")
                }
            }.disabled(model.busy)
            Toggle("Remember the last review on each volume", isOn: $rememberReview)
            if let review = candidate, availableReview == review {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Folder from your last review on this volume")
                        Text(verbatim: review.source.path).lineLimit(2).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Review…") { chooseReview(startingAt: review) }
                        .disabled(choosingFolder)
                    Button("Dismiss Suggestion") {
                        var history = reviewHistory
                        history.dismiss(review.source, on: review.volume)
                        saveReviewHistory(history)
                    }
                }
            }
            if let measurement = model.selectedCleanupMeasurement {
                cleanupComparison(measurement)
            } else if let comparison = model.baselineComparison, !model.busy {
                spaceChange(comparison)
                Text("Moving files into Recovery on this volume reclaims 0 bytes of file contents because they stay on this volume.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Review a Folder…") { chooseReview() }.disabled(choosingFolder)
                Button(model.hasBaseline ? "Reset Free Space Baseline" : "Measure Free Space Baseline") {
                    model.measureBaseline()
                }.disabled(model.busy || model.selected?.reading == nil)
            }
            if let reviewError { Text(reviewError).foregroundStyle(.secondary).textSelection(.enabled) }
        }.padding().frame(minWidth: 520, minHeight: 160)
        .sheet(item: $reviewFolder) { request in
            SpringCleaningSheet(request: request, worker: cleaningWorker, space: model, onChange: {
                model.sample()
            }, onReview: {
                guard rememberReview, let chosenReview else { return }
                var history = reviewHistory
                history.record(chosenReview.source, on: chosenReview.volume)
                saveReviewHistory(history)
            })
        }
        .task(id: candidate) {
            availableReview = nil
            guard let review = candidate else { return }
            let available = await Task.detached(priority: .utility) {
                Self.isAvailable(review)
            }.value
            if available, !Task.isCancelled { availableReview = review }
        }
        .onAppear { UserDefaults.standard.removeObject(forKey: "PairFinder.lastFreeSpaceReview") }
        .onChange(of: rememberReview) { enabled in
            if !enabled { clearReviewHistory() }
        }
    }

    private func cleanupComparison(_ measurement: SpaceModel.CleanupMeasurement) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Cleanup baseline for \(measurement.folder)").lineLimit(1).truncationMode(.middle)
            Text("Estimated candidate size: \(cleanupSize(measurement.candidateBytes)) logical")
            if let comparison = measurement.comparison, !model.busy {
                spaceChange(comparison)
                if comparison.retainedInRecovery {
                    Text("The file contents stayed on this volume after the Recovery move, reclaiming 0 bytes of their space.")
                }
            }
            Menu("Measure After Cleanup") {
                Button("After external archival or another change") { model.compareCleanup(sameVolumeRecovery: false) }
                Button("After moving to Recovery on this volume") { model.compareCleanup(sameVolumeRecovery: true) }
            }.disabled(model.busy || model.selected?.reading == nil)
        }
    }

    private func spaceChange(_ comparison: CleanupSpaceComparison) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(comparison.before.free.formatted()) bytes free at baseline, \(comparison.after.free.formatted()) bytes free at follow-up.")
            switch comparison.measured {
            case .more(let bytes): Text("Measured \(cleanupSize(bytes)) more free since the baseline.")
            case .less(let bytes): Text("Measured \(cleanupSize(bytes)) less free since the baseline.")
            case .unchanged: Text("Measured no change in free space since the baseline.")
            }
            Text("The readings include all volume activity. Allocation, clones and snapshots can affect the result.")
                .foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
    }

    private func chooseReview(startingAt review: ReviewCheck? = nil) {
        choosingFolder = true
        reviewError = nil
        chosenReview = nil
        Task { @MainActor in
            var startingFolder: URL?
            if let review {
                let available = await Task.detached(priority: .utility) {
                    Self.isAvailable(review)
                }.value
                if available, candidate == review {
                    startingFolder = URL(fileURLWithPath: review.source.path, isDirectory: true)
                } else {
                    availableReview = nil
                }
            }
            let panel = NSOpenPanel()
            panel.directoryURL = startingFolder
            panel.title = "Review a Folder"
            panel.prompt = "Review Folder"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.resolvesAliases = false
            panel.begin { response in
                guard response == .OK, let folder = panel.url else { choosingFolder = false; return }
                Task { @MainActor in
                    defer { choosingFolder = false }
                    guard let path = folder.withUnsafeFileSystemRepresentation({ $0.map { Data(bytes: $0, count: strlen($0)) } }) else {
                        reviewError = CocoaError(.fileReadInvalidFileName).localizedDescription
                        return
                    }
                    if rememberReview {
                        chosenReview = await Task.detached(priority: .utility) { () -> (TagCollectionSource, String)? in
                            guard let source = try? TagCollectionSource.approve(folder),
                                  let volume = LocalSpaceVolume.id(containing: source.path) else { return nil }
                            return (source, volume)
                        }.value
                    }
                    reviewFolder = SpringCleaningRequest(root: path)
                }
            }
        }
    }

    private nonisolated static func isAvailable(_ review: ReviewCheck) -> Bool {
        review.source.isAvailable() && LocalSpaceVolume.contains(review.source.path, id: review.volume)
    }

    private func clearReviewHistory() {
        savedHistory = Data()
        legacyDismissal = ""
        chosenReview = nil
    }

    private func saveReviewHistory(_ history: FreeSpaceReviewHistory) {
        guard let encoded = try? JSONEncoder().encode(history) else { return }
        savedHistory = encoded
        legacyDismissal = ""
    }

    private struct ReviewCheck: Equatable, Sendable {
        let source: TagCollectionSource
        let volume: String
    }
}
