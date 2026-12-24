import Foundation
import PaneNavigation
import XCTest

final class ScheduledPairReviewTests: XCTestCase {
    func testExplicitAuthorizationRechecksExactlyTheSavedPairOnTheClock() throws {
        let pair = try pair()
        let now = Date(timeIntervalSince1970: 1000)
        var schedule = ScheduledPairReview()
        XCTAssertNil(schedule.start(at: now, savedPairs: [pair], isStopped: false))

        try schedule.authorize(pair, at: now)
        XCTAssertNil(schedule.start(at: now, savedPairs: [pair], isStopped: true))
        let request = try XCTUnwrap(schedule.start(at: now, savedPairs: [pair], isStopped: false))
        XCTAssertEqual(request.arguments, [
            Data("--recheck-pair".utf8), try XCTUnwrap(pair.scope),
            Data("--tolerance-seconds".utf8), Data("2".utf8), Data("--recursive".utf8),
            Data("--verify-contents".utf8), Data("--exclude".utf8), Data("skip".utf8),
            Data("--scheduled-preview".utf8)
        ])
        let output = Data(#"{"complete":true,"entries":[{"path":"new","status":"Only on right","copy":{"direction":"right_to_left","source":"/right/new","destination":"/left/new"}}],"errors":[]}"#.utf8)
        schedule.finish(request, result: .success(output), at: now, savedPairs: [pair], isStopped: false)
        XCTAssertEqual(schedule.preview?.entries.first?.copy?.source, "/right/new")
        XCTAssertEqual(schedule.preview?.entries.first?.copy?.destination, "/left/new")
        XCTAssertEqual(schedule.nextRun, now.addingTimeInterval(3600))
        XCTAssertNil(schedule.start(at: now.addingTimeInterval(10), savedPairs: [pair], isStopped: false))
        XCTAssertNotNil(schedule.start(at: now.addingTimeInterval(3600), savedPairs: [pair], isStopped: false))
    }

    func testDisconnectCancelsAnInFlightResultAndMountTriggersAFreshCheck() throws {
        let pair = try pair()
        let now = Date(timeIntervalSince1970: 1000)
        var schedule = ScheduledPairReview()
        try schedule.authorize(pair, at: now)
        let first = try XCTUnwrap(schedule.start(at: now, savedPairs: [pair], isStopped: false))

        XCTAssertFalse(schedule.volumeUnmounted("/unrelated", at: now))
        XCTAssertTrue(schedule.isChecking)
        XCTAssertTrue(schedule.volumeUnmounted("/right", at: now))
        XCTAssertFalse(schedule.isChecking)
        schedule.finish(first, result: .success(emptyPreview), at: now, savedPairs: [pair], isStopped: false)
        XCTAssertNil(schedule.preview)
        XCTAssertEqual(schedule.message, "A saved folder’s volume disconnected.")
        XCTAssertNil(schedule.start(at: now, savedPairs: [pair], isStopped: false))

        let returned = now.addingTimeInterval(10)
        schedule.volumeMounted("/right", at: returned)
        let fresh = try XCTUnwrap(schedule.start(at: returned, savedPairs: [pair], isStopped: false))
        schedule.finish(fresh, result: .success(emptyPreview), at: returned, savedPairs: [pair], isStopped: false)
        XCTAssertEqual(schedule.checkedAt, returned)
        XCTAssertTrue(schedule.preview?.complete == true)
    }

    func testRecheckNowRefreshesTheReadOnlyPreviewBeforeTheNextHourlyRun() throws {
        let pair = try pair()
        let now = Date(timeIntervalSince1970: 1000)
        var schedule = ScheduledPairReview()
        try schedule.authorize(pair, at: now)
        let first = try XCTUnwrap(schedule.start(at: now, savedPairs: [pair], isStopped: false))
        schedule.finish(first, result: .success(emptyPreview), at: now, savedPairs: [pair], isStopped: false)

        let retry = now.addingTimeInterval(60)
        XCTAssertNil(schedule.start(at: retry, savedPairs: [pair], isStopped: false))
        XCTAssertNil(schedule.start(at: retry, savedPairs: [pair], isStopped: true, immediately: true))
        let fresh = try XCTUnwrap(schedule.start(at: retry, savedPairs: [pair], isStopped: false, immediately: true))
        XCTAssertEqual(fresh.arguments, first.arguments)
        XCTAssertNil(schedule.preview)
        XCTAssertNil(schedule.start(at: retry, savedPairs: [pair], isStopped: false, immediately: true))

        schedule.finish(fresh, result: .success(emptyPreview), at: retry, savedPairs: [pair], isStopped: false)
        XCTAssertEqual(schedule.checkedAt, retry)
        XCTAssertEqual(schedule.nextRun, retry.addingTimeInterval(3600))
        XCTAssertNil(schedule.start(at: retry, savedPairs: [], isStopped: false, immediately: true))
        XCTAssertNil(schedule.pair)
        XCTAssertNil(schedule.preview)
    }

    func testStaleGrantAndGlobalStopDiscardInFlightResults() throws {
        let pair = try pair()
        let now = Date(timeIntervalSince1970: 1000)
        var schedule = ScheduledPairReview()
        try schedule.authorize(pair, at: now)
        let stopped = try XCTUnwrap(schedule.start(at: now, savedPairs: [pair], isStopped: false))
        schedule.cancel()
        schedule.finish(stopped, result: .success(emptyPreview), at: now, savedPairs: [pair], isStopped: true)
        XCTAssertNil(schedule.preview)

        schedule.resume(at: now)
        let stale = try XCTUnwrap(schedule.start(at: now, savedPairs: [pair], isStopped: false))
        let edited = SavedComparisonPair(id: pair.id, left: pair.left, right: pair.right, direction: pair.direction,
                                         recursive: false, verifyContents: false, tolerance: pair.tolerance,
                                         exclusions: pair.exclusions, scope: pair.scope)
        schedule.finish(stale, result: .success(emptyPreview), at: now, savedPairs: [edited], isStopped: false)
        XCTAssertNil(schedule.preview)
        XCTAssertNil(schedule.pair)
        XCTAssertNil(schedule.start(at: now, savedPairs: [edited], isStopped: false))
    }

    func testMismatchedDirectionCannotBeAuthorized() throws {
        let pair = try pair()
        let mismatched = SavedComparisonPair(id: pair.id, left: pair.left, right: pair.right, direction: .leftToRight,
                                             recursive: pair.recursive, verifyContents: pair.verifyContents,
                                             tolerance: pair.tolerance, exclusions: pair.exclusions, scope: pair.scope)
        var schedule = ScheduledPairReview()
        XCTAssertThrowsError(try schedule.authorize(mismatched, at: Date()))
        XCTAssertNil(schedule.pair)
    }

    private let emptyPreview = Data(#"{"complete":true,"entries":[],"errors":[]}"#.utf8)

    private func pair() throws -> SavedComparisonPair {
        let left = Data("/left".utf8)
        let right = Data("/right".utf8)
        let scope = try JSONSerialization.data(withJSONObject: [
            "left": ["path": Array(left)], "right": ["path": Array(right)], "direction": "right_to_left"
        ])
        return SavedComparisonPair(id: UUID(), left: left, right: right, direction: .rightToLeft,
                                   recursive: true, verifyContents: true, tolerance: "2", exclusions: "skip", scope: scope)
    }
}
