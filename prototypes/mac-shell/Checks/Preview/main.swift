import Foundation
import PaneNavigation

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-preview-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: directory) }
let file = directory.appendingPathComponent("hello.txt")
try Data("hello".utf8).write(to: file)
let details = try PreviewDetails.inspect(rawPath: Data(file.path.utf8))
precondition(details.name == "hello.txt" && details.size == 5 && !details.isDirectory)
do {
    _ = try PreviewDetails.inspect(rawPath: Data(directory.appendingPathComponent("missing").path.utf8))
    fatalError("Missing files must report an error")
} catch {}
var focus = PreviewPaneFocus()
focus.record(.right)
focus.record(nil)
precondition(focus.active == .right, "Preview focus must preserve the last active pane")
focus.record(.left)
precondition(focus.active == .left, "Selecting the left pane must update the active pane")

let started = DispatchSemaphore(value: 0)
let release = DispatchSemaphore(value: 0)
let lock = NSLock()
var loaded: [Data] = []
let stalledPaths = [Data("first stalled lookup".utf8), Data("second stalled lookup".utf8)]
let worker = PreviewWorker { path in
    lock.lock()
    loaded.append(path)
    lock.unlock()
    if stalledPaths.contains(path) {
        started.signal()
        release.wait()
    }
    return details
}
defer {
    worker.cancel()
    release.signal()
    release.signal()
}
var obsoleteDelivered = false
var latestDelivered = false
for path in stalledPaths {
    worker.submit(rawPath: path) { _ in obsoleteDelivered = true }
    precondition(started.wait(timeout: .now() + 5) == .success, "Stalled request did not start")
}
worker.submit(rawPath: Data("intermediate".utf8)) { _ in obsoleteDelivered = true }
worker.submit(rawPath: Data("latest".utf8)) { _ in latestDelivered = true }
release.signal()
let deadline = Date().addingTimeInterval(5)
while !latestDelivered && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
lock.lock()
let observed = loaded
lock.unlock()
precondition(latestDelivered && !obsoleteDelivered, "Only the latest selection may be delivered")
precondition(observed == stalledPaths + [Data("latest".utf8)], "Intermediate requests must not accumulate")
print("Preview checks passed")
