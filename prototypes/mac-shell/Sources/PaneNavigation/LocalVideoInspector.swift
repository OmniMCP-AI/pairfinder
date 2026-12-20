import Darwin
import Foundation

public struct LocalVideoInspector: Sendable {
    public enum Tool: String, CaseIterable, Identifiable, Sendable {
        case ffprobe
        case spotlight

        public var id: String { rawValue }
        public var name: String { self == .ffprobe ? "ffprobe" : "Spotlight (mdls)" }
    }

    public struct Command: Equatable, Sendable {
        public let tool: Tool
        public let path: String
    }

    public struct Selection: Sendable {
        public let command: Command?
        public let alternatives: [Command]
        public let explanation: String
    }

    public struct Details: Sendable {
        public let duration: Double
        public let width: Int
        public let height: Int
    }

    public enum Failure: LocalizedError {
        case invalidInput
        case timedOut
        case excessOutput
        case noMetadata(Tool)

        public var errorDescription: String? {
            switch self {
            case .invalidInput: return "Choose a downloaded MP4, M4V, or MOV regular file on a local volume."
            case .timedOut: return "The video inspection timed out."
            case .excessOutput: return "The inspector returned more than 64 KiB of metadata."
            case .noMetadata(.ffprobe): return "ffprobe could not read a video duration and resolution from this file."
            case .noMetadata(.spotlight): return "Spotlight does not have video duration and resolution for this file."
            }
        }
    }

    private let ffprobeDirectories: [String]
    private let spotlightPath: String
    private let timeLimit: TimeInterval

    public init(
        searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        standardDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"],
        spotlightDirectory: String = "/usr/bin",
        timeLimit: TimeInterval = 5
    ) {
        self.ffprobeDirectories = searchPath.split(separator: ":").map(String.init) + standardDirectories
        self.spotlightPath = spotlightDirectory + "/mdls"
        self.timeLimit = timeLimit
    }

    public static func supports(filename: String) -> Bool {
        ["mp4", "m4v", "mov"].contains((filename as NSString).pathExtension.lowercased())
    }

    static func supports(file: URL) -> Bool {
        file.isFileURL && !file.hasDirectoryPath && file.path.hasPrefix("/")
            && supports(filename: file.lastPathComponent) && isLocalRegularFile(file)
    }

    public func resolve(preferred: Tool?, unixOnly: Bool) -> Selection {
        let installed = Tool.allCases.compactMap { tool -> Command? in
            guard !unixOnly || tool == .ffprobe else { return nil }
            let candidates = tool == .spotlight ? [spotlightPath] : ffprobeDirectories.map { $0 + "/ffprobe" }
            let path = candidates.first { path in
                guard path.hasPrefix("/") else { return false }
                let binary = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                return Self.isLocalRegularFile(binary) && FileManager.default.isExecutableFile(atPath: path)
            }
            return path.map { Command(tool: tool, path: $0) }
        }

        let chosen = if let preferred { installed.first { $0.tool == preferred } } else { installed.first }
        let explanation: String
        if let preferred {
            if chosen != nil { explanation = "\(preferred.name) matches your tool preference." }
            else if unixOnly && preferred == .spotlight { explanation = "Unix tools only excludes Spotlight." }
            else { explanation = "\(preferred.name) was not found in the executable search locations." }
        } else if chosen?.tool == .ffprobe {
            explanation = "ffprobe is installed and reads the selected clip directly."
        } else if chosen?.tool == .spotlight {
            explanation = "ffprobe was unavailable. Spotlight can read indexed video properties."
        } else {
            explanation = "No compatible video metadata command was found."
        }
        return Selection(command: chosen, alternatives: installed.filter { $0 != chosen }, explanation: explanation)
    }

    public func inspect(_ file: URL, using command: Command) throws -> Details {
        guard Self.supports(file: file) else { throw Failure.invalidInput }

        let arguments: [String]
        switch command.tool {
        case .ffprobe:
            // Restrict input to the selected container and disable external QuickTime tracks.
            arguments = ["-v", "error", "-protocol_whitelist", "file", "-f", "mov",
                         "-enable_drefs", "0", "-use_absolute_path", "0",
                         "-select_streams", "V:0", "-show_entries", "stream=width,height:format=duration",
                         "-of", "json", "-i", file.path]
        case .spotlight:
            arguments = ["-name", "kMDItemDurationSeconds", "-name", "kMDItemPixelWidth",
                         "-name", "kMDItemPixelHeight", file.path]
        }
        let result = try run(command, arguments: arguments)
        return try metadata(result, tool: command.tool)
    }

    private static func isLocalRegularFile(_ file: URL) -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0
        else { return false }
        return (try? file.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
    }

    private func metadata(_ data: Data, tool: Tool) throws -> Details {
        let duration: Double?
        let width: Int?
        let height: Int?
        switch tool {
        case .ffprobe:
            struct Probe: Decodable {
                struct Stream: Decodable { let width: Int?; let height: Int? }
                struct Format: Decodable { let duration: String? }
                let streams: [Stream]?
                let format: Format?
            }
            let output = try? JSONDecoder().decode(Probe.self, from: data)
            duration = output?.format?.duration.flatMap(Double.init)
            width = output?.streams?.first?.width
            height = output?.streams?.first?.height
        case .spotlight:
            var values: [String: String] = [:]
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                if parts.count == 2 { values[parts[0]] = parts[1] }
            }
            duration = values["kMDItemDurationSeconds"].flatMap(Double.init)
            width = values["kMDItemPixelWidth"].flatMap(Int.init)
            height = values["kMDItemPixelHeight"].flatMap(Int.init)
        }

        guard let duration, duration.isFinite, duration >= 0,
              let width, width > 0, let height, height > 0 else { throw Failure.noMetadata(tool) }
        return Details(duration: duration, width: width, height: height)
    }

    private func run(_ command: Command, arguments: [String]) throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: command.path)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }
        try? pipe.fileHandleForWriting.close()

        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeLimit
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while descriptor.fd >= 0 || process.isRunning {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timedOut }
            let ready = poll(&descriptor, 1, 25)
            if ready == 0 || (ready == -1 && errno == EINTR) { continue }
            if ready == -1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let count = read(fd, &buffer, buffer.count)
            if count == 0 {
                descriptor.fd = -1
            } else if count > 0 {
                guard data.count + count <= 65_536 else { throw Failure.excessOutput }
                data.append(contentsOf: buffer.prefix(count))
            } else if errno != EAGAIN && errno != EINTR {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.noMetadata(command.tool) }
        return data
    }
}
