import Darwin
import Foundation
import XCTest
@testable import MacShellSpike

final class ExternalHarnessInspectionTests: XCTestCase {
    @MainActor
    func testCancellingPreparationStopsItsReadOnlyChild() async throws {
        try await assertCancellation(decoding: [String].self, arguments: { fixture in
            [Data("capture-rename-sources".utf8), Data(fixture.source.path.utf8)]
        }, cancel: { _, attempt in attempt.cancel() })
    }

    @MainActor
    func testRevokingRenameReviewStopsItsReadOnlyChildAndDiscardsTheProposal() async throws {
        struct Proposal: Decodable { let review: String }

        try await assertCancellation(decoding: Proposal.self, arguments: { fixture in
            [Data("review-rename".utf8), Data(fixture.source.path.utf8),
             Data(fixture.destination.path.utf8), Data("original identity".utf8)]
        }, cancel: { inspection, _ in inspection.cancel() })
    }

    @MainActor
    private func assertCancellation<Response: Decodable>(
        decoding: Response.Type,
        arguments: (SlowFileOperations) -> [Data],
        cancel: (ExternalHarnessInspection, Task<Void, Never>) -> Void
    ) async throws {
        let fixture = try SlowFileOperations()
        defer { fixture.restoreEnvironment() }
        addTeardownBlock { try await fixture.cleanUp() }

        let inspection = ExternalHarnessInspection()
        let request = arguments(fixture)
        let finished = XCTestExpectation(description: "The cancelled inspection returned")
        let attempt = Task {
            defer { finished.fulfill() }
            do {
                let _: Response = try await inspection.inspect(request)
                XCTFail("A cancelled inspection published its result")
            } catch {
                XCTAssertTrue(error is CancellationError, "Unexpected inspection error \(error)")
            }
        }
        defer { attempt.cancel() }
        let pid = try await fixture.waitForChild()
        cancel(inspection, attempt)
        await fulfillment(of: [finished], timeout: 1)
        try await fixture.assertReaped(pid)
        try fixture.assertOriginal()
    }
}

private struct SlowFileOperations {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("pairfinder-harness-inspection-\(UUID().uuidString)")
    private let previousAdapter = ProcessInfo.processInfo.environment["PAIRFINDER_FILEOPS"]
    private let original = Data("synthetic original".utf8)

    var source: URL { directory.appendingPathComponent("original.txt") }
    var destination: URL { directory.appendingPathComponent("renamed.txt") }

    init() throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try original.write(to: source)
            let helper = directory.appendingPathComponent("pairfinder-fileops")
            try Self.script.write(to: helper, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
            setenv("PAIRFINDER_FILEOPS", helper.path, 1)
        } catch {
            try files.removeItem(at: directory)
            throw error
        }
    }

    private var pid: pid_t? {
        let marker = directory.appendingPathComponent("read-only.pid")
        return (try? String(contentsOf: marker, encoding: .utf8)).flatMap(pid_t.init)
    }

    func waitForChild() async throws -> pid_t {
        let deadline = ContinuousClock.now + .seconds(3)
        while pid == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try XCTUnwrap(pid, "The protected read-only helper did not start")
        XCTAssertEqual(kill(pid, 0), 0, "The fixture child must be alive when cancellation is requested")
        return pid
    }

    func assertReaped(_ pid: pid_t) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while kill(pid, 0) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let result = kill(pid, 0)
        let error = errno
        XCTAssertEqual(result, -1, "The cancelled helper was not reaped")
        XCTAssertEqual(error, ESRCH)
    }

    func assertOriginal() throws {
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func restoreEnvironment() {
        if let previousAdapter { setenv("PAIRFINDER_FILEOPS", previousAdapter, 1) }
        else { unsetenv("PAIRFINDER_FILEOPS") }
    }

    func cleanUp() async throws {
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: directory)) }
        if let pid {
            // This PID was written by the direct child inside this test's directory.
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
            try await assertReaped(pid)
        }
    }

    private static let script = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use FindBin;
    my $capture = @ARGV == 4 && $ARGV[2] eq "capture-rename-sources";
    my $review = @ARGV == 6 && $ARGV[2] eq "review-rename";
    die "Unexpected fileops request" unless ($capture || $review) && $ARGV[0] eq "--protect-journal"
        && $ARGV[3] =~ m{/original[.]txt$} && -f $ARGV[3];
    open(my $marker, ">", "$FindBin::Bin/read-only.pid") or die $!;
    print $marker $$;
    close($marker);
    sleep 5;
    print $capture ? '["original identity"]' : '{"review":"fixture approval"}';
    """#
}
