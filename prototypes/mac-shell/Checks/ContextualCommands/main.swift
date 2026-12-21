import Foundation
import Darwin

@main
struct ContextualCommandsChecks {
    static func main() async throws {
        if CommandLine.arguments.dropFirst() == ["--interrupt-fixture"] {
            let target = try ContextualTerminal.Remote(alias: "work-server", account: "casey", directory: Data("/data".utf8))
            try await ContextualTerminal.open(remote: target) { document, _ in
                try FileHandle.standardOutput.write(contentsOf: Data(document.path.utf8))
            }
            return
        }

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
        let prefix = "exec /usr/bin/ssh "
        var terminalDocument: URL?
        var remoteCommand: String?
        try await ContextualTerminal.open(remote: destination) { document, _ in
            terminalDocument = document
            try require(document.pathExtension == "command")
            for path in [document.path, document.deletingLastPathComponent().path] {
                try require(manager.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o700)
            }
            let script = try String(contentsOf: document, encoding: .utf8)
            try require(script.components(separatedBy: prefix).count == 2)
            try require(script.contains("'--' 'work-server'"))
            try require(script.contains("'-l' 'casey' '-tt'"))
            try require(script.contains("'StrictHostKeyChecking=yes'"))
            let fixtureScript = script.replacingOccurrences(of: prefix, with: "exec \"$TEST_SSH\" ")
            let opened = try runTerminalCommand(fixtureScript, ssh: ssh, shell: shell)
            try require(opened.status == 0 && opened.output == localPath)
            let replay = try runTerminalCommand(fixtureScript, ssh: ssh, shell: shell)
            try require(replay.status != 0 && replay.output.isEmpty)
            remoteCommand = fixtureScript.split(separator: "\n").last.map(String.init)
        }
        try require(!manager.fileExists(atPath: requireValue(terminalDocument).deletingLastPathComponent().path))

        var rejectedDocument: URL?
        do {
            try await ContextualTerminal.open(remote: destination) { document, onFailure in
                rejectedDocument = document
                DispatchQueue.global().async { onFailure(CocoaError(.fileWriteNoPermission)) }
            }
            throw CocoaError(.validationMissingMandatoryProperty)
        } catch CocoaError.fileWriteNoPermission {}
        try require(!manager.fileExists(atPath: requireValue(rejectedDocument).deletingLastPathComponent().path))

        var ignoredDocument: URL?
        do {
            try await ContextualTerminal.open(remote: destination, launchTimeout: 1) { document, _ in
                ignoredDocument = document
            }
            throw CocoaError(.validationMissingMandatoryProperty)
        } catch ContextualTerminal.RemoteError.commandNotStarted {}
        try require(!manager.fileExists(atPath: requireValue(ignoredDocument).deletingLastPathComponent().path))
        try await checkInterruptedHandoff()

        let brew = folder.appendingPathComponent("brew")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\"\n".utf8).write(to: brew)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brew.path)
        var installCommand: String?
        try await ContextualTerminal.open(approvedCommand: [brew.path, "install", "ffmpeg"]) { installCommand = $0 }
        let installed = try runTerminalCommand(requireValue(installCommand), ssh: ssh, shell: shell)
        try require(installed.status == 0 && installed.output == Data("install\nffmpeg\n".utf8))

        try manager.removeItem(at: folder)
        let missing = try runTerminalCommand(requireValue(remoteCommand), ssh: ssh, shell: shell)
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

    private static func checkInterruptedHandoff() async throws {
        let child = Process()
        let output = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--interrupt-fixture"]
        child.standardOutput = output
        try child.run()
        defer {
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
                child.waitUntilExit()
            }
        }
        let path = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let manager = FileManager.default
        try require(manager.fileExists(atPath: path))
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try require(kill(child.processIdentifier, SIGKILL) == 0)
        child.waitUntilExit()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while manager.fileExists(atPath: directory.path) {
            try require(clock.now < deadline)
            try await Task.sleep(for: .milliseconds(25))
        }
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
