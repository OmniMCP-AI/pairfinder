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

    func testConfirmedReplacementMakesAnOtherwiseUnknownFileACandidate() throws {
        let replacement = try JSONDecoder().decode(CleanupAdvice.Choice.self, from: Data("\"replaceable\"".utf8))
        let advice = CleanupAdvice(items: [
            .init(path: ["IMG_1234.jpg"], bytes: 800, role: .photograph, choice: nil),
            .init(path: ["Download.zip"], bytes: 800, role: .ordinary, choice: replacement),
            .init(path: ["Source.pdf"], bytes: 800, role: .preservedOriginal, choice: replacement),
        ], groups: [])

        XCTAssertEqual(advice.recommendations.map(\.kind), [.keep, .archive, .keep])
        XCTAssertEqual(advice.recommendations[1].reason,
                       "You marked this file as replaceable. Check that the available copy includes the version you need.")
        XCTAssertEqual(advice.candidateBytes, 800)
    }

    func testVerifiedDuplicatesRetainTheCopyWithoutAReplacementSource() {
        let advice = CleanupAdvice(items: [
            .init(path: ["a-download.zip"], bytes: 800, role: .ordinary, choice: .replaceable),
            .init(path: ["project", "download.zip"], bytes: 800, role: .ordinary, choice: nil),
        ], groups: [.init(fileBytes: 800, paths: ["a-download.zip", "project/download.zip"])])

        XCTAssertEqual(advice.recommendations.map(\.kind), [.review, .keep])
        XCTAssertEqual(advice.recommendations.map(\.candidateBytes), [800, 0])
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
