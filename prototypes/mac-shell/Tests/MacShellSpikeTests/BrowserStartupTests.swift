import XCTest
import PaneNavigation
@testable import MacShellSpike

final class BrowserStartupTests: XCTestCase {
    @MainActor
    func testRestoredBrowserListsOnlyTheInitialVisibleFolders() async throws {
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
        let rightTabs = PaneTabs(navigation: PaneNavigation(path: "/Restored Right"))
        let encoder = JSONEncoder()
        let saved = (left: try encoder.encode(leftTabs), right: try encoder.encode(rightTabs),
                     activePane: PreviewPaneFocus.Pane.right)
        var activePane: PreviewPaneFocus.Pane?
        let openedLaunchFolder = startBrowserTabSession(left: left, right: right, saved: saved,
                                                      launchFolder: Data("/Launch Folder".utf8)) { pane in
            activePane = pane
            XCTAssertFalse(left.loading)
            XCTAssertFalse(right.loading)
        }
        XCTAssertTrue(openedLaunchFolder)
        XCTAssertEqual(activePane, .left)
        XCTAssertFalse(left.waiting)
        XCTAssertFalse(right.waiting)

        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while (left.loading || right.loading), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(left.items.map(\.name), ["row.txt"])
        XCTAssertEqual(right.items.map(\.name), ["row.txt"])
        let listed = try String(contentsOf: paths, encoding: .utf8).split(separator: "\n").sorted()
        XCTAssertEqual(listed, ["/Launch Folder", "/Restored Right"])

        XCTAssertEqual(left.tabState.activeTabID, selectedTab)
        var history = left.navigation
        history.back()
        XCTAssertEqual(history.path, "/Restored Left")
    }
}
