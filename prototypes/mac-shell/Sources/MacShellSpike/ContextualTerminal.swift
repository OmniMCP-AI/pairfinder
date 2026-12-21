import AppKit

enum ContextualTerminal {
    struct Remote {
        let alias: String
        let account: String
        let directory: String
        var login: String { "\(account)@\(alias)" }

        init(alias: String, account: String, directory: Data) throws {
            guard SendToDestination.validSSHName(alias), SendToDestination.validSSHName(account) else {
                throw RemoteError.invalidLogin
            }
            guard SendToDestination.validSSHDirectory(directory),
                  let path = String(data: directory, encoding: .utf8),
                  path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw RemoteError.invalidDirectory
            }
            self.alias = alias
            self.account = account
            self.directory = path
        }

        var arguments: [String] {
            // OpenSSH passes one command to the remote login shell. Encode the path as octal
            // so no part of the filename can become shell syntax in either shell.
            let path = directory.utf8.map { String(format: "\\0%03o", $0) }.joined()
            let command = """
            /bin/sh -c 'path=$(printf "%b" "\(path)") && cd "$path" && exec "${SHELL:-/bin/sh}" -i'
            """
            return [
                "-l", account, "-tt", "-S", "none",
                "-o", "BatchMode=yes",
                "-o", "StrictHostKeyChecking=yes",
                "-o", "NoHostAuthenticationForLocalhost=no",
                "-o", "VerifyHostKeyDNS=no",
                "-o", "UpdateHostKeys=no",
                "-o", "ClearAllForwardings=yes",
                "-o", "ForwardAgent=no",
                "-o", "ForwardX11=no",
                "-o", "Tunnel=no",
                "-o", "ForkAfterAuthentication=no",
                "-o", "PermitLocalCommand=no",
                "-o", "RemoteCommand=none",
                "-o", "SessionType=default",
                "-o", "StdinNull=no",
                "-o", "ConnectTimeout=10",
                "-o", "ServerAliveInterval=5",
                "-o", "ServerAliveCountMax=2",
                "--", alias, command
            ]
        }
    }

    enum RemoteError: LocalizedError {
        case invalidLogin, invalidDirectory, unresolvedAccount, commandNotStarted, launchFailed

        var errorDescription: String? {
            switch self {
            case .invalidLogin: return "The SSH host alias or account is invalid."
            case .invalidDirectory: return "Choose an absolute remote folder with a UTF-8 name and no control characters."
            case .unresolvedAccount: return "PairFinder couldn’t resolve the account from your OpenSSH configuration."
            case .commandNotStarted: return "Terminal didn’t start the SSH command. Try opening it again."
            case .launchFailed: return "PairFinder couldn’t open Terminal. Check Terminal access under System Settings → Privacy & Security → Automation."
            }
        }
    }

    private static let ssh = "/usr/bin/ssh"

    static func configuredAccount(for alias: String) async throws -> String {
        guard SendToDestination.validSSHName(alias) else { throw RemoteError.invalidLogin }
        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: ssh)
            process.arguments = ["-G", "-T", "-s", "-o", "RemoteCommand=none", "--", alias, "sftp"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let configuration = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let user = configuration.split(separator: "\n").first(where: { $0.hasPrefix("user ") }) else {
                throw RemoteError.unresolvedAccount
            }
            let account = String(user.dropFirst(5))
            guard SendToDestination.validSSHName(account) else { throw RemoteError.unresolvedAccount }
            return account
        }.value
    }

    @MainActor
    static func open(
        remote: Remote,
        launchTimeout: Int = 10,
        handoff: (URL, @escaping @Sendable (Error) -> Void) throws -> Void = openDocumentInTerminal
    ) async throws {
        try Task.checkCancellation()
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("pairfinder-terminal-\(UUID())", isDirectory: true)
        let document = directory.appendingPathComponent("PairFinder-SSH.command")
        let claimed = directory.appendingPathComponent("started")
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let lease = Pipe()
        defer {
            try? manager.removeItem(at: document)
            try? manager.removeItem(at: directory)
            try? lease.fileHandleForWriting.close()
        }

        // EOF signals that PairFinder exited. The timeout also covers a hung open request.
        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/bin/bash")
        cleanup.arguments = [
            "-c",
            #"""
            read -r -t "$1" unused
            /bin/rm -f "$2" "$3"
            /bin/rmdir "$4"
            """#,
            "pairfinder-terminal-cleanup", String(launchTimeout + 1), document.path, claimed.path, directory.path
        ]
        cleanup.environment = [:]
        cleanup.standardInput = lease
        cleanup.standardOutput = FileHandle.nullDevice
        cleanup.standardError = FileHandle.nullDevice
        try cleanup.run()

        // The rename acknowledges the start and lets only one invocation reach SSH.
        let script = """
        #!/bin/sh
        /bin/mv -f \(shellCommand([document.path, claimed.path])) || exit 1
        exec \(ssh) \(shellCommand(remote.arguments))
        """
        try Data((script + "\n").utf8).write(to: document, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: document.path)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(launchTimeout))
        try Task.checkCancellation()
        var launchError: Error?
        try handoff(document) { error in
            Task { @MainActor in launchError = error }
        }
        while !manager.fileExists(atPath: claimed.path) {
            if let launchError { throw launchError }
            guard clock.now < deadline else { throw RemoteError.commandNotStarted }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @MainActor
    static func open(approvedCommand: [String], handoff: (String) async throws -> Void = openCommandInTerminal) async throws {
        try await handoff(shellCommand(approvedCommand))
    }

    private static func shellCommand(_ arguments: [String]) -> String {
        arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
    }

    @MainActor
    static func open(at path: Data, handoff: (URL) async throws -> Void = openInTerminal) async throws {
        let folder = try await Task.detached(priority: .userInitiated) {
            guard path.first == 47, !path.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
            let bytes = path.map(CChar.init(bitPattern:)) + [0]
            let url = bytes.withUnsafeBufferPointer { buffer in
                URL(fileURLWithFileSystemRepresentation: buffer.baseAddress!, isDirectory: true, relativeTo: nil)
            }
            _ = try DesktopFolderRequest.folderPath(url)
            return url
        }.value
        try await handoff(folder)
    }

    private static func openInTerminal(_ item: URL) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw CocoaError(.fileNoSuchFile)
        }
        _ = try await NSWorkspace.shared.open([item], withApplicationAt: terminal, configuration: .init())
    }

    private static func openDocumentInTerminal(_ document: URL, onFailure: @escaping @Sendable (Error) -> Void) throws {
        guard let applications = FileManager.default.urls(for: .applicationDirectory, in: .systemDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        let terminal = applications.appendingPathComponent("Utilities/Terminal.app", isDirectory: true)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open([document], withApplicationAt: terminal, configuration: configuration) { _, error in
            if let error { onFailure(error) }
        }
    }

    private static func openCommandInTerminal(_ command: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let script = """
            on run argv
                tell application id "com.apple.Terminal"
                    do script (item 1 of argv)
                    activate
                end tell
            end run
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, command]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RemoteError.launchFailed }
        }.value
    }
}
