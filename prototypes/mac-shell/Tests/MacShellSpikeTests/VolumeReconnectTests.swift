import Darwin
import XCTest
@testable import MacShellSpike
@testable import PaneNavigation

final class VolumeReconnectTests: XCTestCase {
    @MainActor
    func testRestoredWorkspaceKeepsOfflineSMBPathUnavailable() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-smb-workspace-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let share = fixture.appendingPathComponent("Team Share", isDirectory: true)
        let projects = share.appendingPathComponent("Projects", isDirectory: true)
        let local = fixture.appendingPathComponent("Local", isDirectory: true)
        try files.createDirectory(at: projects, withIntermediateDirectories: true)
        try files.createDirectory(at: local, withIntermediateDirectories: true)
        try Data().write(to: projects.appendingPathComponent("Original.txt"))
        try Data().write(to: local.appendingPathComponent("Local.txt"))
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        let listed = fixture.appendingPathComponent("listed")
        try """
        #!/bin/sh
        printf '%s\\n' "$1" >> "${0%/*}/listed"
        for file in "$1"/*; do
            if [ -f "$file" ]; then printf 'f%s\\0' "$file"; fi
        done
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let original = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//fixture-user@nas.test/Team".utf8))
        let replacement = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//different.test/Team".utf8))
        var cached: CachedMounts.Source? = original
        func makePane() -> PaneModel {
            PaneModel(path: Data(local.path.utf8), listingExecutable: adapter.path, startsListing: false,
                      mountSource: { $0 == share.path ? cached : nil })
        }
        let initial = makePane()
        defer { initial.stop() }
        initial.openSMBMount(share.path, address: try XCTUnwrap(SMBShareAddress("smb://nas.test/Team")))
        initial.open(projects.path)
        try await waitUntil("the original share lists its file") {
            !initial.loading && initial.items.map(\.name) == ["Original.txt"]
        }
        let workspaceURL = fixture.appendingPathComponent("workspaces.json")
        let library = WorkspaceLibrary(file: workspaceURL)
        try library.save(name: "Team work", leftTabs: initial.tabState,
                         rightTabs: PaneTabs(navigation: PaneNavigation(path: local.path)), focus: .left)
        let workspace = try XCTUnwrap(library.list().first)
        let stored = try String(contentsOf: workspaceURL, encoding: .utf8)
        XCTAssertFalse(stored.contains("fixture-user"))
        XCTAssertFalse(stored.contains(original.name.base64EncodedString()))
        initial.stop()

        try files.removeItem(at: projects.appendingPathComponent("Original.txt"))
        try Data().write(to: projects.appendingPathComponent("Unrelated.txt"))
        cached = nil
        let restored = makePane()
        let right = makePane()
        defer { restored.stop(); right.stop() }
        restored.restore(workspace.leftTabs)
        right.restore(workspace.rightTabs)
        try await waitUntil("the restored panes settle") { !restored.loading && !right.loading }
        XCTAssertEqual(restored.navigation.path, projects.path)
        XCTAssertEqual(restored.smbShare?.host, "nas.test")
        XCTAssertNotNil(restored.listingError)
        XCTAssertTrue(restored.items.isEmpty)
        XCTAssertThrowsError(try restored.fileOperationEndpoint())
        XCTAssertEqual(right.items.map(\.name), ["Local.txt"])

        cached = replacement
        restored.volumeDidMount(share)
        restored.retry()
        try await waitUntil("retry after a different mount settles") { !restored.loading }
        XCTAssertNotNil(restored.listingError)
        XCTAssertTrue(restored.items.isEmpty)
        XCTAssertThrowsError(try restored.fileOperationEndpoint())

        try files.removeItem(at: projects.appendingPathComponent("Unrelated.txt"))
        try Data().write(to: projects.appendingPathComponent("Remounted.txt"))
        cached = original
        restored.retry()
        try await waitUntil("the same share returns to the saved subfolder") {
            !restored.loading && restored.items.map(\.name) == ["Remounted.txt"]
        }
        XCTAssertNil(restored.listingError)
        XCTAssertTrue(restored.navigation.canGoBack)
        XCTAssertNoThrow(try XCTUnwrap(restored.fileOperationEndpoint().approval).validate())

        let nextLeft = makePane()
        let nextRight = makePane()
        defer { nextLeft.stop(); nextRight.stop() }
        let sceneTabs = try JSONEncoder().encode(restored.tabState.anchoringRelativePaths())
        XCTAssertFalse(startBrowserTabSession(left: nextLeft, right: nextRight,
                                              saved: (sceneTabs, nil, .left), launchFolder: nil) { _ in })
        try await waitUntil("reopening the window from scene state lists the verified original") {
            !nextLeft.loading && !nextRight.loading
        }
        XCTAssertEqual(nextLeft.smbShare?.host, "nas.test")
        XCTAssertEqual(nextLeft.items.map(\.name), ["Remounted.txt"])
        XCTAssertEqual(nextRight.items.map(\.name), ["Local.txt"])
        XCTAssertNoThrow(try XCTUnwrap(nextLeft.fileOperationEndpoint().approval).validate())

        let background = makePane()
        defer { background.stop() }
        var savedWithInactiveSMB = restored.tabState
        let shareTab = savedWithInactiveSMB.activeTabID
        savedWithInactiveSMB.newTab()
        savedWithInactiveSMB.navigation.open(local.path)
        let localTab = savedWithInactiveSMB.activeTabID
        let backgroundScene = try JSONEncoder().encode(savedWithInactiveSMB.anchoringRelativePaths())
        XCTAssertFalse(startBrowserTabSession(left: background, right: nextRight,
                                              saved: (backgroundScene, nil, .left), launchFolder: nil) { _ in })
        try await waitUntil("startup lists the local tab while keeping the SMB tab inactive") {
            !background.loading && !nextRight.loading
        }
        XCTAssertEqual(background.items.map(\.name), ["Local.txt"])

        let beforeSwitch = try Data(contentsOf: listed)
        cached = replacement
        var backgroundTabs = background.tabState
        backgroundTabs.select(shareTab)
        background.updateTabs(backgroundTabs)
        try await waitUntil("switching to the replaced inactive share settles") { !background.loading }
        XCTAssertEqual(background.navigation.path, projects.path)
        XCTAssertEqual(background.smbShare?.host, "nas.test")
        XCTAssertNotNil(background.listingError)
        XCTAssertTrue(background.items.isEmpty)
        XCTAssertThrowsError(try background.fileOperationEndpoint())
        XCTAssertEqual(try Data(contentsOf: listed), beforeSwitch)
        XCTAssertEqual(nextRight.items.map(\.name), ["Local.txt"])

        backgroundTabs.select(localTab)
        background.updateTabs(backgroundTabs)
        try await waitUntil("returning to the local tab lists its own files") { !background.loading }
        XCTAssertEqual(background.items.map(\.name), ["Local.txt"])
    }

    @MainActor
    func testSMBTabsKeepSeparateHostsAndApprovalsThroughReconnect() throws {
        let alpha = URL(fileURLWithPath: "/Volumes/Alpha", isDirectory: true)
        let bravo = URL(fileURLWithPath: "/Volumes/Bravo", isDirectory: true)
        let alphaProject = alpha.appendingPathComponent("Projects")
        let alphaSource = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//alpha.test/Alpha".utf8))
        let bravoSource = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//bravo.test/Bravo".utf8))
        let replacement = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//other.test/Alpha".utf8))
        var mounts = [alpha.path: alphaSource, bravo.path: bravoSource]
        let pane = PaneModel(path: Data("/Volumes".utf8), listingExecutable: "/usr/bin/true", startsListing: false,
                             mountSource: { mounts[$0] })
        defer { pane.stop() }

        pane.openSMBMount(alpha.path, address: try XCTUnwrap(SMBShareAddress("smb://alpha.test/Alpha")))
        pane.open(alphaProject.path)
        let alphaTab = pane.tabState.activeTabID
        let alphaApproval = try XCTUnwrap(pane.fileOperationEndpoint().approval)

        var tabs = pane.tabState
        tabs.newTab()
        pane.updateTabs(tabs)
        pane.openSMBMount(bravo.path, address: try XCTUnwrap(SMBShareAddress("smb://bravo.test/Bravo")))
        let bravoTab = pane.tabState.activeTabID
        let bravoApproval = try XCTUnwrap(pane.fileOperationEndpoint().approval)
        XCTAssertEqual(pane.smbShare?.host, "bravo.test")
        XCTAssertNoThrow(try alphaApproval.validate())

        func select(_ id: UUID) {
            var tabs = pane.tabState
            tabs.select(id)
            pane.updateTabs(tabs)
        }

        select(alphaTab)
        XCTAssertEqual(pane.navigation.path, alphaProject.path)
        XCTAssertEqual(pane.smbShare?.host, "alpha.test")
        XCTAssertNoThrow(try XCTUnwrap(pane.fileOperationEndpoint().approval).validate())

        select(bravoTab)
        let bravoGeneration = pane.generation
        mounts.removeValue(forKey: alpha.path)
        pane.volumeDidUnmount(alpha)
        mounts[alpha.path] = replacement
        pane.volumeDidMount(alpha)
        XCTAssertEqual(pane.generation, bravoGeneration)
        XCTAssertNoThrow(try bravoApproval.validate())
        XCTAssertThrowsError(try alphaApproval.validate())

        select(alphaTab)
        XCTAssertEqual(pane.smbShare?.host, "alpha.test")
        XCTAssertEqual(pane.listingError, "PairFinder could not verify the SMB share at this path. Reconnect to alpha.test or open the volume from its parent folder.")
        XCTAssertThrowsError(try pane.fileOperationEndpoint())

        mounts[alpha.path] = alphaSource
        pane.volumeDidMount(alpha)
        XCTAssertNil(pane.listingError)
        XCTAssertEqual(pane.navigation.path, alphaProject.path)
        XCTAssertNoThrow(try XCTUnwrap(pane.fileOperationEndpoint().approval).validate())
        XCTAssertThrowsError(try alphaApproval.validate())
        XCTAssertNoThrow(try bravoApproval.validate())

        mounts.removeValue(forKey: alpha.path)
        pane.volumeDidUnmount(alpha)
        mounts[alpha.path] = replacement
        pane.volumeDidMount(alpha)
        pane.open("/Volumes")
        pane.activate(ListingRow(path: Data(alpha.path.utf8), kind: .directory,
                                 name: "Alpha", rawName: Data("Alpha".utf8)))
        XCTAssertNil(pane.smbShare)
        XCTAssertNil(try pane.fileOperationEndpoint().approval)
        select(bravoTab)
        XCTAssertEqual(pane.smbShare?.host, "bravo.test")
        XCTAssertNoThrow(try bravoApproval.validate())
    }

    @MainActor
    func testRetryAndBackKeepSMBFolderDisconnectedUntilRemount() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-volume-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let share = fixture.appendingPathComponent("Team Share", isDirectory: true)
        let projects = share.appendingPathComponent("Projects", isDirectory: true)
        let local = fixture.appendingPathComponent("Local", isDirectory: true)
        let hidden = fixture.appendingPathComponent("offline", isDirectory: true)
        let originalSource = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//nas.example.test/Team".utf8))
        var mountSource = originalSource
        try files.createDirectory(at: projects, withIntermediateDirectories: true)
        try files.createDirectory(at: local, withIntermediateDirectories: true)
        try Data().write(to: projects.appendingPathComponent("Before.txt"))
        try Data().write(to: local.appendingPathComponent("Local.txt"))
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        for file in "$1"/*; do
            if [ -f "$file" ]; then printf 'f%s\\0' "$file"; fi
        done
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let pane = PaneModel(path: Data(local.path.utf8), listingExecutable: adapter.path,
                             mountSource: { $0 == share.path ? mountSource : nil })
        defer { pane.stop() }
        pane.openSMBMount(share.path, address: try XCTUnwrap(SMBShareAddress("smb://nas.example.test/Team")))
        pane.open(projects.path)
        try await waitUntil("the share folder lists the original file") {
            !pane.loading && pane.items.map(\.name) == ["Before.txt"]
        }

        try files.moveItem(at: share, to: hidden)
        try files.createDirectory(at: projects, withIntermediateDirectories: true)
        try Data().write(to: projects.appendingPathComponent("Unrelated.txt"))
        pane.volumeDidUnmount(share)
        let warning = "The SMB share on nas.example.test was unmounted."

        pane.reload()
        try await waitUntil("retry settles while the share is unmounted") { !pane.loading }
        XCTAssertEqual(pane.listingError, warning)
        XCTAssertTrue(pane.items.isEmpty)

        pane.open(local.path)
        try await waitUntil("navigation away from the share lists the local file") {
            !pane.loading && pane.items.map(\.name) == ["Local.txt"]
        }
        pane.back()
        try await waitUntil("back navigation settles while the share is unmounted") { !pane.loading }
        XCTAssertEqual(pane.navigation.path, projects.path)
        XCTAssertEqual(pane.listingError, warning)
        XCTAssertTrue(pane.items.isEmpty)

        mountSource = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//other.example.test/Team".utf8))
        pane.volumeDidMount(share)
        pane.reload()
        let mismatch = "PairFinder could not verify the SMB share at this path. Reconnect to nas.example.test or open the volume from its parent folder."
        XCTAssertEqual(pane.listingError, mismatch)
        XCTAssertFalse(pane.loading)
        XCTAssertTrue(pane.items.isEmpty)

        pane.volumeDidUnmount(share)
        try files.removeItem(at: share)
        try files.moveItem(at: hidden, to: share)
        try files.moveItem(at: projects.appendingPathComponent("Before.txt"),
                           to: projects.appendingPathComponent("After.txt"))
        mountSource = originalSource
        pane.volumeDidMount(share)
        try await waitUntil("the same mount path lists the restored share") {
            !pane.loading && pane.items.map(\.name) == ["After.txt"]
        }
        XCTAssertNil(pane.listingError)
        XCTAssertEqual(pane.smbShare?.host, "nas.example.test")
    }

    @MainActor
    func testOpeningAReplacementMountFromVolumesDropsTheOldShareLabel() throws {
        let share = URL(fileURLWithPath: "/Volumes/Team", isDirectory: true)
        var source = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//nas.example.test/Team".utf8))
        let pane = PaneModel(path: Data("/Volumes".utf8), listingExecutable: "/usr/bin/true", startsListing: false,
                             mountSource: { $0 == share.path ? source : nil })
        defer { pane.stop() }
        pane.openSMBMount(share.path, address: try XCTUnwrap(SMBShareAddress("smb://nas.example.test/Team")))
        pane.volumeDidUnmount(share)
        source = CachedMounts.Source(fileSystem: Data("apfs".utf8), name: Data("/dev/disk50s1".utf8))
        pane.volumeDidMount(share)
        XCTAssertNotNil(pane.listingError)

        pane.open("/Volumes")
        pane.activate(ListingRow(path: Data(share.path.utf8), kind: .directory,
                                 name: "Team", rawName: Data("Team".utf8)))
        XCTAssertEqual(pane.navigation.path, share.path)
        XCTAssertNil(pane.listingError)
        XCTAssertNil(pane.smbShare)
    }

    @MainActor
    func testRemountRelistsDisconnectedPaneAndPreservesOtherPane() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-volume-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let share = URL(fileURLWithPath: "/Volumes/Team Share", isDirectory: true)
        let other = URL(fileURLWithPath: "/Volumes/Team Share Archive", isDirectory: true)
        let folder = share.appendingPathComponent("Projects").path
        let pidFile = fixture.appendingPathComponent("listing-pid")
        let remounted = fixture.appendingPathComponent("remounted")
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        if [ "$1" = '\(folder)' ]; then
            if [ ! -e '\(remounted.path)' ]; then
                echo $$ > '\(pidFile.path)'
                printf 'f%s/Before.txt\\0' "$1"
                exec /bin/sleep 10
            fi
            printf 'f%s/After.txt\\0' "$1"
        else
            printf 'f%s/Local.txt\\0' "$1"
        fi
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let left = PaneModel(path: Data(share.path.utf8), listingExecutable: adapter.path)
        let right = PaneModel(path: Data("/Local".utf8), listingExecutable: adapter.path)
        defer { left.stop(); right.stop() }
        left.open(folder)
        right.open(other.path)
        try await waitUntil("the stalled share has streamed a row and the other pane has finished") {
            left.loading && left.items.map(\.name) == ["Before.txt"] && !right.loading
        }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        left.selection = [try XCTUnwrap(left.items.first?.id)]
        right.selection = [try XCTUnwrap(right.items.first?.id)]
        let rightSelection = right.selection
        let rightListing = right.generation

        left.volumeDidUnmount(share)
        right.volumeDidUnmount(share)
        XCTAssertTrue(left.items.isEmpty)
        XCTAssertTrue(left.selection.isEmpty)
        XCTAssertFalse(left.loading)
        XCTAssertEqual(left.listingError, "The volume Team Share was unmounted.")

        left.open("/Local")
        try await waitUntil("the same pane lists a reachable folder after cancellation") {
            !left.loading && left.items.map(\.name) == ["Local.txt"]
        }
        left.back()
        XCTAssertEqual(left.listingError, "The volume Team Share was unmounted.")

        left.volumeDidMount(other)
        XCTAssertEqual(left.listingError, "The volume Team Share was unmounted.")
        XCTAssertTrue(files.createFile(atPath: remounted.path, contents: nil))
        left.volumeDidMount(share)
        right.volumeDidMount(share)
        try await waitUntil("the returning share has been listed") {
            !left.loading && left.items.map(\.name) == ["After.txt"]
        }
        XCTAssertNil(left.listingError)
        XCTAssertEqual(left.navigation.path, folder)
        XCTAssertTrue(left.navigation.canGoBack)
        XCTAssertEqual(right.generation, rightListing)
        XCTAssertEqual(right.navigation.path, other.path)
        XCTAssertTrue(right.navigation.canGoBack)
        XCTAssertEqual(right.selection, rightSelection)
        XCTAssertEqual(right.items.map(\.name), ["Local.txt"])
        let result = kill(pid, 0)
        let processError = errno
        XCTAssertEqual(result, -1)
        XCTAssertEqual(processError, ESRCH)
    }

    @MainActor
    func testSamePaneListsLocalFolderWhileCancelledShareIsStillBlocked() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-stalled-listing-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let share = fixture.appendingPathComponent("Team Share").path
        let local = Data(fixture.appendingPathComponent("Local-").path.utf8) + Data([0xff])
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        printf 'f%s/Local.txt\\0' "$1"
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        // The gate keeps the worker occupied after the pane cancels the listing.
        let shareEntered = expectation(description: "the share reached the launch gate")
        let releaseShare = DispatchSemaphore(value: 0)
        let shareReleased = DispatchSemaphore(value: 0)
        let source = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//nas.test/Team".utf8))
        let pane = PaneModel(path: local, listingExecutable: adapter.path, startsListing: false,
                             mountSource: { $0 == share ? source : nil },
                             beforeListingLaunch: { path in
            guard path == Data(share.utf8) else { return }
            shareEntered.fulfill()
            XCTAssertEqual(releaseShare.wait(timeout: .now() + 15), .success)
            shareReleased.signal()
            throw CancellationError()
        })
        defer {
            pane.stop()
            releaseShare.signal()
            XCTAssertEqual(shareReleased.wait(timeout: .now() + 2), .success)
        }

        pane.openSMBMount(share, address: try XCTUnwrap(SMBShareAddress("smb://nas.test/Team")))
        await fulfillment(of: [shareEntered], timeout: 5)
        pane.retry()
        pane.open(rawPath: local)

        try await waitUntil("the local listing has finished while the share remains blocked") { !pane.loading }
        XCTAssertEqual(pane.items.map(\.path), [local + Data("/Local.txt".utf8)])
        XCTAssertNil(pane.listingError)
    }

    @MainActor
    func testSamePaneListsLocalFolderWhileTimedOutLocalListingIsStillBlocked() async throws {
        try await assertLocalListingRecovers(openReachableBeforeTimeout: false)
    }

    @MainActor
    func testSamePaneRecoversLocalFolderOpenedBeforeListingTimeout() async throws {
        try await assertLocalListingRecovers(openReachableBeforeTimeout: true)
    }

    @MainActor
    private func assertLocalListingRecovers(openReachableBeforeTimeout: Bool) async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-stalled-local-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let stalled = Data(fixture.appendingPathComponent("Stalled").path.utf8)
        let reachable = Data(fixture.appendingPathComponent("Reachable").path.utf8)
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        printf 'f%s/%s.txt\\0' "$1" "${1##*/}"
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let stalledEntered = expectation(description: "the local listing reached the launch gate")
        let releaseStalled = DispatchSemaphore(value: 0)
        let stalledReleased = expectation(description: "the obsolete local listing left the launch gate")
        let pane = PaneModel(path: reachable, listingExecutable: adapter.path, listingIdleTimeout: 1,
                             startsListing: false, beforeListingLaunch: { path in
            guard path == stalled else { return }
            stalledEntered.fulfill()
            guard releaseStalled.wait(timeout: .now() + 15) == .success else { throw CancellationError() }
            stalledReleased.fulfill()
            throw CancellationError()
        })
        defer {
            pane.stop()
            releaseStalled.signal()
        }

        pane.open(rawPath: stalled)
        await fulfillment(of: [stalledEntered], timeout: 5)
        if openReachableBeforeTimeout {
            XCTAssertTrue(pane.loading)
        } else {
            try await waitUntil("the blocked local listing times out") { !pane.loading }
            XCTAssertEqual(pane.listingError, "Incomplete listing: The folder listing stopped responding.")
        }

        pane.open(rawPath: reachable)
        if openReachableBeforeTimeout { XCTAssertTrue(pane.waiting) }
        try await waitUntil("the reachable local listing has finished") { !pane.loading }
        XCTAssertEqual(pane.items.map(\.path), [reachable + Data("/Reachable.txt".utf8)])
        XCTAssertNil(pane.listingError)

        releaseStalled.signal()
        await fulfillment(of: [stalledReleased], timeout: 5)
        XCTAssertEqual(pane.items.map(\.path), [reachable + Data("/Reachable.txt".utf8)])
        XCTAssertNil(pane.listingError)
        pane.retry()
        try await waitUntil("the reachable folder still lists after the obsolete listing unblocks") { !pane.loading }
        XCTAssertEqual(pane.items.map(\.path), [reachable + Data("/Reachable.txt".utf8)])
        XCTAssertNil(pane.listingError)
    }

    @MainActor
    func testStalledRemountListingPreservesPartialRowsAndCanBeRetried() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-volume-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let share = URL(fileURLWithPath: "/Volumes/Team Share", isDirectory: true)
        let folder = share.appendingPathComponent("Projects").path
        let stall = fixture.appendingPathComponent("stall")
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        if [ -e '\(stall.path)' ]; then
            printf 'f%s/Two.txt\\377\\0f%s/Two.txt\\200\\0' "$1" "$1"
            for row in One Two Three Four Five; do
                printf 'f%s/%s.txt\\0' "$1" "$row"
                /bin/sleep 0.3
            done
            exec /bin/sleep 20
        fi
        printf 'f%s/Complete.txt\\0' "$1"
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let pane = PaneModel(path: Data("/Local".utf8), listingExecutable: adapter.path, listingIdleTimeout: 1)
        defer { pane.stop() }
        pane.open(folder)
        try await waitUntil("the share lists successfully before detaching") {
            !pane.loading && pane.items.map(\.name) == ["Complete.txt"]
        }
        pane.volumeDidUnmount(share)
        try Data().write(to: stall)
        pane.volumeDidMount(share)
        try await waitUntil("the remounted share keeps streaming rows past the first deadline") {
            pane.loading && pane.items.contains { $0.name == "Five.txt" }
        }
        try await waitUntil("the stalled listing finishes with an error") { !pane.loading }
        XCTAssertEqual(pane.listingError, "Incomplete listing: The folder listing stopped responding.")
        XCTAssertEqual(pane.items.map(\.rawName),
                       ["Five.txt", "Four.txt", "One.txt", "Three.txt", "Two.txt"].map { Data($0.utf8) } +
                       [Data("Two.txt".utf8) + Data([0x80]), Data("Two.txt".utf8) + Data([0xff])])
        XCTAssertNil(pane.listedDirectoryURL(for: Data(folder.utf8)))
        XCTAssertEqual(pane.navigation.path, folder)
        XCTAssertTrue(pane.navigation.canGoBack)

        try files.removeItem(at: stall)
        pane.reload()
        try await waitUntil("retry replaces the partial listing") {
            !pane.loading && pane.items.map(\.name) == ["Complete.txt"]
        }
        XCTAssertNil(pane.listingError)
    }

    @MainActor
    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
