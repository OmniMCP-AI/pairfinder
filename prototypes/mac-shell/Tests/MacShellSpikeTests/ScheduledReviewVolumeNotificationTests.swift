import AppKit
import Darwin
import PaneNavigation
import XCTest
@testable import MacShellSpike

final class ScheduledReviewVolumeNotificationTests: XCTestCase {
    func testFolderScheduleHandlesWorkspaceUnmountAndMountPaths() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("pairfinder-scheduled-volume-\(UUID())")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        var volume = statfs()
        guard statfs(folder.path, &volume) == 0 else { throw POSIXError(.EIO) }
        let mountPath = withUnsafeBytes(of: volume.f_mntonname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        let now = Date(timeIntervalSince1970: 1000)
        var review = ScheduledFolderReview()
        try review.authorize(folder, at: now)
        try review.inspect(at: now)

        let unmounted = try workspacePath(NSWorkspace.didUnmountNotification, at: mountPath)
        XCTAssertTrue(review.volumeUnmounted(at: unmounted, time: now))
        XCTAssertEqual(review.history.first?.outcome, .offline)
        let mounted = try workspacePath(NSWorkspace.didMountNotification, at: mountPath)
        XCTAssertTrue(review.volumeMounted(at: mounted))
        try review.inspect(at: now.addingTimeInterval(10))
        XCTAssertEqual(review.history.first?.trigger, .volumeArrival)
    }

    func testSavedPairReactsToWorkspaceEventsWithPrivateTmpPath() throws {
        let mountPath = "/private/tmp"
        let left = Data("/outside".utf8)
        let right = Data("/private/tmp/Saved Folder".utf8)
        let scope = try JSONSerialization.data(withJSONObject: [
            "left": ["path": Array(left)], "right": ["path": Array(right)], "direction": "right_to_left"
        ])
        let pair = SavedComparisonPair(id: UUID(), left: left, right: right, direction: .rightToLeft,
                                       recursive: false, verifyContents: false, tolerance: "2", exclusions: "", scope: scope)
        var review = ScheduledPairReview()
        let now = Date(timeIntervalSince1970: 1000)
        try review.authorize(pair, at: now)
        XCTAssertNotNil(review.start(at: now, savedPairs: [pair], isStopped: false))

        let unmounted = try workspacePath(NSWorkspace.didUnmountNotification, at: mountPath)
        XCTAssertTrue(review.volumeUnmounted(unmounted, at: now))
        XCTAssertFalse(review.isChecking)
        let returned = now.addingTimeInterval(10)
        let mounted = try workspacePath(NSWorkspace.didMountNotification, at: mountPath)
        review.volumeMounted(mounted, at: returned)
        XCTAssertNotNil(review.start(at: returned, savedPairs: [pair], isStopped: false))
    }

    private func workspacePath(_ name: Notification.Name, at path: String) throws -> String {
        let event = Notification(name: name, userInfo: [
            NSWorkspace.volumeURLUserInfoKey: URL(fileURLWithPath: path, isDirectory: true)
        ])
        return try XCTUnwrap(ScheduledReviewsModel.volumePath(in: event))
    }
}
