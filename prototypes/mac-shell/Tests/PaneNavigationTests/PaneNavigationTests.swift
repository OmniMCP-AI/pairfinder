import XCTest
import PaneNavigation

final class PaneNavigationTests: XCTestCase {
    func testUnmountedPathIncludesItsRootAndChildrenWithoutMatchingSiblingVolumes() {
        let unmounted = MountedVolumePath("/Volumes/Team Share/")
        XCTAssertTrue(unmounted.contains(Data("/Volumes/Team Share".utf8)))
        XCTAssertTrue(unmounted.contains(Data("/Volumes/Team Share/Projects/Draft.pdf".utf8)))
        XCTAssertFalse(unmounted.contains(Data("/Volumes/Team Share Archive/Draft.pdf".utf8)))
    }

    func testWorkerCanStartAHelperWithoutInheritingTheEnvironment() {
        let worker = ListingWorker()
        let completed = expectation(description: "Helper exited")
        worker.submit(executable: "/usr/bin/env", arguments: [], inheritEnvironment: false) { result in
            XCTAssertEqual(try? result.get(), Data())
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
    }

    func testCancelledWorkerDoesNotDeliverStaleResults() throws {
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data("current\n".utf8))
        let worker = ListingWorker()
        defer { worker.cancel() }
        let completed = expectation(description: "Replacement helper exited")
        worker.submit(executable: "/bin/sleep", path: "2", onStart: {
            worker.cancel()
            worker.submit(executable: "/bin/cat", arguments: [], input: input, inheritEnvironment: false,
                          onStart: { try? input.fileHandleForWriting.close() }) { result in
                XCTAssertEqual(try? result.get(), Data("current\n".utf8))
                completed.fulfill()
            }
        }) { _ in
            XCTFail("The cancelled helper delivered a stale result")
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
