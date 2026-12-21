import XCTest
@testable import MacShellSpike

final class RecoveryFolderChoiceTests: XCTestCase {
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
