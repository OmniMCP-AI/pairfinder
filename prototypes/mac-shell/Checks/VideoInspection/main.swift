import Darwin
import Foundation
import PaneNavigation

struct CheckFailure: Error {
    let message: String
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CheckFailure(message: message) }
}

func run() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("video inspection \(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let video = folder.appendingPathComponent("selected clip $value.mp4")
    try Data("fixture".utf8).write(to: video)
    let source = URL(fileURLWithPath: CommandLine.arguments[0])
    let executable = folder.appendingPathComponent("ffprobe")
    let spotlight = folder.appendingPathComponent("mdls")
    try FileManager.default.copyItem(at: source, to: executable)
    try FileManager.default.copyItem(at: source, to: spotlight)

    let inspector = LocalVideoInspector(searchPath: folder.path, standardDirectories: [], spotlightDirectory: folder.path)
    let selection = inspector.resolve(preferred: nil, unixOnly: false)
    guard let command = selection.command else { throw CheckFailure(message: "No ffprobe discovered") }
    try require(command.path == executable.path, "Installed tool should be discovered without registration")
    try require(selection.alternatives.map(\.tool) == [.spotlight], "The local alternative should be available")
    try require(selection.installation == nil, "An installed ffprobe should need no installation offer")
    try require(command.arguments(for: video).suffix(2) == ["-i", video.path],
                "Command details should show the selected filename as a single argument")
    let details = try inspector.inspect(video, using: command)
    try require(details.duration == 2.5, "Unexpected duration")
    try require(details.width == 640 && details.height == 360, "Unexpected resolution")

    let preferred = inspector.resolve(preferred: .spotlight, unixOnly: false)
    guard let spotlightCommand = preferred.command else { throw CheckFailure(message: "No Spotlight command discovered") }
    try require(spotlightCommand.path == spotlight.path, "Preferred tool should override the automatic choice")
    let indexed = try inspector.inspect(video, using: spotlightCommand)
    try require(indexed.duration == 3.5 && indexed.width == 1920 && indexed.height == 1080, "Unexpected Spotlight details")
    let restricted = inspector.resolve(preferred: .spotlight, unixOnly: true)
    try require(restricted.command == nil && restricted.alternatives == [command], "Unix-only should block Spotlight")

    let second = folder.appendingPathComponent("second.mov")
    let unreadable = folder.appendingPathComponent("broken.mov")
    try Data("second".utf8).write(to: second)
    try Data("broken".utf8).write(to: unreadable)
    let samples: [SelectionVideoDuration.Sample] = [
        .init(name: "First clip", file: video),
        .init(name: "Second clip", file: second),
        .init(name: "Notes.txt", file: folder.appendingPathComponent("Notes.txt")),
        .init(name: "Broken clip", file: unreadable)
    ]
    let mixed = try SelectionVideoDuration.inspect(samples, preferred: nil, unixOnly: false, with: inspector)
    try require(mixed.total == 7 && mixed.measuredCount == 2, "Total should include both measured videos.")
    try require(mixed.unsupportedCount == 1 && mixed.unavailableCount == 1,
                "Distinguish an unsupported selection item from a video without readable metadata.")
    try require(mixed.entries.map(\.name) == samples.map(\.name), "Explain every sample in selection order.")
    let blocked = try SelectionVideoDuration.inspect(samples, preferred: .spotlight, unixOnly: true, with: inspector)
    try require(blocked.total == nil && blocked.tool.command == nil && blocked.unavailableCount == 3,
                "Report the missing chosen capability without silently substituting a tool.")
    try require(blocked.tool.explanation == "Unix tools only excludes Spotlight." && blocked.unsupportedCount == 1,
                "Show the policy reason and distinguish unsupported files even without a usable tool.")
    let largeSelection: [SelectionVideoDuration.Sample] = (0...SelectionVideoDuration.limit).map {
        .init(name: "File \($0)", file: nil)
    }
    let capped = try SelectionVideoDuration.inspect(largeSelection, preferred: nil, unixOnly: false, with: inspector)
    try require(capped.entries.map(\.name) == largeSelection.prefix(SelectionVideoDuration.limit).map(\.name),
                "Inspect only the first samples up to the selection limit.")

    let link = folder.appendingPathComponent("linked clip.mov")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: video)
    do {
        _ = try inspector.inspect(link, using: command)
        throw CheckFailure(message: "Accepted a link in place of the clip")
    } catch LocalVideoInspector.Failure.invalidInput {}

    try Data("oversize".utf8).write(to: video)
    do {
        _ = try inspector.inspect(video, using: command)
        throw CheckFailure(message: "Accepted output beyond the metadata limit")
    } catch LocalVideoInspector.Failure.excessOutput {}

    try Data("timeout".utf8).write(to: video)
    let deadline = LocalVideoInspector(searchPath: folder.path, standardDirectories: [],
                                       spotlightDirectory: folder.path, timeLimit: 0.75)
    do {
        _ = try deadline.inspect(video, using: command)
        throw CheckFailure(message: "Accepted a stalled tool")
    } catch LocalVideoInspector.Failure.timedOut {}
    let pidFile = folder.appendingPathComponent("inspector.pid")
    let pid = try pid_t(String(contentsOf: pidFile, encoding: .utf8))
    try require(pid.map { kill($0, 0) == -1 && errno == ESRCH } == true, "Timed-out CLI process survived")
    try FileManager.default.removeItem(at: pidFile)
    let work = Task.detached {
        try SelectionVideoDuration.inspect(samples, preferred: nil, unixOnly: false, with: inspector)
    }
    defer { work.cancel() }
    let startDeadline = ContinuousClock.now + .seconds(3)
    while !FileManager.default.fileExists(atPath: pidFile.path) && ContinuousClock.now < startDeadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    work.cancel()
    do {
        _ = try await work.value
        throw CheckFailure(message: "Cancelled selection returned a report")
    } catch is CancellationError {}
    let cancelledPID = try pid_t(String(contentsOf: pidFile, encoding: .utf8))
    try require(cancelledPID.map { kill($0, 0) == -1 && errno == ESRCH } == true, "Cancelled CLI process survived")

    try Data("fixture".utf8).write(to: video)
    let replacement = folder.appendingPathComponent("replacement probe")
    try FileManager.default.copyItem(at: source, to: replacement)
    try FileManager.default.removeItem(at: executable)
    try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: replacement)
    var staleFailure: String?
    do {
        _ = try inspector.inspect(video, using: command)
    } catch {
        staleFailure = error.localizedDescription
    }
    try require(staleFailure == "ffprobe changed or is no longer executable. Choose the tool again.",
                "Inspection should reject a changed executable with an actionable message")

    try FileManager.default.removeItem(at: executable)
    try Data("nonexecutable".utf8).write(to: executable)
    let unavailable = inspector.resolve(preferred: .ffprobe, unixOnly: false)
    try require(unavailable.command == nil && unavailable.alternatives == [spotlightCommand],
                "Missing preference should disclose the alternative and await an explicit choice")
    try require(inspector.resolve(preferred: nil, unixOnly: true).command == nil,
                "A non-executable ffprobe should be ignored")
    try require(inspector.resolve(preferred: nil, unixOnly: false).command == spotlightCommand,
                "Automatic selection should use Spotlight when ffprobe is missing")

    let offline = inspector.resolve(preferred: .ffprobe, unixOnly: false, offlineOnly: true)
    try require(offline.command == nil && offline.alternatives == [spotlightCommand],
                "Offline-only should preserve allowed installed tools")
    try require(offline.installation == .blockedOffline && offline.installation?.guide(confirmed: true) == nil,
                "Offline-only should prevent the external installation handoff even after confirmation")
    let online = inspector.resolve(preferred: .ffprobe, unixOnly: false, offlineOnly: false)
    try require(online.installation?.guide(confirmed: false) == nil,
                "Declining installation should leave no external action to perform")
    try require(online.installation?.guide(confirmed: true)?.absoluteString == "https://ffmpeg.org/download.html",
                "Confirming installation should offer the official FFmpeg download page")

    let brew = folder.appendingPathComponent("package manager's brew")
    try FileManager.default.copyItem(at: source, to: brew)
    let withHomebrew = LocalVideoInspector(searchPath: folder.path, standardDirectories: [],
                                           spotlightDirectory: folder.path, homebrewExecutables: [brew.path])
    let install = withHomebrew.resolve(preferred: .ffprobe, unixOnly: true, offlineOnly: false)
    guard case .homebrew(let review) = install.installation else {
        throw CheckFailure(message: "An installed package manager should offer to install missing ffprobe")
    }
    try require(withHomebrew.approvedHomebrewArguments(reviewing: review, confirmed: false, offlineOnly: false) == nil,
                "Declining the package manager review should offer no command to launch")
    try require(withHomebrew.approvedHomebrewArguments(reviewing: review, confirmed: true, offlineOnly: true) == nil,
                "Switching to Offline only should invalidate the package manager review")
    try require(withHomebrew.approvedHomebrewArguments(reviewing: review, confirmed: true, offlineOnly: false)
                == [brew.path, "install", "ffmpeg"],
                "Approval should launch only the selected package, with a literal package manager path")
    _ = try FileManager.default.replaceItemAt(brew, withItemAt: replacement)
    try require(withHomebrew.approvedHomebrewArguments(reviewing: review, confirmed: true, offlineOnly: false) == nil,
                "A replacement package manager should require renewed review")
}

func runFixture() throws {
    let args = CommandLine.arguments
    guard let input = args.last,
          ["selected clip $value.mp4", "second.mov", "broken.mov"].contains(URL(fileURLWithPath: input).lastPathComponent)
    else { exit(2) }
    if args[1] == "-name" {
        print("""
        kMDItemDurationSeconds = 3.5
        kMDItemPixelHeight     = 1080
        kMDItemPixelWidth      = 1920
        """)
        return
    }
    guard args.contains("mov"), args.contains("file"),
          let references = args.firstIndex(of: "-enable_drefs"), args[references + 1] == "0"
    else { exit(2) }
    switch try String(contentsOfFile: input, encoding: .utf8) {
    case "fixture":
        print("""
        {"streams":[{"width":640,"height":360}],"format":{"duration":"2.5"}}
        """)
    case "second":
        print("""
        {"streams":[{"width":640,"height":360}],"format":{"duration":"4.5"}}
        """)
    case "oversize":
        print(String(repeating: "x", count: 70_000))
    case "timeout":
        let pidFile = URL(fileURLWithPath: input).deletingLastPathComponent().appendingPathComponent("inspector.pid")
        try String(getpid()).write(to: pidFile, atomically: true, encoding: .utf8)
        while true { pause() }
    default:
        exit(2)
    }
}

if CommandLine.arguments.count > 1 {
    try runFixture()
} else {
    try await run()
    print("Local video inspection checks passed")
}
