import Foundation
import XCTest
import PaneNavigation

final class ExternalHarnessTests: XCTestCase {
    func testReviewedFilenamesYieldAnInertRenameProposal() async throws {
        let fixture = try fixture(named: "propose")
        let review = try ExternalHarness.Review(executable: fixture, names: ["original.txt"])
        XCTAssertEqual(review.payload, #"{"files":["original.txt"],"version":1}"#)

        let proposal = try await review.run()
        XCTAssertEqual(proposal?.source, "original.txt")
        XCTAssertEqual(proposal?.destination, "renamed.txt")
        try assertOriginal(at: fixture)
    }

    func testRefusalReturnsNoProposalAndPreservesTheOriginal() async throws {
        let fixture = try fixture(named: "refuse")
        let review = try ExternalHarness.Review(executable: fixture, names: ["original.txt"])
        let proposal = try await review.run()
        XCTAssertNil(proposal)
        try assertOriginal(at: fixture)
    }

    func testTheExecutablePickerRejectsScriptsBeforeApproval() throws {
        let executable = try fixture(named: "script")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        XCTAssertThrowsError(try ExternalHarness.Review(executable: executable, names: ["original.txt"])) {
            XCTAssertEqual($0 as? ExternalHarness.Failure, .invalidExecutable)
        }
    }

    func testRejectsOutOfScopeAndOversizedReplies() async throws {
        for (mode, failure) in [("outside", ExternalHarness.Failure.outsideSelection),
                                ("escape", .outsideSelection), ("oversized", .invalidReply)] {
            let fixture = try fixture(named: mode)
            let review = try ExternalHarness.Review(executable: fixture, names: ["original.txt"])
            do {
                _ = try await review.run()
                XCTFail("Expected to reject \(mode)")
            } catch let error as ExternalHarness.Failure {
                XCTAssertEqual(error, failure)
            }
            try assertOriginal(at: fixture)
        }
    }

    func testRevocationEndsAnAttemptAndPreventsReuse() async throws {
        let fixture = try fixture(named: "delay")
        let review = try ExternalHarness.Review(executable: fixture, names: ["original.txt"])
        let attempt = Task { try await review.run() }
        try await Task.sleep(for: .milliseconds(300))
        await review.revoke()
        do {
            _ = try await attempt.value
            XCTFail("Expected revocation to cancel the attempt")
        } catch is CancellationError {
        } catch ExternalHarness.Failure.revoked {}

        do {
            _ = try await review.run()
            XCTFail("Expected revocation to prevent reuse")
        } catch ExternalHarness.Failure.revoked {}
        try assertOriginal(at: fixture)
    }

    private func fixture(named name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-harness-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("HarnessFixture")
        let executable = root.appendingPathComponent(name)
        try FileManager.default.copyItem(at: built, to: executable)
        try Data("private original".utf8).write(to: root.appendingPathComponent("original.txt"))
        return executable
    }

    private func assertOriginal(at fixture: URL) throws {
        let root = fixture.deletingLastPathComponent()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("original.txt")), Data("private original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("renamed.txt").path))
    }
}
