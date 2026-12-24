import Foundation
import Darwin
import PaneNavigation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw NSError(domain: message, code: 1) }
}

func checkTabsKeepIndependentNavigation() throws {
    let unavailable = Data("/left/missing-".utf8) + Data([255])
    var left = PaneTabs(navigation: PaneNavigation(path: "/left/start"))
    let first = left.activeTabID
    left.navigation.open(rawPath: unavailable)
    left.newTab()
    let second = left.activeTabID
    try expect(first != second, "a new tab should have its own identity")
    try expect(left.navigation.rawPath == unavailable && !left.navigation.canGoBack,
               "a new tab should open the same raw location with fresh history")
    left.navigation.open("/left/second")
    left.select(first)
    try expect(left.navigation.rawPath == unavailable, "switching tabs should restore the original raw location")
    left.navigation.back()
    try expect(left.navigation.path == "/left/start", "the original back history should survive switching tabs")
    left.select(second)
    try expect(left.navigation.path == "/left/second", "the second tab should retain its own location")
    left.navigation.back()
    try expect(left.navigation.rawPath == unavailable && left.navigation.canGoForward,
               "the second tab should retain its own back and forward history")
}

func checkReopeningRestoresTabOrderAndHistory() throws {
    var tabs = PaneTabs(navigation: PaneNavigation(path: "/start"))
    let first = tabs.activeTabID
    tabs.newTab()
    let second = tabs.activeTabID
    tabs.navigation.open("/second")
    tabs.filenameFilter = "invoice"
    tabs.newTab()
    let third = tabs.activeTabID

    tabs.close(second)
    try expect(tabs.activeTabID == third, "closing a background tab should preserve the active tab")
    tabs.close(third)
    try expect(tabs.activeTabID == first, "closing the active tab should select its neighbor")
    tabs.close(first)
    try expect(tabs.tabs.map(\.id) == [first], "closing the last tab should keep the pane usable")

    tabs.reopenClosedTab()
    try expect(tabs.activeTabID == third, "reopen should activate the tab closed most recently")
    tabs.reopenClosedTab()
    try expect(tabs.tabs.map(\.id) == [first, second, third], "reopen should restore the tab order")
    try expect(tabs.activeTabID == second && tabs.navigation.path == "/second",
               "reopen should restore the tab's current location")
    try expect(tabs.filenameFilter == "invoice", "reopen should restore the closed tab's filename filter")
    tabs.navigation.back()
    try expect(tabs.navigation.path == "/start", "reopen should restore the tab's back history")
    try expect(!tabs.canReopenClosedTab, "each tab should reopen only once")
}

@MainActor
func checkGroupsKeepTabsOpenAndRestoreTogether(at file: URL) throws {
    var tabs = PaneTabs(navigation: PaneNavigation(path: "/base"))
    let base = tabs.activeTabID
    tabs.newTab()
    let inbox = tabs.activeTabID
    tabs.navigation.open("/projects/inbox")
    tabs.newTab()
    let other = tabs.activeTabID
    tabs.newTab()
    let done = tabs.activeTabID
    tabs.navigation.open("/projects/done")

    guard let group = tabs.createGroup(name: "  Work  ", color: .purple, tabIDs: [inbox, done]) else {
        throw NSError(domain: "could not group tabs", code: 1)
    }
    tabs.toggleCollapsed(group)
    try expect(tabs.visibleTabs.map(\.id) == [base, other] && tabs.activeTabID == done,
               "collapse should hide group members without changing the active tab")
    try expect(tabs.matching("INBOX").map(\.id) == [inbox, other] && tabs.matching("work").map(\.id) == [inbox, done],
               "search should include collapsed tabs and find them by path or group name")

    let library = WorkspaceLibrary(file: file)
    try library.save(name: "Grouped", leftTabs: tabs, rightTabs: PaneTabs(navigation: PaneNavigation(path: "/right")), focus: .left)
    guard var restored = try library.list().first?.leftTabs else {
        throw NSError(domain: "could not restore the group", code: 1)
    }
    try expect(restored.groups.first?.name == "Work" && restored.groups.first?.color == .purple &&
               restored.groups.first?.isCollapsed == true && restored.tabs.map(\.id) == [base, inbox, other, done],
               "relaunch should retain the group’s name, color, collapse state, and order")
    restored.togglePinned(inbox)
    restored.select(inbox)
    try expect(restored.visibleTabs.map(\.id) == [base, inbox, other] && restored.activeTabID == inbox,
               "selecting a pinned tab should leave its collapsed group closed")
    try expect(!restored.canCloseGroup(group), "a pinned tab should protect its group from closing")
    restored.togglePinned(inbox)
    restored.select(done)
    restored.toggleCollapsed(group)
    restored.closeGroup(group)
    try expect(restored.tabs.map(\.id) == [base, other], "closing a group should leave ungrouped tabs open")
    restored.reopenClosedTab()
    try expect(restored.activeTabID == done && restored.visibleTabs.map(\.id) == [base, inbox, other, done],
               "reopening a group should restore and reveal its tabs in their original order")
    restored.navigation.back()
    try expect(restored.navigation.path == "/projects/inbox", "reopening a group should preserve its navigation history")
}

@MainActor
func checkLocationSuggestionsRespectManualChoices(at file: URL) throws {
    var tabs = PaneTabs(navigation: PaneNavigation(path: "/projects/manual"))
    let manual = tabs.activeTabID
    guard let group = tabs.createGroup(name: "Manual", color: .blue, tabIDs: [manual]) else {
        throw NSError(domain: "could not create the manual group", code: 1)
    }
    tabs.move(manual, to: nil)
    for path in ["/projects/one", "/projects/two", "/media/one", "/media/two"] {
        tabs.newTab()
        tabs.navigation.open(path)
    }
    try expect(!tabs.groups.contains { $0.id == group }, "empty groups should disappear")
    guard let projects = tabs.locationSuggestions().first(where: { $0.location == "/projects" }),
          let media = tabs.locationSuggestions().first(where: { $0.location == "/media" }) else {
        throw NSError(domain: "sibling locations should produce suggestions", code: 1)
    }
    try expect(projects.tabIDs.count == 2 && !projects.tabIDs.contains(manual),
               "a manual move should keep its tab out of suggestions")
    tabs.dismissLocationSuggestion(media.location)
    let pinned = tabs.activeTabID
    tabs.togglePinned(pinned)
    tabs.close(pinned)
    let library = WorkspaceLibrary(file: file)
    try library.save(name: "Choices", leftTabs: tabs, rightTabs: tabs, focus: .right)
    guard var restored = try library.list().first?.leftTabs,
          let suggestion = restored.locationSuggestions().first else {
        throw NSError(domain: "could not restore grouping choices", code: 1)
    }
    try expect(restored.tabs.first(where: { $0.id == pinned })?.isPinned == true,
               "pinning should survive restart and protect the tab from closing")
    restored.togglePinned(pinned)
    try expect(restored.locationSuggestions().map(\.location) == ["/projects"] &&
               suggestion.tabIDs.count == 2 && !suggestion.tabIDs.contains(manual),
               "manual moves and dismissal should still apply after reopening")
    restored.acceptLocationSuggestion(suggestion.location)
    try expect(restored.groups.first?.name == "projects" && restored.tabs.first?.groupID == nil,
               "accepting a suggestion should group only the eligible sibling locations")
}

@MainActor
func checkSavedPurposeGrouping(at file: URL) throws {
    var tabs = PaneTabs(navigation: PaneNavigation(path: "/archive/manual"))
    let manual = tabs.activeTabID
    if let group = tabs.createGroup(name: "Manual", color: .green, tabIDs: [manual]) {
        tabs.ungroup(group)
    }
    var byPath: [String: UUID] = [:]
    for path in ["/work/open", "/archive/closed", "/archive/pinned", "/photos/raw", "/photos/edited"] {
        tabs.newTab()
        tabs.navigation.open(path)
        byPath[path] = tabs.activeTabID
    }
    tabs.togglePinned(byPath["/archive/pinned"]!)
    let purposes = [
        "/work/open": "Customer projects", "/archive/closed": "Customer projects",
        "/archive/manual": "Customer projects", "/archive/pinned": "Customer projects",
        "/photos/raw": "Family photos", "/photos/edited": "Family photos",
    ]

    let suggestions = tabs.purposeSuggestions(savedPurposes: purposes)
    guard let projects = suggestions.first(where: { $0.name == "Customer projects" }),
          let photos = suggestions.first(where: { $0.name == "Family photos" }) else {
        throw NSError(domain: "matching saved purposes should suggest groups across folders", code: 1)
    }
    try expect(projects.tabIDs == [byPath["/work/open"]!, byPath["/archive/closed"]!] && tabs.groups.isEmpty,
               "a purpose suggestion should omit pinned and manually ungrouped tabs and wait for acceptance")
    tabs.dismissPurposeSuggestion(photos.id)
    let library = WorkspaceLibrary(file: file)
    try library.save(name: "Purpose choices", leftTabs: tabs, rightTabs: tabs, focus: .left)
    guard var restored = try library.list().first?.leftTabs else {
        throw NSError(domain: "could not reopen the purpose grouping choices", code: 1)
    }
    try expect(restored.purposeSuggestions(savedPurposes: purposes).map(\.id) == [projects.id] &&
               restored.locationSuggestions().contains { $0.location == "/photos" },
               "dismissal should survive restart and affect only the saved purpose")
    restored.acceptPurposeSuggestion(projects.id, savedPurposes: purposes)
    try expect(restored.groups.first?.name == "Customer projects" &&
               Set(restored.tabs.filter { $0.groupID != nil }.map(\.id)) == projects.tabIDs &&
               restored.tabs.map(\.id) == tabs.tabs.map(\.id),
               "accepting the purpose should group only matching tabs in their existing pane order")
}

@MainActor
func checkWorkspaceRestoresTabsBesideLegacySaves(at file: URL) throws {
    let legacy = Data("""
        [{"name":"Legacy","left":{"paths":["L2JlZm9yZQ==","L2FmdGVy"],"index":1},
        "right":{"paths":["L3JpZ2h0"],"index":0},"focus":"right"},
        {"name":"Pre-group tabs","left":{"activeIndex":1,"tabs":[
        {"id":"00000000-0000-0000-0000-000000000001","navigation":{"paths":["L2JlZm9yZQ=="],"index":0}},
        {"id":"00000000-0000-0000-0000-000000000002","navigation":{"paths":["L2FmdGVy"],"index":0}}]},
        "right":{"paths":["L3JpZ2h0"],"index":0},"focus":"right"}]
        """.utf8)
    try legacy.write(to: file)
    let unavailable = Data("/disconnected-".utf8) + Data([255])
    var left = PaneTabs(navigation: PaneNavigation(path: "/left"))
    let first = left.activeTabID
    left.navigation.open(rawPath: unavailable)
    left.navigation.back()
    left.filenameFilter = "draft"
    left.newTab()
    try expect(left.filenameFilter.isEmpty, "new tabs should start with their own empty filter")
    left.navigation.open("/left/active")
    left.filenameFilter = "notes"
    var right = PaneTabs(navigation: PaneNavigation(path: "/right"))
    right.newTab()
    right.navigation.open("/right/active")
    right.filenameFilter = "photos"
    try WorkspaceLibrary(file: file).save(name: "Tabbed", leftTabs: left, rightTabs: right, focus: .left)

    let saved = try WorkspaceLibrary(file: file).list()
    guard let older = saved.first(where: { $0.name == "Legacy" }),
          let preGroup = saved.first(where: { $0.name == "Pre-group tabs" }),
          let tabbed = saved.first(where: { $0.name == "Tabbed" }) else {
        throw NSError(domain: "the old and new workspaces should both survive reopening", code: 1)
    }
    var oldLeft = older.leftTabs
    try expect(oldLeft.tabs.count == 1 && oldLeft.navigation.path == "/after" && older.focus == .right,
               "a legacy workspace should restore as one tab per pane")
    try expect(oldLeft.filenameFilter.isEmpty && preGroup.leftTabs.filenameFilter.isEmpty,
               "older workspace tabs should restore with no filename filter")
    oldLeft.navigation.back()
    try expect(oldLeft.navigation.path == "/before", "the legacy tab should keep its history")
    try expect(preGroup.leftTabs.visibleTabs.map { $0.navigation.path } == ["/before", "/after"] &&
               preGroup.leftTabs.groups.isEmpty && !preGroup.leftTabs.tabs.contains(where: \.isPinned) &&
               preGroup.left.path == "/after" && preGroup.focus == .right,
               "pre-group saves should restore their original tabs, order, and focus")
    try expect(tabbed.leftTabs.tabs.map(\.id) == left.tabs.map(\.id) && tabbed.leftTabs.activeTabID == left.activeTabID,
               "saving should preserve tab order and active tab")
    try expect(tabbed.left.path == "/left/active" && tabbed.right.path == "/right/active" && tabbed.focus == .left,
               "both panes should reopen their own active tab and restore focus")
    try expect(tabbed.leftTabs.filenameFilter == "notes" && tabbed.rightTabs.filenameFilter == "photos",
               "both panes should restore their own filename filters")
    var restoredLeft = tabbed.leftTabs
    restoredLeft.select(first)
    try expect(restoredLeft.filenameFilter == "draft", "switching to an inactive saved tab should restore its filter")
    restoredLeft.navigation.forward()
    try expect(restoredLeft.navigation.rawPath == unavailable, "an inactive tab should retain raw history after saving")
    var restoredRight = tabbed.rightTabs
    restoredRight.navigation.back()
    try expect(restoredRight.navigation.path == "/right", "the right tab's history should restore independently")
}

@MainActor
func checkNamedWorkspaceRestoresIndependentHistoryAndFocus(at file: URL) throws {
    var left = PaneNavigation(path: "/left/start")
    left.open("/left/current")
    left.open("/left/next")
    left.back()
    var right = PaneNavigation(path: "/right/start")
    right.open("/right/current")

    let library = WorkspaceLibrary(file: file)
    try library.save(name: "Research", left: left, right: right, focus: .right)
    try library.save(name: "Inbox", left: right, right: left, focus: .left)
    left.open("/left/elsewhere")

    let reopened = try WorkspaceLibrary(file: file).list()
    try expect(reopened.count == 2, "both workspaces should survive reopening the library")
    guard let research = reopened.first(where: { $0.name == "Research" }),
          let inbox = reopened.first(where: { $0.name == "Inbox" }) else {
        throw NSError(domain: "the saved workspace names should survive reopening", code: 1)
    }
    try expect(research.focus == .right && inbox.focus == .left, "each workspace should remember its own focus")
    try expect(research.left.path == "/left/current" && research.right.path == "/right/current",
               "Research should reopen the saved locations")
    try expect(inbox.left.path == "/right/current" && inbox.right.path == "/left/current",
               "Inbox should reopen its own locations")

    var restoredLeft = research.left
    var restoredRight = research.right
    restoredLeft.forward()
    try expect(restoredLeft.path == "/left/next", "the left forward history should survive reopening")
    restoredRight.back()
    try expect(restoredRight.path == "/right/start", "the right back history should survive reopening")
    restoredLeft.back()
    restoredLeft.back()
    try expect(restoredLeft.path == "/left/start", "the left back history should survive reopening")
    try expect(!restoredRight.canGoBack && restoredRight.canGoForward, "changing the left history should leave the right history alone")
}

@MainActor
func checkRelativeLocationsRestoreFromAnotherWorkingDirectory(in directory: URL) throws {
    let manager = FileManager.default
    let original = manager.currentDirectoryPath
    defer { _ = manager.changeCurrentDirectoryPath(original) }
    try expect(manager.changeCurrentDirectoryPath(directory.path), "could not enter the fixture directory")
    let physicalDirectory = manager.currentDirectoryPath
    var left = PaneTabs(navigation: PaneNavigation(path: "before"))
    let first = left.activeTabID
    left.navigation.open("current")
    left.newTab()
    left.navigation.open("active")
    let file = directory.appendingPathComponent("relative.json")
    try WorkspaceLibrary(file: file).save(name: "Relative", leftTabs: left, rightTabs: left, focus: .left)

    try expect(manager.changeCurrentDirectoryPath("/"), "could not change the working directory")
    let workspaces = try WorkspaceLibrary(file: file).list()
    guard var restored = workspaces.first?.leftTabs else { throw NSError(domain: "missing saved relative workspace", code: 1) }
    try expect(restored.navigation.path == physicalDirectory + "/active",
               "reopening should use the original working directory")
    restored.select(first)
    try expect(restored.navigation.path == physicalDirectory + "/current",
               "inactive tabs should use the original working directory")
    restored.navigation.back()
    try expect(restored.navigation.path == physicalDirectory + "/before", "back should use the original working directory")
}

@MainActor
func checkUnavailableLocationKeepsTheOtherPaneUsable(in directory: URL, adapter: String) throws {
    let disconnected = directory.appendingPathComponent("disconnected")
    let gone = Data(disconnected.path.utf8)
    let available = directory.appendingPathComponent("available")
    try FileManager.default.createDirectory(at: available, withIntermediateDirectories: false)
    let file = available.appendingPathComponent("visible.txt")
    try Data().write(to: file)

    var left = PaneTabs(navigation: PaneNavigation(path: directory.path))
    let localTab = left.activeTabID
    left.newTab()
    left.navigation.open(rawPath: gone)
    let library = WorkspaceLibrary(file: directory.appendingPathComponent("unavailable.json"))
    try library.save(name: "Unavailable", leftTabs: left,
                     rightTabs: PaneTabs(navigation: PaneNavigation(path: available.path)), focus: .left)
    guard let workspace = try library.list().first else { throw NSError(domain: "missing saved unavailable workspace", code: 1) }
    try expect(workspace.left.rawPath == gone, "the unavailable location should preserve its original bytes")
    var backedUp = workspace.left
    backedUp.back()
    try expect(backedUp.path == directory.path, "the unavailable pane should retain a location to go back to")
    var switched = workspace.leftTabs
    switched.select(localTab)
    try expect(switched.navigation.path == directory.path, "an unavailable tab should leave the other tabs intact")

    let leftWorker = ListingWorker()
    let rightWorker = ListingWorker()
    defer { leftWorker.cancel(); rightWorker.cancel() }
    var leftListing: Result<Data, Error>?
    var rightListing: Result<Data, Error>?
    leftWorker.submit(executable: adapter, rawPath: workspace.left.rawPath) { leftListing = $0 }
    rightWorker.submit(executable: adapter, rawPath: workspace.right.rawPath) { rightListing = $0 }
    let deadline = Date().addingTimeInterval(5)
    while (leftListing == nil || rightListing == nil) && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    guard case .failure? = leftListing, case .success(let rows)? = rightListing else {
        throw NSError(domain: "the unavailable pane should report an error while the other pane lists its location", code: 1)
    }
    try expect(rows == Data("f\(file.path)\0".utf8), "the available pane should show its own file")

    try FileManager.default.createDirectory(at: disconnected, withIntermediateDirectories: false)
    let recovered = disconnected.appendingPathComponent("recovered.txt")
    try Data().write(to: recovered)
    leftListing = nil
    leftWorker.submit(executable: adapter, rawPath: workspace.left.rawPath) { leftListing = $0 }
    let recoveryDeadline = Date().addingTimeInterval(5)
    while leftListing == nil && Date() < recoveryDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    guard case .success(let recoveredRows)? = leftListing else {
        throw NSError(domain: "retry should list the restored location once available", code: 1)
    }
    try expect(recoveredRows == Data("f\(recovered.path)\0".utf8), "retry should reopen the original path")
}

@MainActor
func checkConcurrentProcessesKeepEachSave(at file: URL) throws {
    let gate = Pipe()
    var workers: [Process] = []
    defer {
        try? gate.fileHandleForWriting.close()
        for worker in workers where worker.isRunning {
            kill(worker.processIdentifier, SIGKILL)
            worker.waitUntilExit()
        }
    }
    let prefixes = ["First", "Second"]
    for prefix in prefixes {
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        worker.arguments = ["--write-workspaces", file.path, prefix]
        worker.standardInput = gate.fileHandleForReading
        try worker.run()
        workers.append(worker)
    }
    try gate.fileHandleForWriting.close()
    let deadline = Date().addingTimeInterval(10)
    while workers.contains(where: \.isRunning) && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    try expect(workers.allSatisfy { !$0.isRunning && $0.terminationStatus == 0 },
               "both workspace writer processes should finish successfully")
    let names = try WorkspaceLibrary(file: file).list().map(\.name)
    let expected = prefixes.flatMap { prefix in (0..<20).map { "\(prefix) \($0)" } }
    try expect(names.sorted() == expected.sorted(), "concurrent processes should keep each successful workspace save")
}

@MainActor
func runWriter(file: String, prefix: String) throws {
    _ = try FileHandle.standardInput.readToEnd()
    let library = WorkspaceLibrary(file: URL(fileURLWithPath: file))
    let left = PaneNavigation(path: "/workspace-left")
    let right = PaneNavigation(path: "/workspace-right")
    for number in 0..<20 {
        try library.save(name: "\(prefix) \(number)", left: left, right: right, focus: .left)
    }
}

@MainActor
func runChecks() throws {
    guard CommandLine.arguments.count == 2 else { throw NSError(domain: "pass the absolute path to pairfinder-list", code: 1) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-workspaces-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try checkTabsKeepIndependentNavigation()
    try checkReopeningRestoresTabOrderAndHistory()
    try checkGroupsKeepTabsOpenAndRestoreTogether(at: directory.appendingPathComponent("groups.json"))
    try checkLocationSuggestionsRespectManualChoices(at: directory.appendingPathComponent("choices.json"))
    try checkSavedPurposeGrouping(at: directory.appendingPathComponent("purpose-choices.json"))
    try checkWorkspaceRestoresTabsBesideLegacySaves(at: directory.appendingPathComponent("tabbed.json"))
    try checkNamedWorkspaceRestoresIndependentHistoryAndFocus(at: directory.appendingPathComponent("named.json"))
    try checkRelativeLocationsRestoreFromAnotherWorkingDirectory(in: directory)
    try checkUnavailableLocationKeepsTheOtherPaneUsable(in: directory, adapter: CommandLine.arguments[1])
    let concurrentFile = directory.appendingPathComponent("first-save/workspaces.json")
    try checkConcurrentProcessesKeepEachSave(at: concurrentFile)
}

@main
struct WorkspaceChecks {
    @MainActor
    static func main() {
        do {
            let arguments = CommandLine.arguments
            if arguments.count == 4 && arguments[1] == "--write-workspaces" {
                try runWriter(file: arguments[2], prefix: arguments[3])
            } else {
                try runChecks()
                print("Named workspace checks passed")
            }
        } catch { fputs("\(error)\n", stderr); exit(1) }
    }
}
