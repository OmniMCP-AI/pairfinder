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
    let draft = customer.appendingPathComponent("draft v1.zip")
    let excluded = root.appendingPathComponent("Private.pdf")
    let archive = root.appendingPathComponent("Acme approved delivery.zip")
    let originals = [signed, editable, uncertain, draft, excluded, archive]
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

    let draftPath = ["Acme", draft.lastPathComponent]
    guard let index = report.entries.firstIndex(where: { $0.path == draftPath }),
          let archiveSource = report.archiveSource(root: rootBytes, entryAt: index) else {
        throw CocoaError(.fileReadUnknown)
    }
    let selection = try archiveSource.archiveSelection()
    try check(selection.path == Data("Acme/draft v1.zip".utf8), "Cold Storage must start with the selected original path.")
    let review = try JSONSerialization.jsonObject(with: json) as? [String: Any]
    let selected = (review?["entries"] as? [[String: Any]])?[index]
    let expected = ["root_identity": review?["root_identity"], "preview_stamp": selected?["preview_stamp"], "size": selected?["size"]]
    let actual = try JSONSerialization.jsonObject(with: selection.review) as? NSDictionary
    try check(actual?.isEqual(to: expected.compactMapValues { $0 }) == true, "Cold Storage needs the original scan identity.")
    for (index, entry) in report.entries.enumerated() where entry.path != draftPath {
        try check(report.archiveSource(root: rootBytes, entryAt: index) == nil, "Cold Storage accepted another entry: \(entry.path)")
    }
    try files.moveItem(at: draft, to: customer.appendingPathComponent("former draft.zip"))
    try content.write(to: draft)
    if case .success = Result(catching: archiveSource.archiveSelection) {
        try check(false, "Cold Storage accepted a replacement with matching bytes.")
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

func reviewedDestinations(includeDelivery: Bool) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("cleaning-destination-\(UUID())", isDirectory: true)
    let root = directory.appendingPathComponent("original", isDirectory: true)
    let journal = directory.appendingPathComponent("journal", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: directory) }
    var edits = [(source: "Acme proposal.docx", destination: ["Acme", "Masters", "Editable master.docx"], contents: Data("editable original".utf8))]
    if includeDelivery {
        edits.append(("Acme approved delivery.zip", ["Acme", "Acme approved delivery.zip"], Data("original delivery".utf8)))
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
    let moves = try edits.map { edit -> CleaningDestinationRequest.Move in
        guard let move = report.plan?.moves.first(where: { $0.source == [edit.source] }) else {
            throw CocoaError(.fileReadUnknown)
        }
        return .init(id: move.id, destination: edit.destination)
    }
    let request = CleaningDestinationRequest(moves: moves)
    try input.write(contentsOf: request.message())
    let revised = try readMessage(CleaningDestinationPreview.self)
    try check(Set(revised.proposedMoves.map(\.destination)) == Set(edits.map(\.destination)),
              "Review did not return the edited paths.")
    try check(!files.fileExists(atPath: journal.path) && edits.allSatisfy {
        files.fileExists(atPath: root.appendingPathComponent($0.source).path)
    }, "Reviewing destinations must leave files and journal untouched.")

    try input.write(contentsOf: JSONEncoder().encode(revised.selection))
    try input.close()
    _ = try readMessage(CleaningBatch.self)
    waitFor { completion != nil }
    try check(try completion?.get() != nil, "Approval did not complete.")
    for edit in edits {
        try check(try Data(contentsOf: root.appendingPathComponent(edit.destination.joined(separator: "/"))) == edit.contents,
                  "Approval did not move the original bytes to the reviewed destination.")
    }
    try check(try Data(contentsOf: signed) == signedContents, "Approval changed the deselected signed record.")
}

func editedHandoff() throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("cleaning-edits-\(UUID())", isDirectory: true)
    let root = directory.appendingPathComponent("original", isDirectory: true)
    let journal = directory.appendingPathComponent("journal", isDirectory: true)
    let unreadable = root.appendingPathComponent("Beta/Private", isDirectory: true)
    try files.createDirectory(at: unreadable, withIntermediateDirectories: true)
    defer {
        _ = chmod(unreadable.path, 0o700)
        try? files.removeItem(at: directory)
    }
    try check(chmod(unreadable.path, 0) == 0, "Could not set permissions on the fixture folder.")

    let draftName = "Acme draft 2.docx"
    let scanName = "scan-017.pdf"
    let originals = ["Acme signed.pdf", "Acme proposal.docx", draftName,
                     "Acme approved delivery.zip", scanName]
    let newFolder = ["Acme", "Drafts"]
    let editedPath = ["Acme", "Drafts", "Working draft.docx"]
    let languageFolder = newFolder + ["Reviewed"]
    let languagePath = languageFolder + [draftName]
    for name in originals {
        try Data(name.utf8).write(to: root.appendingPathComponent(name))
    }

    func checkTree(_ phase: String, draftMoved: Bool = false) throws {
        var rootNames = Set(originals + ["Beta"])
        if draftMoved {
            rootNames.remove(draftName)
            rootNames.formUnion(["Acme", "Reference"])
            try check(try files.contentsOfDirectory(atPath: root.appendingPathComponent("Acme").path) == ["Drafts"]
                      && files.contentsOfDirectory(atPath: root.appendingPathComponent("Acme/Drafts").path) == ["Reviewed"]
                      && files.contentsOfDirectory(atPath: root.appendingPathComponent("Acme/Drafts/Reviewed").path) == [draftName],
                      "\(phase): Only the edited draft belongs in the new folders.")
            try check(try files.contentsOfDirectory(atPath: root.appendingPathComponent("Reference").path) == ["Templates"]
                      && files.contentsOfDirectory(atPath: root.appendingPathComponent("Reference/Templates").path).isEmpty,
                      "\(phase): The selected empty folder tree must exist.")
        }
        try check(Set(try files.contentsOfDirectory(atPath: root.path)) == rootNames,
                  "\(phase): The handoff root has unexpected entries.")
        try check(try files.contentsOfDirectory(atPath: root.appendingPathComponent("Beta").path) == ["Private"],
                  "\(phase): The incomplete Beta branch must stay in place.")
        for name in originals {
            let path = draftMoved && name == draftName ? languagePath.joined(separator: "/") : name
            try check(try Data(contentsOf: root.appendingPathComponent(path)) == Data(name.utf8),
                      "\(phase): \(path) must contain its original bytes.")
        }
    }

    func command(_ arguments: [String]) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        process.arguments = arguments
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "Cleaning command failed.")
        return result
    }

    let initial = try CleaningCommands.decode(CleaningReport.self, from: command([root.path, "--native-review", journal.path]))
    let rootBytes = Data(root.path.utf8)
    if geteuid() != 0 {
        try check(initial.entries.contains { $0.path == ["Beta", "Private"] && $0.status == .unavailable },
                  "The model must report incomplete coverage for Beta.")
    }
    let initialDraft = try initial.entries.first(where: { $0.path == [draftName] }).unwrap()
    let initialScan = try initial.entries.first(where: { $0.path == [scanName] }).unwrap()
    var draft = CleaningDraft()
    try check(initialScan.status == .uncertain, "The handoff scan should need review.")
    try check(initialDraft.proposed == ["Drafts", "Acme", draftName], "The original suggestion should put the draft elsewhere.")
    let moveDraft = try draft.suggestRefinement("Move “Acme draft 2.docx” to Acme/Drafts/", root: rootBytes, report: initial).unwrap()
    try check(moveDraft.message == "Move “Acme draft 2.docx” to “Acme/Drafts/Acme draft 2.docx”."
              && draft.project(root: rootBytes, report: initial).destination(for: initialDraft) == initialDraft.proposed,
              "Interpreting a move should show its exact paths while leaving the draft alone.")
    try draft.useRefinement(moveDraft, root: rootBytes, report: initial)
    let targeted = draft.project(root: rootBytes, report: initial)
    try check(targeted.destination(for: initialDraft) == newFolder + [draftName]
              && targeted.moves.contains { $0.source == [draftName] && targeted.revisedMoves.contains($0.id) },
              "A confirmed language edit should enter the same exact destination review as a direct edit.")
    try checkTree("After the language edit")
    draft.undo()
    let originalFolder = ["Drafts", "Acme"]
    try draft.addFolder(originalFolder, root: rootBytes, report: initial)
    let emptyFolder = ["Reference", "Templates"]
    try draft.addFolder(emptyFolder, root: rootBytes, report: initial)
    try draft.addFolder(["Acme signed.pdf", "Conflict"], root: rootBytes, report: initial)
    let proposedFolders = draft.project(root: rootBytes, report: initial)
    try check(proposedFolders.creatableFolders == [originalFolder, emptyFolder] && proposedFolders.hasConflicts,
              "Standalone folders should be eligible for review while an occupied parent blocks its subtree.")
    draft.undo()
    try draft.relocateFolder(originalFolder, to: newFolder, root: rootBytes, report: initial)
    try check(draft.project(root: rootBytes, report: initial).destination(for: initialDraft) == newFolder + [draftName],
              "A suggested move into the folder should follow the folder edit.")
    draft.undo()

    let unselectedFolder = newFolder + ["Keep for later"]
    let originalUnselectedFolder = originalFolder + ["Keep for later"]
    try draft.addFolder(originalUnselectedFolder, root: rootBytes, report: initial)
    try draft.change(.destination(originalFolder + [draftName]), entry: initialDraft, root: rootBytes, report: initial)
    let conflictingMove = try draft.suggestRefinement("Move Acme draft 2.docx to Acme/Drafts/", root: rootBytes, report: initial).unwrap()
    try check(conflictingMove.conflict == "Move “Acme draft 2.docx” to “Drafts/Acme/Acme draft 2.docx”.",
              "A later language request should surface an existing destination.")
    if case .success = Result(catching: { try draft.useRefinement(moveDraft, root: rootBytes, report: initial) }) {
        try check(false, "An earlier suggestion must not replace a later explicit edit.")
    }
    let keepScan = try draft.suggestRefinement("Leave scan-017.pdf where it is.", root: rootBytes, report: initial).unwrap()
    try check(keepScan.message == "Keep “scan-017.pdf” in its original location."
              && !draft.project(root: rootBytes, report: initial).kept.contains(initialScan.pathBytes),
              "Interpreting the request should name the exact original without changing the draft.")
    try draft.useRefinement(keepScan, root: rootBytes, report: initial)
    let conflictingKeep = try draft.suggestRefinement("Keep scan-017.pdf in place", root: rootBytes, report: initial).unwrap()
    try check(conflictingKeep.conflict == keepScan.message, "Further language requests should keep the existing exclusion.")
    try draft.change(.destination(originalFolder + ["Working draft.docx"]), entry: initialDraft, root: rootBytes, report: initial)
    draft.undo()
    try check(draft.project(root: rootBytes, report: initial).destination(for: initialDraft) == originalFolder + [draftName],
              "Undo should restore the preceding proposed destination.")
    try draft.change(.destination(originalFolder + ["Working draft.docx"]), entry: initialDraft, root: rootBytes, report: initial)

    for invalidDestination in [originalUnselectedFolder, emptyFolder] {
        if case .success = Result(catching: {
            try draft.relocateFolder(originalFolder, to: invalidDestination, root: rootBytes, report: initial)
        }) {
            try check(false, "A proposed folder cannot merge into another proposed folder or move inside itself.")
        }
    }
    try draft.relocateFolder(originalFolder, to: newFolder, root: rootBytes, report: initial)
    let rehomed = draft.project(root: rootBytes, report: initial)
    try check(rehomed.folders == [newFolder, emptyFolder, unselectedFolder]
              && rehomed.destination(for: initialDraft) == editedPath
              && rehomed.kept.contains(initialScan.pathBytes),
              "Moving and renaming a proposed folder should carry the nested folder and edited draft with it.")
    draft.undo()
    let restored = draft.project(root: rootBytes, report: initial)
    try check(restored.folders == [originalFolder, emptyFolder, originalUnselectedFolder]
              && restored.destination(for: initialDraft) == originalFolder + ["Working draft.docx"]
              && restored.kept.contains(initialScan.pathBytes),
              "One Undo Edit should restore the entire proposed subtree.")
    try draft.relocateFolder(originalFolder, to: newFolder, root: rootBytes, report: initial)
    try draft.change(.destination(["Acme signed.pdf"]), entry: initialDraft, root: rootBytes, report: initial)
    let collision = draft.project(root: rootBytes, report: initial)
    try check(collision.conflictedSources.contains(initialDraft.pathBytes)
              && !collision.moves.contains(where: { $0.source == [draftName] })
              && collision.moves.contains(where: { $0.source == ["Acme signed.pdf"] }),
              "The occupied destination must appear immediately and only block the affected move.")
    draft.undo()
    draft.restoreSuggestion(for: initialDraft)
    let finalMove = try draft.suggestRefinement("Move Acme draft 2.docx to Acme/Drafts/Reviewed/", root: rootBytes, report: initial).unwrap()
    try draft.useRefinement(finalMove, root: rootBytes, report: initial)
    try checkTree("After editing the simulation")
    try check(!files.fileExists(atPath: journal.path), "A draft edit must stay out of the journal.")

    let worker = ListingWorker()
    let input = Pipe()
    var output = Data()
    var completion: Result<Data, Error>?
    worker.submit(executable: CommandLine.arguments[1], arguments: [
        root.path, "--drafts-with-customers", "--native-review", journal.path
    ].map { Data($0.utf8) }, input: input, onData: { output.append($0) }) { completion = $0 }
    func waitFor(_ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
    defer {
        try? input.fileHandleForWriting.close()
        waitFor { completion != nil }
        worker.cancel()
    }
    func read<T: Decodable>(_ type: T.Type) throws -> T {
        waitFor { output.contains(10) || completion != nil }
        let end = try output.firstIndex(of: 10).unwrap()
        defer { output.removeSubrange(...end) }
        return try CleaningCommands.decode(type, from: Data(output[..<end]))
    }
    let refined = try read(CleaningReport.self)
    let projection = draft.project(root: rootBytes, report: refined)
    try check(projection.kept.contains(initialScan.pathBytes) && !projection.blocked
              && projection.destination(for: initialScan) == nil
              && !projection.moves.contains { $0.source == [scanName] }
              && !projection.tags.contains { $0.source == [scanName] },
              "Keep in place should survive language refinement.")
    try check(projection.messages.contains(where: { $0.contains(languagePath.joined(separator: "/")) && $0.contains(draftName) }),
              "A new conflicting suggestion must show both paths.")
    let proposed = try projection.moves.first(where: { $0.source == [draftName] }).unwrap()
    let request = CleaningDestinationRequest(moves: [.init(id: proposed.id, destination: proposed.destination)], folders: [emptyFolder])
    try input.fileHandleForWriting.write(contentsOf: request.message())
    let reviewed = try read(CleaningDestinationPreview.self)
    try check(reviewed.proposedMoves.map(\.source) == [[draftName]]
              && reviewed.proposedMoves.map(\.destination) == [languagePath]
              && reviewed.proposedMoves.flatMap(\.creates) == [["Acme"], newFolder, languageFolder]
              && reviewed.proposedFolders == [["Reference"], emptyFolder],
              "Approval must describe the exact move, its required folders, and only the selected standalone folder tree.")
    try checkTree("Before approval")
    try check(!files.fileExists(atPath: journal.path), "Validating the draft must stay out of the journal.")
    try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(reviewed.selection))
    try input.fileHandleForWriting.close()
    let batch = try read(CleaningBatch.self)
    waitFor { completion != nil }
    try check(try completion?.get() != nil, "Approval did not complete.")
    let applied = batch.steps.compactMap(\.action.move)
    try check(batch.steps.count == 6
              && applied.map(\.source) == reviewed.proposedMoves.map(\.source)
              && applied.map(\.destination) == reviewed.proposedMoves.map(\.destination)
              && batch.steps.compactMap(\.action.create).map(\.path) == reviewed.proposedFolders + reviewed.proposedMoves.flatMap(\.creates)
              && batch.steps.allSatisfy { $0.action.tag == nil }
              && batch.steps.allSatisfy { $0.status == .completed },
              "Only the approved steps should run.")
    try checkTree("After approval", draftMoved: true)
    var remaining = draft
    remaining.completed(batch)
    try check(remaining.project(root: rootBytes, report: refined).creatableFolders == [unselectedFolder],
              "The unselected folder must stay available for later review.")
    let undone = try CleaningCommands.decode(CleaningBatch.self, from: command(["--undo", journal.path, batch.id]))
    try check(undone.id == batch.id && undone.steps.count == batch.steps.count
              && undone.steps.allSatisfy { $0.status == .undone }, "Undo must restore the entire approved batch.")
    try checkTree("After grouped Undo")

    try Data("external edit".utf8).write(to: root.appendingPathComponent(draftName))
    let changed = try CleaningCommands.decode(CleaningReport.self, from: command([root.path, "--native-review", journal.path]))
    let stale = draft.project(root: rootBytes, report: changed)
    try check(stale.conflictedSources.contains(initialDraft.pathBytes)
              && !stale.moves.contains(where: { $0.source == [draftName] })
              && stale.moves.contains(where: { $0.source == ["Acme proposal.docx"] }),
              "A changed original must block its edit while leaving other reviewed moves available.")
    let former = directory.appendingPathComponent("former")
    try files.moveItem(at: root, to: former)
    defer {
        try? files.removeItem(at: root)
        try? files.moveItem(at: former, to: root)
    }
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    for name in originals {
        try Data(name.utf8).write(to: root.appendingPathComponent(name))
    }
    let replacement = try CleaningCommands.decode(CleaningReport.self, from: command([root.path, "--native-review", journal.path]))
    try check(draft.project(root: rootBytes, report: replacement).blocked,
              "An edit must stay bound to the same original folder identity.")
    draft.reset()
    try check(!draft.project(root: rootBytes, report: changed).hasConflicts,
              "Reset should let the user review the current originals.")
}

private extension Optional {
    func unwrap() throws -> Wrapped {
        guard let self else { throw CocoaError(.fileReadCorruptFile) }
        return self
    }
}

do {
    try fixture()
    try reviewedDestinations(includeDelivery: false)
    try reviewedDestinations(includeDelivery: true)
    try editedHandoff()
    print("Spring Cleaning preview, edited handoff, exact approval and undo passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
