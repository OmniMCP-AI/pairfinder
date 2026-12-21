import PaneNavigation
import XCTest
@testable import MacShellSpike

final class SMBConnectRequestTests: XCTestCase {
    @MainActor
    func testMountOpensAfterRefreshButRefusesAChangedTarget() async throws {
        let original = "/Local"
        let share = "/Volumes/Team"
        let address = try XCTUnwrap(SMBShareAddress("smb://nas.example.test/Team"))
        let pane = PaneModel(path: Data(original.utf8), listingExecutable: "/usr/bin/true")
        defer { pane.stop() }

        let superseded = SMBConnectRequest(pane: .right, model: pane, reconnecting: nil)
        let pending = SMBConnectRequest(pane: .right, model: pane, reconnecting: nil)
        XCTAssertFalse(superseded.open(share, address: address, in: pane, currentRequestID: pending.id))

        pane.open("/Other")
        XCTAssertFalse(pending.open(share, address: address, in: pane, currentRequestID: pending.id))
        XCTAssertEqual(pane.navigation.path, "/Other")

        let previousTab = SMBConnectRequest(pane: .right, model: pane, reconnecting: nil)
        var tabs = pane.tabState
        tabs.newTab()
        pane.updateTabs(tabs)
        XCTAssertFalse(previousTab.open(share, address: address, in: pane, currentRequestID: previousTab.id))
        XCTAssertEqual(pane.navigation.path, "/Other")

        let refreshed = SMBConnectRequest(pane: .right, model: pane, reconnecting: nil)
        pane.reload()
        XCTAssertTrue(refreshed.open(share, address: address, in: pane, currentRequestID: refreshed.id))
        XCTAssertEqual(pane.navigation.path, share)
        XCTAssertEqual(pane.smbShare?.host, "nas.example.test")
    }
}
