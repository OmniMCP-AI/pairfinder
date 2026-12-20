import XCTest
@testable import MacShellSpike

final class ComparisonRequestTests: XCTestCase {
    @MainActor
    func testCompareKeepsTheFolderPathsAndFilePairFromTheToolbarAction() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-compare-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        case "$1" in
            /Drafts) printf 'f/Drafts/Original.ODT\\0' ;;
            /Reviews) printf 'f/Reviews/Edited.docx\\0' ;;
        esac
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let left = PaneModel(path: Data("/Drafts".utf8), listingExecutable: adapter.path)
        let right = PaneModel(path: Data("/Reviews".utf8), listingExecutable: adapter.path)
        defer { left.stop(); right.stop() }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while (left.loading || right.loading), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        left.selection = [try XCTUnwrap(left.items.first?.id)]
        right.selection = [try XCTUnwrap(right.items.first?.id)]
        let request = ComparisonRequest(left: left, right: right)

        left.open("/Another Folder")
        right.selection = []
        let pair = try XCTUnwrap(request.selectedPair)
        let diff = TextDiffRequest.selectedPair(left: pair.left, right: pair.right)

        XCTAssertEqual(request.leftPath, Data("/Drafts".utf8))
        XCTAssertEqual(request.rightPath, Data("/Reviews".utf8))
        XCTAssertEqual(diff.bodyText?.title, "Document Body Text Diff")
        guard case let .documentFiles(leftPath, rightPath, _) = diff.source else {
            return XCTFail("Expected the selected files to open the document body viewer")
        }
        XCTAssertEqual(leftPath, Data("/Drafts/Original.ODT".utf8))
        XCTAssertEqual(rightPath, Data("/Reviews/Edited.docx".utf8))

        let nextRequest = ComparisonRequest(left: left, right: right)
        XCTAssertEqual(nextRequest.leftPath, Data("/Another Folder".utf8))
        XCTAssertNil(nextRequest.selectedPair)
    }
}
