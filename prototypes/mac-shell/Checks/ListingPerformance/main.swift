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
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard arguments.count == 4, let trials = Int(arguments[3]), trials > 0 else {
            throw ProbeFailure("Usage: listing-probe APP FIXTURE EMPTY_HOME_ROOT TRIALS")
        }
        guard AXIsProcessTrusted() else { throw ProbeFailure("The probe needs an Accessibility-authorized terminal.") }
        let app = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
        let fixture = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let homeRoot = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let workspace = NSWorkspace.shared
        let originalFocus = workspace.frontmostApplication
        print("trial,accessible_window_s,visible_file_s,scroll_confirmed_s,full_rows_s,first_file,before_scroll,after_scroll")
        for index in 1...trials {
            let home = homeRoot.appendingPathComponent("trial-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            try await measure(index, app: app, fixture: fixture, home: home, workspace: workspace,
                              originalFocus: originalFocus)
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    @MainActor
    private static func measure(_ index: Int, app: URL, fixture: URL, home: URL, workspace: NSWorkspace,
                                originalFocus: NSRunningApplication?) async throws {
        func running() -> NSRunningApplication? {
            workspace.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath().path == app.path }
        }
        guard running() == nil else { throw ProbeFailure("The probe bundle already has a running process.") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true
        config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        config.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path]
        var launch: Result<NSRunningApplication, Error>?
        let started = DispatchTime.now().uptimeNanoseconds
        let launchTask = Task {
            do { launch = .success(try await workspace.open([fixture], withApplicationAt: app, configuration: config)) }
            catch { launch = .failure(error) }
        }
        var measuredApp: NSRunningApplication?
        defer {
            launchTask.cancel()
            if let owned = measuredApp ?? running() {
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
        var table: AXUIElement?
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
            if case .failure(let error) = launch { throw error }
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
            if let window, table == nil {
                table = descendants(window, depth: 10) { element, role in
                    role == "AXTable" && value(element, "AXIdentifier", as: String.self) == "Left pane"
                }
            }
            if let table {
                if scrollTime == nil, let name = visibleName(table) {
                    if firstTime == nil {
                        firstTime = seconds()
                        firstName = name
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
                if scrollTime != nil, rowCount(table) == 100_000 {
                    allTime = seconds()
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let windowTime, let firstTime, let scrollTime, let allTime,
              let firstName, let scrollBeforeName, let scrollName else {
            if let window { dumpWindow(window, remainingDepth: 10) }
            throw ProbeFailure("Trial \(index) timed out (window \(String(describing: windowTime)), table \(table != nil), first \(String(describing: firstName)), scroll \(String(describing: scrollTime)), scrollBar \(scrollBar != nil), before \(String(describing: scrollBeforeName)), rows \(String(describing: table.flatMap(rowCount)))).")
        }
        let count: [AXUIElement] = application.flatMap { value($0, "AXWindows") } ?? []
        guard count.count == 1 else { throw ProbeFailure("Expected one browser, found \(count.count).") }
        print(String(format: "%d,%.6f,%.6f,%.6f,%.6f,%@,%@,%@", index, windowTime, firstTime, scrollTime,
                     allTime, firstName, scrollBeforeName, scrollName))
        fflush(stdout)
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
