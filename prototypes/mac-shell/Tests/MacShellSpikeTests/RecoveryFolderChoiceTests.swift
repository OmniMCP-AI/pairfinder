import XCTest
@testable import MacShellSpike

final class RecoveryFolderChoiceTests: XCTestCase {
    func testChooserStartsInTheInvokingFolderWhileItExists() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PairFinder Picker \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let path = Data(folder.path.utf8)
        let start = try XCTUnwrap(RecoverySheet.startingDirectoryURL(for: path))
        XCTAssertEqual(FinderTransfer.path(for: start), path)

        try FileManager.default.removeItem(at: folder)
        XCTAssertNil(RecoverySheet.startingDirectoryURL(for: path))
    }

    func testRememberedRecoveryFolderSurvivesReopeningPreferences() throws {
        let name = "pairfinder-recovery-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: folder)
            defaults.removePersistentDomain(forName: name)
        }

        let choice = try XCTUnwrap(RecoveryFolderChoice(path: Data(folder.path.utf8)))
        choice.remember(in: defaults)

        let reopened = try XCTUnwrap(UserDefaults(suiteName: name))
        XCTAssertEqual(RecoveryFolderChoice.remembered(in: reopened)?.path, Data(folder.path.utf8))
    }
}
