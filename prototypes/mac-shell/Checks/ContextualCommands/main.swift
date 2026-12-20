import Foundation
import Darwin

@main
struct ContextualCommandsChecks {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("contextual-commands-\(UUID())")
        let folder = root.appendingPathComponent("Quotes ' * $ ; # 雪", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        let local = try SendToDestination(local: folder)
        let remote = try SendToDestination(alias: "work-server", account: "casey", directory: "/data/a 'literal' path")
        let saved = try JSONEncoder().encode([local, remote])
        try require(JSONDecoder().decode([SendToDestination].self, from: saved) == [local, remote])
        try require(local.name == "Quotes ' * $ ; # 雪")
        try require(remote.name == "casey@work-server · /data/a 'literal' path")
        for (host, account, directory) in [
            ("-oProxyCommand", "casey", "/data"),
            ("work-server", "-bad", "/data"),
            ("work-server", "casey@other", "/data"),
            ("work-server", "casey", "relative"),
            ("work-server", "casey", "/bad\0path")
        ] {
            try require((try? SendToDestination(alias: host, account: account, directory: directory)) == nil)
        }

        let localPath = try DesktopFolderRequest(urls: [folder]).left
        var handedOff: URL?
        try await ContextualTerminal.open(at: localPath) { handedOff = $0 }
        try require(handedOff.map { Data($0.path.utf8) } == localPath)
        try manager.removeItem(at: folder)

        for path in [localPath, Data("/bad\0path".utf8), Data("-relative/path".utf8)] {
            do {
                try await ContextualTerminal.open(at: path) { _ in
                    fputs("An invalid request reached the terminal handoff\n", stderr)
                    exit(1)
                }
            } catch {
                continue
            }
            throw CocoaError(.fileReadInvalidFileName)
        }
        print("Saved destinations and contextual Terminal checks passed")
    }

    private static func require(_ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() { throw CocoaError(.validationMissingMandatoryProperty) }
    }
}
