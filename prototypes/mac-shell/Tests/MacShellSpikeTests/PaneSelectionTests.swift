import XCTest
@testable import MacShellSpike

final class PaneSelectionTests: XCTestCase {
    @MainActor
    func testNativeSelectionKeepsRawPathsAndRejectsStalePaneRows() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-selection-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }
        let replacement = fixture.appendingPathComponent("replacement")
        let adapter = fixture.appendingPathComponent("pairfinder-list")
        try """
        #!/bin/sh
        kind=f
        if [ -e '\(replacement.path)' ]; then kind=d; fi
        printf '%s%s/Match.\\377\\0f%s/Other.txt\\0f%s/Match.\\200\\0' "$kind" "$1" "$1" "$1"
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)

        let pane = PaneModel(path: Data("/Fixtures".utf8), listingExecutable: adapter.path)
        defer { pane.stop() }
        let initialFilter = "non-UTF-8"
        pane.filenameFilter = initialFilter
        try await waitForListing(pane)
        let firstPath = Data("/Fixtures/Match.".utf8) + Data([0x80])
        let secondPath = Data("/Fixtures/Match.".utf8) + Data([0xff])
        XCTAssertEqual(pane.visibleItems.map(\.id), [firstPath, secondPath])
        let first = try XCTUnwrap(pane.visibleItems.first)
        let second = try XCTUnwrap(pane.visibleItems.last)
        let generation = pane.generation

        XCTAssertTrue(pane.select([second, first], generation: generation, filenameFilter: initialFilter))
        XCTAssertEqual(pane.selectedItems.map(\.id), [firstPath, secondPath])
        XCTAssertNil(pane.selectedFile)
        XCTAssertTrue(pane.select([second], generation: generation, filenameFilter: initialFilter))
        XCTAssertEqual(pane.selectedFile?.id, secondPath)

        pane.filenameFilter = "Other"
        try await waitForListing(pane)
        XCTAssertEqual(pane.generation, generation)
        XCTAssertEqual(pane.visibleItems.map(\.name), ["Other.txt"])
        XCTAssertFalse(pane.select([second], generation: generation, filenameFilter: initialFilter))
        XCTAssertTrue(pane.selection.isEmpty)
        XCTAssertNil(pane.selectedItem)

        try Data().write(to: replacement)
        pane.reload()
        try await waitForListing(pane)
        XCTAssertFalse(pane.select([second], generation: generation, filenameFilter: pane.filenameFilter))
        XCTAssertTrue(pane.selection.isEmpty)
        XCTAssertNil(pane.selectedItem)

        pane.selection = [secondPath]
        XCTAssertEqual(pane.selectedItem?.id, secondPath)
        XCTAssertEqual(pane.selectedItem?.directory, true)
        XCTAssertNil(pane.selectedFile)
    }

    @MainActor
    private func waitForListing(_ pane: PaneModel) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while (pane.loading || pane.filteringItems), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(pane.loading)
        XCTAssertFalse(pane.filteringItems)
        XCTAssertNil(pane.listingError)
    }
}
