import XCTest
@testable import MacShellSpike

final class RecoveryFolderChoiceTests: XCTestCase {
    @MainActor
    func testChooserUsesOnlyTheReadyPanePathWithoutCheckingDisk() async throws {
        let volume = FileManager.default.temporaryDirectory
            .appendingPathComponent("PairFinder Picker \(UUID())", isDirectory: true)
        let path = Data((volume.path + "/Cafe\u{301} 100% #").utf8)
        // A successful empty listing lets the test exercise the picker without creating a folder.
        let pane = PaneModel(path: path, listingExecutable: "/usr/bin/true")
        defer { pane.stop() }

        XCTAssertNil(pane.listedDirectoryURL(for: path))
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while pane.loading && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let start = try XCTUnwrap(pane.listedDirectoryURL(for: path))
        XCTAssertTrue(start.hasDirectoryPath)
        XCTAssertEqual(FinderTransfer.path(for: start), path)

        pane.volumeDidUnmount(volume)
        XCTAssertNotNil(pane.listingError)
        XCTAssertNil(pane.listedDirectoryURL(for: path))
    }

    func testRememberedRecoveryFolderSurvivesReopeningPreferences() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory
            .appendingPathComponent("pairfinder-recovery-\(UUID())", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try files.removeItem(at: folder) }

        // macOS treats an absolute suite name as a plist path without its extension.
        let suite = folder.appendingPathComponent("preferences").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

        let choice = try XCTUnwrap(RecoveryFolderChoice(path: Data(folder.path.utf8)))
        choice.remember(in: defaults)
        XCTAssertTrue(defaults.synchronize())
        XCTAssertTrue(files.fileExists(atPath: suite + ".plist"))

        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(RecoveryFolderChoice.remembered(in: reopened)?.path, Data(folder.path.utf8))
    }
}
