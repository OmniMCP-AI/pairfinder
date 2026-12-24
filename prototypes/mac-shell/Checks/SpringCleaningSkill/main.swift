import Foundation

func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw NSError(domain: "Spring Cleaning skill fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

func reviewOutput(_ arguments: [Data]) throws -> Data {
    let adapter = Process()
    let stdout = Pipe()
    adapter.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    adapter.arguments = arguments.map { String(decoding: $0, as: UTF8.self) }
    adapter.standardOutput = stdout
    try adapter.run()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    adapter.waitUntilExit()
    try check(adapter.terminationStatus == 0, "The built-in adapter rejected the approved preview.")
    return output
}

func applyCorrectedGrouping(_ arguments: [Data], journal: URL) throws -> CleaningBatch {
    let adapter = Process()
    let input = Pipe()
    let stdout = Pipe()
    adapter.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    adapter.arguments = arguments.map { String(decoding: $0, as: UTF8.self) } + ["--native-review", journal.path]
    adapter.standardInput = input
    adapter.standardOutput = stdout
    try adapter.run()
    defer {
        try? input.fileHandleForWriting.close()
        adapter.waitUntilExit()
    }

    let output = stdout.fileHandleForReading
    var line = Data()
    while let byte = try output.read(upToCount: 1), !byte.isEmpty, byte.first != 10 {
        line.append(byte)
    }
    let review = try CleaningCommands.decode(CleaningReport.self, from: line)
    guard let move = review.plan?.moves.first(where: { $0.source == ["Private draft.docx"] }) else {
        throw CocoaError(.featureUnsupported)
    }
    try check(move.destination == ["Private", "Drafts", "Private draft.docx"],
              "The corrected plan should group the draft under its customer.")
    var selection = try JSONEncoder().encode(CleaningSelection(selected: [move.id]))
    selection.append(10)
    try input.fileHandleForWriting.write(contentsOf: selection)
    try input.fileHandleForWriting.close()
    let result = output.readDataToEndOfFile()
    adapter.waitUntilExit()
    try check(adapter.terminationStatus == 0, "Applying the corrected plan failed.")
    return try CleaningCommands.decode(CleaningBatch.self, from: result)
}

func samplePreview(for review: SkillReview) throws -> SkillSampleSelection.Preview {
    let selection = try SkillSampleSelection(review: review)
    guard let arguments = selection.request.reviewArguments(
        folderApproved: true, draftsWithCustomers: nil, exclusions: "", purposeStorage: nil
    ) else { throw CocoaError(.featureUnsupported) }
    return try selection.preview(from: reviewOutput(arguments))
}

func checkMCPExport(_ document: Data, grouping: String) throws {
    guard CommandLine.arguments.count > 2 else { return }
    let fixture = URL(fileURLWithPath: CommandLine.arguments[2])
        .appendingPathComponent(grouping)
        .appendingPathComponent("SKILL.md")
    try check(document == Data(contentsOf: fixture), "The Swift export differs from the MCP interoperability fixture.")
}

func runFixture() throws {
    let files = FileManager.default
    let fixture = files.temporaryDirectory.appendingPathComponent("spring-cleaning-skill-\(UUID().uuidString)")
    try files.createDirectory(at: fixture, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: fixture) }

    let source = fixture.appendingPathComponent("private-original-folder")
    let recipient = fixture.appendingPathComponent("recipient-folder")
    let original = SpringCleaningRequest(root: Data(source.path.utf8))
    let journal = fixture.appendingPathComponent("private-journal")
    let purposeStorage = fixture.appendingPathComponent("private-purpose-store")
    try files.createDirectory(at: source, withIntermediateDirectories: false)
    try files.createDirectory(at: source.appendingPathComponent("private-exclusion"), withIntermediateDirectories: false)
    try Data("synthetic document".utf8).write(to: source.appendingPathComponent("Private draft.docx"))
    try Data().write(to: source.appendingPathComponent("Private signed.pdf"))
    let originalArguments = original.reviewArguments(
        folderApproved: false, draftsWithCustomers: nil, exclusions: "private-exclusion",
        purposeStorage: purposeStorage.path
    )
    guard let originalArguments else { throw CocoaError(.featureUnsupported) }
    try check(originalArguments.contains(Data("--purpose-storage".utf8)), "Built-in review still reads purpose.")
    let originalReview = try CleaningCommands.decode(CleaningReport.self, from: reviewOutput(originalArguments))
    let originalDraft = originalReview.entries.first { $0.path == ["Private draft.docx"] }
    try check(originalDraft?.proposed == ["Drafts", "Private", "Private draft.docx"],
              "The initial review should group drafts together before the correction.")

    let correctedRecipe = SpringCleaningSkill.Recipe(draftsWithCustomers: true)
    guard let correctedArguments = original.reviewArguments(
        folderApproved: false, draftsWithCustomers: correctedRecipe.draftsWithCustomers, exclusions: "private-exclusion",
        purposeStorage: purposeStorage.path
    ) else { throw CocoaError(.featureUnsupported) }
    let batch = try applyCorrectedGrouping(correctedArguments, journal: journal)
    let destination = source.appendingPathComponent("Private/Drafts/Private draft.docx")
    try check(files.fileExists(atPath: destination.path), "The approved correction did not apply.")
    guard let completedRecipe = correctedRecipe.afterApplying(batch) else {
        throw NSError(domain: "Spring Cleaning skill fixture", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "The successful correction lost its export recipe."])
    }
    let incomplete = CleaningBatch(id: batch.id, rootDisplay: batch.rootDisplay, steps: [])
    try check(correctedRecipe.afterApplying(incomplete) == nil, "An empty result counted as a successful correction.")
    if let completedStep = batch.steps.first {
        let skipped = CleaningBatch.Step(action: completedStep.action, status: .skipped, message: nil,
                                         restoreConflict: nil, restorePath: nil)
        let partial = CleaningBatch(id: batch.id, rootDisplay: batch.rootDisplay, steps: batch.steps + [skipped])
        try check(correctedRecipe.afterApplying(partial) == nil, "A partial batch counted as a successful correction.")
    }
    let portable = try completedRecipe.named("customer-draft-review")
    let package = fixture.appendingPathComponent(portable.name)
    try portable.export(to: package)
    let document = package.appendingPathComponent("SKILL.md")
    let exported = try String(contentsOf: document, encoding: .utf8)
    try checkMCPExport(Data(contentsOf: document), grouping: "customer")
    try check(exported.contains("name: \"customer-draft-review\""), "The export needs the chosen skill name.")
    try check(exported.contains("pairfinder-cleaning"), "The export needs a tools section.")
    try check(exported.contains("Example signed.pdf"), "The export needs a generic sample input.")
    for marker in [source.path, "private-exclusion", purposeStorage.path, journal.path, batch.id, "Private draft.docx",
                   "Private signed.pdf", "synthetic document"] {
        try check(!exported.contains(marker), "The shareable skill embedded local review data.")
    }
    do {
        try portable.export(to: package)
        try check(false, "Export overwrote an existing skill folder.")
    } catch SpringCleaningSkill.SkillError.destinationExists {}
    try check(Set(files.contentsOfDirectory(atPath: fixture.path)) == [portable.name, source.lastPathComponent, journal.lastPathComponent],
              "Export left a staging directory.")

    guard case .replay(let imported) = try SkillImport.open(from: document) else {
        try check(false, "A PairFinder export should offer built-in replay.")
        return
    }
    try check(imported == portable, "The chosen name and draft grouping did not round-trip.")
    let terms = "Synthetic license terms for the portable skill."
    try Data(terms.utf8).write(to: package.appendingPathComponent("LICENSE.txt"))
    let portableReview = try SkillImport.inspect(from: document)
    try check(try portableReview.compatibility.get() == imported,
              "An exact PairFinder export should also qualify for a reviewed menu item.")
    try check(portableReview.licenses.contains { $0.filename == "LICENSE.txt" && $0.text == terms },
              "Reviewing an exact PairFinder export should retain its adjacent license evidence.")
    var portableLibrary = ReviewedSkills()
    do {
        try portableLibrary.enable(portableReview, replacing: nil, sample: nil)
        try check(false, "An inspected skill was enabled before its sample preview.")
    } catch ReviewedSkills.UpdateError.sampleRequired {}
    try check(portableLibrary.entries.isEmpty, "A failed activation must leave the library empty.")
    let sampleFolder: URL
    let preview: SkillSampleSelection.Preview
    do {
        let selection = try SkillSampleSelection(review: portableReview)
        sampleFolder = selection.folder
        guard let trialArguments = selection.request.reviewArguments(
            folderApproved: true, draftsWithCustomers: nil, exclusions: "", purposeStorage: source.path
        ) else {
            try check(false, "The approved sample did not prepare a preview.")
            return
        }
        try check(trialArguments == [Data(sampleFolder.path.utf8), Data("--drafts-with-customers".utf8)],
                  "Trial must reuse the metadata-only review on disposable files.")
        let output = try reviewOutput(trialArguments)
        preview = try selection.preview(from: output)
        let draft = preview.entries.first { $0.path == ["Example draft.docx"] }
        try check(preview.entries.count == 2 && draft?.proposed == ["Example", "Drafts", "Example draft.docx"],
                  "Sample preview should show the exported skill's grouping on the generated selection.")
        do {
            let otherSelection = try SkillSampleSelection(review: portableReview)
            _ = try otherSelection.preview(from: output)
            try check(false, "A report for another folder counted as the disposable sample.")
        } catch SkillSampleSelection.PreviewError.incomplete {}
        try check(files.contentsOfDirectory(atPath: sampleFolder.path).sorted() == ["Example draft.docx", "Example signed.pdf"],
                  "Sample files were changed on disk.")
        try check(portableLibrary.entries.isEmpty, "Export, import and trial must leave the library empty.")
    }
    try check(!files.fileExists(atPath: sampleFolder.path), "Trial left the disposable selection on disk.")
    try portableLibrary.enable(portableReview, replacing: nil, sample: preview)
    portableLibrary = try JSONDecoder().decode(ReviewedSkills.self, from: JSONEncoder().encode(portableLibrary))
    guard let added = portableLibrary[portableReview.source], added.enabled, let menuSkill = added.current.skill else {
        try check(false, "The enabled portable skill must survive reinstantiation.")
        return
    }
    try check(menuSkill.name == "customer-draft-review", "The menu skill did not keep its exported name.")
    let request = SpringCleaningRequest(root: Data(recipient.path.utf8), skill: menuSkill)
    let pending = request.reviewArguments(
        folderApproved: false, draftsWithCustomers: nil, exclusions: "", purposeStorage: "/private-purpose-store"
    )
    try check(pending == nil, "Import must not submit a review until the recipient approves their folder.")
    guard let approved = request.reviewArguments(
        folderApproved: true, draftsWithCustomers: nil, exclusions: "", purposeStorage: "/private-purpose-store"
    ) else {
        try check(false, "Folder approval did not prepare the read-only review.")
        return
    }
    try check(approved == [Data(recipient.path.utf8), Data("--drafts-with-customers".utf8)],
              "The imported skill may provide grouping only. Its scope must come from the recipient.")

    try files.createDirectory(at: recipient, withIntermediateDirectories: false)
    let originals = ["Beta signed.pdf", "Beta draft.docx"]
    for file in originals {
        try Data("fixture".utf8).write(to: recipient.appendingPathComponent(file))
    }
    try files.createSymbolicLink(at: recipient.appendingPathComponent("outside"), withDestinationURL: package)
    let entries = try CleaningCommands.decode(CleaningReport.self, from: reviewOutput(approved)).entries
    let draft = entries.first { $0.path == ["Beta draft.docx"] }
    try check(draft?.proposed == ["Beta", "Drafts", "Beta draft.docx"],
              "The imported grouping was not applied to the recipient's files.")
    let outside = entries.first { $0.path == ["outside"] }
    try check(outside?.status == .unchecked && entries.count == 3,
              "Preview followed a link outside the recipient's folder.")
    try check(files.contentsOfDirectory(atPath: recipient.path).sorted() == (originals + ["outside"]).sorted(),
              "Preview changed the recipient's folder.")
    for file in originals {
        try check(Data(contentsOf: recipient.appendingPathComponent(file)) == Data("fixture".utf8),
                  "Preview changed file contents.")
    }

    let secondExport = fixture.appendingPathComponent("second-export")
    try files.createDirectory(at: secondExport, withIntermediateDirectories: false)
    let updatedSkill = try SpringCleaningSkill(name: portable.name, draftsWithCustomers: false)
    let updatedPackage = secondExport.appendingPathComponent(updatedSkill.name)
    try updatedSkill.export(to: updatedPackage)
    let updatedDefinition = try Data(contentsOf: updatedPackage.appendingPathComponent("SKILL.md"))
    try checkMCPExport(updatedDefinition, grouping: "together")
    try updatedDefinition.write(to: document, options: .atomic)
    let portableUpdate = try SkillImport.inspect(from: document)
    do {
        try portableLibrary.enable(portableUpdate, replacing: added, sample: preview)
        try check(false, "A preview of an older definition enabled a new revision.")
    } catch ReviewedSkills.UpdateError.sampleRequired {}
    try check(portableLibrary[portableReview.source] == added,
              "An untested update replaced the working revision.")
    let updatePreview = try samplePreview(for: portableUpdate)
    try check(updatePreview.entries.first { $0.path == ["Example draft.docx"] }?.proposed
              == ["Drafts", "Example", "Example draft.docx"],
              "The fresh sample should show the updated draft grouping.")
    try portableLibrary.enable(portableUpdate, replacing: added, sample: updatePreview)
    try check(portableLibrary[portableReview.source]?.current.skill == updatedSkill,
              "Enabling the update should change the portable skill's grouping.")
    portableLibrary.restore(at: portableReview.source)
    try check(portableLibrary[portableReview.source]?.current.skill == imported,
              "Restoring the portable skill must use the saved revision even if its source now contains the update.")
    portableLibrary.remove(at: portableReview.source)
    portableLibrary = try JSONDecoder().decode(ReviewedSkills.self, from: JSONEncoder().encode(portableLibrary))
    try check(portableLibrary.entries.isEmpty, "Removing a portable skill must remove its saved menu item.")
    try check(Data(contentsOf: document) == updatedDefinition, "Removing a skill from the library altered its source.")

    let otherPackage = fixture.appendingPathComponent("external-organizer")
    try files.createDirectory(at: otherPackage, withIntermediateDirectories: false)
    let external = otherPackage.appendingPathComponent("SKILL.md")
    let raw = """
    ---
    name: external-organizer
    description: >-
      File workflow for another host.
    license: MIT
    allowed-tools: Bash(organize:*) Read
    compatibility: Requires the organizer CLI
    effects:
      - Reads input files
      - Uploads summaries
    metadata:
      source: https://example.invalid/organizer
      revision: deadbeef
      version: "1.2"
      host:
        source: ignored-nested-source
    ---

    [Link](https://example.invalid/script)
    Run the bundled script.
    """
    try Data(raw.utf8).write(to: external)
    try Data("Local license terms".utf8).write(to: otherPackage.appendingPathComponent("LICENSE.txt"))
    try files.createSymbolicLink(at: otherPackage.appendingPathComponent("LICENSE"),
                                 withDestinationURL: document)
    guard case .review(let preview) = try SkillImport.open(from: external) else {
        try check(false, "A third-party definition must not enable replay.")
        return
    }
    let declared = Dictionary(uniqueKeysWithValues: preview.declarations.compactMap { field in
        field.text.map { (field.label, $0) }
    })
    try check(declared["Origin"] == "https://example.invalid/organizer",
              "The declaration should show the upstream source as supplied.")
    try check(declared["Revision"] == "deadbeef", "The declared revision was lost.")
    try check(declared["Allowed tools"] == "Bash(organize:*) Read", "The tool declaration was lost.")
    try check(declared["Effects"] == "- Reads input files\n  - Uploads summaries",
              "The effect declarations were lost.")
    try check(declared["License"] == "MIT", "The declared license was lost.")
    try check(preview.licenses.contains { $0.filename == "LICENSE.txt" && $0.text == "Local license terms" },
              "The adjacent plain-text license was lost.")
    try check(preview.licenses.contains { $0.filename == "LICENSE" && $0.text == nil },
              "License evidence must not follow a symlink.")
    try check(preview.document == raw, "The original source should stay available as inert text.")
    try check((try? preview.compatibility.get()) == nil, "A workflow for another host must stay inert.")

    func revision(_ number: Int, grouping: String) -> String {
        """
        ---
        name: external-organizer
        description: Organize a folder for a handoff.
        source: https://example.invalid/organizer
        revision: r\(number)
        license: MIT
        required-tools: pairfinder-cleaning
        capabilities: folder-metadata
        effects: preview-only
        pairfinder-format: "1"
        pairfinder-workflow: spring-cleaning
        pairfinder-grouping: \(grouping)
        ---

        This documentation describes the preview workflow.
        """
    }
    func inspect(_ contents: String) throws -> SkillReview {
        try Data(contents.utf8).write(to: external)
        guard case .review(let review) = try SkillImport.open(from: external) else {
            throw NSError(domain: "Expected an inspection snapshot", code: 1)
        }
        return review
    }

    let first = try inspect(revision(1, grouping: "customer"))
    let candidate = try first.compatibility.get()
    var library = ReviewedSkills()
    try check(library.entries.isEmpty, "Inspecting a compatible skill does not enable it.")

    let firstPreview = try samplePreview(for: first)
    try library.enable(first, replacing: nil, sample: firstPreview)
    let active = try JSONDecoder().decode(ReviewedSkills.self, from: JSONEncoder().encode(library))
    let initial = active.entries.first
    try check(initial?.current.skill == candidate, "A tested, enabled skill should survive reinstantiation.")
    try check(candidate.name == "external-organizer", "Wrong skill name.")
    let broken = try inspect(revision(2, grouping: "customer").replacingOccurrences(
        of: "required-tools: pairfinder-cleaning", with: "required-tools: terminal"
    ))
    do {
        try library.enable(broken, replacing: initial, sample: nil)
        try check(false, "A missing or unsupported tool was accepted.")
    } catch SkillReview.CompatibilityError.tool {}
    try check(library.entries.first == initial, "An invalid update replaced the working revision.")
    for unsupported in [
        revision(2, grouping: "customer").replacingOccurrences(of: "folder-metadata", with: "network"),
        revision(2, grouping: "customer").replacingOccurrences(of: "preview-only", with: "write-files"),
        revision(2, grouping: "customer").replacingOccurrences(of: "license: MIT", with: "dependencies: helper"),
        revision(2, grouping: "customer").replacingOccurrences(of: "license: MIT", with: "name: different-name"),
    ] {
        let inspection = try inspect(unsupported)
        try check((try? inspection.compatibility.get()) == nil, "An unsupported or ambiguous definition allowed trial.")
    }

    let update = try inspect(revision(2, grouping: "together"))
    try library.enable(update, replacing: initial, sample: samplePreview(for: update))
    try check(library.entries.first?.current.skill?.draftsWithCustomers == false,
              "A compatible update did not change the enabled review.")
    do {
        try library.enable(first, replacing: initial, sample: firstPreview)
        try check(false, "A review open during an update replaced a newer revision.")
    } catch ReviewedSkills.UpdateError.changed {}
    library = try JSONDecoder().decode(ReviewedSkills.self, from: JSONEncoder().encode(library))
    try files.removeItem(at: external)
    library.restore(at: first.source)
    try check(library.entries.first?.current.skill == candidate,
              "Restoring the working revision must not reread the package.")
    guard let restored = library.entries.first?.current.skill else {
        try check(false, "The restored skill was unavailable.")
        return
    }
    let run = SpringCleaningRequest(root: original.root, skill: restored)
    try check(run.reviewArguments(
        folderApproved: false, draftsWithCustomers: nil, exclusions: "", purposeStorage: source.path
    ) == nil, "A menu run must ask for its own folder scope.")
    library.setEnabled(false, at: first.source)
    try check(library.entries.first?.enabled == false, "Disabling removes the runnable menu entry.")
    library.setEnabled(true, at: first.source)
    try check(library.entries.first?.enabled == true, "Re-enabling uses the saved revision even without the source.")

    let linkedPackage = fixture.appendingPathComponent("linked-package")
    try files.createSymbolicLink(at: linkedPackage, withDestinationURL: otherPackage)
    do {
        _ = try SkillImport.open(from: linkedPackage.appendingPathComponent("SKILL.md"))
        try check(false, "Import followed a symbolic link in place of the skill directory.")
    } catch SkillImport.ReadError.unsupported {}

    let badDocument = fixture.appendingPathComponent("SKILL.md")
    for unsupported in [
        exported.replacingOccurrences(of: "pairfinder-format: \"1\"", with: "pairfinder-format: \"2\""),
        exported + "\nRead another folder.",
        "\u{feff}" + exported,
        String(repeating: "X", count: 4097),
    ] {
        try Data(unsupported.utf8).write(to: badDocument)
        guard case .review(let review) = try SkillImport.open(from: badDocument) else {
            try check(false, "An unsupported definition was available for replay.")
            return
        }
        try check((try? review.compatibility.get()) == nil, "A modified export was available for activation.")
    }
    try Data("Instructions without frontmatter.".utf8).write(to: badDocument)
    guard case .review(let plain) = try SkillImport.open(from: badDocument) else {
        try check(false, "A plain document should only be available for inspection.")
        return
    }
    try check(!plain.hasFrontMatter && plain.declarations.allSatisfy { $0.text == nil },
              "Undeclared metadata should be reported as absent.")
    try check(plain.licenses.isEmpty, "Missing license files should remain absent.")
    for invalid in [Data(repeating: 88, count: 65537), Data([255])] {
        try invalid.write(to: badDocument)
        do {
            _ = try SkillImport.open(from: badDocument)
            try check(false, "Import accepted an oversized or non-UTF-8 document.")
        } catch SkillImport.ReadError.unsupported {}
    }
    try files.removeItem(at: badDocument)
    try files.createSymbolicLink(at: badDocument, withDestinationURL: document)
    do {
        _ = try SkillImport.open(from: badDocument)
        try check(false, "Import read a document through a symbolic link.")
    } catch SkillImport.ReadError.unsupported {}
}

do {
    try runFixture()
    print("Spring Cleaning skill export, scoped replay, reviewed activation and rollback passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
