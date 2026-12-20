import Foundation
import PaneNavigation
import XCTest

final class DiskUsageHistoryTests: XCTestCase {
    @MainActor
    func testOnlyAnExplicitRememberCreatesABaselineAcrossWindowLifetimes() async throws {
        try withDefaults { defaults in
            let history = DiskUsageHistory(defaults: defaults)
            let first = try summary(logical: 100, allocated: 80)
            let later = try summary(logical: 150, allocated: 60)
            let date = Date(timeIntervalSince1970: 100)
            XCTAssertNil(history.observe(first, remember: false, startedAt: date, revision: history.revision))
            XCTAssertFalse(history.hasHistory)
            XCTAssertEqual(history.observe(first, remember: true, startedAt: date,
                                           revision: history.revision, at: date), .baselineSaved)

            let reopened = DiskUsageHistory(defaults: defaults)
            let laterDate = date.addingTimeInterval(10)
            let expected = DiskUsageHistory.Observation.change(.init(previousDate: date,
                logical: .increased(50), allocated: .decreased(20)))
            XCTAssertEqual(reopened.observe(later, remember: false, startedAt: laterDate,
                                           revision: reopened.revision, at: laterDate), expected)
            XCTAssertEqual(reopened.observe(later, remember: true, startedAt: laterDate,
                                           revision: reopened.revision, at: laterDate), expected)
            XCTAssertEqual(reopened.observe(later, remember: false, startedAt: laterDate.addingTimeInterval(1),
                                           revision: reopened.revision),
                           .change(.init(previousDate: laterDate, logical: .unchanged, allocated: .unchanged)))
        }
    }

    @MainActor
    func testIncompleteAndDifferentRootsNeverReplaceAnEligibleSample() async throws {
        try withDefaults { defaults in
            let history = DiskUsageHistory(defaults: defaults)
            let date = Date(timeIntervalSince1970: 100)
            _ = history.observe(try summary(), remember: true, startedAt: date, revision: history.revision, at: date)
            let later = date.addingTimeInterval(1)
            for sample in [try summary(status: "partial"), try summary(status: "cancelled"),
                           try summary(gaps: 1), try summary(inode: nil)] {
                XCTAssertNil(history.observe(sample, remember: true, startedAt: later, revision: history.revision))
            }
            for otherRoot in [try summary(inode: 3), try summary(device: 9), try summary(birth: 10)] {
                XCTAssertNil(history.observe(otherRoot, remember: false, startedAt: later, revision: history.revision))
            }
            XCTAssertEqual(history.observe(try summary(), remember: false, startedAt: later, revision: history.revision),
                           .change(.init(previousDate: date, logical: .unchanged, allocated: .unchanged)))
        }
    }

    @MainActor
    func testAnOverlappingCaptureKeepsTheBaselineAlreadySavedByAnotherWindow() async throws {
        try withDefaults { defaults in
            let history = DiskUsageHistory(defaults: defaults)
            let oldScanStarted = Date(timeIntervalSince1970: 100)
            let newScanStarted = oldScanStarted.addingTimeInterval(5)
            let newScanCompleted = newScanStarted.addingTimeInterval(5)
            let oldScanCompleted = newScanCompleted.addingTimeInterval(5)
            let earlier = try summary(logical: 200, allocated: 150)
            let recent = try summary(logical: 300, allocated: 250)
            let revision = history.revision

            XCTAssertEqual(history.observe(recent, remember: true, startedAt: newScanStarted,
                                           revision: revision, at: newScanCompleted), .baselineSaved)
            XCTAssertEqual(history.observe(earlier, remember: true, startedAt: oldScanStarted,
                                           revision: revision, at: oldScanCompleted), .overlappingBaselineKept)
            XCTAssertNil(history.observe(earlier, remember: false, startedAt: oldScanStarted,
                                         revision: revision, at: oldScanCompleted))

            let reopened = DiskUsageHistory(defaults: defaults)
            XCTAssertEqual(reopened.observe(recent, remember: false,
                                            startedAt: oldScanCompleted.addingTimeInterval(1),
                                            revision: reopened.revision),
                           .change(.init(previousDate: newScanCompleted, logical: .unchanged, allocated: .unchanged)))
        }
    }

    @MainActor
    func testClearingHistoryRejectsScansAlreadyInFlight() async throws {
        try withDefaults { defaults in
            let history = DiskUsageHistory(defaults: defaults)
            let sample = try summary()
            let date = Date(timeIntervalSince1970: 100)
            let previousRevision = history.revision
            _ = history.observe(sample, remember: true, startedAt: date, revision: previousRevision, at: date)
            history.clear()
            XCTAssertNil(history.observe(sample, remember: true, startedAt: date, revision: previousRevision))

            let emptyRevision = history.revision
            history.clear()
            XCTAssertNil(history.observe(sample, remember: true, startedAt: date, revision: emptyRevision))
            XCTAssertFalse(DiskUsageHistory(defaults: defaults).hasHistory)
        }
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "PairFinder.DiskUsageHistoryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            // macOS can retain an empty plist after clearing a test-only suite.
            _ = defaults.synchronize()
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suite).plist")
            do {
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileNoSuchFile {
                // The preferences service already removed it.
            } catch {
                XCTFail("Could not remove temporary test preferences at \(file.path): \(error)")
            }
        }
        try body(defaults)
    }

    private func summary(status: String = "complete", logical: UInt64 = 100, allocated: UInt64 = 80,
                         gaps: Int = 0, device: Int = 1, inode: Int? = 2, birth: Int = 3) throws -> DiskUsageSummary {
        var payload: [String: Any] = ["status": status, "totals": [
            "logical_bytes": logical, "allocated_bytes": allocated, "files": 1, "entries": 1, "gaps": gaps,
        ]]
        if let inode {
            payload["local_root"] = ["device": device, "inode": inode, "birth_seconds": birth, "birth_nanoseconds": 4]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(DiskUsageSummary.self, from: JSONSerialization.data(withJSONObject: payload))
    }
}
