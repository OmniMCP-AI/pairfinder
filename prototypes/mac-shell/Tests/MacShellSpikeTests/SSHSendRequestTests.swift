import AppKit
import PaneNavigation
import SwiftUI
import XCTest
@testable import MacShellSpike

final class SSHSendRequestTests: XCTestCase {
    private let mount = URL(fileURLWithPath: "/Volumes/Fixture SMB", isDirectory: true)
    private var source: URL { mount.appendingPathComponent("Quarterly report.txt") }

    @MainActor
    func testSavedUploadDiscardsReviewAfterTheSMBSourceDisconnectsAndReturns() throws {
        let fixture = try SSHSendFixture()
        defer { fixture.cleanUp() }
        let pane = try trackedSource()
        defer { pane.stop() }
        let approval = try XCTUnwrap(try pane.fileOperationEndpoint().approval)
        let window = hostUpload(sourceApproval: approval)
        defer { window.close() }
        let host = try connect(window)
        try review(fixture, in: host)

        pane.volumeDidUnmount(mount)
        pane.volumeDidMount(mount)
        // In the upload confirmation row, Back is followed by Upload.
        buttons(in: host)[1].performClick(nil)
        try eventually("upload decision") { fixture.uploadDecision != nil }
        XCTAssertEqual(fixture.uploadDecision, false)
        try eventually("stale request unavailable after rejection") {
            let controls = self.buttons(in: host)
            return controls.count == 5 && controls.first?.isEnabled == false && controls[1].isEnabled
        }
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testSavedUploadRefusesAReplacedSMBSourceBeforeReview() throws {
        let fixture = try SSHSendFixture()
        defer { fixture.cleanUp() }
        let replacement = CachedMounts.Source(fileSystem: Data("smbfs".utf8),
                                              name: Data("//other.test/Fixture SMB".utf8))
        var replaced = false
        let pane = try trackedSource { replaced ? replacement : $0 }
        defer { pane.stop() }
        let approval = try XCTUnwrap(try pane.fileOperationEndpoint().approval)
        let window = hostUpload(sourceApproval: approval)
        defer { window.close() }
        let host = try connect(window)

        // The cache changed before a mount event reached PairFinder.
        replaced = true
        try XCTUnwrap(buttons(in: host).first).performClick(nil)
        try eventually("review refusal or adapter request") {
            let controls = self.buttons(in: host)
            return fixture.reviewedSource != nil ||
                   (controls.count == 5 && controls.first?.isEnabled == false && controls[1].isEnabled)
        }
        XCTAssertNil(fixture.reviewedSource)
        XCTAssertNil(fixture.uploadDecision)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    func testUntrackedSavedUploadStillConfirmsTheReviewedFile() throws {
        let fixture = try SSHSendFixture()
        defer { fixture.cleanUp() }
        let window = hostUpload(sourceApproval: nil)
        defer { window.close() }
        let host = try connect(window)
        try review(fixture, in: host)

        buttons(in: host)[1].performClick(nil)
        try eventually("upload decision") { fixture.uploadDecision != nil }
        XCTAssertEqual(fixture.uploadDecision, true)
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    private func trackedSource(cachedSource: @escaping (CachedMounts.Source) -> CachedMounts.Source? = { $0 })
        throws -> PaneModel {
        let mount = self.mount
        let cached = CachedMounts.Source(fileSystem: Data("smbfs".utf8), name: Data("//nas.test/Fixture SMB".utf8))
        let pane = PaneModel(path: Data("/Volumes".utf8), listingExecutable: "/usr/bin/true", startsListing: false,
                             mountSource: { $0 == mount.path ? cachedSource(cached) : nil })
        pane.openSMBMount(mount.path, address: try XCTUnwrap(SMBShareAddress("smb://nas.test/Fixture%20SMB")))
        return pane
    }

    @MainActor
    private func hostUpload(sourceApproval: SMBFileOperationApproval?) -> NSWindow {
        let request = SSHSendRequest(
            destination: .init(alias: "fixture", account: "fixture-user", directory: "/team"),
            files: [.init(path: Data(source.path.utf8), name: Data(source.lastPathComponent.utf8))],
            localFolder: Data(mount.path.utf8), sourceApproval: sourceApproval
        )
        _ = NSApplication.shared
        let host = NSHostingView(rootView: SSHBrowserSheet(localFolder: request.localFolder, recoveryFolder: nil,
                                                           sendRequest: request, onFileChange: {})
            .buttonStyle(HostedButtonStyle()))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    @MainActor
    private func connect(_ window: NSWindow) throws -> NSView {
        let host = try XCTUnwrap(window.contentView)
        try eventually("connect control") { self.buttons(in: host).count == 2 }
        try XCTUnwrap(buttons(in: host).first).performClick(nil)
        try eventually("saved file review") {
            let controls = self.buttons(in: host)
            return controls.count == 5 && controls.first?.isEnabled == true
        }
        return host
    }

    @MainActor
    private func review(_ fixture: SSHSendFixture, in host: NSView) throws {
        let reviewControls = buttons(in: host)
        try XCTUnwrap(reviewControls.first).performClick(nil)
        try eventually("upload confirmation") {
            let controls = self.buttons(in: host)
            return fixture.reviewedSource == Array(self.source.path.utf8) && controls.count == 5 &&
                   controls.first !== reviewControls.first && controls[1].isEnabled
        }
    }

    @MainActor
    private func eventually(_ description: String, _ condition: () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for \(description)", file: file, line: line)
    }

    @MainActor
    private func buttons(in host: NSView) -> [NSButton] {
        host.window?.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        return nativeButtons(in: host).sorted {
            $0.convert(.zero, to: host).x < $1.convert(.zero, to: host).x
        }
    }

    @MainActor
    private func nativeButtons(in view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { nativeButtons(in: $0) }
    }
}

private struct SSHSendFixture {
    private let directory: URL
    private let originalAdapter = ProcessInfo.processInfo.environment["PAIRFINDER_SFTP"]

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-ssh-send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let adapter = directory.appendingPathComponent("pairfinder-sftp")
            try Self.script.write(to: adapter, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)
            setenv("PAIRFINDER_SFTP", adapter.path, 1)
        } catch {
            cleanUp()
            throw error
        }
    }

    var reviewedSource: [UInt8]? { recorded("review") }
    var uploadDecision: Bool? { recorded("decision") }

    private func recorded<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func cleanUp() {
        if let originalAdapter { setenv("PAIRFINDER_SFTP", originalAdapter, 1) }
        else { unsetenv("PAIRFINDER_SFTP") }
        do {
            try Data().write(to: directory.appendingPathComponent("stop"))
            if let pid: Int32 = recorded("pid") {
                let deadline = ProcessInfo.processInfo.systemUptime + 5
                while kill(pid, 0) == 0 && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                XCTAssertNotEqual(kill(pid, 0), 0, "Owned adapter PID \(pid) did not exit")
            }
            try FileManager.default.removeItem(at: directory)
        } catch {
            XCTFail("Could not clean up \(directory.path): \(error)")
        }
    }

    private static let script = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use FindBin;
    use JSON::PP qw(encode_json decode_json);
    $| = 1;
    alarm(15);
    sub record {
        my ($name, $value) = @_;
        my $path = "$FindBin::Bin/$name";
        open(my $file, ">", "$path.tmp") or die $!;
        print $file encode_json($value);
        close($file) or die $!;
        rename("$path.tmp", $path) or die $!;
    }
    record("pid", $$);
    my $folder = [unpack("C*", "/team")];
    print encode_json({listing => {path => $folder, entries => []}}) . "\n";
    my $stdin = "";
    vec($stdin, fileno(STDIN), 1) = 1;
    until (-e "$FindBin::Bin/stop") {
        my $ready = $stdin;
        next unless select($ready, undef, undef, 0.05);
        my $line = <STDIN>;
        last unless defined $line;
        my $command = decode_json($line);
        if (exists $command->{prepare_upload}) {
            my $source = $command->{prepare_upload}{source};
            record("review", $source);
            my $destination = [unpack("C*", "/team/Quarterly report.txt")];
            print encode_json({upload_preview => {source => $source, destination => $destination}}) . "\n";
        } elsif (exists $command->{upload}) {
            record("decision", $command->{upload});
            my $result = $command->{upload} ? {transfer => "uploaded"} : {};
            print encode_json({upload_result => $result}) . "\n";
        } else { die "unexpected command"; }
    }
    """#
}
