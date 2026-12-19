import XCTest
import PaneNavigation

final class PaneNavigationTests: XCTestCase {
    func testIndependentHistoryAndForwardBranch() {
        var left = PaneNavigation(path: "/one")
        var right = PaneNavigation(path: "/other")
        left.open("/two")
        left.open("/three")
        left.back()
        XCTAssertEqual(left.path, "/two")
        XCTAssertEqual(right.path, "/other")
        left.open("/four")
        left.forward()
        XCTAssertEqual(left.path, "/four")
        right.open("/another")
        right.back()
        XCTAssertEqual(right.path, "/other")
    }
}
