import XCTest
import PaneNavigation

final class PaneNavigationTests: XCTestCase {
    func testWorkerCanStartAHelperWithoutInheritingTheEnvironment() {
        let worker = ListingWorker()
        let completed = expectation(description: "Helper exited")
        worker.submit(executable: "/usr/bin/env", arguments: [], inheritEnvironment: false) { result in
            XCTAssertEqual(try? result.get(), Data())
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
    }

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
