import Foundation
import PaneNavigation
import XCTest
@testable import MacShellSpike

final class SMBWriteApprovalTests: XCTestCase {
    @MainActor
    func testPendingCopyDoesNotLaunchHelperForAReusedMountPath() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-smb-write-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let mount = fixture.appendingPathComponent("Team", isDirectory: true)
        try files.createDirectory(at: mount, withIntermediateDirectories: false)
        let local = fixture.appendingPathComponent("Local.txt")
        try Data("original".utf8).write(to: local)
        let marker = fixture.appendingPathComponent("helper-ran")
        let adapter = fixture.appendingPathComponent("pairfinder-fileops")
        try """
        #!/bin/sh
        /usr/bin/touch '\(marker.path)'
        case "$3" in
            copy) printf '{"status":"copied","path":"fixture"}\\n' ;;
            create) printf '{"status":"created","path":"fixture"}\\n' ;;
            *) exit 3 ;;
        esac
        """.write(to: adapter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)
        let oldAdapter = ProcessInfo.processInfo.environment["PAIRFINDER_FILEOPS"]
        setenv("PAIRFINDER_FILEOPS", adapter.path, 1)
        defer {
            if let oldAdapter { setenv("PAIRFINDER_FILEOPS", oldAdapter, 1) }
            else { unsetenv("PAIRFINDER_FILEOPS") }
        }

        let original = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//nas.example.test/Team".utf8))
        let replacement = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//other.example.test/Team".utf8))
        var mounted = original
        var replaceAfterFirstStep = false
        let pane = PaneModel(path: Data(fixture.path.utf8), listingExecutable: "/usr/bin/true", startsListing: false,
                             mountSource: { path in
            guard path == mount.path else { return nil }
            return replaceAfterFirstStep && files.fileExists(atPath: marker.path) ? replacement : mounted
        })
        defer { pane.stop() }
        pane.openSMBMount(mount.path, address: try XCTUnwrap(SMBShareAddress("smb://nas.example.test/Team")))

        let file = FinderTransfer.File(path: Data(local.path.utf8), name: Data(local.lastPathComponent.utf8))
        func pendingCopy() throws -> FileAction {
            let endpoint = try pane.fileOperationEndpoint()
            let request = FileTransfer(files: [file], destination: endpoint.path,
                                       smbApprovals: [endpoint.approval].compactMap { $0 })
            return try XCTUnwrap(request.actions.first)
        }
        let action = try pendingCopy()

        // The helper must also see a cached replacement before the UI receives the event.
        mounted = replacement
        let beforeNotification = await submit(action, in: fixture)
        assertMountChanged(beforeNotification)
        XCTAssertFalse(files.fileExists(atPath: marker.path))

        pane.volumeDidUnmount(mount)
        pane.volumeDidMount(mount)
        XCTAssertThrowsError(try pendingCopy())
        let afterReplacement = await submit(action, in: fixture)
        assertMountChanged(afterReplacement)
        XCTAssertFalse(files.fileExists(atPath: marker.path))

        mounted = original
        pane.volumeDidMount(mount)
        let afterReconnect = await submit(action, in: fixture)
        assertMountChanged(afterReconnect)
        XCTAssertFalse(files.fileExists(atPath: marker.path))
        let fresh = await submit(try pendingCopy(), in: fixture)
        XCTAssertEqual(try fresh.get().status, "copied")
        XCTAssertTrue(files.fileExists(atPath: marker.path))
        XCTAssertEqual(try Data(contentsOf: local), Data("original".utf8))

        try files.removeItem(at: marker)
        replaceAfterFirstStep = true
        let endpoint = try pane.fileOperationEndpoint()
        let approval = try XCTUnwrap(endpoint.approval)
        var draft = FileNameBatch(kind: .create, destination: endpoint.path, smbApprovals: [approval])
        draft.rows[0].editedName = "first.txt"
        draft.rows[1].editedName = "second.txt"
        let batch = FileActionBatch(journal: fixture.appendingPathComponent("batch-journal"))
        let actions = draft.actions
        guard actions.count == 2 else {
            XCTFail("Expected two file creation actions")
            return
        }
        await withCheckedContinuation { continuation in
            batch.start(actions, keepBoth: false, recordUndo: false) { continuation.resume() }
        }
        XCTAssertEqual(batch.messages, [
            "Created fixture",
            "second.txt: The SMB share disconnected or changed. Reconnect and open a new file operation."
        ])
    }

    @MainActor
    private func submit(_ action: FileAction, in fixture: URL) async -> Result<FileActionResult, Error> {
        let worker = ListingWorker()
        defer { worker.cancel() }
        let journal = fixture.appendingPathComponent("journal")
        return await withCheckedContinuation { continuation in
            action.submit(name: action.initialName, keepBoth: false, journal: journal, on: worker) {
                continuation.resume(returning: $0)
            }
        }
    }

    private func assertMountChanged(_ result: Result<FileActionResult, Error>, line: UInt = #line) {
        XCTAssertThrowsError(try result.get(), line: line) { error in
            XCTAssertEqual(error.localizedDescription,
                           "The SMB share disconnected or changed. Reconnect and open a new file operation.",
                           line: line)
        }
    }
}
