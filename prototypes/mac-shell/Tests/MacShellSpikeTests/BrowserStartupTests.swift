import Combine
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
    func testTallPanePublishesEnoughRowsToScrollWhileListingIsActive() async throws {
        try await checkPublication(scrollableRowCount: 76, fillsViewportWhileLoading: true)
    }

    @MainActor
    func testShortPaneCoalescesRowsAfterTheInitialBatch() async throws {
        try await checkPublication(scrollableRowCount: 21, fillsViewportWhileLoading: false)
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

    @MainActor
    private func checkPublication(scrollableRowCount: Int, fillsViewportWhileLoading: Bool) async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-publishing-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try #"""
        #!/usr/bin/perl
        $| = 1;
        alarm 10;
        my $folder = $ARGV[0];
        sub emit_rows { print join '', map { "f$folder/Row $_.txt\0" } ($_[0] .. $_[1]); }
        sub wait_for { select undef, undef, undef, 0.002 until -e "$folder/$_[0]"; }
        emit_rows(1, 1);
        wait_for('batch');
        emit_rows(2, 64);
        wait_for('overflow');
        emit_rows(65, 67);
        select undef, undef, undef, 0.025;
        emit_rows(68, 76);
        wait_for('finish');
        emit_rows(77, 90);
        """#.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let pane = PaneModel(path: Data(fixture.path.utf8), listingExecutable: adapter.path,
                             startsListing: false, listingPublishDelay: .seconds(5))
        defer { pane.stop() }
        pane.updateListingViewportRows(scrollableRowCount)
        var publications: [Int] = []
        let observation = pane.$items.sink { items in
            if !items.isEmpty { publications.append(items.count) }
        }
        defer { observation.cancel() }

        pane.reload()
        try await waitUntil { !publications.isEmpty }
        XCTAssertEqual(publications, [1])

        try Data().write(to: fixture.appendingPathComponent("batch"))
        try await waitUntil { publications.count > 1 }
        XCTAssertEqual(publications, [1, 64])

        try Data().write(to: fixture.appendingPathComponent("overflow"))
        if fillsViewportWhileLoading {
            try await waitUntil(timeout: 2) { publications.count > 2 }
            XCTAssertTrue(pane.loading)
        }

        try Data().write(to: fixture.appendingPathComponent("finish"))
        try await waitUntil { !pane.loading }
        XCTAssertNil(pane.listingError)
        XCTAssertEqual(publications, fillsViewportWhileLoading ? [1, 64, 76, 90] : [1, 64, 90])
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                XCTFail("The expected listing update did not arrive")
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}
