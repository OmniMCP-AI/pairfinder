import AppKit
import SwiftUI
import XCTest
@testable import MacShellSpike

final class ProviderRelaySheetTests: XCTestCase {
    private let request = ProviderRelayRequest(
        source: "/Volumes/Fixture SMB/Quarterly report.txt",
        destination: .init(remote: "fixture-account", folder: "Shared/Archive", folderID: "folder-fixture")
    )

    @MainActor
    func testHostedReviewRequiresApprovalAndLooksUpTheExactNameAfterCancellation() throws {
        let fixture = try RelayFixture()
        defer { fixture.cleanUp() }

        let commonArguments = [
            "fixture-account", "Shared/Archive", "folder-fixture", "/Volumes/Fixture SMB/Quarterly report.txt",
            request.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        ]
        let window = hostReview()
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("review controls") { self.buttons(in: host).count == 2 }
        XCTAssertEqual(fixture.arguments("relay-review"), commonArguments)
        XCTAssertNil(fixture.arguments("relay-upload"))
        XCTAssertFalse(window.isVisible)

        // The sheet orders Close before the confirmation action.
        try XCTUnwrap(buttons(in: host).last).performClick(nil)
        try eventually("upload start") {
            self.buttons(in: host).count == 1 && fixture.arguments("relay-upload") != nil
        }
        XCTAssertEqual(fixture.arguments("relay-upload"), commonArguments + ["fixture-identity", "45", "--create-only"])

        // Stop Upload is the only action while the adapter is running.
        try XCTUnwrap(buttons(in: host).first).performClick(nil)
        try eventually("adapter receiving Stop Upload") { fixture.exists("stopping") }
        let stoppingControls = buttons(in: host)
        XCTAssertEqual(stoppingControls.count, 1)
        XCTAssertFalse(try XCTUnwrap(stoppingControls.first).isEnabled)
        XCTAssertTrue(fixture.isRunning)
        XCTAssertNil(fixture.arguments("relay-check"))

        // Even if the adapter prints a success reply when it exits, a stopped upload
        // must offer the exact-name check. A verified upload offers only Close.
        try fixture.release("upload")
        try eventually("copy check after adapter exit") { self.buttons(in: host).count == 2 }
        XCTAssertFalse(fixture.isRunning)
        try XCTUnwrap(buttons(in: host).last).performClick(nil)
        try eventually("running exact-name check") {
            self.buttons(in: host).last?.isEnabled == false && fixture.arguments("relay-check") != nil
        }
        XCTAssertEqual(fixture.arguments("relay-check"), commonArguments)
        try fixture.release("check")
        try eventually("copy check still available after one match") {
            let controls = self.buttons(in: host)
            return controls.count == 2 && controls.last?.isEnabled == true
        }
    }

    @MainActor
    func testHostedReviewOffersOnlyCloseAfterVerifiedUpload() throws {
        let fixture = try RelayFixture()
        defer { fixture.cleanUp() }
        let window = hostReview()
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("review controls") { self.buttons(in: host).count == 2 }
        try XCTUnwrap(buttons(in: host).last).performClick(nil)
        try eventually("upload start") {
            self.buttons(in: host).count == 1 && fixture.arguments("relay-upload") != nil
        }
        let stop = try XCTUnwrap(buttons(in: host).first)

        try fixture.release("upload")
        try eventually("upload exit and dismissal of Stop Upload") {
            !fixture.isRunning && !self.buttons(in: host).contains { $0 === stop }
        }
        let finishedControls = buttons(in: host)
        XCTAssertEqual(finishedControls.count, 1, "A verified upload offers Close without a copy check")
        XCTAssertTrue(try XCTUnwrap(finishedControls.first).isEnabled)
        XCTAssertNil(fixture.arguments("relay-check"))
    }

    @MainActor
    func testHostedReviewRejectsAnOldAdapterBeforeOfferingApproval() throws {
        let fixture = try RelayFixture(createOnly: false)
        defer { fixture.cleanUp() }
        let window = hostReview()
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)

        try eventually("adapter review request") { fixture.arguments("relay-review") != nil }
        XCTAssertEqual(buttons(in: host).count, 1)
        let pendingHeight = host.fittingSize.height
        try fixture.release("review")
        // Wait for the review response to change the sheet before inspecting its controls.
        try eventually("review response") { host.fittingSize.height != pendingHeight }
        XCTAssertEqual(buttons(in: host).count, 1, "An old review should offer only Close")
        XCTAssertNil(fixture.arguments("relay-upload"))
    }

    @MainActor
    private func hostReview() -> NSWindow {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ProviderRelaySheet(request: request).buttonStyle(HostedButtonStyle()))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    @MainActor
    private func eventually(_ description: String, _ condition: () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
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

// Use the real SwiftUI labels and actions through test-only AppKit controls.
// The host stays hidden, so no desktop events or accessibility permissions are needed.
private struct HostedButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            HostedButton(action: configuration.trigger)
        }
    }
}

private struct HostedButton: NSViewRepresentable {
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.press))
        button.isTransparent = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = isEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject {
        var action: (() -> Void)?
        @objc func press() { action?() }
    }
}

private struct RelayFixture {
    private let directory: URL
    private let originalAdapter = ProcessInfo.processInfo.environment["PAIRFINDER_CLOUD"]

    init(createOnly: Bool = true) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let adapter = directory.appendingPathComponent("pairfinder-cloud")
            try Self.script.write(to: adapter, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adapter.path)
            if !createOnly { try Data().write(to: directory.appendingPathComponent("legacy-review")) }
            setenv("PAIRFINDER_CLOUD", adapter.path, 1)
        } catch {
            cleanUp()
            throw error
        }
    }

    var pid: pid_t? { processID("relay-upload") }

    var isRunning: Bool { pid.map { kill($0, 0) == 0 } ?? false }

    private func processID(_ command: String) -> pid_t? {
        let path = directory.appendingPathComponent("\(command).pid")
        return (try? String(contentsOf: path, encoding: .utf8)).flatMap(pid_t.init)
    }

    func arguments(_ command: String) -> [String]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(command)) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    func release(_ action: String) throws {
        try Data().write(to: directory.appendingPathComponent("release-\(action)"))
    }

    func cleanUp() {
        if let originalAdapter {
            setenv("PAIRFINDER_CLOUD", originalAdapter, 1)
        } else {
            unsetenv("PAIRFINDER_CLOUD")
        }
        do {
            try Data().write(to: directory.appendingPathComponent("abort"))
        } catch {
            XCTFail("Could not stop fixture adapters: \(error)")
        }
        for pid in ["relay-review", "relay-upload", "relay-check"].compactMap(processID) {
            let deadline = Date().addingTimeInterval(15)
            while kill(pid, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            XCTAssertNotEqual(kill(pid, 0), 0, "Owned adapter PID \(pid) did not exit")
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            XCTFail("Could not remove \(directory.path): \(error)")
        }
    }

    private static let script = #"""
    #!/usr/bin/perl
    use strict;
    use warnings;
    use FindBin;
    use JSON::PP qw(encode_json);
    my $command = shift;
    sub record {
        my ($name, $contents) = @_;
        my $path = "$FindBin::Bin/$name";
        open(my $file, ">", "$path.tmp") or die $!;
        print $file $contents;
        close($file) or die $!;
        rename("$path.tmp", $path) or die $!;
    }
    sub wait_for_release {
        my ($action) = @_;
        alarm(15);
        record("$command.pid", $$);
        record($command, encode_json(\@ARGV));
        until (-e "$FindBin::Bin/release-$action") {
            exit if -e "$FindBin::Bin/abort";
            select(undef, undef, undef, 0.01);
        }
    }
    if ($command eq "relay-review") {
        my $legacy = -e "$FindBin::Bin/legacy-review";
        if ($legacy) { wait_for_release("review"); }
        else { record($command, encode_json(\@ARGV)); }
        print encode_json({copyName => 'Quarterly report.txt', sourceIdentity => 'fixture-identity',
            size => 45, maxUpload => 268435456,
            createOnly => $legacy ? JSON::PP::false : JSON::PP::true});
    } elsif ($command eq "relay-upload") {
        $SIG{TERM} = sub { record("stopping", "") };
        wait_for_release("upload");
        print '{"uploaded":"Quarterly report.txt"}';
    } elsif ($command eq "relay-check") {
        wait_for_release("check");
        print '{"copyName":"Quarterly report.txt","copyMatches":1}';
    } else {
        die "unexpected relay command: $command";
    }
    """#
}
