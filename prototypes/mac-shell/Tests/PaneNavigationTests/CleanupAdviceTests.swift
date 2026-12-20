import PaneNavigation
import XCTest

final class CleanupAdviceTests: XCTestCase {
    func testEqualSizePhotoAndReplaceableDownloadGetDifferentAdvice() {
        let advice = CleanupAdvice(items: [
            .init(path: ["IMG_1234.jpg"], bytes: 800, role: .init(filename: "IMG_1234.jpg", inDownloads: true), choice: nil),
            .init(path: ["Installer.dmg"], bytes: 800, role: .init(filename: "Installer.dmg", inDownloads: true), choice: nil),
        ], groups: [])

        XCTAssertEqual(advice.recommendations.map(\.kind), [.keep, .archive])
        XCTAssertEqual(advice.candidateBytes, 800)
    }

    func testVerifiedCopiesLeaveAKeeperAndChoicesOverrideCandidates() {
        let advice = CleanupAdvice(items: [
            .init(path: ["first.jpg"], bytes: 800, role: .photograph, choice: nil),
            .init(path: ["protected.jpg"], bytes: 800, role: .photograph, choice: .keep),
            .init(path: ["dismissed.pkg"], bytes: 800, role: .replaceableDownload, choice: .dismiss),
            .init(path: ["possible.pkg"], bytes: 800, role: .ordinary, choice: nil),
        ], groups: [.init(fileBytes: 800, paths: ["first.jpg", "protected.jpg"])])

        XCTAssertEqual(advice.recommendations.map(\.kind), [.review, .keep, .review])
        XCTAssertEqual(advice.candidateBytes, 800)
        XCTAssertEqual(advice.candidateBytes(for: [Data("possible.pkg".utf8)]), 0)
    }

    func testComparisonUsesActualCountersAndDistinguishesRecovery() {
        let before = CleanupSpaceComparison.Reading(volume: "A", capacity: 1_000, free: 100)
        let after = CleanupSpaceComparison.Reading(volume: "A", capacity: 1_000, free: 160)
        let remounted = CleanupSpaceComparison.Reading(volume: "B", capacity: 1_000, free: 160)
        let resized = CleanupSpaceComparison.Reading(volume: "A", capacity: 2_000, free: 160)
        XCTAssertNil(CleanupSpaceComparison(estimate: 80, before: before, after: remounted, sameVolumeRecovery: false))
        XCTAssertNil(CleanupSpaceComparison(estimate: 80, before: before, after: resized, sameVolumeRecovery: false))
        let result = CleanupSpaceComparison(estimate: 80, before: before, after: after, sameVolumeRecovery: true)
        XCTAssertEqual(result?.estimate, 80)
        XCTAssertEqual(result?.before.free, 100)
        XCTAssertEqual(result?.after.free, 160)
        XCTAssertEqual(result?.measured, .more(60))
        XCTAssertEqual(result?.retainedInRecovery, true)
    }
}
