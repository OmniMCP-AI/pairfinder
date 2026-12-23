import AppKit
import ApplicationServices
import Darwin
import Foundation

private struct CheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private func value<T>(_ element: AXUIElement, _ attribute: String, as type: T.Type = T.self) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
    return result as? T
}

private func role(_ item: AXUIElement) -> String { value(item, "AXRole") ?? "" }

private func children(_ item: AXUIElement) -> [AXUIElement] { value(item, "AXChildren") ?? [] }

private func belongs(_ item: AXUIElement, to ancestor: AXUIElement) -> Bool {
    var current: AXUIElement? = item
    for _ in 0..<20 {
        guard let node = current else { return false }
        if CFEqual(node, ancestor) { return true }
        current = value(node, "AXParent")
    }
    return false
}

private func labels(_ item: AXUIElement) -> [String] {
    ["AXTitle", "AXDescription", "AXIdentifier", "AXValue"].compactMap { value(item, $0) }
}

private func find(_ item: AXUIElement, depth: Int = 14,
                  matching predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    if predicate(item) { return item }
    guard depth > 0, role(item) != "AXTable" else { return nil }
    for child in children(item) {
        if let result = find(child, depth: depth - 1, matching: predicate) { return result }
    }
    return nil
}

private func control(_ root: AXUIElement, _ name: String, role expectedRole: String = "AXButton") -> AXUIElement? {
    find(root) { role($0) == expectedRole && labels($0).contains(name) }
}

private func enabled(_ item: AXUIElement) -> Bool { value(item, "AXEnabled") == true }

private func needs(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message) }
}

private func canonical(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.utf8.contains(0), let result = realpath(path, nil) else { return nil }
    defer { free(result) }
    return String(cString: result)
}

private func displaysPath(_ item: AXUIElement, prefix: String, path: String) -> Bool {
    labels(item).contains { label in
        label.hasPrefix(prefix) && canonical(String(label.dropFirst(prefix.count))) == path
    }
}

private func eventually<T>(_ label: String, _ check: () throws -> T?) async throws -> T {
    let deadline = ContinuousClock.now + .seconds(12)
    repeat {
        if let result = try check() { return result }
        try await Task.sleep(for: .milliseconds(50))
    } while ContinuousClock.now < deadline
    throw CheckFailure("Timed out waiting for \(label).")
}

private func processPath(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return canonical(String(cString: buffer))
}

private func isChild(_ pid: pid_t, of parent: pid_t) -> Bool {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size && info.pbi_ppid == UInt32(parent)
}

private func dumpSheetControls(_ item: AXUIElement, depth: Int = 0) {
    let itemRole = role(item)
    let excluded = ["AXBrowser", "AXCell", "AXColumn", "AXList", "AXMenu", "AXMenuBar", "AXOutline",
                    "AXRow", "AXScrollArea", "AXTable", "AXToolbar"]
    guard depth < 10, !excluded.contains(itemRole) else { return }
    if ["AXButton", "AXComboBox", "AXPopUpButton", "AXProgressIndicator", "AXSheet", "AXTextField"].contains(itemRole) {
        // The picker exposes system locations and saved entries in other attributes.
        let identifier: String = value(item, "AXIdentifier") ?? ""
        let title: String = value(item, "AXTitle") ?? ""
        fputs("\(String(repeating: " ", count: depth))\(itemRole) \(identifier) \(title)\n", stderr)
    }
    for child in children(item) { dumpSheetControls(child, depth: depth + 1) }
}

@main
struct ColdStorageCancelCheck {
    @MainActor
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.count == 2, args[0] == "--check-registration" {
                let urls = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: args[1])
                try needs(urls.isEmpty, "Fixture bundle identifier \(args[1]) is registered at \(urls.map(\.path)).")
            } else if args.count == 2, args[0] == "--check-home" {
                let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                try needs(canonical(NSHomeDirectory()) == args[1] &&
                          support.flatMap { canonical($0.path) } == args[1] + "/Library/Application Support",
                          "Foundation did not use the disposable home for Application Support.")
            } else {
                try needs(args.count == 3, "Usage: cold-storage-cancel-check APP SCRATCH BUNDLE_ID")
                try await exercise(app: URL(fileURLWithPath: args[0]), scratch: args[1], bundleID: args[2])
            }
        } catch {
            fputs("Cold Storage check: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor
    private static func exercise(app: URL, scratch: String, bundleID: String) async throws {
        let workspace = NSWorkspace.shared
        let previousApp = workspace.frontmostApplication
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try needs(session?["kCGSSessionOnConsoleKey"] as? Bool == true &&
                  session?["kCGSSessionScreenIsLocked"] as? Bool != true && AXIsProcessTrusted(),
                  "Use an Accessibility-authorized terminal in the unlocked console session.")
        try needs(!workspace.runningApplications.contains(where: { $0.bundleIdentifier == bundleID }),
                  "The fixture bundle identifier is already running.")
        let home = scratch + "/home"
        let archive = scratch + "/archive"
        let gate = scratch + "/gate"
        let selection = "transfer-fixture"
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.promptsUserIfNeeded = false
        config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-NSQuitAlwaysKeepsWindows", "NO"]
        config.environment = ["HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": scratch + "/tmp",
                              "PAIRFINDER_ARCHIVE": scratch + "/archive-fixture"]
        let launched = try await workspace.openApplication(at: app, configuration: config)
        let pid = launched.processIdentifier
        let executable = app.appendingPathComponent("Contents/MacOS/PairFinder").path
        try needs(launched.bundleIdentifier == bundleID && launched.bundleURL.flatMap { canonical($0.path) } == app.path &&
                  processPath(pid) == executable, "Launch Services returned a different bundle or executable.")
        print("Owned app PID \(pid), bundle \(bundleID), path \(app.path)")
        defer {
            if workspace.frontmostApplication?.processIdentifier == pid { _ = previousApp?.activate() }
            _ = launched.forceTerminate()
        }

        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        var checkedWindow: AXUIElement?
        do {
            let window = try await eventually("the sole browser with the exact disposable home in the left pane") {
                let windows: [AXUIElement] = value(ax, "AXWindows") ?? []
                guard windows.count == 1, let window = windows.first,
                      showsSource(window, source: home) else { return nil as AXUIElement? }
                return window
            }
            checkedWindow = window

            func ownsWindow() throws {
                let windows: [AXUIElement] = value(ax, "AXWindows") ?? []
                try needs(processPath(pid) == executable && !launched.isTerminated &&
                          workspace.frontmostApplication?.processIdentifier == pid &&
                          windows.contains(where: { CFEqual($0, window) }) && showsSource(window, source: home),
                          "Lost the foreground fixture app, the exact browser, or the exact source path.")
            }

            func press(_ item: AXUIElement) throws {
                try ownsWindow()
                var itemPID: pid_t = 0
                try needs(AXUIElementGetPid(item, &itemPID) == .success && itemPID == pid,
                          "Refused to press a control outside the owned app.")
                try needs(AXUIElementPerformAction(item, "AXPress" as CFString) == .success,
                          "AXPress failed for \(labels(item)).")
            }

            func key(_ code: CGKeyCode, in panel: AXUIElement, flags: CGEventFlags = []) throws {
                try ownsWindow()
                guard CGPreflightPostEventAccess(), let focused: AXUIElement = value(ax, "AXFocusedUIElement"),
                      labels(panel).contains("open-panel"), belongs(panel, to: window),
                      belongs(focused, to: panel) else {
                    throw CheckFailure("Refused to send a keyboard event outside the focused owned archive picker.")
                }
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                    throw CheckFailure("Could not create a keyboard event.")
                }
                down.flags = flags
                up.flags = flags
                guard let current: AXUIElement = value(ax, "AXFocusedUIElement"),
                      CFEqual(focused, current),
                      workspace.frontmostApplication?.processIdentifier == pid else {
                    throw CheckFailure("The owned archive picker lost focus before the keystroke.")
                }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }

            let (table, row) = try await eventually("the exact source row in the left table") {
                guard let table = find(window, matching: {
                    role($0) == "AXTable" && value($0, "AXIdentifier") == "Left pane"
                }) else { return nil as (AXUIElement, AXUIElement)? }
                let rows: [AXUIElement] = value(table, "AXVisibleRows") ?? []
                let matches = rows.filter { find($0) { labels($0).contains(selection) } != nil }
                guard matches.count == 1, let row = matches.first else { return nil }
                return (table, row)
            }
            try ownsWindow()
            try needs(AXUIElementSetAttributeValue(table, "AXSelectedRows" as CFString, [row] as CFArray) == .success,
                      "Could not select the fixture directory in the left table.")
            let _: AXUIElement = try await eventually("only the fixture directory selected") {
                let selected: [AXUIElement] = value(table, "AXSelectedRows") ?? []
                return selected.count == 1 && CFEqual(selected[0], row) ? row : nil
            }
            guard let toolbar = find(window, matching: { role($0) == "AXToolbar" }) else {
                throw CheckFailure("The exact browser has no native toolbar.")
            }
            if let coldStorage = control(toolbar, "Cold Storage…") {
                try press(coldStorage)
            } else {
                guard let overflow: AXUIElement = value(toolbar, "AXOverflowButton") ?? find(toolbar, matching: {
                    labels($0).contains { $0.lowercased().contains("more toolbar items") }
                }) else { throw CheckFailure("The toolbar has neither Cold Storage nor overflow.") }
                try press(overflow)
                let menuItem: AXUIElement = try await eventually("Cold Storage in the toolbar overflow") {
                    let menu: AXUIElement? = value(overflow, "AXShownMenuUIElement") ?? value(ax, "AXShownMenuUIElement")
                    return control(menu ?? ax, "Cold Storage…", role: "AXMenuItem")
                }
                try press(menuItem)
            }

            let sheet: AXUIElement = try await eventually("the Cold Storage sheet for exactly one item in the disposable source") {
                return find(window) { item in
                    role(item) == "AXSheet" && control(item, "Choose Archive Folder…") != nil &&
                    find(item) { displaysPath($0, prefix: "1 selected in ", path: home) } != nil
                }
            }
            guard let choose = control(sheet, "Choose Archive Folder…") else { throw CheckFailure("Archive folder button disappeared.") }
            try press(choose)
            let panel: AXUIElement = try await eventually("the archive folder picker attached to the exact browser") {
                find(window) { role($0) == "AXSheet" && labels($0).contains("open-panel") &&
                    control($0, "Choose Folder") != nil &&
                    find($0) { labels($0).contains("Choose an archive folder, ideally on a separate disk") } != nil }
            }

            let originalFocus: AXUIElement? = value(ax, "AXFocusedUIElement")
            try key(5, in: panel, flags: [.maskCommand, .maskShift]) // Command-Shift-G
            let goField: AXUIElement = try await eventually("the Go to Folder field in the owned picker") {
                guard let focus: AXUIElement = value(ax, "AXFocusedUIElement"),
                      ["AXTextField", "AXComboBox"].contains(role(focus)),
                      originalFocus.map({ !CFEqual($0, focus) }) != false,
                      belongs(focus, to: panel) else { return nil }
                return focus
            }
            try ownsWindow()
            try needs(AXUIElementSetAttributeValue(goField, "AXValue" as CFString, archive as CFString) == .success,
                      "Could not set the exact destination through Accessibility.")
            let _: AXUIElement = try await eventually("the exact destination in Go to Folder") {
                value(goField, "AXValue") == archive ? goField : nil
            }
            try key(36, in: panel) // Return moves the chooser to the entered folder.
            let chooseFolder: AXUIElement = try await eventually("the chooser at the fixture destination") {
                guard let button = control(panel, "Choose Folder"), enabled(button),
                      find(panel, matching: { item in
                          ["AXPopUpButton", "AXStaticText"].contains(role(item)) && labels(item).contains("archive")
                      }) != nil else { return nil }
                return button
            }
            try press(chooseFolder)

            let create: AXUIElement = try await eventually("the exact destination and three reviewed entries") {
                guard let button = control(sheet, "Create Verified Archive"), enabled(button),
                      find(sheet, matching: { displaysPath($0, prefix: "Archive folder  ", path: archive) }) != nil,
                      find(sheet, matching: { labels($0).contains("3 included entries. Originals stay in place.") }) != nil
                else { return nil }
                return button
            }
            print("Confirmed Cold Storage preview from \(home)/\(selection) to \(archive)")
            try press(create)

            let ready: [String] = try await eventually("real staged bytes and the pacing receipt") {
                try ownsWindow()
                guard let receipt = try? String(contentsOfFile: gate + "/ready", encoding: .utf8) else { return nil }
                return receipt.split(separator: "\n").map(String.init)
            }
            guard ready.count == 2, let worker = pid_t(ready[0]) else { throw CheckFailure("Invalid pacing receipt.") }
            let helper = app.appendingPathComponent("Contents/Helpers/pairfinder-archive").path
            guard let path = canonical(ready[1]) else { throw CheckFailure("Staged fixture file is missing.") }
            let staged = URL(fileURLWithPath: path)
            let stage = staged.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let source = URL(fileURLWithPath: home + "/" + selection + "/first.bin")
            let first = try Data(contentsOf: staged)
            try needs(processPath(worker) == helper && isChild(worker, of: pid) &&
                      stage.deletingLastPathComponent().path == archive && stage.lastPathComponent.hasPrefix(".pairfinder-archive-") &&
                      staged.path == stage.path + "/files/\(selection)/first.bin" && !first.isEmpty &&
                      !FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path + "/second.bin"),
                      "Receipt did not identify the owned helper and a partially staged archive.")
            try needs(first == Data(contentsOf: source), "First staged file differs from its exact source.")
            guard let cancel = control(sheet, "Cancel Transfer"), enabled(cancel),
                  find(sheet, matching: { labels($0).contains("Copying and verifying archive…") }) != nil else {
                throw CheckFailure("The real Cancel Transfer button was unavailable during staging.")
            }
            print("Owned worker PID \(worker) staged \(first.count) exact bytes at \(staged.path). Second file is pending.")
            try press(cancel)
            let _: AXUIElement = try await eventually("the stop request while the worker is still held") {
                guard let cancel = control(sheet, "Cancel Transfer"), !enabled(cancel),
                      processPath(worker) == helper,
                      find(sheet, matching: { labels($0).contains("Stopping transfer. An unresponsive volume can delay cancellation…") }) != nil
                else { return nil }
                return cancel
            }
            try Data().write(to: URL(fileURLWithPath: gate + "/release"), options: .withoutOverwriting)
            let _: AXUIElement = try await eventually("the cancellation acknowledgement and reclaimed stage") {
                guard control(sheet, "Cancel Transfer") == nil, processPath(worker) == nil,
                      !FileManager.default.fileExists(atPath: stage.path) else { return nil }
                return find(sheet) { labels($0).contains("Transfer cancelled before publication.") }
            }
            print("Observed Transfer cancelled before publication. The owned helper exited and the staging package was removed.")
        } catch {
            if let browser = checkedWindow {
                for sheet in children(browser).filter({ role($0) == "AXSheet" }) { dumpSheetControls(sheet) }
            }
            throw error
        }
    }

    private static func showsSource(_ window: AXUIElement, source: String) -> Bool {
        guard let location = control(window, "Left pane location path", role: "AXTextField"),
              let path: String = value(location, "AXValue"), path.hasPrefix("/") else { return false }
        return canonical(path) == source
    }
}
