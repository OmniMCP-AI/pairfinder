import Darwin
import Foundation
import MachO

public enum ExternalHarness {
    public struct Rename: Equatable, Sendable {
        public let source: String
        public let destination: String
    }

    public enum Failure: LocalizedError, Equatable {
        case invalidSelection, invalidExecutable, unavailable, invalidReply, outsideSelection, revoked, timedOut

        public var errorDescription: String? {
            switch self {
            case .invalidSelection: "Select up to 32 files with supported UTF-8 filenames."
            case .invalidExecutable: "Choose a compatible local executable. If it changed, review it again."
            case .unavailable: "The adapter could not run under the local harness restrictions."
            case .invalidReply: "The adapter returned an invalid or oversized proposal."
            case .outsideSelection: "The proposal exceeds the approved selection or changes folders."
            case .revoked: "This one-time harness approval has ended."
            case .timedOut: "The adapter did not respond within 10 seconds."
            }
        }
    }

    public actor Review {
        public nonisolated let executable: URL
        public nonisolated let payload: String
        private let selection: Set<Data>
        private let identity: ExecutableIdentity
        private var used = false
        private var revoked = false
        private var running: Task<Rename?, Error>?

        public init(executable: URL, names: [String]) throws {
            struct Request: Encodable { let files: [String]; let version = 1 }

            let selection = Set(names.map { Data($0.utf8) })
            guard !names.isEmpty, names.count <= 32, names.count == selection.count,
                  names.allSatisfy(ExternalHarness.isFilename) else { throw Failure.invalidSelection }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(Request(files: names))
            guard data.count <= 4_096 else { throw Failure.invalidSelection }
            guard executable.isFileURL, executable.path.hasPrefix("/"),
                  let resolved = realpath(executable.path, nil) else { throw Failure.invalidExecutable }
            defer { free(resolved) }
            let executable = URL(fileURLWithPath: String(cString: resolved))
            guard let identity = ExecutableIdentity(executable) else { throw Failure.invalidExecutable }

            self.executable = executable
            self.payload = String(decoding: data, as: UTF8.self)
            self.identity = identity
            self.selection = selection
        }

        /// Call only after the user approves the executable and the exact `payload`.
        public func run() async throws -> Rename? {
            try Task.checkCancellation()
            guard !used, !revoked else { throw Failure.revoked }
            used = true
            guard ExecutableIdentity(executable) == identity else { throw Failure.invalidExecutable }
            try Task.checkCancellation()
            let task = Task { [executable, payload, selection] in
                let reply = try await ExternalHarness.execute(executable, payload: Data(payload.utf8))
                return try ExternalHarness.proposal(from: reply, selection: selection)
            }
            running = task
            defer { running = nil }
            let proposal = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard !revoked else { throw Failure.revoked }
            return proposal
        }

        public func revoke() {
            revoked = true
            running?.cancel()
        }
    }

    private struct ExecutableIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(_ url: URL) {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_mode & (S_ISUID | S_ISGID) == 0, access(url.path, X_OK) == 0 else { return nil }
            var magic: UInt32 = 0
            guard read(fd, &magic, MemoryLayout<UInt32>.size) == MemoryLayout<UInt32>.size,
                  [MH_MAGIC, MH_MAGIC_64, MH_CIGAM, MH_CIGAM_64, FAT_MAGIC,
                   FAT_MAGIC_64, FAT_CIGAM, FAT_CIGAM_64].contains(magic) else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private static func isFilename(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".."
            && !name.contains("/") && !name.contains(":")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func proposal(from data: Data, selection: Set<Data>) throws -> Rename? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object.count == 1, let value = object["rename"] else { throw Failure.invalidReply }
        if value is NSNull { return nil }
        guard let rename = value as? [String: String], rename.count == 2,
              let source = rename["source"], let destination = rename["destination"] else { throw Failure.invalidReply }
        let destinationBytes = Data(destination.utf8)
        guard selection.contains(Data(source.utf8)), isFilename(destination),
              !selection.contains(destinationBytes) else { throw Failure.outsideSelection }
        return Rename(source: source, destination: destination)
    }

    private static let sandbox = "/usr/bin/sandbox-exec"
    // dyld opens the root directory while locating the operating system runtime.
    private static let profile = """
        (version 1)
        (deny default)
        (allow process-exec (literal (param "ADAPTER")))
        (allow file-read* (literal (param "ADAPTER")) (subpath "/System/Library") (subpath "/usr/lib"))
        (allow file-read-data (literal "/"))
        """

    private static func execute(_ executable: URL, payload: Data) async throws -> Data {
        try Task.checkCancellation()
        let input = Pipe()
        let output = Pipe()
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0, fcntl(writer, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
        let pid = try spawn(executable, input: input.fileHandleForReading.fileDescriptor,
                            output: output.fileHandleForWriting.fileDescriptor)
        var reaped = false
        defer {
            if !reaped {
                kill(pid, SIGKILL)
                while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
            }
        }
        try input.fileHandleForReading.close()
        try output.fileHandleForWriting.close()
        let sent = payload.withUnsafeBytes { write(writer, $0.baseAddress, $0.count) }
        try input.fileHandleForWriting.close()
        guard sent == payload.count else { throw Failure.unavailable }

        let deadline = ContinuousClock.now + .seconds(10)
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
            let count = read(reader, &chunk, chunk.count)
            if count > 0 {
                guard reply.count + count <= 16_384 else { throw Failure.invalidReply }
                reply.append(contentsOf: chunk.prefix(count))
                continue
            }
            if count == 0 {
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    reaped = true
                    guard status == 0 else { throw Failure.unavailable }
                    return reply
                }
                if waited == -1 && errno != EINTR {
                    reaped = true
                    throw Failure.unavailable
                }
            } else if errno != EAGAIN && errno != EINTR {
                throw Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func spawn(_ executable: URL, input: Int32, output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.unavailable }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.unavailable }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, "/") == 0 else { throw Failure.unavailable }

        let adapterPath: String = executable.path
        let command = [sandbox, "-p", profile, "-D", "ADAPTER=\(adapterPath)",
                       adapterPath, "--pairfinder-request-v1"]
        var arguments = command.map { strdup($0) }
        defer { arguments.forEach { free($0) } }
        guard arguments.allSatisfy({ $0 != nil }) else { throw Failure.unavailable }
        arguments.append(nil)
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        guard posix_spawn(&pid, sandbox, &actions, &attributes, &arguments, &environment) == 0 else {
            throw Failure.unavailable
        }
        return pid
    }
}
