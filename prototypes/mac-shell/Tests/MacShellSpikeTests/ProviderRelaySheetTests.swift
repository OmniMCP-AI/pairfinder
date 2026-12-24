import AppKit
import PaneNavigation
import SwiftUI
import XCTest
@testable import MacShellSpike

final class ProviderRelaySheetTests: XCTestCase {
    private let request = ProviderRelayRequest(
        source: "/Volumes/Fixture SMB/Quarterly report.txt",
        destination: .init(remote: "fixture-account", folder: "Shared/Archive", folderID: "folder-fixture")
    )

    @MainActor
    func testDirectBrowseForwardsTheSelectedFolderID() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let browser = CloudBrowser()
        defer { browser.cancel() }

        browser.browse(remote: "fixture-account", folder: "Shared/Archive", relay: false, expectedID: "folder-fixture")
        try eventually("folder listing reply") { browser.activity == nil }

        XCTAssertEqual(fixture.arguments("list"), ["fixture-account", "Shared/Archive", "folder-fixture"])
        XCTAssertEqual(browser.listing?.entries.first?.name, "Report.txt")
        XCTAssertEqual(browser.listing?.folderID, "folder-fixture")
    }

    @MainActor
    func testDirectBrowseDiscardsAReplyForADifferentFolderID() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let browser = CloudBrowser()
        defer { browser.cancel() }

        browser.browse(remote: "fixture-account", folder: "Shared/Archive", relay: false, expectedID: "former-folder-id")
        try eventually("folder listing reply") { browser.activity == nil }

        XCTAssertNil(browser.listing)
        XCTAssertTrue(browser.message?.contains("couldn’t verify") == true)
    }

    @MainActor
    func testUpAndRefreshKeepTheReviewedParentIdentityInBothDriveBrowsers() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }

        for relay in [false, true] {
            let browser = CloudBrowser()
            defer { browser.cancel() }
            let command = relay ? "relay-list" : "list"
            let remote = "fixture-account"
            browser.browse(remote: remote, folder: "", relay: relay, expectedID: nil)
            try eventually("account root") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, ""])

            try openFolder("Records", in: browser)
            try openFolder("FY26", in: browser)
            browser.refresh(try XCTUnwrap(browser.listing))
            try eventually("refreshed child") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records/FY26", "fy26-id"])

            let child = try XCTUnwrap(browser.listing)
            browser.goUp(from: child)
            try eventually("reviewed parent") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records", "records-id"])
            let parent = try XCTUnwrap(browser.listing)
            XCTAssertEqual(parent.folderID ?? parent.destinationID, "records-id")
            XCTAssertNotEqual(parent.id, child.id)
            if relay {
                browser.saveDestination(child) { _ in XCTFail("A previous listing cannot authorize saving a destination") }
                XCTAssertNil(fixture.arguments("relay-destination"))
            } else {
                browser.openPreview(DriveSelection(listingID: child.id, entryID: "file-fixture"))
                XCTAssertNil(fixture.arguments("preview"))
            }
            XCTAssertNil(browser.activity)

            browser.refresh(parent)
            try eventually("refreshed parent") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records", "records-id"])
            browser.goUp(from: try XCTUnwrap(browser.listing))
            try eventually("account root again") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, ""])
            XCTAssertFalse(browser.canGoUp)
        }
    }

    @MainActor
    func testExplicitBrowseStartsANewTrailAndRemotesCannotReuseIt() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }

        for relay in [false, true] {
            let browser = CloudBrowser()
            defer { browser.cancel() }
            let command = relay ? "relay-list" : "list"
            let remote = "fixture-account"
            browser.browse(remote: remote, folder: "", relay: relay)
            try eventually("account root") { browser.activity == nil }
            try openFolder("Records", in: browser)

            browser.browse(remote: remote, folder: "Records", relay: relay)
            try eventually("typed starting folder") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records"])
            XCTAssertFalse(browser.canGoUp)
            try openFolder("FY26", in: browser)
            browser.goUp(from: try XCTUnwrap(browser.listing))
            try eventually("typed starting folder again") { browser.activity == nil }
            // The relay can verify a typed subfolder while the direct browser only has its path.
            XCTAssertEqual(fixture.arguments(command), [remote, "Records"] + (relay ? ["records-id"] : []))
            XCTAssertFalse(browser.canGoUp)

            try openFolder("FY26", in: browser)
            let old = try XCTUnwrap(browser.listing)
            browser.reset()
            XCTAssertNil(browser.listing)
            XCTAssertFalse(browser.canGoUp)
            browser.browse(remote: "other-account", folder: "Records/FY26", relay: relay)
            try eventually("new account") { browser.activity == nil }
            browser.goUp(from: old)
            XCTAssertNil(browser.activity)
            XCTAssertEqual(fixture.arguments(command), ["other-account", "Records/FY26"])
            XCTAssertFalse(browser.canGoUp)
        }
    }

    @MainActor
    func testFailedUpCanRetryThePinnedParentOrRecoverToItsAncestor() throws {
        for relay in [false, true] {
            let fixture = try DriveAdapterFixture()
            defer { fixture.cleanUp() }
            let browser = CloudBrowser()
            defer { browser.cancel() }
            let remote = "fixture-account"
            let command = relay ? "relay-list" : "list"
            browser.browse(remote: remote, folder: "", relay: relay)
            try eventually("account root") { browser.activity == nil }
            try openFolder("Records", in: browser)
            try openFolder("FY26", in: browser)
            try fixture.replaceFolder("Records")

            browser.goUp(from: try XCTUnwrap(browser.listing))
            try eventually("replaced parent refusal") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records", "records-id"])
            XCTAssertNil(browser.listing)
            XCTAssertTrue(browser.message?.contains("Browse") == true)
            XCTAssertTrue(browser.canGoUp, "The verified root should remain reachable after the parent fails")
            XCTAssertEqual(browser.recoveryLocation, "\(remote):Records")

            browser.retryFolder()
            XCTAssertNotNil(browser.activity)
            try eventually("retried parent refusal") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records", "records-id"])
            XCTAssertNil(browser.listing)

            browser.goUpFromFailedFolder()
            try eventually("recovered account root") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, ""])
            XCTAssertEqual(browser.listing?.folder, "")
            XCTAssertNil(browser.recoveryLocation)
            XCTAssertFalse(browser.canGoUp)
            try openFolder("Records", in: browser)
            XCTAssertEqual(fixture.arguments(command), [remote, "Records", "new-records-id"])
            XCTAssertEqual(browser.listing?.folder, "Records")
        }
    }

    @MainActor
    func testCancelledChildCanRetryTheSamePinnedFolder() throws {
        for relay in [false, true] {
            let fixture = try DriveAdapterFixture()
            defer { fixture.cleanUp() }
            let browser = CloudBrowser()
            defer { browser.cancel() }
            let remote = "fixture-account"
            let command = relay ? "relay-list" : "list"
            browser.browse(remote: remote, folder: "", relay: relay)
            try eventually("account root") { browser.activity == nil }
            try openFolder("Records", in: browser)
            let parent = try XCTUnwrap(browser.listing)
            let child = try XCTUnwrap(parent.entries.first { $0.name == "FY26" })
            let childArguments = [remote, "Records/FY26", "fy26-id"]
            try fixture.pauseListings()

            browser.openFolder(DriveSelection(listingID: parent.id, entryID: child.id))
            try eventually("blocked child request") { fixture.arguments(command) == childArguments }
            let cancelledPID = try XCTUnwrap(fixture.processID(command))
            XCTAssertNil(browser.recoveryLocation)
            browser.cancel()
            try eventually("cancelled adapter exit") { kill(cancelledPID, 0) != 0 }
            XCTAssertNil(browser.listing)
            XCTAssertEqual(browser.recoveryLocation, "\(remote):Records/FY26")
            XCTAssertTrue(browser.canGoUp)

            try fixture.release("listing")
            browser.retryFolder()
            try eventually("retried child") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), childArguments)
            XCTAssertEqual(browser.listing?.providerFolderID, "fy26-id")
            XCTAssertNil(browser.recoveryLocation)
            XCTAssertTrue(browser.canGoUp)
        }
    }

    @MainActor
    func testFailedChildCanGoUpToItsPinnedParentAndResetClearsRecovery() throws {
        for relay in [false, true] {
            let fixture = try DriveAdapterFixture()
            defer { fixture.cleanUp() }
            let browser = CloudBrowser()
            defer { browser.cancel() }
            let remote = "fixture-account"
            let command = relay ? "relay-list" : "list"
            browser.browse(remote: remote, folder: "", relay: relay)
            try eventually("account root") { browser.activity == nil }
            try openFolder("Records", in: browser)
            let parent = try XCTUnwrap(browser.listing)
            try fixture.replaceFolder("FY26")

            try openFolder("FY26", in: browser)
            XCTAssertEqual(fixture.arguments(command), [remote, "Records/FY26", "fy26-id"])
            XCTAssertNil(browser.listing)
            XCTAssertNil(browser.preview)
            XCTAssertEqual(browser.recoveryLocation, "\(remote):Records/FY26")
            XCTAssertTrue(browser.canGoUp)
            browser.goUpFromFailedFolder()
            try eventually("recovered pinned parent") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), [remote, "Records", "records-id"])
            XCTAssertEqual(browser.listing?.folder, "Records")
            XCTAssertNotEqual(browser.listing?.id, parent.id)

            try openFolder("FY26", in: browser)
            let child = try XCTUnwrap(browser.listing)
            XCTAssertEqual(child.providerFolderID, "new-fy26-id")
            try fixture.replaceFolder("FY26", replaced: false)
            browser.refresh(child)
            try eventually("refresh refusal") { browser.activity == nil }
            XCTAssertNil(browser.listing)
            XCTAssertEqual(browser.recoveryLocation, "\(remote):Records/FY26")
            browser.reset()
            XCTAssertNil(browser.recoveryLocation)
            XCTAssertFalse(browser.canGoUp)
            browser.retryFolder()
            browser.goUpFromFailedFolder()
            XCTAssertNil(browser.activity)
            XCTAssertEqual(fixture.arguments(command), [remote, "Records/FY26", "new-fy26-id"])

            browser.browse(remote: "other-account", folder: "", relay: relay)
            try eventually("new account") { browser.activity == nil }
            XCTAssertEqual(fixture.arguments(command), ["other-account", ""])
            XCTAssertFalse(browser.canGoUp)
        }
    }

    @MainActor
    func testDirectFileActionsForwardAKnownFolderID() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let browser = CloudBrowser()
        defer { browser.cancel() }
        let localFolder = try XCTUnwrap(DriveDownloadFolder(fixture.destination))
        let protected = ["/protected-recovery", "/protected-journal"]

        for (folder, folderID) in [("Shared/Archive", "folder-fixture"), ("Shared/Archive", nil), ("", nil)] {
            browser.browse(remote: "fixture-account", folder: folder, relay: false, expectedID: folderID)
            try eventually("folder listing reply") { browser.activity == nil }
            let listing = try XCTUnwrap(browser.listing)
            let entry = try XCTUnwrap(listing.entries.first)
            let selection = DriveSelection(listingID: listing.id, entryID: entry.id)
            let source = ["fixture-account", folder, "Report.txt", "file-fixture", DriveAdapterFixture.fileHash]

            browser.openPreview(selection)
            try eventually("preview reply") { browser.activity == nil }
            XCTAssertEqual(browser.preview?.reply.preview, "hello")
            XCTAssertEqual(fixture.arguments("preview"), source + (folderID.map { [$0] } ?? []))

            var published = false
            browser.download(selection, to: localFolder, protected: protected) { published = true }
            try eventually("download reply") { browser.activity == nil }
            XCTAssertTrue(published)
            let operation = folderID == nil ? "download-reviewed" : "download-reviewed-in-folder"
            let folderArgument = folderID.map { [$0] } ?? []
            XCTAssertEqual(fixture.arguments(operation),
                           source + [localFolder.url.path, localFolder.identity] + folderArgument + protected)
        }
    }

    @MainActor
    func testUnavailablePreviewKeepsTheDriveSelectionAndParent() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let browser = CloudBrowser()
        defer { browser.cancel() }
        browser.browse(remote: "fixture-account", folder: "", relay: false)
        try eventually("account root") { browser.activity == nil }
        try openFolder("Records", in: browser)
        try openFolder("FY26", in: browser)
        let listing = try XCTUnwrap(browser.listing)
        let selection = DriveSelection(listingID: listing.id, entryID: "file-fixture")

        browser.openPreview(selection)
        try eventually("previous preview") { browser.activity == nil }
        XCTAssertEqual(browser.preview?.reply.preview, "hello")

        try fixture.reply(to: "preview", with: #"{"error":"File cannot be previewed.","previewUnavailable":true}"#)
        browser.openPreview(selection)
        try eventually("file-level preview refusal") { browser.activity == nil }
        XCTAssertEqual(browser.message, "File cannot be previewed.")
        XCTAssertNil(browser.preview)
        XCTAssertEqual(browser.listing?.id, listing.id)
        let selectedEntry = try XCTUnwrap(browser.listing?.entry(for: selection))
        XCTAssertEqual(selectedEntry.name, "Report.txt")
        XCTAssertTrue(selectedEntry.canDownload)
        XCTAssertTrue(browser.canGoUp)

        var published = false
        let destination = try XCTUnwrap(DriveDownloadFolder(fixture.destination))
        browser.download(selection, to: destination, protected: []) { published = true }
        try eventually("download from retained selection") { browser.activity == nil }
        XCTAssertTrue(published)

        browser.goUp(from: listing)
        try eventually("reviewed parent") { browser.activity == nil }
        XCTAssertEqual(browser.listing?.folder, "Records")
        XCTAssertEqual(browser.listing?.folderID, "records-id")
    }

    @MainActor
    func testDriveInvalidatesTheListingForAStalePreviewOrDownloadError() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let browser = CloudBrowser()
        defer { browser.cancel() }
        let destination = try XCTUnwrap(DriveDownloadFolder(fixture.destination))
        try fixture.reply(to: "preview", with: #"{"error":"The selected file changed."}"#)
        try fixture.reply(to: "download-reviewed-in-folder", with: #"{"error":"Access changed.","previewUnavailable":true}"#)

        for (operation, message) in [("preview", "The selected file changed."), ("download", "Access changed.")] {
            browser.browse(remote: "fixture-account", folder: "", relay: false)
            try eventually("account root") { browser.activity == nil }
            try openFolder("Records", in: browser)
            let listing = try XCTUnwrap(browser.listing)
            let selection = DriveSelection(listingID: listing.id, entryID: "file-fixture")

            if operation == "preview" {
                browser.openPreview(selection)
            } else {
                browser.download(selection, to: destination, protected: []) { XCTFail("An error cannot publish a download") }
            }
            try eventually("\(operation) error") { browser.activity == nil }
            XCTAssertEqual(browser.message, message)
            XCTAssertNil(browser.listing)
            XCTAssertNil(browser.preview)
            XCTAssertFalse(browser.canGoUp)
        }
    }

    @MainActor
    func testHostedReviewRequiresApprovalAndLooksUpTheExactNameAfterCancellation() throws {
        let fixture = try DriveAdapterFixture(accountLabelJSON: #""first@example.invalid""#)
        defer { fixture.cleanUp() }
        var mounted = true
        let (pane, trackedRequest) = try trackedSource { mounted ? $0 : nil }
        defer { pane.stop() }

        let commonArguments = [
            "fixture-account", "Shared/Archive", "folder-fixture", "/Volumes/Fixture SMB/Quarterly report.txt",
            trackedRequest.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        ]
        let window = hostReview(trackedRequest)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("review controls") { self.buttons(in: host).count == 2 }
        XCTAssertEqual(fixture.arguments("relay-review"), commonArguments)
        XCTAssertNil(fixture.arguments("relay-upload"))
        XCTAssertFalse(window.isVisible)

        // The sheet orders Close before the confirmation action.
        try XCTUnwrap(buttons(in: host).last).performClick(nil)
        try eventually("upload start") {
            self.buttons(in: host).count == 1 && fixture.arguments("relay-upload") != nil
        }
        XCTAssertEqual(fixture.arguments("relay-upload"),
                       commonArguments + ["fixture-identity", "45", "--create-only", DriveAdapterFixture.accountIdentity])

        // Stop Upload is the only action while the adapter is running.
        try XCTUnwrap(buttons(in: host).first).performClick(nil)
        try eventually("adapter receiving Stop Upload") { fixture.exists("stopping") }
        let stoppingControls = buttons(in: host)
        XCTAssertEqual(stoppingControls.count, 1)
        XCTAssertFalse(try XCTUnwrap(stoppingControls.first).isEnabled)
        XCTAssertTrue(fixture.isRunning)
        XCTAssertNil(fixture.arguments("relay-check"))

        // Even if the adapter prints a success reply when it exits, a stopped upload
        // must offer the exact-name check. A verified upload offers only Close.
        try fixture.release("upload")
        try eventually("copy check after adapter exit") { self.buttons(in: host).count == 2 }
        XCTAssertFalse(fixture.isRunning)
        mounted = false
        pane.volumeDidUnmount(sourceMount)
        try XCTUnwrap(buttons(in: host).last).performClick(nil)
        try eventually("running exact-name check") {
            self.buttons(in: host).last?.isEnabled == false && fixture.arguments("relay-check") != nil
        }
        XCTAssertEqual(fixture.arguments("relay-check"), commonArguments + [DriveAdapterFixture.accountIdentity])
        try fixture.release("check")
        try eventually("copy check still available after one match") {
            let controls = self.buttons(in: host)
            return controls.count == 2 && controls.last?.isEnabled == true
        }
    }

    @MainActor
    func testHostedReviewOffersOnlyCloseAfterVerifiedUpload() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let window = hostReview()
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("review controls") { self.buttons(in: host).count == 2 }
        try XCTUnwrap(buttons(in: host).last).performClick(nil)
        try eventually("upload start") {
            self.buttons(in: host).count == 1 && fixture.arguments("relay-upload") != nil
        }
        let stop = try XCTUnwrap(buttons(in: host).first)

        try fixture.release("upload")
        try eventually("upload exit and dismissal of Stop Upload") {
            !fixture.isRunning && !self.buttons(in: host).contains { $0 === stop }
        }
        let finishedControls = buttons(in: host)
        XCTAssertEqual(finishedControls.count, 1, "A verified upload offers Close without a copy check")
        XCTAssertTrue(try XCTUnwrap(finishedControls.first).isEnabled)
        XCTAssertNil(fixture.arguments("relay-check"))
    }

    @MainActor
    func testHostedReviewRejectsAnOldAdapterBeforeOfferingApproval() throws {
        let fixture = try DriveAdapterFixture(createOnly: false)
        defer { fixture.cleanUp() }
        let window = hostReview()
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("adapter review request") { fixture.arguments("relay-review") != nil }
        XCTAssertEqual(buttons(in: host).count, 1)
        let pendingHeight = host.fittingSize.height
        try fixture.release("review")
        // Wait for the review response to change the sheet before inspecting its controls.
        try eventually("review response") { host.fittingSize.height != pendingHeight }
        XCTAssertEqual(buttons(in: host).count, 1, "An old review should offer only Close")
        XCTAssertNil(fixture.arguments("relay-upload"))
    }

    @MainActor
    func testHostedReviewRequiresAnAccountFingerprintBeforeOfferingApproval() throws {
        for accountIdentity in [nil, DriveAdapterFixture.accountIdentity.uppercased()] {
            let fixture = try DriveAdapterFixture(accountIdentity: accountIdentity, pauseReview: true)
            defer { fixture.cleanUp() }
            let window = hostReview()
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)

            try eventually("adapter review request") { fixture.arguments("relay-review") != nil }
            XCTAssertEqual(buttons(in: host).count, 1)
            let pendingHeight = host.fittingSize.height
            try fixture.release("review")
            try eventually("review response") { host.fittingSize.height != pendingHeight }
            XCTAssertEqual(buttons(in: host).count, 1, "A review without a valid account fingerprint should offer only Close")
            XCTAssertNil(fixture.arguments("relay-upload"))
        }
    }

    @MainActor
    func testReviewAdapterKeepsTheAccountLabelSeparateFromTheFingerprint() throws {
        let firstIdentity = DriveAdapterFixture.accountIdentity
        let secondIdentity = String(firstIdentity.reversed())
        let scenarios: [(String?, String, String?)] = [
            (#""first@example.invalid""#, firstIdentity, "first@example.invalid"),
            (#""second@example.invalid""#, secondIdentity, "second@example.invalid"),
            (nil, secondIdentity, nil),
            (#""Spoof\u202Eaccount""#, firstIdentity, nil),
            ("true", firstIdentity, nil)
        ]
        for (labelJSON, identity, expected) in scenarios {
            let fixture = try DriveAdapterFixture(accountIdentity: identity, accountLabelJSON: labelJSON)
            defer { fixture.cleanUp() }
            let browser = CloudBrowser()
            defer { browser.cancel() }
            var reviewed: CloudReply?

            browser.run(["relay-review"] + request.arguments, activity: "Checking…") { reviewed = $0 }
            try eventually("account review reply") { browser.activity == nil }
            let reply = try XCTUnwrap(reviewed)
            XCTAssertEqual(reply.accountIdentity, identity)
            XCTAssertEqual(reply.accountLabel?.text, expected)
            XCTAssertNil(fixture.arguments("relay-upload"))
        }
    }

    @MainActor
    func testHostedReviewDisplaysTheAccountLabelBeforeOfferingApproval() throws {
        func reviewHeight(labelJSON: String?) throws -> CGFloat {
            let fixture = try DriveAdapterFixture(accountLabelJSON: labelJSON)
            defer { fixture.cleanUp() }
            let window = hostReview()
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)

            try eventually("review controls") { self.buttons(in: host).count == 2 }
            XCTAssertNil(fixture.arguments("relay-upload"))
            XCTAssertFalse(window.isVisible)
            return host.fittingSize.height
        }

        let unavailableHeight = try reviewHeight(labelJSON: nil)
        let longLabel = String(repeating: "Fixture Account Holder ", count: 10)
        XCTAssertGreaterThan(try reviewHeight(labelJSON: "\"\(longLabel)\""), unavailableHeight,
                             "The hosted sheet should lay out the verified label instead of the one-line fallback")
    }

    @MainActor
    func testHostedReviewRejectsAReplacedSMBSourceBeforeStartingTheAdapter() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let replacement = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//other.test/Fixture SMB".utf8))
        var replaced = false
        var checkedReplacement = false
        let (pane, trackedRequest) = try trackedSource { original in
            guard replaced else { return original }
            checkedReplacement = true
            return replacement
        }
        defer { pane.stop() }

        // The cached volume has changed before macOS delivers an unmount notification.
        replaced = true
        let window = hostReview(trackedRequest)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try eventually("mount check or adapter review") {
            checkedReplacement || fixture.arguments("relay-review") != nil
        }
        XCTAssertTrue(checkedReplacement)
        XCTAssertNil(fixture.arguments("relay-review"))
        XCTAssertEqual(buttons(in: host).count, 1)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testHostedReviewInvalidatesApprovalWhenTheSMBShareDisconnectsAndReturns() throws {
        let fixture = try DriveAdapterFixture()
        defer { fixture.cleanUp() }
        let (pane, trackedRequest) = try trackedSource()
        defer { pane.stop() }
        let window = hostReview(trackedRequest)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("review controls") { self.buttons(in: host).count == 2 }
        XCTAssertNotNil(fixture.arguments("relay-review"))
        let controls = buttons(in: host)
        let close = try XCTUnwrap(controls.first)
        pane.volumeDidUnmount(sourceMount)
        pane.volumeDidMount(sourceMount)

        try XCTUnwrap(controls.last).performClick(nil)
        try eventually("stale review refusal or adapter launch") {
            let actions = self.buttons(in: host)
            return fixture.arguments("relay-upload") != nil || (actions.count == 1 && actions.first === close)
        }
        XCTAssertNil(fixture.arguments("relay-upload"))
        XCTAssertEqual(buttons(in: host).count, 1)
        XCTAssertFalse(window.isVisible)
    }

    private var sourceMount: URL {
        URL(fileURLWithPath: request.source, isDirectory: false).deletingLastPathComponent()
    }

    @MainActor
    private func trackedSource(cachedSource: @escaping (CachedMounts.Source) -> CachedMounts.Source? = { $0 })
        throws -> (PaneModel, ProviderRelayRequest) {
        let mount = sourceMount
        let mountedSource = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//nas.test/Fixture SMB".utf8))
        let pane = PaneModel(path: Data("/Volumes".utf8), listingExecutable: "/usr/bin/true", startsListing: false,
                             mountSource: { $0 == mount.path ? cachedSource(mountedSource) : nil })
        pane.openSMBMount(mount.path, address: try XCTUnwrap(SMBShareAddress("smb://nas.test/Fixture%20SMB")))
        let approval = try XCTUnwrap(try pane.fileOperationEndpoint().approval)
        return (pane, ProviderRelayRequest(source: request.source, destination: request.destination, sourceApproval: approval))
    }

    @MainActor
    private func hostReview(_ trackedRequest: ProviderRelayRequest? = nil) -> NSWindow {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ProviderRelaySheet(request: trackedRequest ?? request).buttonStyle(HostedButtonStyle()))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    @MainActor
    private func openFolder(_ name: String, in browser: CloudBrowser) throws {
        let listing = try XCTUnwrap(browser.listing)
        let entry = try XCTUnwrap(listing.entries.first { $0.name == name })
        browser.openFolder(DriveSelection(listingID: listing.id, entryID: entry.id))
        try eventually(name) { browser.activity == nil }
    }

    @MainActor
    private func eventually(_ description: String, _ condition: () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for \(description)", file: file, line: line)
    }

    @MainActor
    private func buttons(in host: NSView) -> [NSButton] {
        host.window?.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        return nativeButtons(in: host).sorted {
            $0.convert(.zero, to: host).x < $1.convert(.zero, to: host).x
        }
    }

    @MainActor
    private func nativeButtons(in view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { nativeButtons(in: $0) }
    }
}

// Use the real SwiftUI labels and actions through test-only AppKit controls.
// The host stays hidden, so no desktop events or accessibility permissions are needed.
struct HostedButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            HostedButton(action: configuration.trigger)
        }
    }
}

private struct HostedButton: NSViewRepresentable {
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.press))
        button.isTransparent = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = isEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var action: (() -> Void)?
        @objc func press() { action?() }
    }
}

private struct DriveAdapterFixture {
    static let accountIdentity = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    static let fileHash = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    private let directory: URL
    private let originalAdapter = ProcessInfo.processInfo.environment["PAIRFINDER_CLOUD"]
    var destination: URL { directory }

    init(createOnly: Bool = true, accountIdentity: String? = Self.accountIdentity, pauseReview: Bool = false,
         accountLabelJSON: String? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let adapter = directory.appendingPathComponent("pairfinder-cloud")
            try Self.script.write(to: adapter, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)
            if !createOnly { try Data().write(to: directory.appendingPathComponent("legacy-review")) }
            if pauseReview { try Data().write(to: directory.appendingPathComponent("pause-review")) }
            if let accountIdentity {
                try Data(accountIdentity.utf8).write(to: directory.appendingPathComponent("account-identity"))
            }
            if let accountLabelJSON {
                try Data(accountLabelJSON.utf8).write(to: directory.appendingPathComponent("account-label"))
            }
            setenv("PAIRFINDER_CLOUD", adapter.path, 1)
        } catch {
            cleanUp()
            throw error
        }
    }

    var pid: pid_t? { processID("relay-upload") }

    var isRunning: Bool { pid.map { kill($0, 0) == 0 } ?? false }

    func processID(_ command: String) -> pid_t? {
        let path = directory.appendingPathComponent("\(command).pid")
        return (try? String(contentsOf: path, encoding: .utf8)).flatMap(pid_t.init)
    }

    func arguments(_ command: String) -> [String]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(command)) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    func release(_ action: String) throws {
        try Data().write(to: directory.appendingPathComponent("release-\(action)"))
    }

    func reply(to command: String, with json: String) throws {
        try Data(json.utf8).write(to: directory.appendingPathComponent("\(command)-reply"))
    }

    func pauseListings() throws {
        try Data().write(to: directory.appendingPathComponent("pause-listing"))
    }

    func replaceFolder(_ name: String, replaced: Bool = true) throws {
        let marker = directory.appendingPathComponent("\(name)-replaced")
        if replaced {
            try Data().write(to: marker)
        } else {
            try FileManager.default.removeItem(at: marker)
        }
    }

    func cleanUp() {
        if let originalAdapter {
            setenv("PAIRFINDER_CLOUD", originalAdapter, 1)
        } else {
            unsetenv("PAIRFINDER_CLOUD")
        }
        do {
            try Data().write(to: directory.appendingPathComponent("abort"))
        } catch {
            XCTFail("Could not stop fixture adapters: \(error)")
        }
        let commands = ["list", "relay-list", "relay-destination", "preview", "download-reviewed", "download-reviewed-in-folder",
                        "relay-review", "relay-upload", "relay-check"]
        for pid in commands.compactMap(processID) {
            let deadline = Date().addingTimeInterval(15)
            while kill(pid, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertNotEqual(kill(pid, 0), 0, "Owned adapter PID \(pid) did not exit")
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            XCTFail("Could not remove \(directory.path): \(error)")
        }
    }

    private static let script = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use FindBin;
    use JSON::PP qw(decode_json encode_json);
    my $command = shift;
    sub record {
        my ($name, $contents) = @_;
        my $path = "$FindBin::Bin/$name";
        open(my $file, ">", "$path.tmp") or die $!;
        print $file $contents;
        close($file) or die $!;
        rename("$path.tmp", $path) or die $!;
    }
    sub wait_for_release {
        my ($action) = @_;
        alarm(15);
        record("$command.pid", $$);
        record($command, encode_json(\@ARGV));
        until (-e "$FindBin::Bin/release-$action") {
            exit if -e "$FindBin::Bin/abort";
            select(undef, undef, undef, 0.01);
        }
    }
    if ($command eq "list" || $command eq "relay-list") {
        if (-e "$FindBin::Bin/pause-listing") { wait_for_release("listing"); }
        else {
            record("$command.pid", $$);
            record($command, encode_json(\@ARGV));
        }
        my %reply = (remote => $ARGV[0], folder => $ARGV[1], entries => [
            {id => 'file-fixture', name => 'Report.txt', directory => JSON::PP::false, text => JSON::PP::true, size => 5,
             sha256 => '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824'}
        ]);
        my $recordsID = -e "$FindBin::Bin/Records-replaced" ? 'new-records-id' : 'records-id';
        my $fy26ID = -e "$FindBin::Bin/FY26-replaced" ? 'new-fy26-id' : 'fy26-id';
        if ($ARGV[1] eq '') {
            push @{$reply{entries}}, {id => $recordsID, name => 'Records', directory => JSON::PP::true, text => JSON::PP::false};
        } elsif ($ARGV[1] eq 'Records') {
            push @{$reply{entries}}, {id => $fy26ID, name => 'FY26', directory => JSON::PP::true, text => JSON::PP::false};
        }
        my %folderIDs = ('Records' => $recordsID, 'Records/FY26' => $fy26ID);
        my $id = $folderIDs{$ARGV[1]} // 'folder-fixture';
        $reply{folderID} = $id if $command eq 'list' && defined $ARGV[2];
        $reply{destinationID} = $id if $command eq 'relay-list' && $ARGV[1] ne '';
        print encode_json(\%reply);
    } elsif ($command eq "relay-destination") {
        record("$command.pid", $$);
        record($command, encode_json(\@ARGV));
        print encode_json({destinationID => $ARGV[2]});
    } elsif ($command eq "preview" || $command eq "download-reviewed" || $command eq "download-reviewed-in-folder") {
        record("$command.pid", $$);
        record($command, encode_json(\@ARGV));
        if (open(my $reply, "<", "$FindBin::Bin/$command-reply")) {
            print <$reply>;
            close($reply) or die $!;
        } elsif ($command eq "preview") { print '{"preview":"hello","truncated":false}'; }
        else { print encode_json({downloaded => "$ARGV[5]/Report.txt"}); }
    } elsif ($command eq "relay-review") {
        my $legacy = -e "$FindBin::Bin/legacy-review";
        if ($legacy || -e "$FindBin::Bin/pause-review") { wait_for_release("review"); }
        else { record($command, encode_json(\@ARGV)); }
        my %reply = (copyName => 'Quarterly report.txt', sourceIdentity => 'fixture-identity',
            size => 45, maxUpload => 268435456,
            createOnly => $legacy ? JSON::PP::false : JSON::PP::true);
        if (open(my $identity, "<", "$FindBin::Bin/account-identity")) {
            $reply{accountIdentity} = <$identity>;
            close($identity) or die $!;
        }
        if (open(my $label, "<", "$FindBin::Bin/account-label")) {
            $reply{accountLabel} = decode_json(<$label>);
            close($label) or die $!;
        }
        print encode_json(\%reply);
    } elsif ($command eq "relay-upload") {
        $SIG{TERM} = sub { record("stopping", "") };
        wait_for_release("upload");
        print '{"uploaded":"Quarterly report.txt"}';
    } elsif ($command eq "relay-check") {
        wait_for_release("check");
        print '{"copyName":"Quarterly report.txt","copyMatches":1}';
    } else {
        die "unexpected relay command: $command";
    }
    """#
}
