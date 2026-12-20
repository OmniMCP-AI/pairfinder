import Darwin
import Foundation
import PaneNavigation

func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw NSError(domain: "Spring Cleaning preview", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

func fixture() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("cleaning-preview-\(UUID())", isDirectory: true)
    let root = directory.appendingPathComponent("original", isDirectory: true)
    let customer = root.appendingPathComponent("Acme", isDirectory: true)
    try files.createDirectory(at: customer, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }

    let signed = root.appendingPathComponent("Acme signed.pdf")
    let editable = root.appendingPathComponent("Acme proposal.docx")
    let uncertain = customer.appendingPathComponent("scan-017.pdf")
    let excluded = root.appendingPathComponent("Private.pdf")
    let archive = root.appendingPathComponent("Acme approved delivery.zip")
    let originals = [signed, editable, uncertain, excluded, archive]
    let content = Data("original bytes".utf8)
    for file in originals { try content.write(to: file) }
    let linked = root.appendingPathComponent("linked.pdf")
    try files.createSymbolicLink(at: linked, withDestinationURL: signed)
    try check(mkfifo(root.appendingPathComponent("fifo.pdf").path, 0o600) == 0, "Cannot create FIFO fixture.")

    let process = Process()
    let stdout = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    process.arguments = [root.path, "--exclude", excluded.lastPathComponent]
    process.standardOutput = stdout
    try process.run()
    defer {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }
    let json = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try check(process.terminationStatus == 0, "Review adapter failed.")
    let report = try CleaningCommands.decode(CleaningReport.self, from: json)
    let rootBytes = Data(root.path.utf8)

    func source(_ path: [String], under folder: Data = rootBytes) -> CleaningPreviewSource? {
        guard let index = report.entries.firstIndex(where: { $0.path == path }) else { return nil }
        return report.previewSource(root: folder, entryAt: index)
    }

    guard let signedPreview = source([signed.lastPathComponent]),
          let editablePreview = source([editable.lastPathComponent]),
          let uncertainPreview = source(["Acme", uncertain.lastPathComponent]) else {
        throw CocoaError(.fileReadUnknown)
    }
    try check(report.entries.first { $0.path == [editable.lastPathComponent] }?.proposed != nil,
              "The fixture needs a proposed destination distinct from its original.")
    for (preview, original) in [(signedPreview, signed), (editablePreview, editable), (uncertainPreview, uncertain)] {
        let item = try preview.inspect()
        guard let canonical = realpath(original.path, nil) else { throw CocoaError(.fileReadUnknown) }
        defer { free(canonical) }
        try check(item.path == String(cString: canonical), "Preview did not resolve the reviewed original.")
        try check(Data(contentsOf: item) == content, "Preview changed the original bytes.")
    }
    for path in [["Acme"], [excluded.lastPathComponent], [linked.lastPathComponent], ["fifo.pdf"]] {
        try check(report.entries.contains { $0.path == path }, "Fixture entry was never reported.")
        try check(source(path) == nil, "This entry must stay metadata-only: \(path)")
    }

    func reject(_ preview: CleaningPreviewSource?, _ message: String) throws {
        guard let preview else { return }
        let result = Result { try preview.inspect() }
        if case .success = result { try check(false, message) }
    }

    try reject(source([archive.lastPathComponent]), "An archive needs a metadata-only fallback.")
    try content.write(to: signed)
    try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: signed.path)
    try reject(signedPreview, "Changed metadata must require a new review.")
    try files.removeItem(at: editable)
    try reject(editablePreview, "A removed original must be unavailable.")
    try files.createSymbolicLink(at: editable, withDestinationURL: signed)
    try reject(editablePreview, "A symlink replacement must stay unavailable.")

    let movedCustomer = root.appendingPathComponent("moved", isDirectory: true)
    try files.moveItem(at: customer, to: movedCustomer)
    try files.createSymbolicLink(at: customer, withDestinationURL: movedCustomer)
    try reject(uncertainPreview, "A changed parent routed through a link must stay unavailable.")
    try files.removeItem(at: customer)
    try files.moveItem(at: movedCustomer, to: customer)

    try reject(source(["Acme", uncertain.lastPathComponent], under: Data(directory.path.utf8)),
               "Preview accepted a different root from the review.")
    try files.moveItem(at: root, to: directory.appendingPathComponent("former-original"))
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    try reject(uncertainPreview, "Preview accepted a replacement at the reviewed root path.")
}

func reviewedRenames(includeDelivery: Bool) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("cleaning-rename-\(UUID())", isDirectory: true)
    let root = directory.appendingPathComponent("original", isDirectory: true)
    let journal = directory.appendingPathComponent("journal", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }
    var edits = [(source: "Acme proposal.docx", filename: "Editable master.docx", contents: Data("editable original".utf8))]
    if includeDelivery {
        edits.append(("Acme approved delivery.zip", "Approved delivery.zip", Data("original delivery".utf8)))
    }
    for edit in edits { try edit.contents.write(to: root.appendingPathComponent(edit.source)) }
    let signed = root.appendingPathComponent("Acme signed.pdf")
    let signedContents = Data("signed original".utf8)
    try signedContents.write(to: signed)

    let worker = ListingWorker()
    let stdin = Pipe()
    let input = stdin.fileHandleForWriting
    var output = Data()
    var completion: Result<Data, Error>?
    let arguments = [root.path, "--native-review", journal.path].map { Data($0.utf8) }
    worker.submit(executable: CommandLine.arguments[1], arguments: arguments, input: stdin, onData: {
        output.append($0)
    }) { completion = $0 }

    func waitFor(_ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }
    defer {
        try? input.close()
        waitFor { completion != nil }
        worker.cancel()
    }

    func readMessage<T: Decodable>(_ type: T.Type) throws -> T {
        waitFor { output.contains(10) || completion != nil }
        guard let end = output.firstIndex(of: 10) else {
            _ = try completion?.get()
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { output.removeSubrange(...end) }
        return try CleaningCommands.decode(type, from: Data(output[..<end]))
    }

    let report = try readMessage(CleaningReport.self)
    let renames = try edits.map { edit -> CleaningRenameRequest.Rename in
        guard let move = report.plan?.moves.first(where: { $0.source == [edit.source] }) else {
            throw CocoaError(.fileReadUnknown)
        }
        return .init(id: move.id, filename: edit.filename)
    }
    let request = CleaningRenameRequest(renames: renames)
    try input.write(contentsOf: request.message())
    let revised = try readMessage(CleaningRenamePreview.self)
    try check(Set(revised.moves.map(\.destination)) == Set(edits.map { ["Acme", $0.filename] }),
              "Review did not return the edited paths.")
    try check(!files.fileExists(atPath: journal.path) && edits.allSatisfy {
        files.fileExists(atPath: root.appendingPathComponent($0.source).path)
    }, "Reviewing renames must leave files and journal untouched.")

    try input.write(contentsOf: JSONEncoder().encode(revised.selection))
    try input.close()
    _ = try readMessage(CleaningBatch.self)
    waitFor { completion != nil }
    try check(try completion?.get() != nil, "Approval did not complete.")
    for edit in edits {
        try check(try Data(contentsOf: root.appendingPathComponent("Acme/\(edit.filename)")) == edit.contents,
                  "Approval did not move the original bytes to the reviewed destination.")
    }
    try check(try Data(contentsOf: signed) == signedContents, "Approval changed the deselected signed record.")
}

do {
    try fixture()
    try reviewedRenames(includeDelivery: false)
    try reviewedRenames(includeDelivery: true)
    print("Spring Cleaning original content preview and reviewed rename validation passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
