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
    func testOnlyMatchingChildFoldersReceiveByteDeltas() async throws {
        try withDefaults { defaults in
            let history = DiskUsageHistory(defaults: defaults)
            let date = Date(timeIntervalSince1970: 100)
            let later = date.addingTimeInterval(10)
            let volume = [1, 2, 3, 4]
            let before = try summary(volume: volume, subtrees: [
                subtree("changed", inode: 10, logical: 13, allocated: 4096),
                subtree("unchanged", inode: 11, logical: 200),
                subtree("missing", inode: 12, logical: 17),
                subtree("replaced", inode: 13, logical: 23),
                subtree("linked", inode: 14, logical: 29, linked: true),
            ])
            let after = try summary(volume: volume, subtrees: [
                subtree("changed", inode: 10, logical: 41, allocated: 8192),
                subtree("unchanged", inode: 11, logical: 200),
                subtree("added", inode: 15, logical: 50),
                subtree("replaced", inode: 16, logical: 40),
                subtree("linked", inode: 14, logical: 90),
            ])
            XCTAssertEqual(history.observe(before, remember: true, startedAt: date,
                                           revision: history.revision, at: date), .baselineSaved)
            let reopened = DiskUsageHistory(defaults: defaults)
            guard case .change(let change) = reopened.observe(after, remember: false,
                                                               startedAt: later, revision: reopened.revision) else {
                return XCTFail("Expected the two complete scans to compare.")
            }
            let rows = try XCTUnwrap(change.subtrees)
            XCTAssertEqual(rows.map(\.name), ["added", "changed", "linked", "missing", "replaced"].map { Data($0.utf8) })
            XCTAssertEqual(rows.map(\.result), [
                .unavailable(.absentBefore),
                .change(logical: .increased(28), allocated: .increased(4096)),
                .unavailable(.hardLinks),
                .unavailable(.absentNow),
                .unavailable(.replaced),
            ])
            let anotherVolume = try summary(volume: [5, 6, 7, 8], subtrees: [])
            XCTAssertNil(reopened.observe(anotherVolume, remember: false,
                                          startedAt: later, revision: reopened.revision))
        }
    }

    @MainActor
    func testOlderBaselinesStillCompareTotalsWithoutSubtreeAttribution() async throws {
        try withDefaults { defaults in
            let history = DiskUsageHistory(defaults: defaults)
            let date = Date(timeIntervalSince1970: 100)
            XCTAssertEqual(history.observe(try summary(logical: 25), remember: true, startedAt: date,
                                           revision: history.revision, at: date), .baselineSaved)
            let latest = try summary(logical: 50, volume: [1, 2, 3, 4], subtrees: [])
            let reopened = DiskUsageHistory(defaults: defaults)
            XCTAssertEqual(reopened.observe(latest, remember: true, startedAt: date.addingTimeInterval(1),
                                            revision: reopened.revision),
                           .change(.init(previousDate: date, logical: .increased(25), allocated: .unchanged)))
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

    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        try body(MemoryDefaults())
    }

    private func summary(status: String = "complete", logical: UInt64 = 100, allocated: UInt64 = 80,
                         gaps: Int = 0, device: Int = 1, inode: Int? = 2, birth: Int = 3,
                         volume: [Int]? = nil, subtrees: [[String: Any]]? = nil) throws -> DiskUsageSummary {
        var payload: [String: Any] = ["status": status, "totals": [
            "logical_bytes": logical, "allocated_bytes": allocated, "files": 1, "entries": 1, "gaps": gaps,
        ]]
        if let inode {
            var root: [String: Any] = ["device": device, "inode": inode, "birth_seconds": birth, "birth_nanoseconds": 4]
            root["volume"] = volume
            payload["local_root"] = root
        }
        payload["subtrees"] = subtrees
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(DiskUsageSummary.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    private func subtree(_ name: String, inode: Int, logical: Int, allocated: Int = 0,
                         linked: Bool = false) -> [String: Any] {
        ["name": Array(name.utf8), "logical": logical, "allocated": allocated, "has_hard_links": linked,
         "identity": ["device": 1, "inode": inode, "birth_seconds": 3, "birth_nanoseconds": 4]]
    }
}

private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    override func data(forKey defaultName: String) -> Data? {
        values[defaultName] as? Data
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        values[defaultName] = value
    }

    override func removeObject(forKey defaultName: String) {
        values.removeValue(forKey: defaultName)
    }
}
