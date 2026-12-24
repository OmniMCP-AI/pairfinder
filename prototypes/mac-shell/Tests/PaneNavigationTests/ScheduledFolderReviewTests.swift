import Darwin
import Foundation
import XCTest
import PaneNavigation

final class ScheduledFolderReviewTests: XCTestCase {
    func testAuthorizedFolderRunsOnTheClockAndCoalescesNewFileEvents() throws {
        let root = try fixture()
        let folder = try makeFolder("Selected", in: root)
        let file = folder.appendingPathComponent("original.txt")
        let original = Data("original contents".utf8)
        try original.write(to: file)
        let outside = try makeFolder("Outside", in: root)
        try Data("private".utf8).write(to: outside.appendingPathComponent("private.txt"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Link"), withDestinationURL: outside)
        var review = ScheduledFolderReview()
        let start = Date(timeIntervalSince1970: 1000)

        try review.authorize(folder, at: start)
        try review.inspect(at: start)
        XCTAssertEqual(review.history.first?.outcome, .reviewed(files: 1, folders: 0, added: nil, partial: false))
        XCTAssertEqual(review.nextRun, start.addingTimeInterval(3600))

        let arrival = start.addingTimeInterval(10)
        try Data().write(to: folder.appendingPathComponent("new.txt"))
        try Data().write(to: folder.appendingPathComponent("also-new.txt"))
        try review.inspect(at: arrival)
        try review.inspect(at: arrival.addingTimeInterval(1))
        XCTAssertEqual(review.history.count, 2)
        XCTAssertEqual(review.history.first?.trigger, .newFiles)
        XCTAssertEqual(review.history.first?.timestamp, arrival)
        XCTAssertEqual(review.history.first?.outcome, .reviewed(files: 3, folders: 0, added: 2, partial: false))
        XCTAssertEqual(try Data(contentsOf: file), original)

        let due = try XCTUnwrap(review.nextRun)
        try review.inspect(at: due)
        XCTAssertEqual(review.history.count, 3)
        XCTAssertEqual(review.history.first?.trigger, .scheduled)
    }

    func testReturningFolderResumesAndAReplacementExpiresTheGrant() throws {
        let root = try fixture()
        let folder = try makeFolder("Selected", in: root)
        let away = root.appendingPathComponent("Away")
        var review = ScheduledFolderReview()
        let start = Date(timeIntervalSince1970: 1000)
        try review.authorize(folder, at: start)
        try review.inspect(at: start)

        try FileManager.default.moveItem(at: folder, to: away)
        try review.inspect(at: start.addingTimeInterval(10))
        try review.inspect(at: start.addingTimeInterval(20))
        XCTAssertEqual(review.history.map(\.outcome).filter { $0 == .offline }.count, 1)

        try Data("arrived".utf8).write(to: away.appendingPathComponent("New while away.txt"))
        try FileManager.default.moveItem(at: away, to: folder)
        let returned = start.addingTimeInterval(30)
        try review.inspect(at: returned)
        try review.inspect(at: returned)
        let entry = try XCTUnwrap(review.history.first)
        XCTAssertEqual(entry.trigger, .volumeArrival)
        XCTAssertEqual(entry.timestamp, returned)
        XCTAssertEqual(entry.outcome, .reviewed(files: 1, folders: 0, added: 1, partial: false))
        XCTAssertEqual(review.history.filter { $0.trigger == .volumeArrival }.count, 1)

        try FileManager.default.moveItem(at: folder, to: away)
        let replacement = try makeFolder("Selected", in: root)
        try Data("unapproved".utf8).write(to: replacement.appendingPathComponent("Private.txt"))
        try review.inspect(at: returned.addingTimeInterval(10))
        XCTAssertEqual(review.history.first?.outcome, .expired)
        XCTAssertNil(review.folder)
        XCTAssertNil(review.nextRun)

        try FileManager.default.removeItem(at: replacement)
        try FileManager.default.moveItem(at: away, to: folder)
        try review.inspect(at: returned.addingTimeInterval(30))
        XCTAssertEqual(review.history.first?.outcome, .expired)
    }

    func testNewFileTriggersOnceAfterAnIncompleteReview() throws {
        let root = try fixture()
        let folder = try makeFolder("Selected", in: root)
        let original = folder.appendingPathComponent("Original.txt")
        try Data().write(to: original)
        let start = Date(timeIntervalSince1970: 1000)
        var review = ScheduledFolderReview()
        try review.authorize(folder, at: start)
        try review.inspect(at: start)

        let arrival = folder.appendingPathComponent("New.txt")
        let contents = Data("Original new file contents".utf8)
        try contents.write(to: arrival)
        let transient = (0..<9_999).map { folder.appendingPathComponent("Transient-\($0)") }
        for file in transient { try Data().write(to: file) }
        let due = try XCTUnwrap(review.nextRun)
        try review.inspect(at: due)
        XCTAssertEqual(review.history.first?.trigger, .scheduled)
        XCTAssertEqual(review.history.first?.outcome, .reviewed(files: 10_000, folders: 0, added: nil, partial: true))

        for file in transient { try FileManager.default.removeItem(at: file) }
        let recovered = due.addingTimeInterval(10)
        try review.inspect(at: recovered)
        try review.inspect(at: recovered.addingTimeInterval(10))
        XCTAssertEqual(review.history.map(\.trigger), [.newFiles, .scheduled, .scheduled])
        XCTAssertEqual(review.history.first?.timestamp, recovered)
        XCTAssertEqual(review.history.first?.outcome, .reviewed(files: 2, folders: 0, added: 1, partial: false))
        XCTAssertEqual(review.nextRun, due.addingTimeInterval(3600))
        XCTAssertEqual(try Data(contentsOf: arrival), contents)
    }

    func testApprovedVolumeMountReviewsOnceWithoutAnOfflinePoll() throws {
        let root = try fixture()
        let folder = try makeFolder("Selected", in: root)
        let mountPath = try mountPath(for: folder)
        let start = Date(timeIntervalSince1970: 1000)
        var review = ScheduledFolderReview()
        try review.authorize(folder, at: start)
        try review.inspect(at: start)

        let arrival = start.addingTimeInterval(10)
        XCTAssertFalse(review.volumeMounted(at: root.path))
        try review.inspect(at: arrival)
        XCTAssertEqual(review.history.count, 1)

        let source = folder.appendingPathComponent("Arrived.txt")
        let contents = Data("arrived".utf8)
        try contents.write(to: source)
        XCTAssertTrue(review.volumeMounted(at: mountPath))
        XCTAssertFalse(review.volumeMounted(at: mountPath))
        try review.inspect(at: arrival)
        XCTAssertFalse(review.volumeMounted(at: mountPath))
        try review.inspect(at: arrival.addingTimeInterval(1))
        XCTAssertEqual(review.history.map(\.trigger), [.volumeArrival, .scheduled])
        XCTAssertEqual(review.history.first?.outcome, .reviewed(files: 1, folders: 0, added: 1, partial: false))
        XCTAssertEqual(review.nextRun, start.addingTimeInterval(3600))
        XCTAssertEqual(try Data(contentsOf: source), contents)

        let unmount = arrival.addingTimeInterval(10)
        XCTAssertTrue(review.volumeUnmounted(at: mountPath, time: unmount))
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Away"))
        let replacement = try makeFolder("Selected", in: root)
        try Data().write(to: replacement.appendingPathComponent("Private.txt"))
        XCTAssertTrue(review.volumeMounted(at: mountPath))
        try review.inspect(at: unmount.addingTimeInterval(10))
        XCTAssertEqual(review.history.first?.outcome, .expired)
        XCTAssertNil(review.folder)
    }

    func testDetachedMountRootRemainsAuthorizedWhileItsBackingDirectoryExists() throws {
        let folder = try makeFolder("Mount", in: fixture())
        try Data().write(to: folder.appendingPathComponent("Backing volume file"))
        let start = Date(timeIntervalSince1970: 1000)
        var review = ScheduledFolderReview()
        try review.authorize(folder, at: start)
        let approvedPath = try XCTUnwrap(review.folder)
        review = try savedReviewWithDifferentVolume(review, mountPath: folder.path)

        try review.inspect(at: start)
        try review.inspect(at: start.addingTimeInterval(10))

        XCTAssertEqual(review.history.map(\.outcome), [.offline])
        XCTAssertEqual(review.folder, approvedPath)
    }

    func testDifferentVolumeAtTheApprovedMountPathExpiresTheGrant() throws {
        let folder = try makeFolder("Selected", in: fixture())
        let start = Date(timeIntervalSince1970: 1000)
        var review = ScheduledFolderReview()
        try review.authorize(folder, at: start)
        review = try savedReviewWithDifferentVolume(review, mountPath: mountPath(for: folder))

        try review.inspect(at: start)

        XCTAssertEqual(review.history.map(\.outcome), [.expired])
        XCTAssertNil(review.folder)
    }

    func testPauseGlobalStopAndRevocationHoldAcrossRelaunch() throws {
        let root = try fixture()
        let folder = try makeFolder("Selected", in: root)
        var review = ScheduledFolderReview()
        let start = Date(timeIntervalSince1970: 1000)
        try review.authorize(folder, at: start)
        try review.inspect(at: start)
        review.pause()
        let future = start.addingTimeInterval(7200)
        try review.inspect(at: future)
        XCTAssertEqual(review.history.count, 1)
        XCTAssertNil(review.nextRun)

        review.stop()
        review = try reloaded(review)
        review.resume(at: future)
        XCTAssertTrue(review.isStopped)
        try review.inspect(at: future)
        XCTAssertEqual(review.history.count, 1)

        review.enable(at: future)
        try review.inspect(at: future)
        XCTAssertEqual(review.history.count, 2)
        review.revoke(at: future)
        review = try reloaded(review)
        try Data().write(to: folder.appendingPathComponent("After revocation.txt"))
        try review.inspect(at: future.addingTimeInterval(3600))
        XCTAssertEqual(review.history.first?.outcome, .revoked)
        XCTAssertEqual(review.history.count, 3)
        XCTAssertNil(review.nextRun)
    }

    func testPermissionDenialRequiresExplicitReauthorization() throws {
        guard getuid() != 0 else { throw XCTSkip("The root user bypasses file permissions") }
        let root = try fixture()
        let folder = try makeFolder("Selected", in: root)
        var review = ScheduledFolderReview()
        let start = Date(timeIntervalSince1970: 1000)
        try review.authorize(folder, at: start)
        try review.inspect(at: start)

        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try review.inspect(at: start.addingTimeInterval(10))
        XCTAssertEqual(review.history.first?.outcome, .expired)
        XCTAssertNil(review.folder)

        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try review.inspect(at: start.addingTimeInterval(20))
        XCTAssertEqual(review.history.first?.outcome, .expired)
        try review.authorize(folder, at: start.addingTimeInterval(30))
        try review.inspect(at: start.addingTimeInterval(30))
        XCTAssertEqual(review.history.first?.outcome, .reviewed(files: 0, folders: 0, added: nil, partial: false))
    }

    private func mountPath(for folder: URL) throws -> String {
        var volume = statfs()
        guard statfs(folder.path, &volume) == 0 else { throw POSIXError(.EIO) }
        return withUnsafeBytes(of: volume.f_mntonname) {
            String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    private func reloaded(_ review: ScheduledFolderReview) throws -> ScheduledFolderReview {
        try JSONDecoder().decode(ScheduledFolderReview.self, from: JSONEncoder().encode(review))
    }

    private func savedReviewWithDifferentVolume(_ review: ScheduledFolderReview, mountPath: String) throws -> ScheduledFolderReview {
        let data = try JSONEncoder().encode(review)
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var grant = try XCTUnwrap(state["grant"] as? [String: Any])
        grant["mountPath"] = mountPath
        var uuid = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(grant["volumeUUID"] as? String)))
        uuid[0] ^= 0x01
        grant["volumeUUID"] = uuid.base64EncodedString()
        state["grant"] = grant
        return try JSONDecoder().decode(ScheduledFolderReview.self, from: JSONSerialization.data(withJSONObject: state))
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-scheduled-review-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeFolder(_ name: String, in root: URL) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}
