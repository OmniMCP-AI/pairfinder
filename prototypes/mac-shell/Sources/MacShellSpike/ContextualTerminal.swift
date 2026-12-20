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

    private enum RemoteError: LocalizedError {
        case invalidLogin, invalidDirectory, unresolvedAccount, launchFailed

        var errorDescription: String? {
            switch self {
            case .invalidLogin: return "The SSH host alias or account is invalid."
            case .invalidDirectory: return "Choose an absolute remote folder with a UTF-8 name and no control characters."
            case .unresolvedAccount: return "PairFinder couldn’t resolve the account from your OpenSSH configuration."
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
    static func open(remote: Remote, handoff: (String) async throws -> Void = openCommandInTerminal) async throws {
        try await handoff("exec \(ssh) \(shellCommand(remote.arguments))")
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

    private static func openInTerminal(_ folder: URL) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw CocoaError(.fileNoSuchFile)
        }
        _ = try await NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: .init())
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
