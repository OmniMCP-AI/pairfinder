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

private struct HostedFixture {
    static let bundleID = "ai.omnimcp.pairfinder"
    let app: URL
    let executable: URL
    let marker: URL
    let allowedApps: Set<String>

    init(app: URL, fixture: URL, homeRoot: URL) throws {
        let arm = app.deletingLastPathComponent()
        let root = arm.deletingLastPathComponent()
        let temp = URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath()
        let prefix = "pairfinder-hosted-folder-prevalidation."
        let name = root.lastPathComponent
        self.app = app
        executable = app.appendingPathComponent("Contents/MacOS/PairFinder")
        marker = root.appendingPathComponent("launch-attempted")
        allowedApps = Set(["A", "B"].map { root.appendingPathComponent("\($0)/PairFinder.app").path })
        guard root.deletingLastPathComponent().path == temp.path, name.hasPrefix(prefix),
              name.count == prefix.count + 6, allowedApps.contains(app.path),
              fixture.path == root.appendingPathComponent("fixture").path,
              homeRoot.path == root.appendingPathComponent("homes").path,
              [app, executable, fixture, homeRoot].allSatisfy({ $0.resolvingSymlinksInPath().path == $0.path }),
              Bundle(url: app)?.bundleIdentifier == Self.bundleID,
              FileManager.default.isExecutableFile(atPath: executable.path),
              try [fixture, homeRoot].allSatisfy({ try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }) else {
            throw ProbeFailure("Expected the stock bundle and an owned temporary fixture.")
        }
    }

    func owns(_ process: NSRunningApplication) -> Bool {
        process.bundleURL?.resolvingSymlinksInPath().path == app.path &&
            process.executableURL?.resolvingSymlinksInPath().path == executable.path
    }

    func registrations(_ workspace: NSWorkspace) -> [String] {
        workspace.urlsForApplications(withBundleIdentifier: Self.bundleID)
            .map { $0.resolvingSymlinksInPath().path }
    }

    static func requireRunner() throws {
        let env = ProcessInfo.processInfo.environment
        var model = [CChar](repeating: 0, count: 128)
        var size = model.count
        guard env["GITHUB_ACTIONS"] == "true", env["RUNNER_ENVIRONMENT"] == "github-hosted",
              env["RUNNER_OS"] == "macOS", env["RUNNER_ARCH"] == "ARM64",
              env["GITHUB_REPOSITORY"] == "OmniMCP-AI/pairfinder",
              env["GITHUB_REF"] == "refs/heads/codex/pf10-native-listing-identity-diagnostic",
              ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26,
              sysctlbyname("hw.model", &model, &size, nil, 0) == 0,
              String(cString: model).hasPrefix("VirtualMac") else {
            throw ProbeFailure("Hosted benchmark requires a GitHub-hosted arm64 macOS 26 virtual Mac.")
        }
        #if !arch(arm64)
        throw ProbeFailure("Hosted benchmark requires a native arm64 probe.")
        #endif
    }

    static func requireSession() throws {
        try requireRunner()
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let unlocked = session?["kCGSSessionOnConsoleKey"] as? Bool == true &&
            session?["CGSSessionScreenIsLocked"] as? Bool != true
        let trusted = AXIsProcessTrusted()
        print("Hosted GUI console_unlocked=\(unlocked) accessibility_trusted=\(trusted)")
        guard unlocked, trusted else { throw ProbeFailure("Hosted GUI preflight failed.") }
    }
}

private func hasLeftLocation(_ window: AXUIElement, fixture: URL) -> Bool {
    descendants(window, depth: 12) { element, role in
        guard role == "AXTextField", let path: String = value(element, "AXValue"), path.hasPrefix("/"),
              URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path == fixture.path else {
            return false
        }
        return ["AXDescription", "AXTitle", "AXIdentifier"].contains {
            value(element, $0) == "Left pane location path"
        }
    } != nil
}

private func onscreenWindows(ownedBy pid: pid_t) -> Int? {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
    return windows?.filter {
        ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
    }.count
}

private func belongsTo(_ element: AXUIElement, pid: pid_t) -> Bool {
    var owner: pid_t = 0
    return AXUIElementGetPid(element, &owner) == .success && owner == pid
}

private struct ToolbarSnapshot {
    let direct: [String: Bool]
    let overflowButton: AXUIElement?
    let toolbar: AXUIElement

    static let expected = Dictionary(uniqueKeysWithValues: [
        "Free Space", "Disk Usage", "Workspaces", "Tag Collections", "Spring Cleaning",
        "Ask PairFinder", "Teach Interface", "Compare", "Google Drive", "SSH", "SMB",
        "Exact Duplicates", "Document Revisions", "Recovery", "New", "Paste Files",
        "Cold Storage", "Text Diff",
    ].map { ($0, $0 != "Text Diff") })

    static let newCommands = ["New File": true, "New Folder": true, "New Files": true, "New Folders": true]

    var affordancesAvailable: Bool {
        direct.values.contains(true) &&
            (direct.count == Self.expected.count || overflowButton.map { Self.supports("AXPress", on: $0) } == true)
    }

    static func read(_ window: AXUIElement) -> Self? {
        guard let toolbar = descendants(window, depth: 2, find: { _, role in role == "AXToolbar" }) else { return nil }
        let children: [AXUIElement] = value(toolbar, "AXVisibleChildren") ?? value(toolbar, "AXChildren") ?? []
        var direct: [String: Bool] = [:]
        for child in children {
            _ = descendants(child, depth: 4) { element, _ in
                guard let action = actionState(element) else { return false }
                direct[action.0] = action.1
                return true
            }
        }
        let overflowButton: AXUIElement? = value(toolbar, "AXOverflowButton")
        return Self(direct: direct, overflowButton: overflowButton, toolbar: toolbar)
    }

    private static func actionState(_ element: AXUIElement, expected: [String: Bool] = ToolbarSnapshot.expected) -> (String, Bool)? {
        guard let role: String = value(element, "AXRole"),
              ["AXButton", "AXMenuButton", "AXPopUpButton", "AXMenuItem"].contains(role) else { return nil }
        for attribute in ["AXTitle", "AXDescription", "AXLabel"] {
            guard let label: String = value(element, attribute) else { continue }
            let title = label.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            guard expected[title] != nil, let enabled: Bool = value(element, "AXEnabled"),
                  !enabled || supports("AXPress", on: element) || supports("AXShowMenu", on: element) ||
                  supports("AXPick", on: element) else { continue }
            return (title, enabled)
        }
        return nil
    }

    private static func supports(_ action: String, on element: AXUIElement) -> Bool {
        var actions: CFArray?
        return AXUIElementCopyActionNames(element, &actions) == .success &&
            (actions as? [String])?.contains(action) == true
    }

    private static func overflowInventory(_ menu: AXUIElement, pid: pid_t, trial: Int) -> [String: Bool] {
        let items: [AXUIElement] = value(menu, "AXChildren") ?? []
        var pending = items.prefix(48).map { ($0, 0) }
        var inspected = 0
        var entries: [String: Bool] = [:]
        var newChildren: [String: Bool] = [:]
        while !pending.isEmpty, inspected < 48 {
            let (element, depth) = pending.removeFirst()
            inspected += 1
            guard belongsTo(element, pid: pid) else { continue }
            let role = value(element, "AXRole", as: String.self) ?? ""
            let title = value(element, "AXTitle", as: String.self) ?? ""
            let label = value(element, "AXDescription", as: String.self) ?? ""
            let enabled: Bool? = value(element, "AXEnabled")
            print("trial=\(trial) ax_overflow_depth=\(depth) role=\(role.debugDescription) title=\(String(title.prefix(160)).debugDescription) description=\(String(label.prefix(160)).debugDescription) enabled=\(String(describing: enabled))")
            if depth == 0, let (name, enabled) = actionState(element) { entries[name] = enabled }
            if let (name, enabled) = actionState(element, expected: newCommands) { newChildren[name] = enabled }
            if depth < 3, let children: [AXUIElement] = value(element, "AXChildren") {
                pending.append(contentsOf: children.prefix(max(0, 48 - inspected - pending.count)).map { ($0, depth + 1) })
            }
        }
        if entries["New"] == nil, newChildren == newCommands { entries["New"] = true }
        print("trial=\(trial) new_overflow_control=\(String(describing: entries["New"])) new_overflow_children=\(newChildren)")
        return entries
    }

    @MainActor
    func verify(application: AXUIElement, pid: pid_t, trial: Int) async throws -> [String: Bool] {
        guard belongsTo(application, pid: pid), belongsTo(toolbar, pid: pid) else {
            throw ProbeFailure("Toolbar is outside the owned app.")
        }
        if direct.count == Self.expected.count { return [:] }
        guard let overflowButton, belongsTo(overflowButton, pid: pid) else {
            throw ProbeFailure("Toolbar overflow is unavailable in the owned app.")
        }
        let alreadyShown: AXUIElement? = value(application, "AXShownMenuUIElement")
        guard alreadyShown == nil else { throw ProbeFailure("A menu was already open in the owned app.") }
        let press = AXUIElementPerformAction(overflowButton, "AXPress" as CFString)
        guard press == .success || press == .cannotComplete else {
            throw ProbeFailure("Could not open toolbar overflow via Accessibility (\(press.rawValue)).")
        }
        for _ in 0..<20 {
            let menu: AXUIElement? = value(overflowButton, "AXShownMenuUIElement") ??
                value(toolbar, "AXShownMenuUIElement") ?? value(application, "AXShownMenuUIElement") ??
                descendants(overflowButton, depth: 2, find: { _, role in role == "AXMenu" })
            if let menu {
                guard belongsTo(menu, pid: pid), value(menu, "AXRole") == "AXMenu" else {
                    throw ProbeFailure("The shown overflow element is not an owned menu.")
                }
            }
            if let menu, let items: [AXUIElement] = value(menu, "AXChildren"), !items.isEmpty {
                let entries = Self.overflowInventory(menu, pid: pid, trial: trial)
                guard AXUIElementPerformAction(menu, "AXCancel" as CFString) == .success else {
                    throw ProbeFailure("Could not close toolbar overflow via Accessibility.")
                }
                return entries
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProbeFailure("The toolbar overflow menu was not exposed via Accessibility (direct \(direct)).")
    }
}

private enum ToolbarPhase: String {
    case timed, minimum, wide
}

private struct ToolbarInventory {
    var width: CGFloat?
    var direct: [String: Bool] = [:]
    var overflow: [String: Bool] = [:]
    var limitation: String?

    var actions: [String: Bool] { direct.merging(overflow) { direct, _ in direct } }
    var complete: Bool { limitation == nil && actions == ToolbarSnapshot.expected }
}

private func windowSize(_ window: AXUIElement) -> CGSize? {
    guard let wrapped: AXValue = value(window, "AXSize"), AXValueGetType(wrapped) == .cgSize else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(wrapped, .cgSize, &size) ? size : nil
}

@MainActor
private func verifyToolbar(_ window: AXUIElement, application: AXUIElement,
                           index: Int, pid: pid_t, phase: ToolbarPhase) async -> ToolbarInventory {
    var inventory = ToolbarInventory()
    do {
        guard belongsTo(window, pid: pid) else { throw ProbeFailure("Browser is outside the owned app.") }
        if phase != .timed {
            guard let actual = windowSize(window) else { throw ProbeFailure("Could not read browser size.") }
            let width = phase == .minimum ? 700 : CGDisplayBounds(CGMainDisplayID()).width
            if phase == .wide, width <= 701 {
                throw ProbeFailure("The hosted display offers no wider browser window.")
            }
            var requested = CGSize(width: width, height: actual.height)
            guard let axSize = AXValueCreate(.cgSize, &requested),
                  AXUIElementSetAttributeValue(window, "AXSize" as CFString, axSize) == .success else {
                throw ProbeFailure("Could not resize the browser to \(width) points via Accessibility.")
            }
            for _ in 0..<20 {
                if let size = windowSize(window), abs(size.width - width) <= 1,
                   ToolbarSnapshot.read(window)?.affordancesAvailable == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard let size = windowSize(window), abs(size.width - width) <= 1 else {
                throw ProbeFailure("Could not inspect the toolbar at \(width) points (size \(String(describing: windowSize(window)))).")
            }
        }
        inventory.width = windowSize(window)?.width
        guard let layout = ToolbarSnapshot.read(window) else { throw ProbeFailure("No browser toolbar was exposed.") }
        inventory.direct = layout.direct
        inventory.overflow = try await layout.verify(application: application, pid: pid, trial: index)
    } catch {
        inventory.limitation = error.localizedDescription
    }
    let missing = Set(ToolbarSnapshot.expected.keys).subtracting(inventory.actions.keys).sorted()
    print("trial=\(index) phase=\(phase.rawValue) toolbar_width=\(String(describing: inventory.width)) actions_complete=\(inventory.complete) toolbar_direct=\(inventory.direct.keys.sorted()) toolbar_overflow=\(inventory.overflow.keys.sorted()) unverified=\(missing) new_direct=\(inventory.direct["New"] == true) limitation=\(inventory.limitation ?? "none")")
    return inventory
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
        try HostedFixture.requireRunner()
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--hosted-preflight"] {
            try HostedFixture.requireSession()
            return
        }
        if arguments.count == 4, arguments[0] == "--verify-hosted-unregistered" {
            let hosted = try HostedFixture(app: URL(fileURLWithPath: arguments[1]).resolvingSymlinksInPath(),
                                           fixture: URL(fileURLWithPath: arguments[2], isDirectory: true).resolvingSymlinksInPath(),
                                           homeRoot: URL(fileURLWithPath: arguments[3], isDirectory: true).resolvingSymlinksInPath())
            guard !hosted.registrations(.shared).contains(hosted.app.path) else {
                throw ProbeFailure("Launch Services still returns \(hosted.app.path).")
            }
            return
        }
        if arguments.first == "--hosted-paired" {
            try await runHostedPairs(Array(arguments.dropFirst()))
            return
        }
        guard arguments.count == 4, let trials = Int(arguments[3]), trials > 0 else {
            throw ProbeFailure("Usage: listing-probe APP FIXTURE EMPTY_HOME_ROOT TRIALS")
        }
        guard AXIsProcessTrusted() else { throw ProbeFailure("The probe needs an Accessibility-authorized terminal.") }
        let app = URL(fileURLWithPath: arguments[0]).resolvingSymlinksInPath()
        let fixture = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let homeRoot = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let workspace = NSWorkspace.shared
        let originalFocus = workspace.frontmostApplication
        printHeader()
        for index in 1...trials {
            let home = homeRoot.appendingPathComponent("trial-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
            _ = try await measure(index, app: app, fixture: fixture, home: home, workspace: workspace,
                                  originalFocus: originalFocus, hosted: nil, seenPIDs: [])
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private static func printHeader() {
        print("trial,accessible_window_s,visible_file_s,scroll_confirmed_s,full_rows_s,first_file,before_scroll,after_scroll,toolbar_affordances_s,usable_proxy_s")
        fflush(stdout)
    }

    @MainActor
    private static func runHostedPairs(_ arguments: [String]) async throws {
        try HostedFixture.requireSession()
        guard arguments.count == 4, ["AB", "BA"].contains(arguments[3]) else {
            throw ProbeFailure("Usage: listing-probe --hosted-paired ROOT FIXTURE HOMES AB_OR_BA")
        }
        let root = URL(fileURLWithPath: arguments[0], isDirectory: true).resolvingSymlinksInPath()
        let fixture = URL(fileURLWithPath: arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let homes = URL(fileURLWithPath: arguments[2], isDirectory: true).resolvingSymlinksInPath()
        let hosted = try ["A", "B"].map { arm in
            try HostedFixture(app: root.appendingPathComponent("\(arm)/PairFinder.app"),
                              fixture: fixture, homeRoot: homes)
        }
        let workspace = NSWorkspace.shared
        let initialOrder = arguments[3] == "AB" ? [0, 1] : [1, 0]
        guard Set(hosted[0].registrations(workspace)).isSubset(of: hosted[0].allowedApps),
              NSRunningApplication.runningApplications(withBundleIdentifier: HostedFixture.bundleID).isEmpty else {
            throw ProbeFailure("The stock identifier already has a foreign registration or running process.")
        }
        try Data().write(to: hosted[0].marker, options: .withoutOverwriting)
        printHeader()
        var seenPIDs = Set<pid_t>()
        for pair in 1...8 {
            let order = pair.isMultiple(of: 2) ? Array(initialOrder.reversed()) : initialOrder
            for (position, arm) in order.enumerated() {
                let condition = hosted[arm]
                let index = (pair - 1) * 2 + position + 1
                let label = arm == 0 ? "A" : "B"
                guard Set(condition.registrations(workspace)).isSubset(of: condition.allowedApps),
                      NSRunningApplication.runningApplications(withBundleIdentifier: HostedFixture.bundleID).isEmpty else {
                    throw ProbeFailure("Found a running process or foreign registration for the stock bundle identifier.")
                }
                print("trial=\(index) pair=\(pair) position=\(position + 1) arm=\(label) first_use=\(pair == 1) phase=timed")
                fflush(stdout)
                let home = homes.appendingPathComponent("trial-\(index)-\(label)", isDirectory: true)
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
                // AX calls can block inside the system, so protect the whole measurement.
                alarm(45)
                let result = try await measure(index, app: condition.app, fixture: fixture, home: home,
                                               workspace: workspace, originalFocus: nil, hosted: condition,
                                               seenPIDs: seenPIDs)
                alarm(0)
                seenPIDs.insert(result.pid)
                try await Task.sleep(for: .milliseconds(300))
                for _ in 0..<20 {
                    if NSRunningApplication.runningApplications(withBundleIdentifier: HostedFixture.bundleID).isEmpty {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard NSRunningApplication.runningApplications(withBundleIdentifier: HostedFixture.bundleID).isEmpty else {
                    throw ProbeFailure("The measured process did not exit between trials.")
                }
            }
        }
    }

    @MainActor
    private static func measure(_ index: Int, app: URL, fixture: URL, home: URL, workspace: NSWorkspace,
                                originalFocus: NSRunningApplication?, hosted: HostedFixture?,
                                seenPIDs: Set<pid_t>, phase: ToolbarPhase = .timed) async throws
        -> (pid: pid_t, toolbar: ToolbarInventory?) {
        func owns(_ candidate: NSRunningApplication) -> Bool {
            hosted?.owns(candidate) ?? (candidate.bundleURL?.resolvingSymlinksInPath().path == app.path)
        }
        func running() -> NSRunningApplication? {
            workspace.runningApplications.first(where: owns)
        }
        func isForeground(_ app: NSRunningApplication) -> Bool {
            app.isActive && workspace.frontmostApplication?.processIdentifier == app.processIdentifier
        }
        guard running() == nil else { throw ProbeFailure("The probe bundle already has a running process.") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = hosted != nil
        config.addsToRecentItems = false
        config.createsNewApplicationInstance = true
        if hosted != nil {
            config.allowsRunningApplicationSubstitution = false
            config.promptsUserIfNeeded = false
        }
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
        var toolbarTime: Double?
        while seconds() < 15 {
            if case .failure(let error) = launch { throw error }
            if hosted != nil, case .success(let launched) = launch, !owns(launched) {
                throw ProbeFailure("Launch Services returned a different application.")
            }
            if application == nil {
                if case .success(let launched) = launch { measuredApp = launched }
                else { measuredApp = running() }
                if let measuredApp {
                    if hosted != nil, seenPIDs.contains(measuredApp.processIdentifier) {
                        throw ProbeFailure("Trial \(index) reused an earlier app PID.")
                    }
                    let ax = AXUIElementCreateApplication(measuredApp.processIdentifier)
                    AXUIElementSetMessagingTimeout(ax, 0.2)
                    application = ax
                    fputs("Trial \(index) owned PID \(measuredApp.processIdentifier)\n", stderr)
                }
            }
            if hosted != nil, let measuredApp, !isForeground(measuredApp) {
                guard window == nil else { throw ProbeFailure("The owned browser lost foreground during trial \(index).") }
                try await Task.sleep(for: .milliseconds(5))
                continue
            }
            if let application, window == nil, let windows: [AXUIElement] = value(application, "AXWindows"),
               let browser = windows.first(where: { hosted == nil || value($0, "AXTitle") == "PairFinder" }) {
                window = browser
                windowTime = seconds()
            }
            if let window, table == nil, hasLeftLocation(window, fixture: fixture) {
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
                    guard case .success(let launched) = launch, owns(launched),
                          launched.processIdentifier == measuredApp?.processIdentifier else {
                        try await Task.sleep(for: .milliseconds(5))
                        continue
                    }
                    if scrollBar == nil, let measuredApp,
                       let area: AXUIElement = value(table, "AXParent"),
                       let candidate: AXUIElement = value(area, "AXVerticalScrollBar"),
                       belongsTo(candidate, pid: measuredApp.processIdentifier) {
                        scrollBar = candidate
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
                if allTime == nil, scrollTime != nil, rowCount(table) == 100_000 {
                    allTime = seconds()
                }
            }
            if hosted != nil, toolbarTime == nil, let window,
               ToolbarSnapshot.read(window)?.affordancesAvailable == true {
                toolbarTime = seconds()
            }
            if let allTime, hosted == nil || toolbarTime != nil || seconds() - allTime >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let window, let windowTime, let firstTime, let scrollTime, let allTime,
              let firstName, let scrollBeforeName, let scrollName, let measuredApp else {
            if let window { dumpWindow(window, remainingDepth: 10) }
            if hosted != nil, let measuredApp {
                let pid = measuredApp.processIdentifier
                fputs("Trial \(index) pid=\(pid) finished=\(measuredApp.isFinishedLaunching) active=\(measuredApp.isActive) terminated=\(measuredApp.isTerminated) onscreen=\(String(describing: onscreenWindows(ownedBy: pid)))\n", stderr)
                fputs("Trial \(index) partial timings (s): window=\(String(describing: windowTime)) visible_file=\(String(describing: firstTime)) scroll=\(String(describing: scrollTime)) full_rows=\(String(describing: allTime)) toolbar=\(String(describing: toolbarTime))\n", stderr)
            }
            throw ProbeFailure("Trial \(index) timed out (window \(String(describing: windowTime)), table \(table != nil), first \(String(describing: firstName)), scroll \(String(describing: scrollTime)), scrollBar \(scrollBar != nil), before \(String(describing: scrollBeforeName)), rows \(String(describing: table.flatMap(rowCount)))).")
        }
        let count: [AXUIElement] = application.flatMap { value($0, "AXWindows") } ?? []
        guard count.count == 1 else { throw ProbeFailure("Expected one browser, found \(count.count).") }
        let pid = measuredApp.processIdentifier
        if hosted != nil {
            guard isForeground(measuredApp), belongsTo(window, pid: pid),
                  hasLeftLocation(window, fixture: fixture), onscreenWindows(ownedBy: pid) == 1 else {
                throw ProbeFailure("Trial \(index) did not show one owned foreground browser at the exact fixture location.")
            }
            print("trial=\(index) owned_pid=\(pid) exact_fixture=true foreground_browser=true onscreen_browser=true phase=\(phase.rawValue) scroll_timing_valid=true toolbar_proxy_valid=\(toolbarTime != nil) toolbar_inventory=pending")
        }
        if phase == .timed {
            let metrics = String(format: "%d,%.6f,%.6f,%.6f,%.6f,%@,%@,%@", index, windowTime, firstTime, scrollTime,
                                 allTime, firstName, scrollBeforeName, scrollName)
            let readiness = toolbarTime.map {
                String(format: "%.6f,%.6f", $0, max(scrollTime, $0))
            } ?? ","
            print("\(metrics),\(readiness)")
        }
        fflush(stdout)
        fflush(stdout)
        return (pid, nil)
    }

    private static func dumpWindow(_ element: AXUIElement, remainingDepth: Int) {
        let role: String = value(element, "AXRole") ?? ""
        let identifier: String = value(element, "AXIdentifier") ?? ""
        let label: String = value(element, "AXDescription") ?? ""
        let title: String = value(element, "AXTitle") ?? ""
        print(String(repeating: " ", count: 10 - remainingDepth) + "\(role) \(identifier) \(label) \(title)")
        guard remainingDepth > 0, role != "AXTable" else { return }
        let children: [AXUIElement] = value(element, "AXChildren") ?? []
        for child in children { dumpWindow(child, remainingDepth: remainingDepth - 1) }
    }
}
