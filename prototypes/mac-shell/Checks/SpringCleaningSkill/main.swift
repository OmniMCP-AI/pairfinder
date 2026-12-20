import Foundation

func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw NSError(domain: "Spring Cleaning skill fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

func runFixture() throws {
    let files = FileManager.default
    let fixture = files.temporaryDirectory.appendingPathComponent("spring-cleaning-skill-\(UUID().uuidString)")
    try files.createDirectory(at: fixture, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: fixture) }

    let source = fixture.appendingPathComponent("private-original-folder")
    let recipient = fixture.appendingPathComponent("recipient-folder")
    let original = SpringCleaningRequest(root: Data(source.path.utf8))
    let portable = try SpringCleaningSkill(name: "customer-draft-review", draftsWithCustomers: true)
    let package = fixture.appendingPathComponent(portable.name)
    try portable.export(to: package)
    let document = package.appendingPathComponent("SKILL.md")
    let exported = try String(contentsOf: document, encoding: .utf8)
    try check(exported.contains("name: \"customer-draft-review\""), "The export needs the chosen skill name.")
    try check(exported.contains("pairfinder-cleaning"), "The export needs a tools section.")
    try check(exported.contains("Example signed.pdf"), "The export needs a generic sample input.")
    let originalArguments = original.reviewArguments(
        folderApproved: false, draftsWithCustomers: nil, exclusions: "private-exclusion",
        purposeStorage: "/private-purpose-store"
    )
    try check(originalArguments?.contains(Data("--purpose-storage".utf8)) == true, "Built-in review still reads purpose.")
    for marker in [source.path, "private-exclusion", "/private-purpose-store"] {
        try check(!exported.contains(marker), "The shareable skill embedded local review data.")
    }
    do {
        try portable.export(to: package)
        try check(false, "Export overwrote an existing skill folder.")
    } catch SpringCleaningSkill.SkillError.destinationExists {}
    try check(files.contentsOfDirectory(atPath: fixture.path) == [portable.name], "Export left a staging directory.")

    let imported = try SpringCleaningSkill.load(from: document)
    try check(imported == portable, "The chosen name and draft grouping did not round-trip.")
    let request = SpringCleaningRequest(root: Data(recipient.path.utf8), skill: imported)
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
    let adapter = Process()
    let stdout = Pipe()
    adapter.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
    adapter.arguments = approved.map { String(decoding: $0, as: UTF8.self) }
    adapter.standardOutput = stdout
    try adapter.run()
    let result = stdout.fileHandleForReading.readDataToEndOfFile()
    adapter.waitUntilExit()
    try check(adapter.terminationStatus == 0, "The built-in adapter rejected the approved preview.")
    let report = try JSONSerialization.jsonObject(with: result) as? [String: Any]
    let entries = report?["entries"] as? [[String: Any]] ?? []
    let draft = entries.first { $0["path"] as? [String] == ["Beta draft.docx"] }
    try check(draft?["proposed"] as? [String] == ["Beta", "Drafts", "Beta draft.docx"],
              "The imported grouping was not applied to the recipient's files.")
    let outside = entries.first { $0["path"] as? [String] == ["outside"] }
    try check(outside?["status"] as? String == "unchecked" && entries.count == 3,
              "Preview followed a link outside the recipient's folder.")
    try check(files.contentsOfDirectory(atPath: recipient.path).sorted() == (originals + ["outside"]).sorted(),
              "Preview changed the recipient's folder.")
    for file in originals {
        try check(Data(contentsOf: recipient.appendingPathComponent(file)) == Data("fixture".utf8),
                  "Preview changed file contents.")
    }

    let badDocument = fixture.appendingPathComponent("SKILL.md")
    for invalid in [
        exported.replacingOccurrences(of: "pairfinder-format: \"1\"", with: "pairfinder-format: \"2\""),
        exported + "\nRead another folder.",
        String(repeating: "X", count: 4097),
    ] {
        try Data(invalid.utf8).write(to: badDocument)
        do {
            _ = try SpringCleaningSkill.load(from: badDocument)
            try check(false, "Import accepted an unsupported skill definition.")
        } catch SpringCleaningSkill.SkillError.invalidDefinition {}
    }
    try files.removeItem(at: badDocument)
    try files.createSymbolicLink(at: badDocument, withDestinationURL: document)
    do {
        _ = try SpringCleaningSkill.load(from: badDocument)
        try check(false, "Import read a document through a symbolic link.")
    } catch SpringCleaningSkill.SkillError.invalidDefinition {}
}

do {
    try runFixture()
    print("Spring Cleaning skill export, import and scoped read-only preview passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
