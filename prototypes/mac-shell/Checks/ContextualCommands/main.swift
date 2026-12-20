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

        let shell = root.appendingPathComponent("interactive-shell")
        try Data("#!/bin/sh\n[ \"$1\" = -i ] || exit 2\nprintf '%s' \"$PWD\"\n".utf8).write(to: shell)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let ssh = root.appendingPathComponent("ssh-fixture")
        try Data("#!/bin/sh\nfor command do :; done\nexec /bin/sh -c \"$command\"\n".utf8).write(to: ssh)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ssh.path)
        let destination = try ContextualTerminal.Remote(alias: "work-server", account: "casey", directory: localPath)
        try require(destination.login == "casey@work-server")
        try require(destination.directory == String(decoding: localPath, as: UTF8.self))
        var terminalCommand: String?
        try await ContextualTerminal.open(remote: destination) { terminalCommand = $0 }
        let command = try requireValue(terminalCommand)
        let prefix = "exec /usr/bin/ssh "
        try require(command.hasPrefix(prefix))
        try require(destination.arguments.suffix(3).dropLast() == ["--", "work-server"])
        try require(destination.arguments.prefix(2) == ["-l", "casey"])
        try require(destination.arguments.contains("-tt"))
        try require(destination.arguments.contains("StrictHostKeyChecking=yes"))
        let fixtureCommand = "exec \"$TEST_SSH\" " + command.dropFirst(prefix.count)
        let opened = try runTerminalCommand(fixtureCommand, ssh: ssh, shell: shell)
        try require(opened.status == 0 && opened.output == localPath)

        let brew = folder.appendingPathComponent("brew")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\"\n".utf8).write(to: brew)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        var installCommand: String?
        try await ContextualTerminal.open(approvedCommand: [brew.path, "install", "ffmpeg"]) { installCommand = $0 }
        let installed = try runTerminalCommand(requireValue(installCommand), ssh: ssh, shell: shell)
        try require(installed.status == 0 && installed.output == Data("install\nffmpeg\n".utf8))

        try manager.removeItem(at: folder)
        let missing = try runTerminalCommand(fixtureCommand, ssh: ssh, shell: shell)
        try require(missing.status != 0 && missing.output.isEmpty)

        for (host, account, path) in [
            ("-oProxyCommand", "casey", localPath),
            ("work-server", "casey@other", localPath),
            ("work-server", "casey", Data("relative".utf8)),
            ("work-server", "casey", Data("/line\nbreak".utf8)),
            ("work-server", "casey", Data([47, 255]))
        ] {
            try require((try? ContextualTerminal.Remote(alias: host, account: account, directory: path)) == nil)
        }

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

    private static func requireValue<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw CocoaError(.validationMissingMandatoryProperty) }
        return value
    }

    private static func runTerminalCommand(_ command: String, ssh: URL, shell: URL) throws -> (status: Int32, output: Data) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["SHELL": shell.path, "TEST_SSH": ssh.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}
