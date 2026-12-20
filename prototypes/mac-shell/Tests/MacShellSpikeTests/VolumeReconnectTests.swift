import Darwin
import XCTest
@testable import MacShellSpike

final class VolumeReconnectTests: XCTestCase {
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
