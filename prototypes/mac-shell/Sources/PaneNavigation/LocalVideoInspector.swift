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
        fileprivate let executable: Executable

        public var executablePath: String { executable.url.path }

        public func arguments(for file: URL) -> [String] {
            switch tool {
            case .ffprobe:
                // Restrict input to the selected container and disable external QuickTime tracks.
                return ["-v", "error", "-protocol_whitelist", "file", "-f", "mov",
                        "-enable_drefs", "0", "-use_absolute_path", "0",
                        "-select_streams", "V:0", "-show_entries", "stream=width,height:format=duration",
                        "-of", "json", "-i", file.path]
            case .spotlight:
                return ["-name", "kMDItemDurationSeconds", "-name", "kMDItemPixelWidth",
                        "-name", "kMDItemPixelHeight", file.path]
            }
        }
    }

    fileprivate struct Executable: Equatable, Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t

        init?(path: String) {
            guard path.hasPrefix("/") else { return nil }
            url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard let info = LocalVideoInspector.localRegularFileInfo(url),
                  FileManager.default.isExecutableFile(atPath: url.path)
            else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    public struct Selection: Sendable {
        public let command: Command?
        public let alternatives: [Command]
        public let explanation: String
        public let installation: Installation?
    }

    public enum Installation: Equatable, Sendable {
        case blockedOffline
        case available
        case homebrew(HomebrewReview)

        public func guide(confirmed: Bool) -> URL? {
            guard confirmed, self != .blockedOffline else { return nil }
            return URL(string: "https://ffmpeg.org/download.html")
        }
    }

    public struct HomebrewReview: Equatable, Sendable {
        public let path: String
        fileprivate let executable: Executable

        public var arguments: [String] { [path, "install", "ffmpeg"] }
    }

    public struct Details: Sendable {
        public let duration: Double
        public let width: Int
        public let height: Int
    }

    public enum Failure: LocalizedError {
        case invalidInput
        case unavailableExecutable(Tool)
        case timedOut
        case excessOutput
        case noMetadata(Tool)

        public var errorDescription: String? {
            switch self {
            case .invalidInput: return "Choose a downloaded MP4, M4V, or MOV regular file on a local volume."
            case .unavailableExecutable(let tool): return "\(tool.name) changed or is no longer executable. Choose the tool again."
            case .timedOut: return "The video inspection timed out."
            case .excessOutput: return "The inspector returned more than 64 KiB of metadata."
            case .noMetadata(.ffprobe): return "ffprobe could not read a video duration and resolution from this file."
            case .noMetadata(.spotlight): return "Spotlight does not have video duration and resolution for this file."
            }
        }
    }

    private let ffprobeDirectories: [String]
    private let spotlightPath: String
    private let homebrewExecutables: [String]
    private let timeLimit: TimeInterval

    public init(
        searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        standardDirectories: [String] = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"],
        spotlightDirectory: String = "/usr/bin",
        homebrewExecutables: [String] = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"],
        timeLimit: TimeInterval = 5
    ) {
        self.ffprobeDirectories = searchPath.split(separator: ":").map(String.init) + standardDirectories
        self.spotlightPath = spotlightDirectory + "/mdls"
        self.homebrewExecutables = homebrewExecutables
        self.timeLimit = timeLimit
    }

    public static func supports(filename: String) -> Bool {
        ["mp4", "m4v", "mov"].contains((filename as NSString).pathExtension.lowercased())
    }

    static func supports(file: URL) -> Bool {
        file.isFileURL && !file.hasDirectoryPath && file.path.hasPrefix("/")
            && supports(filename: file.lastPathComponent) && localRegularFileInfo(file) != nil
    }

    public func resolve(preferred: Tool?, unixOnly: Bool, offlineOnly: Bool = true) -> Selection {
        // Both tools operate on local files. The offline rule also covers the installation handoff.
        let installed = Tool.allCases.compactMap { tool -> Command? in
            guard !unixOnly || tool == .ffprobe else { return nil }
            let candidates = tool == .spotlight ? [spotlightPath] : ffprobeDirectories.map { $0 + "/ffprobe" }
            for path in candidates {
                if let executable = Executable(path: path) {
                    return Command(tool: tool, path: path, executable: executable)
                }
            }
            return nil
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
        let installation = installed.contains { $0.tool == .ffprobe } ? nil : installationOption(offlineOnly: offlineOnly)
        return Selection(command: chosen, alternatives: installed.filter { $0 != chosen },
                         explanation: explanation, installation: installation)
    }

    private func installationOption(offlineOnly: Bool) -> Installation {
        if offlineOnly { return .blockedOffline }
        for path in homebrewExecutables {
            if let executable = Executable(path: path) {
                return .homebrew(HomebrewReview(path: path, executable: executable))
            }
        }
        return .available
    }

    public func approvedHomebrewArguments(reviewing review: HomebrewReview, confirmed: Bool, offlineOnly: Bool) -> [String]? {
        guard confirmed,
              resolve(preferred: .ffprobe, unixOnly: true, offlineOnly: offlineOnly).installation == .homebrew(review)
        else { return nil }
        return review.arguments
    }

    public func inspect(_ file: URL, using command: Command) throws -> Details {
        guard Self.supports(file: file) else { throw Failure.invalidInput }

        guard Executable(path: command.path) == command.executable else {
            throw Failure.unavailableExecutable(command.tool)
        }
        let result = try run(command, arguments: command.arguments(for: file))
        return try metadata(result, tool: command.tool)
    }

    private static func localRegularFileInfo(_ file: URL) -> stat? {
        var info = stat()
        guard lstat(file.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              (try? file.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        else { return nil }
        return info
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
        process.executableURL = command.executable.url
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
