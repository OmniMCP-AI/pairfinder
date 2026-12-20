import Foundation
import PaneNavigation
import XCTest

final class PreviewWorkerTests: XCTestCase {
    func testLatestFileDetailsArriveWhilePreviousLookupIsBlocked() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let stalledPath = Data("stalled".utf8)
        let lookupStarted = DispatchSemaphore(value: 0)
        let releaseLookup = DispatchSemaphore(value: 0)
        let worker = PreviewWorker { path in
            if path == stalledPath {
                lookupStarted.signal()
                releaseLookup.wait()
                throw CocoaError(.fileReadUnknown)
            }
            return try PreviewDetails.inspect(rawPath: path)
        }
        defer {
            worker.cancel()
            releaseLookup.signal()
        }

        worker.submit(rawPath: stalledPath) { _ in XCTFail("An obsolete result was delivered") }
        guard lookupStarted.wait(timeout: .now() + 5) == .success else {
            return XCTFail("The first lookup did not start")
        }

        worker.cancel()
        let delivered = expectation(description: "Latest file details")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            XCTAssertEqual((try? result.get())?.name, file.lastPathComponent)
            XCTAssertEqual((try? result.get())?.size, 5)
            delivered.fulfill()
        }
        wait(for: [delivered], timeout: 5)
    }
}
