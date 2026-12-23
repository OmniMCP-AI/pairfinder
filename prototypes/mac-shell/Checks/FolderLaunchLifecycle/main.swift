import AppKit
import ApplicationServices
import Foundation

private struct ProbeFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result as? T
}

private func leftPath(_ element: AXUIElement, depth: Int = 12) -> String? {
    let label: String? = attribute(element, "AXDescription")
    if label == "Left pane location path" {
        return attribute(element, "AXValue")
    }
    let role: String? = attribute(element, "AXRole")
    guard depth > 0, role != "AXTable", role != "AXOutline" else { return nil }
    let children: [AXUIElement] = attribute(element, "AXChildren") ?? []
    return children.lazy.compactMap { leftPath($0, depth: depth - 1) }.first
}

private enum Scenario: String {
    case passiveCold, foregroundCold, plainThenWarm
}

@main
struct FolderLaunchLifecycle {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            fputs("Folder launch probe: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 5, let scenario = Scenario(rawValue: args[3]), AXIsProcessTrusted() else {
            throw ProbeFailure("Usage in the authorized hosted session: probe APP FOLDER HOME SCENARIO TRACE")
        }
        let app = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
        let fixture = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath()
        let home = URL(fileURLWithPath: args[2], isDirectory: true).resolvingSymlinksInPath()
        let trace = args[4]
        let workspace = NSWorkspace.shared
        let originalFocus = workspace.frontmostApplication
        func owns(_ running: NSRunningApplication) -> Bool {
            running.bundleURL?.resolvingSymlinksInPath().path == app.path
        }
        func running() -> NSRunningApplication? {
            workspace.runningApplications.first(where: owns)
        }
        guard running() == nil else { throw ProbeFailure("The fixture already has a running process.") }
        defer {
            if let owned = running() {
                if workspace.frontmostApplication?.processIdentifier == owned.processIdentifier {
                    _ = originalFocus?.activate()
                }
                _ = owned.forceTerminate()
            }
        }

        func configuration(activates: Bool, fresh: Bool) -> NSWorkspace.OpenConfiguration {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = activates
            config.addsToRecentItems = false
            config.createsNewApplicationInstance = fresh
            config.allowsRunningApplicationSubstitution = false
            config.promptsUserIfNeeded = false
            if fresh {
                config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
                config.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path,
                                      "PAIRFINDER_FOLDER_LAUNCH_TRACE": trace]
            }
            return config
        }

        var launch: Result<NSRunningApplication, Error>?
        let config = configuration(activates: scenario == .foregroundCold, fresh: true)
        let launchTask = Task {
            do {
                print("\(DispatchTime.now().uptimeNanoseconds) request \(scenario.rawValue)")
                let launched: NSRunningApplication
                if scenario == .plainThenWarm {
                    launched = try await workspace.openApplication(at: app, configuration: config)
                } else {
                    launched = try await workspace.open([fixture], withApplicationAt: app, configuration: config)
                }
                guard owns(launched) else { throw ProbeFailure("Launch Services returned a different bundle.") }
                print("\(DispatchTime.now().uptimeNanoseconds) completed cold request PID=\(launched.processIdentifier)")
                launch = .success(launched)
            } catch {
                launch = .failure(error)
            }
        }
        defer { launchTask.cancel() }

        var measured: NSRunningApplication?
        var accessibility: AXUIElement?
        var observations = Set<[String]>()
        var final: [String] = []
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(12)
        var settledSince: ContinuousClock.Instant?
        while clock.now < deadline {
            if case .failure(let error) = launch { throw error }
            if measured == nil, let candidate = running() {
                measured = candidate
                let ax = AXUIElementCreateApplication(candidate.processIdentifier)
                AXUIElementSetMessagingTimeout(ax, 0.2)
                accessibility = ax
            }
            if case .success(let launched) = launch, let measured,
               launched.processIdentifier != measured.processIdentifier {
                throw ProbeFailure("Launch Services returned a different fixture process.")
            }
            if let accessibility {
                let windows: [AXUIElement] = attribute(accessibility, "AXWindows") ?? []
                final = windows.map { leftPath($0) ?? "<no left path>" }.sorted()
                if observations.insert(final).inserted {
                    print("\(DispatchTime.now().uptimeNanoseconds) AX windows=\(final.count) paths=\(final)")
                }
                if case .success = launch, settledSince == nil,
                   final.contains(where: { $0.hasPrefix("/") }) {
                    settledSince = clock.now
                }
                if let settledSince, clock.now > settledSince + .seconds(2) { break }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard case .success(let launched) = launch, let accessibility, !final.isEmpty else {
            throw ProbeFailure("The cold request did not finish with an accessible window.")
        }
        print("COLD_SUMMARY scenario=\(scenario.rawValue) windows=\(final.count) exact=\(containsFixture(final, fixture)) paths=\(final) preservedFocus=\(workspace.frontmostApplication?.processIdentifier == originalFocus?.processIdentifier)")

        if scenario == .plainThenWarm {
            print("\(DispatchTime.now().uptimeNanoseconds) request warm passive")
            let reused = try await workspace.open([fixture], withApplicationAt: app,
                                                  configuration: configuration(activates: false, fresh: false))
            guard owns(reused), reused.processIdentifier == launched.processIdentifier else {
                throw ProbeFailure("The warm request did not go to the fixture process.")
            }
            let deadline = clock.now + .seconds(8)
            while clock.now < deadline {
                let windows: [AXUIElement] = attribute(accessibility, "AXWindows") ?? []
                final = windows.map { leftPath($0) ?? "<no left path>" }.sorted()
                if observations.insert(final).inserted {
                    print("\(DispatchTime.now().uptimeNanoseconds) AX windows=\(final.count) paths=\(final)")
                }
                if containsFixture(final, fixture) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            print("WARM_SUMMARY windows=\(final.count) exact=\(containsFixture(final, fixture)) paths=\(final)")
        }
    }

    private static func containsFixture(_ paths: [String], _ fixture: URL) -> Bool {
        paths.contains { path in
            path.hasPrefix("/") && URL(fileURLWithPath: path).resolvingSymlinksInPath().path == fixture.path
        }
    }
}
