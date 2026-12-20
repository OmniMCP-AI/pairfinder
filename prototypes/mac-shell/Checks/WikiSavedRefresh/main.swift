import Foundation
import PaneNavigation

@main
struct WikiSavedRefreshChecks {
    static func main() async {
        do {
            try await runFixture()
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func runFixture() async throws {
        guard CommandLine.arguments.count == 3 else {
            throw failure("Pass the pairfinder-wiki executable and an existing scratch folder.")
        }
        let adapter = CommandLine.arguments[1]
        guard let scratch = resolvedWikiVault(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)) else {
            throw failure("The scratch folder could not be resolved.")
        }
        let worker = ListingWorker()
        defer { worker.cancel() }

        func run(_ arguments: [Data]) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                worker.submit(executable: adapter, arguments: arguments) { result in
                    continuation.resume(with: result)
                }
            }
        }

        let files = FileManager.default
        let fixture = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let vault = fixture.appendingPathComponent("Review vault", isDirectory: true)
        defer { try? files.removeItem(at: fixture) }
        try files.createDirectory(at: vault, withIntermediateDirectories: true)
        let topic = "Pilot migration"
        let note = vault.appendingPathComponent("Pilot.md")
        let source = fixture.appendingPathComponent("Field notes.md")
        let other = fixture.appendingPathComponent("Other notes.md")
        try Data("# Field notes\nThe pilot starts in April.\n".utf8).write(to: source)
        try Data("# Private material\n".utf8).write(to: other)
        _ = try await run(
            ["publish", vault.path, note.lastPathComponent, topic, source.path].map { Data($0.utf8) }
        )

        let target = WikiRefreshTarget(vault: vault, note: note)
        let report = try await run(target.scopeArguments)
        guard let scope = WikiSavedSourceScope(target: target, data: report) else {
            throw failure("The adapter returned an unreadable source scope.")
        }
        try expect(scope.report.contains("Field notes.md"), "The saved path is visible.")
        try expect(scope.report.contains("Source scope: "), "The fingerprint is visible.")
        let original = try String(contentsOf: note, encoding: .utf8)
        let edited = original.replacingOccurrences(of: "The pilot starts in April", with: "Handwritten date")
        try Data(edited.utf8).write(to: note)
        for month in ["May", "June"] {
            let sourceText = Data("# Field notes\nThe pilot starts in \(month).\n".utf8)
            try sourceText.write(to: source)
            let preview = String(decoding: try await run(scope.previewArguments(topic: topic)), as: UTF8.self)
            try expect(preview.contains("Changed:") && preview.contains("+> The pilot starts in \(month)"),
                       "Repeated preview shows current evidence.")
            try expect(preview.contains("Conflict:") && preview.contains("Handwritten date"),
                       "Preview surfaces a handwritten conflict.")
            try expect(Data(contentsOf: note) == Data(edited.utf8), "Read-only preview preserves the topic.")
            try expect(Data(contentsOf: source) == sourceText, "Read-only preview preserves the source.")
        }

        let changedScope = edited.replacingOccurrences(
            of: source.resolvingSymlinksInPath().path, with: other.resolvingSymlinksInPath().path
        )
        try Data(changedScope.utf8).write(to: note)
        var refusal = ""
        do { _ = try await run(scope.previewArguments(topic: topic)) }
        catch { refusal = error.localizedDescription }
        try expect(refusal.contains("The recorded source scope changed."), "A changed path scope is refused.")
        try expect(Data(contentsOf: note) == Data(changedScope.utf8), "Refusal preserves the topic.")

        try Data(edited.utf8).write(to: note)
        try files.removeItem(at: source)
        try files.createSymbolicLink(at: source, withDestinationURL: other)
        let redirected = String(decoding: try await run(scope.previewArguments(topic: topic)), as: UTF8.self)
        try expect(redirected.contains("Unavailable:") && !redirected.contains("Private material"),
                   "A redirected source is reported without reading its target.")
        try expect(files.contentsOfDirectory(atPath: vault.path) == ["Pilot.md"], "No revision is written.")
        print("Saved wiki review, repeat previews, handwritten conflict, scope refusal and link warning passed.")

        try files.removeItem(at: source)
        try Data("# Field notes\nThe pilot starts in July.\n".utf8).write(to: source)
        let now = Date(timeIntervalSince1970: 1000)
        var scheduled = ScheduledWikiReview()
        try expect(scheduled.start(at: now, isStopped: false) == nil, "Checks require opt-in.")
        scheduled.authorize(scope, topic: topic, at: now)
        try expect(scheduled.start(at: now, isStopped: true) == nil, "Global stop blocks checks.")
        guard let first = scheduled.start(at: now, isStopped: false) else {
            throw failure("The authorized check runs immediately.")
        }
        try expect(scheduled.start(at: now, isStopped: false) == nil, "Only one check runs at a time.")
        let latest = try await run(first.arguments)
        scheduled.finish(first, result: .success(latest), at: now, isStopped: false)
        try expect(scheduled.preview?.contains("+> The pilot starts in July") == true &&
                   scheduled.preview?.contains("Conflict:") == true, "The check reports changed evidence and handwritten edits.")
        try expect(scheduled.nextRun == now.addingTimeInterval(3600), "The next check is hourly.")
        try expect(scheduled.start(at: now.addingTimeInterval(3599), isStopped: false) == nil, "A check cannot run early.")
        try expect(Data(contentsOf: note) == Data(edited.utf8), "The check preserves the handwritten note.")
        try expect(files.contentsOfDirectory(atPath: vault.path) == ["Pilot.md"], "The check creates no revision.")

        let later = now.addingTimeInterval(3600)
        guard let pending = scheduled.start(at: later, isStopped: false) else {
            throw failure("The next check runs when due.")
        }
        scheduled.pause()
        scheduled.finish(pending, result: .success(latest), at: later, isStopped: false)
        try expect(scheduled.preview == nil && scheduled.start(at: later, isStopped: false) == nil,
                   "Pause discards a pending result and blocks future checks.")

        scheduled.resume(at: later)
        guard let resumed = scheduled.start(at: later, isStopped: false) else {
            throw failure("Resume restarts the check.")
        }
        scheduled.cancel()
        scheduled.finish(resumed, result: .success(latest), at: later, isStopped: true)
        try expect(scheduled.preview == nil, "Global stop discards a pending result.")

        scheduled.resume(at: later)
        guard let restarting = scheduled.start(at: later, isStopped: false) else {
            throw failure("Allowing reviews restarts the check.")
        }
        scheduled.revoke()
        scheduled.finish(restarting, result: .success(latest), at: later, isStopped: false)
        try expect(scheduled.scope == nil && scheduled.preview == nil &&
                   scheduled.start(at: later, isStopped: false) == nil, "Revocation discards access and pending results.")

        scheduled.authorize(scope, topic: topic, at: later)
        guard let refused = scheduled.start(at: later, isStopped: false) else {
            throw failure("The reviewed paths can be explicitly authorized again.")
        }
        try Data(changedScope.utf8).write(to: note)
        let changedResult: Result<Data, Error>
        do { changedResult = .success(try await run(refused.arguments)) }
        catch { changedResult = .failure(error) }
        scheduled.finish(refused, result: changedResult, at: later, isStopped: false)
        try expect(scheduled.preview == nil && scheduled.error?.contains("The recorded source scope changed.") == true,
                   "A scheduled check refuses new source paths and publishes no preview.")
        try Data(edited.utf8).write(to: note)

        let movedVault = fixture.appendingPathComponent("Moved vault", isDirectory: true)
        try files.moveItem(at: vault, to: movedVault)
        try files.createSymbolicLink(at: vault, withDestinationURL: movedVault)
        var redirectError = ""
        do { _ = try await run(refused.arguments) }
        catch { redirectError = error.localizedDescription }
        try expect(redirectError.contains("resolved vault"), "A scheduled check refuses a redirected vault.")
        try expect(files.contentsOfDirectory(atPath: movedVault.path) == ["Pilot.md"], "The redirected vault remains intact.")
        try files.removeItem(at: vault)
        try files.copyItem(at: movedVault, to: vault)
        let priorApproval = refused.arguments
        var replacementError = ""
        do { _ = try await run(priorApproval) }
        catch { replacementError = error.localizedDescription }
        try expect(replacementError.contains("The recorded source scope changed."),
                   "A replacement directory needs a fresh review even when the note bytes match.")
        try expect(Data(contentsOf: note) == Data(edited.utf8), "A refused check preserves the replacement note.")
        print("Scheduled wiki opt-in, hourly checks, stale results, scope refusal and vault pinning passed.")
    }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw failure(description) }
    }

    static func failure(_ description: String) -> NSError {
        NSError(domain: "WikiSavedRefreshChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
