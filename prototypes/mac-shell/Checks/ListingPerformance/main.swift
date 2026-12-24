import AppKit
import ApplicationServices
import Foundation

private struct ProbeFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func value<T>(_ element: AXUIElement, _ attribute: String, as type: T.Type = T.self) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
    return result as? T
}

private func descendants(_ element: AXUIElement, depth: Int,
                         find: (AXUIElement, String) -> Bool) -> AXUIElement? {
    let role: String = value(element, "AXRole") ?? ""
    if find(element, role) { return element }
    guard depth > 0, role != "AXTable" else { return nil }
    let children: [AXUIElement] = value(element, "AXChildren") ?? []
    for child in children {
        if let found = descendants(child, depth: depth - 1, find: find) { return found }
    }
    return nil
}

private func leftLocationField(_ window: AXUIElement) -> AXUIElement? {
    descendants(window, depth: 12) { element, role in
        role == "AXTextField" && ["AXDescription", "AXTitle", "AXIdentifier"].contains {
            value(element, $0) == "Left pane location path"
        }
    }
}

private func showsFixture(_ field: AXUIElement, fixture: URL) -> Bool? {
    guard let path: String = value(field, "AXValue"), !path.isEmpty else { return nil }
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
    return URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path == fixture.path
}

private func visibleName(_ table: AXUIElement) -> String? {
    guard let rows: [AXUIElement] = value(table, "AXVisibleRows"), let first = rows.first else { return nil }
    var name: String?
    _ = descendants(first, depth: 4) { element, _ in
        guard let filename: String = value(element, "AXValue"),
              filename.hasPrefix("entry-"), filename.hasSuffix(".txt") else { return false }
        name = filename
        return true
    }
    return name
}

private func rowCount(_ table: AXUIElement) -> Int? {
    if let count: Int = value(table, "AXRowCount") { return count }
    var count: CFIndex = 0
    guard AXUIElementGetAttributeValueCount(table, "AXRows" as CFString, &count) == .success else { return nil }
    return count
}

@main
struct ListingProbe {
    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            fputs("Native listing probe: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let background = arguments.first == "--background"
        if background { arguments.removeFirst() }
        guard arguments.count == 4, let trials = Int(arguments[3]), trials > 0 else {
            throw ProbeFailure("Usage: listing-probe [--background] APP FIXTURE EMPTY_HOME_ROOT TRIALS")
        }
        if background {
            fputs("Native listing background diagnostic. Foreground acceptance requires the default mode.\n", stderr)
        }
        guard AXIsProcessTrusted() else { throw ProbeFailure("The probe needs an Accessibility-authorized terminal.") }
        let app = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
        let fixture = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let homeRoot = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let workspace = NSWorkspace.shared
        let originalFocus = workspace.frontmostApplication
        let launchTarget = 1.5
        let scrollTarget = 1.0
        var launchMisses: [String] = []
        var scrollMisses: [String] = []
        print("trial,accessible_window_s,visible_file_s,scroll_confirmed_s,full_rows_s,first_file,before_scroll,after_scroll")
        for index in 1...trials {
            let home = homeRoot.appendingPathComponent("trial-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            let timing = try await measure(index, app: app, fixture: fixture, home: home, workspace: workspace,
                                           originalFocus: originalFocus, background: background)
            if timing.windowTime >= launchTarget {
                launchMisses.append(String(format: "trial %d (%.9f s)", index, timing.windowTime))
            }
            if timing.scrollTime >= scrollTarget {
                scrollMisses.append(String(format: "trial %d (%.9f s)", index, timing.scrollTime))
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        guard !launchMisses.isEmpty || !scrollMisses.isEmpty else { return }

        func reportMisses(_ target: String, _ misses: [String]) {
            let details = misses.isEmpty ? "" : ". " + misses.joined(separator: ", ")
            fputs("\(target): \(misses.count)/\(trials) missed\(details)\n", stderr)
        }
        fputs("Native listing performance targets missed after \(trials) completed trials.\n", stderr)
        reportMisses("Cold launch (< \(launchTarget) s)", launchMisses)
        reportMisses("Confirmed scroll (< \(scrollTarget) s)", scrollMisses)
        exit(2)
    }

    @MainActor
    private static func measure(_ index: Int, app: URL, fixture: URL, home: URL, workspace: NSWorkspace,
                                originalFocus: NSRunningApplication?, background: Bool) async throws
        -> (windowTime: Double, scrollTime: Double) {
        func owns(_ candidate: NSRunningApplication) -> Bool {
            candidate.bundleURL?.resolvingSymlinksInPath().path == app.path
        }
        func running() -> NSRunningApplication? {
            workspace.runningApplications.first(where: owns)
        }
        func checkBackgroundFocus() throws {
            if background, let focused = workspace.frontmostApplication, owns(focused) {
                throw ProbeFailure("Background diagnostic trial \(index): the probe app became foreground.")
            }
        }
        guard running() == nil else { throw ProbeFailure("The probe bundle already has a running process.") }
        let config = NSWorkspace.OpenConfiguration()
        // The default uses the same foreground folder-open request as an interactive launch.
        config.activates = !background
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.promptsUserIfNeeded = false
        config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        config.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path]
        var launch: Result<NSRunningApplication, Error>?
        let started = DispatchTime.now().uptimeNanoseconds
        let launchTask = Task {
            do {
                let launched = try await workspace.open([fixture], withApplicationAt: app, configuration: config)
                guard owns(launched) else { throw ProbeFailure("Launch Services returned a different app bundle.") }
                launch = .success(launched)
            } catch { launch = .failure(error) }
        }
        var measuredApp: NSRunningApplication?
        defer {
            launchTask.cancel()
            if let owned = measuredApp ?? running(), owns(owned) {
                if workspace.frontmostApplication?.processIdentifier == owned.processIdentifier {
                    _ = originalFocus?.activate()
                }
                _ = owned.forceTerminate()
            }
        }

        func seconds() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000_000
        }
        var application: AXUIElement?
        var window: AXUIElement?
        var locationField: AXUIElement?
        var sawExactFixture = false
        var table: AXUIElement?
        var lastRowCount: Int?
        var firstTime: Double?
        var firstName: String?
        var scrollTime: Double?
        var scrollName: String?
        var scrollBeforeName: String?
        var priorPosition: Double?
        var scrollAttemptTime: Double?
        var scrollBar: AXUIElement?
        var windowTime: Double?
        var allTime: Double?
        while seconds() < 15 {
            try checkBackgroundFocus()
            if case .failure(let error) = launch { throw error }
            if case .success(let launched) = launch, let measuredApp,
               launched.processIdentifier != measuredApp.processIdentifier {
                throw ProbeFailure("Launch Services returned a different process for the probe bundle.")
            }
            if application == nil {
                if case .success(let launched) = launch { measuredApp = launched }
                else { measuredApp = running() }
                if let measuredApp {
                    let ax = AXUIElementCreateApplication(measuredApp.processIdentifier)
                    AXUIElementSetMessagingTimeout(ax, 0.2)
                    application = ax
                    fputs("Trial \(index) owned PID \(measuredApp.processIdentifier)\n", stderr)
                }
            }
            if let application, window == nil, let windows: [AXUIElement] = value(application, "AXWindows"),
               let browser = windows.first {
                window = browser
                windowTime = seconds()
            }
            if let window, locationField == nil { locationField = leftLocationField(window) }
            let pathMatches = locationField.flatMap { showsFixture($0, fixture: fixture) }
            if pathMatches == nil { locationField = nil }
            if pathMatches == false, firstTime != nil {
                throw ProbeFailure("Trial \(index) lost the exact fixture in the left pane during measurement.")
            }
            let atFixture = pathMatches == true
            sawExactFixture = sawExactFixture || atFixture
            if atFixture, let window, table == nil {
                table = descendants(window, depth: 10) { element, role in
                    role == "AXTable" && value(element, "AXIdentifier", as: String.self) == "Left pane"
                }
            }
            if atFixture, let table {
                if scrollTime == nil, let name = visibleName(table) {
                    if firstTime == nil {
                        firstTime = seconds()
                        firstName = name
                    }
                    // The exact bundle can expose its window before Launch Services returns its PID.
                    guard case .success = launch else {
                        try await Task.sleep(for: .milliseconds(5))
                        continue
                    }
                    if scrollBar == nil,
                       let area: AXUIElement = value(table, "AXParent") {
                        scrollBar = value(area, "AXVerticalScrollBar")
                    }
                    if let scrollBar, let position: Double = value(scrollBar, "AXValue") {
                        if let before = scrollBeforeName, let old = priorPosition {
                            if position > old, name != before {
                                scrollTime = seconds()
                                scrollName = name
                            } else if let attempted = scrollAttemptTime, seconds() - attempted > 0.1 {
                                scrollBeforeName = nil
                                priorPosition = nil
                            }
                        } else {
                            let target = min(1, position + 0.35)
                            try checkBackgroundFocus()
                            if target > position,
                               AXUIElementSetAttributeValue(scrollBar, "AXValue" as CFString,
                                                            NSNumber(value: target)) == .success {
                                scrollBeforeName = name
                                priorPosition = position
                                scrollAttemptTime = seconds()
                            }
                        }
                    }
                }
                if scrollTime != nil {
                    lastRowCount = rowCount(table)
                    if lastRowCount == 100_000 {
                        allTime = seconds()
                        break
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let window, let windowTime, let firstTime, let scrollTime, let allTime,
              let firstName, let scrollBeforeName, let scrollName else {
            if let window { dumpWindow(window, remainingDepth: 10) }
            guard sawExactFixture else { throw ProbeFailure("Trial \(index) never showed the exact fixture in the left pane.") }
            throw ProbeFailure("Trial \(index) timed out (window \(String(describing: windowTime)), table \(table != nil), first \(String(describing: firstName)), scroll \(String(describing: scrollTime)), scrollBar \(scrollBar != nil), before \(String(describing: scrollBeforeName)), rows \(String(describing: lastRowCount))).")
        }
        let windows: [AXUIElement] = application.flatMap { value($0, "AXWindows") } ?? []
        guard windows.count == 1, let browser = windows.first else {
            throw ProbeFailure("Expected one browser, found \(windows.count).")
        }
        guard CFEqual(window, browser), let field = leftLocationField(browser),
              showsFixture(field, fixture: fixture) == true else {
            throw ProbeFailure("Trial \(index) did not finish in the measured browser at the exact fixture.")
        }
        try checkBackgroundFocus()
        print(String(format: "%d,%.6f,%.6f,%.6f,%.6f,%@,%@,%@", index, windowTime, firstTime, scrollTime,
                     allTime, firstName, scrollBeforeName, scrollName))
        fflush(stdout)
        return (windowTime, scrollTime)
    }

    private static func dumpWindow(_ element: AXUIElement, remainingDepth: Int) {
        let role: String = value(element, "AXRole") ?? ""
        let identifier: String = value(element, "AXIdentifier") ?? ""
        let label: String = value(element, "AXDescription") ?? ""
        print(String(repeating: " ", count: 10 - remainingDepth) + "\(role) \(identifier) \(label)")
        guard remainingDepth > 0, role != "AXTable" else { return }
        let children: [AXUIElement] = value(element, "AXChildren") ?? []
        for child in children { dumpWindow(child, remainingDepth: remainingDepth - 1) }
    }
}
