import Foundation
import PaneNavigation

@main
struct WikiSavedRefreshChecks {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else {
            throw failure("Pass the pairfinder-wiki executable and an existing scratch folder.")
        }
        let adapter = CommandLine.arguments[1]
        let scratch = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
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
    }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw failure(description) }
    }

    static func failure(_ description: String) -> NSError {
        NSError(domain: "WikiSavedRefreshChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
