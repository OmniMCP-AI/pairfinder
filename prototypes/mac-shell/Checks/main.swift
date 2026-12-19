import Foundation
import Darwin
import PaneNavigation

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: message, code: 1) }
}

func runChecks() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-worker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let pidPath = directory.appendingPathComponent("pid")
    let script = directory.appendingPathComponent("slow")
    try "#!/bin/sh\necho $$ > '\(pidPath.path)'\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let first = ListingWorker()
    let second = ListingWorker()
    defer { first.cancel(); second.cancel() }
    var obsolete = false
    var independent = false
    var replacement = false
    first.submit(executable: script.path, path: "unused") { _ in obsolete = true }
    second.submit(executable: "/bin/echo", path: "independent") { result in
        if case .success(let data) = result { independent = String(data: data, encoding: .utf8) == "independent\n" }
        if case .failure(let error) = result { fputs("Independent listing: \(error)\n", stderr) }
    }
    let deadline = Date().addingTimeInterval(5)
    while (!FileManager.default.fileExists(atPath: pidPath.path) || !independent) && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    try check(independent && FileManager.default.fileExists(atPath: pidPath.path), "independent pane did not complete")
    let pid = try Int32(String(contentsOf: pidPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
    let waiting = first.submit(executable: "/bin/echo", path: "replacement") { result in
        if case .success(let data) = result { replacement = String(data: data, encoding: .utf8) == "replacement\n" }
    }
    let secondDeadline = Date().addingTimeInterval(5)
    while !replacement && Date() < secondDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(waiting && replacement && !obsolete, "replacement did not supersede slow request")
    try check(kill(pid, 0) == -1 && errno == ESRCH, "superseded process not reaped")

    let verbose = directory.appendingPathComponent("verbose")
    try "#!/bin/sh\necho ready\n/usr/bin/head -c 1048576 /dev/zero >&2\n".write(to: verbose, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: verbose.path)
    var verboseFinished = false
    first.submit(executable: verbose.path, path: "unused") { result in
        if case .success(let data) = result { verboseFinished = String(data: data, encoding: .utf8) == "ready\n" }
    }
    let verboseDeadline = Date().addingTimeInterval(5)
    while !verboseFinished && Date() < verboseDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(verboseFinished, "stdout and stderr were not drained concurrently")

    var missingReported = false
    first.submit(executable: directory.appendingPathComponent("missing").path, path: "unused") { result in
        if case .failure = result { missingReported = true }
    }
    let missingDeadline = Date().addingTimeInterval(5)
    while !missingReported && Date() < missingDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(missingReported, "failed spawn was not reported")
}

do { try runChecks(); print("Listing worker checks passed") }
catch { fputs("\(error)\n", stderr); exit(1) }
