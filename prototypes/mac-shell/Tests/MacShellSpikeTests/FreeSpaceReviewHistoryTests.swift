import Foundation
import PaneNavigation
import XCTest
@testable import MacShellSpike

final class FreeSpaceReviewHistoryTests: XCTestCase {
    func testEachVolumeKeepsItsReviewAndDismissalAcrossRelaunch() throws {
        let startupReview = try approvedFixture("Downloads")
        let archiveReview = try approvedFixture("Archive")

        var history = FreeSpaceReviewHistory(stored: Data(), legacyDismissal: "")
        history.record(startupReview, on: "startup")
        history.record(archiveReview, on: "archive")
        XCTAssertEqual(history.suggestion(on: "startup"), startupReview)
        XCTAssertEqual(history.suggestion(on: "archive"), archiveReview)

        history.dismiss(startupReview, on: "startup")
        history.dismiss(archiveReview, on: "archive")
        var relaunched = FreeSpaceReviewHistory(stored: try JSONEncoder().encode(history), legacyDismissal: "")
        XCTAssertNil(relaunched.suggestion(on: "startup"))
        XCTAssertNil(relaunched.suggestion(on: "archive"))

        let otherReview = try approvedFixture("Other")
        relaunched.record(otherReview, on: "archive")
        XCTAssertEqual(relaunched.suggestion(on: "archive"), otherReview)
        XCTAssertNil(relaunched.suggestion(on: "startup"))
    }

    func testExistingReviewAndDismissalSurviveTheHistoryFormatChange() throws {
        let legacy = try approvedFixture("Downloads")
        let stored = try JSONEncoder().encode(legacy)
        let existing = FreeSpaceReviewHistory(stored: stored, legacyDismissal: "")
        XCTAssertEqual(existing.suggestion(on: "startup"), legacy)

        var dismissed = FreeSpaceReviewHistory(stored: stored, legacyDismissal: legacy.path)
        let archive = try approvedFixture("Archive")
        dismissed.record(archive, on: "archive")
        let relaunched = FreeSpaceReviewHistory(stored: try JSONEncoder().encode(dismissed), legacyDismissal: "")
        XCTAssertNil(relaunched.suggestion(on: "startup"))
        XCTAssertEqual(relaunched.suggestion(on: "archive"), archive)
    }

    func testDismissalAppliesOnlyToTheReviewedFolderIdentityAndVolume() throws {
        let original = try approvedFixture("Downloads")
        var history = FreeSpaceReviewHistory(stored: Data(), legacyDismissal: "")
        history.record(original, on: "startup")
        history.record(original, on: "archive")
        history.dismiss(original, on: "startup")
        let relaunched = FreeSpaceReviewHistory(stored: try JSONEncoder().encode(history), legacyDismissal: "")
        XCTAssertNil(relaunched.suggestion(on: "startup"))
        XCTAssertEqual(relaunched.suggestion(on: "archive"), original)

        let folder = URL(fileURLWithPath: original.path, isDirectory: true)
        let files = FileManager.default
        try files.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent("Previous"))
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        let replacement = try TagCollectionSource.approve(folder)
        history.record(replacement, on: "startup")
        XCTAssertEqual(history.suggestion(on: "startup"), replacement)
    }

    private func approvedFixture(_ name: String) throws -> TagCollectionSource {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-space-review-\(UUID())")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        addTeardownBlock { try files.removeItem(at: fixture) }
        let folder = fixture.appendingPathComponent(name, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        return try TagCollectionSource.approve(folder)
    }
}
