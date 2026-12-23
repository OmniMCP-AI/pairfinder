import XCTest
import PaneNavigation
@testable import MacShellSpike

final class BrowserStartupTests: XCTestCase {
    @MainActor
    func testRestoredBrowserListsOnlyTheInitialVisibleFolders() async throws {
        try await assertRestoredBrowser(launchFolder: "/Launch Folder", activeLeft: "/Launch Folder",
                                        activePane: .left, addedHistory: true)
    }

    @MainActor
    func testOpeningAlreadyRestoredFolderFocusesTheRequestedPane() async throws {
        try await assertRestoredBrowser(launchFolder: "/Restored Left", activeLeft: "/Restored Left",
                                        activePane: .left, addedHistory: false)
    }

    @MainActor
    func testOrdinaryLaunchKeepsTheSavedActivePane() async throws {
        try await assertRestoredBrowser(launchFolder: nil, activeLeft: "/Restored Left",
                                        activePane: .right, addedHistory: false)
    }

    @MainActor
    private func assertRestoredBrowser(launchFolder: String?, activeLeft: String,
                                       activePane expectedPane: PreviewPaneFocus.Pane,
                                       addedHistory: Bool) async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-browser-startup-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        let paths = fixture.appendingPathComponent("paths")
        try """
        #!/bin/sh
        printf '%s\\n' "$1" >> "${0%/*}/paths"
        printf 'f%s/row.txt\\0' "$1"
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let home = Data("/Home".utf8)
        let left = PaneModel(path: home, listingExecutable: adapter.path, startsListing: false)
        let right = PaneModel(path: home, listingExecutable: adapter.path, startsListing: false)
        defer { left.stop(); right.stop() }
        var leftTabs = PaneTabs(navigation: PaneNavigation(path: "/Previous"))
        leftTabs.newTab()
        leftTabs.navigation.open("/Restored Left")
        let selectedTab = leftTabs.activeTabID
        var rightTabs = PaneTabs(navigation: PaneNavigation(path: "/Other Right Tab"))
        rightTabs.newTab()
        rightTabs.navigation.open("/Restored Right")
        let encoder = JSONEncoder()
        let saved = (left: try encoder.encode(leftTabs), right: try encoder.encode(rightTabs),
                     activePane: PreviewPaneFocus.Pane.right)
        var activePane: PreviewPaneFocus.Pane?
        let navigatedToLaunchFolder = startBrowserTabSession(left: left, right: right, saved: saved,
                                                            launchFolder: launchFolder.map { Data($0.utf8) }) { pane in
            activePane = pane
            XCTAssertFalse(left.loading)
            XCTAssertFalse(right.loading)
        }
        XCTAssertEqual(navigatedToLaunchFolder, addedHistory)
        XCTAssertEqual(activePane, expectedPane)
        XCTAssertFalse(left.waiting)
        XCTAssertFalse(right.waiting)

        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while (left.loading || right.loading), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(left.items.map(\.name), ["row.txt"])
        XCTAssertEqual(right.items.map(\.name), ["row.txt"])
        let listed = try String(contentsOf: paths, encoding: .utf8).split(separator: "\n").map(String.init).sorted()
        XCTAssertEqual(listed, [activeLeft, "/Restored Right"])

        XCTAssertEqual(left.tabState.activeTabID, selectedTab)
        XCTAssertEqual(right.tabState.activeTabID, rightTabs.activeTabID)
        XCTAssertEqual(right.tabState.tabs.map(\.id), rightTabs.tabs.map(\.id))
        var history = left.navigation
        history.back()
        XCTAssertEqual(history.path, addedHistory ? "/Restored Left" : "/Previous")
    }
}
