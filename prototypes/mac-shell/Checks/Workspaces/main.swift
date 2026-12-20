import Foundation
import Darwin
import PaneNavigation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw NSError(domain: message, code: 1) }
}

@MainActor
func checkNamedWorkspaceRestoresIndependentHistoryAndFocus(at file: URL) throws {
    var left = PaneNavigation(path: "/left/start")
    left.open("/left/current")
    left.open("/left/next")
    left.back()
    var right = PaneNavigation(path: "/right/start")
    right.open("/right/current")

    let library = WorkspaceLibrary(file: file)
    try library.save(name: "Research", left: left, right: right, focus: .right)
    try library.save(name: "Inbox", left: right, right: left, focus: .left)
    left.open("/left/elsewhere")

    let reopened = try WorkspaceLibrary(file: file).list()
    try expect(reopened.count == 2, "both workspaces should survive reopening the library")
    guard let research = reopened.first(where: { $0.name == "Research" }),
          let inbox = reopened.first(where: { $0.name == "Inbox" }) else {
        throw NSError(domain: "the saved workspace names should survive reopening", code: 1)
    }
    try expect(research.focus == .right && inbox.focus == .left, "each workspace should remember its own focus")
    try expect(research.left.path == "/left/current" && research.right.path == "/right/current",
               "Research should reopen the saved locations")
    try expect(inbox.left.path == "/right/current" && inbox.right.path == "/left/current",
               "Inbox should reopen its own locations")

    var restoredLeft = research.left
    var restoredRight = research.right
    restoredLeft.forward()
    try expect(restoredLeft.path == "/left/next", "the left forward history should survive reopening")
    restoredRight.back()
    try expect(restoredRight.path == "/right/start", "the right back history should survive reopening")
    restoredLeft.back()
    restoredLeft.back()
    try expect(restoredLeft.path == "/left/start", "the left back history should survive reopening")
    try expect(!restoredRight.canGoBack && restoredRight.canGoForward, "changing the left history should leave the right history alone")
}

@MainActor
func checkRelativeLocationsRestoreFromAnotherWorkingDirectory(in directory: URL) throws {
    let manager = FileManager.default
    let original = manager.currentDirectoryPath
    defer { _ = manager.changeCurrentDirectoryPath(original) }
    try expect(manager.changeCurrentDirectoryPath(directory.path), "could not enter the fixture directory")
    let physicalDirectory = manager.currentDirectoryPath
    var left = PaneNavigation(path: "before")
    left.open("current")
    let file = directory.appendingPathComponent("relative.json")
    try WorkspaceLibrary(file: file).save(name: "Relative", left: left, right: left, focus: .left)

    try expect(manager.changeCurrentDirectoryPath("/"), "could not change the working directory")
    let workspaces = try WorkspaceLibrary(file: file).list()
    guard var restored = workspaces.first?.left else { throw NSError(domain: "missing saved relative workspace", code: 1) }
    try expect(restored.path == physicalDirectory + "/current", "reopening should use the original working directory")
    restored.back()
    try expect(restored.path == physicalDirectory + "/before", "back should use the original working directory")
}

@MainActor
func checkUnavailableLocationKeepsTheOtherPaneUsable(in directory: URL, adapter: String) throws {
    let gone = Data(directory.appendingPathComponent("disconnected-").path.utf8) + Data([255])
    let available = directory.appendingPathComponent("available")
    try FileManager.default.createDirectory(at: available, withIntermediateDirectories: false)
    let file = available.appendingPathComponent("visible.txt")
    try Data().write(to: file)

    var left = PaneNavigation(path: directory.path)
    left.open(rawPath: gone)
    let library = WorkspaceLibrary(file: directory.appendingPathComponent("unavailable.json"))
    try library.save(name: "Unavailable", left: left, right: PaneNavigation(path: available.path), focus: .left)
    guard let workspace = try library.list().first else { throw NSError(domain: "missing saved unavailable workspace", code: 1) }
    try expect(workspace.left.rawPath == gone, "the unavailable location should preserve its original bytes")
    var backedUp = workspace.left
    backedUp.back()
    try expect(backedUp.path == directory.path, "the unavailable pane should retain a location to go back to")

    let leftWorker = ListingWorker()
    let rightWorker = ListingWorker()
    defer { leftWorker.cancel(); rightWorker.cancel() }
    var leftListing: Result<Data, Error>?
    var rightListing: Result<Data, Error>?
    leftWorker.submit(executable: adapter, rawPath: workspace.left.rawPath) { leftListing = $0 }
    rightWorker.submit(executable: adapter, rawPath: workspace.right.rawPath) { rightListing = $0 }
    let deadline = Date().addingTimeInterval(5)
    while (leftListing == nil || rightListing == nil) && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    guard case .failure? = leftListing, case .success(let rows)? = rightListing else {
        throw NSError(domain: "the unavailable pane should report an error while the other pane lists its location", code: 1)
    }
    try expect(rows == Data("f\(file.path)\0".utf8), "the available pane should show its own file")
}

@MainActor
func checkConcurrentProcessesKeepEachSave(at file: URL) throws {
    let gate = Pipe()
    var workers: [Process] = []
    defer {
        try? gate.fileHandleForWriting.close()
        for worker in workers where worker.isRunning {
            kill(worker.processIdentifier, SIGKILL)
            worker.waitUntilExit()
        }
    }
    let prefixes = ["First", "Second"]
    for prefix in prefixes {
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        worker.arguments = ["--write-workspaces", file.path, prefix]
        worker.standardInput = gate.fileHandleForReading
        try worker.run()
        workers.append(worker)
    }
    try gate.fileHandleForWriting.close()
    let deadline = Date().addingTimeInterval(10)
    while workers.contains(where: \.isRunning) && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    try expect(workers.allSatisfy { !$0.isRunning && $0.terminationStatus == 0 },
               "both workspace writer processes should finish successfully")
    let names = try WorkspaceLibrary(file: file).list().map(\.name)
    let expected = prefixes.flatMap { prefix in (0..<20).map { "\(prefix) \($0)" } }
    try expect(names.sorted() == expected.sorted(), "concurrent processes should keep each successful workspace save")
}

@MainActor
func runWriter(file: String, prefix: String) throws {
    _ = try FileHandle.standardInput.readToEnd()
    let library = WorkspaceLibrary(file: URL(fileURLWithPath: file))
    let left = PaneNavigation(path: "/workspace-left")
    let right = PaneNavigation(path: "/workspace-right")
    for number in 0..<20 {
        try library.save(name: "\(prefix) \(number)", left: left, right: right, focus: .left)
    }
}

@MainActor
func runChecks() throws {
    guard CommandLine.arguments.count == 2 else { throw NSError(domain: "pass the absolute path to pairfinder-list", code: 1) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-workspaces-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try checkNamedWorkspaceRestoresIndependentHistoryAndFocus(at: directory.appendingPathComponent("named.json"))
    try checkRelativeLocationsRestoreFromAnotherWorkingDirectory(in: directory)
    try checkUnavailableLocationKeepsTheOtherPaneUsable(in: directory, adapter: CommandLine.arguments[1])
    let concurrentFile = directory.appendingPathComponent("first-save/workspaces.json")
    try checkConcurrentProcessesKeepEachSave(at: concurrentFile)
}

@main
struct WorkspaceChecks {
    @MainActor
    static func main() {
        do {
            let arguments = CommandLine.arguments
            if arguments.count == 4 && arguments[1] == "--write-workspaces" {
                try runWriter(file: arguments[2], prefix: arguments[3])
            } else {
                try runChecks()
                print("Named workspace checks passed")
            }
        } catch { fputs("\(error)\n", stderr); exit(1) }
    }
}
