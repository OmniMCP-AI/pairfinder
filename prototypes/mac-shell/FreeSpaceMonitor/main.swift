import AppKit
import SwiftUI

final class SpaceModel: ObservableObject {
    @Published var message = "Checking startup volume…"
    @Published var capacity = ""
    @Published var reserveGB = ""
    private let queue = DispatchQueue(label: "pairfinder.space")
    private var timer: Timer?
    private var wake: NSObjectProtocol?
    private let state = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PairFinder/free-space.json")
    private let executable = ProcessInfo.processInfo.environment["PAIRFINDER_SPACE"] ??
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("target/debug/pairfinder-space").path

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
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = args
                let output = Pipe()
                process.standardOutput = output
                process.standardError = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    self.capacity = String(format: "Startup volume: %.1f GB free of %.1f GB", free.doubleValue / 1e9, total.doubleValue / 1e9)
                    self.message = process.terminationStatus == 0 ? result : "Monitor error: \(result)"
                }
            } catch {
                DispatchQueue.main.async { self.message = "Monitor unavailable: \(error.localizedDescription)" }
            }
        }
    }
}

@main
struct FreeSpaceApp: App {
    @StateObject private var model = SpaceModel()
    var body: some Scene {
        Window("PairFinder Free Space", id: "free-space") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Free space").font(.title)
                Text(model.capacity)
                Text(model.message).textSelection(.enabled)
                HStack {
                    Text("Reserve (GB)")
                    TextField("Reserve", text: $model.reserveGB).frame(width: 80)
                    Button("Set reserve") { model.setReserve() }
                }
                HStack {
                    Button("Refresh") { model.sample() }
                    Button("Snooze 1 day") { model.action("snooze", value: UInt64(Date().timeIntervalSince1970) + 86400) }
                    Button("Disable") { model.action("disable") }
                    Button("Enable") { model.action("enable") }
                    Button("Clear history") { model.action("clear") }
                }
            }.padding().frame(minWidth: 600, minHeight: 180)
        }
    }
}
