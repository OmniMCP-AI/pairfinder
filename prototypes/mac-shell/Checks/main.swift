import Foundation
import Darwin
import PaneNavigation

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw NSError(domain: message, code: 1) }
}

func runChecks() throws {
    let nonUTF8 = Data([47, 116, 109, 112, 47, 255])
    var navigation = PaneNavigation(path: "/tmp")
    navigation.open(rawPath: nonUTF8)
    navigation.back()
    try check(navigation.path == "/tmp", "back did not restore the previous path")
    navigation.forward()
    try check(navigation.rawPath == nonUTF8, "history lost non-UTF-8 path bytes")
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-worker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let pidPath = directory.appendingPathComponent("pid")
    let script = directory.appendingPathComponent("slow")
    try "#!/bin/sh\nexec >/dev/null 2>&1\necho $$ > '\(pidPath.path)'\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let first = ListingWorker()
    let second = ListingWorker()
    defer { first.cancel(); second.cancel() }
    let streaming = directory.appendingPathComponent("streaming")
    try "#!/bin/sh\nprintf 'f/first\\0'\nexec /bin/sleep 30\n".write(to: streaming, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: streaming.path)
    var received: [ListingRow] = []
    first.submitListing(executable: streaming.path, rawPath: Data("unused".utf8), onRows: { received.append(contentsOf: $0) }) { _ in }
    let streamDeadline = Date().addingTimeInterval(5)
    while received.isEmpty && Date() < streamDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(received.map(\.name) == ["first"], "rows were not delivered before the process finished")
    first.cancel()
    var trailingOutput = Data()
    var trailingResult: Result<Data, Error>?
    first.submit(executable: "/bin/echo", path: "trailing", onStart: {
        Thread.sleep(forTimeInterval: 0.3)
    }, onData: {
        trailingOutput.append($0)
        Thread.sleep(forTimeInterval: 0.3)
    }) { trailingResult = $0 }
    let trailingDeadline = Date().addingTimeInterval(5)
    while trailingResult == nil && Date() < trailingDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(trailingOutput == Data("trailing\n".utf8), "trailing rows were dropped")
    try check((try? trailingResult?.get()) != nil, "delivery time consumed the post-exit drain allowance")
    let failing = directory.appendingPathComponent("failing")
    try "#!/bin/sh\nprintf 'partial\\0'\necho unavailable >&2\nexit 1\n".write(to: failing, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failing.path)
    var partial = Data()
    var failed = false
    first.submit(executable: failing.path, path: "unused", onData: { partial.append($0) }) { result in
        if case .failure = result { failed = true }
    }
    let failureDeadline = Date().addingTimeInterval(5)
    while !failed && Date() < failureDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(failed && partial == Data("partial\0".utf8), "partial rows and failure were not both delivered")

    let records = directory.appendingPathComponent("listing-records")
    let longPath = Data("/path/".utf8) + Data(repeating: 97, count: 20_000) + Data("/folder".utf8)
    let rawFile = Data("/path/".utf8) + Data([255])
    // The first record spans multiple worker reads. The trailing record is incomplete.
    let listing = Data("d".utf8) + longPath + Data([0]) + Data("f".utf8) + rawFile + Data([0, 102])
    try listing.write(to: records)
    var rows: [ListingRow] = []
    var rowsOnMain = true
    var listingResult: Result<Void, Error>?
    first.submitListing(executable: "/bin/cat", rawPath: Data(records.path.utf8), onRows: { batch in
        rowsOnMain = rowsOnMain && Thread.isMainThread
        rows.append(contentsOf: batch)
    }) { listingResult = $0 }
    let listingDeadline = Date().addingTimeInterval(5)
    while listingResult == nil && Date() < listingDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    try check(rowsOnMain && rows.map(\.path) == [longPath, rawFile] && rows.map(\.directory) == [true, false],
              "listing rows were not delivered in order with their original paths and kinds")
    try check(rows.last?.rawName == Data([255]) && rows.last?.name == "[non-UTF-8 name: ff]",
              "listing lost the raw filename or its fallback display name")
    guard case .failure? = listingResult else {
        throw NSError(domain: "truncated listing did not report an error", code: 1)
    }

    try Data("f/good\0x/unknown\0f\0\0u/unsupported\0".utf8).write(to: records)
    var retained: [ListingRow] = []
    var malformedResult: Result<Void, Error>?
    first.submitListing(executable: "/bin/cat", rawPath: Data(records.path.utf8), onRows: { batch in
        retained.append(contentsOf: batch)
    }) { malformedResult = $0 }
    let malformedDeadline = Date().addingTimeInterval(5)
    while malformedResult == nil && Date() < malformedDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    guard case .failure? = malformedResult else {
        throw NSError(domain: "malformed listing did not report an error", code: 1)
    }
    try check(retained.map(\.name) == ["good", "unsupported"] && retained.map(\.supportsFileHandoff) == [true, false],
              "malformed output dropped valid rows or included invalid rows")

    var rawArgumentPassed = false
    first.submit(executable: "/bin/echo", rawPath: nonUTF8) { result in
        if case .success(let data) = result { rawArgumentPassed = data == nonUTF8 + Data([10]) }
    }
    let rawDeadline = Date().addingTimeInterval(5)
    while !rawArgumentPassed && Date() < rawDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(rawArgumentPassed, "listing process did not receive raw path bytes")
    var argumentResult: Result<Data, Error>?
    first.submit(executable: "/usr/bin/printf", arguments: [Data("%s\\n".utf8), nonUTF8, Data("right folder".utf8)]) {
        argumentResult = $0
    }
    let argumentsDeadline = Date().addingTimeInterval(5)
    while argumentResult == nil && Date() < argumentsDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    let output = try argumentResult?.get()
    try check(output == nonUTF8 + Data("\nright folder\n".utf8), "worker changed the comparison arguments")

    let expiredInput = Pipe()
    defer { try? expiredInput.fileHandleForWriting.close() }
    var expiredResult: Result<Data, Error>?
    first.submit(executable: "/usr/bin/true", arguments: [], input: expiredInput) { expiredResult = $0 }
    let expiredDeadline = Date().addingTimeInterval(5)
    while expiredResult == nil && Date() < expiredDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    try check((try? expiredResult?.get()) != nil, "closed approval helper failed to exit")
    var expiredRejected = false
    do { try expiredInput.fileHandleForWriting.write(contentsOf: Data("late approval".utf8)) }
    catch { expiredRejected = true }
    try check(expiredRejected, "the private approval pipe accepted data after the reader exited")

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
    try check(waiting && replacement && !obsolete, "replacement did not supersede the child after both output pipes reached EOF")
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

    let descendantPidPath = directory.appendingPathComponent("descendant-pid")
    let spawning = directory.appendingPathComponent("spawning")
    try "#!/bin/sh\n/bin/sleep 3 &\necho $! > '\(descendantPidPath.path)'\necho parent-complete\n".write(to: spawning, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: spawning.path)
    defer {
        if let text = try? String(contentsOf: descendantPidPath, encoding: .utf8),
           let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let cleanupDeadline = Date().addingTimeInterval(5)
            while kill(pid, 0) == 0 && Date() < cleanupDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            if kill(pid, 0) == 0 { fputs("Descendant still running: \(pid)\n", stderr) }
        }
    }
    var parentFinished = false
    first.submit(executable: spawning.path, path: "unused") { result in
        if case .success(let data) = result { parentFinished = String(data: data, encoding: .utf8) == "parent-complete\n" }
    }
    let parentDeadline = Date().addingTimeInterval(0.8)
    while !parentFinished && Date() < parentDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(parentFinished, "inherited pipes blocked completion after the direct child exited")
    let descendantPid = try Int32(String(contentsOf: descendantPidPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
    try check(kill(descendantPid, 0) == 0, "descendant was not alive during the check")
    var afterDescendant = false
    first.submit(executable: "/bin/echo", path: "next") { result in
        if case .success(let data) = result { afterDescendant = String(data: data, encoding: .utf8) == "next\n" }
    }
    let nextDeadline = Date().addingTimeInterval(0.8)
    while !afterDescendant && Date() < nextDeadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    try check(afterDescendant && kill(descendantPid, 0) == 0, "descendant blocked the replacement listing")
    let cleanupDeadline = Date().addingTimeInterval(5)
    while kill(descendantPid, 0) == 0 && Date() < cleanupDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    try check(kill(descendantPid, 0) == -1 && errno == ESRCH, "test descendant did not exit")
}

do { try runChecks(); print("Listing worker checks passed") }
catch { fputs("\(error)\n", stderr); exit(1) }
