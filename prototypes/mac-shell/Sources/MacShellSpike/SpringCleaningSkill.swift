import Darwin
import Foundation

struct SpringCleaningRequest: Identifiable {
    let id = UUID()
    let root: Data
    let skill: SpringCleaningSkill?

    init(root: Data, skill: SpringCleaningSkill? = nil) {
        self.root = root
        self.skill = skill
    }

    init(selectedFolder: URL) throws {
        try self.init(root: DesktopFolderRequest.folderPath(selectedFolder, localVolumeOnly: true))
    }

    var folder: String? { String(data: root, encoding: .utf8) }

    func reviewArguments(
        folderApproved: Bool, draftsWithCustomers: Bool?, exclusions: String, purposeStorage: String?
    ) -> [Data]? {
        guard skill == nil || folderApproved else { return nil }
        var arguments = [root]
        if skill == nil, let purposeStorage {
            arguments += [Data("--purpose-storage".utf8), Data(purposeStorage.utf8)]
        }
        for path in exclusions.split(whereSeparator: \.isNewline) {
            arguments += [Data("--exclude".utf8), Data(path.utf8)]
        }
        if draftsWithCustomers ?? skill?.draftsWithCustomers ?? false {
            arguments.append(Data("--drafts-with-customers".utf8))
        }
        return arguments
    }
}

struct SpringCleaningSkill: Equatable {
    struct Recipe {
        let draftsWithCustomers: Bool

        func afterApplying(_ batch: CleaningBatch) -> Self? {
            guard !batch.steps.isEmpty, batch.steps.allSatisfy({ $0.status == .completed }) else { return nil }
            return self
        }

        func named(_ name: String) throws -> SpringCleaningSkill {
            try SpringCleaningSkill(name: name, draftsWithCustomers: draftsWithCustomers)
        }
    }

    enum SkillError: LocalizedError {
        case invalidName
        case destinationExists

        var errorDescription: String? {
            switch self {
            case .invalidName: return "Use up to 64 lowercase letters, digits and single hyphens for the skill name."
            case .destinationExists: return "An item with this name already exists. Choose a new folder name."
            }
        }
    }

    let name: String
    let draftsWithCustomers: Bool

    init(name: String, draftsWithCustomers: Bool) throws {
        let parts = name.utf8.split(separator: 45, omittingEmptySubsequences: false)
        guard (1...64).contains(name.utf8.count),
              parts.allSatisfy({ part in
                  !part.isEmpty && part.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
              }) else {
            throw SkillError.invalidName
        }
        self.name = name
        self.draftsWithCustomers = draftsWithCustomers
    }

    // Only the name and the built-in grouping choice are serialized. The rest is a fixed template.
    private var document: Data {
        let grouping = draftsWithCustomers ? "Keep drafts under each customer." : "Group drafts together."
        return Data("""
        ---
        name: "\(name)"
        description: Preview a read-only Spring Cleaning review of a folder selected by the user.
        metadata:
          pairfinder-format: "1"
          pairfinder-grouping: "\(draftsWithCustomers ? "customer" : "together")"
        ---

        # Spring Cleaning review

        1. Ask the user to approve a local folder for a metadata-only review.
        2. Identify signed records, editable sources and likely drafts by filename.
        3. \(grouping)
        4. Show the original and proposed trees and identify unchecked or ambiguous items. Leave the files in place.

        ## Required tool

        Use PairFinder's built-in Spring Cleaning reviewer (pairfinder-cleaning).

        ## Sample input

        A folder with Example signed.pdf and Example draft.docx.

        """.utf8)
    }

    func export(to folder: URL) throws {
        guard folder.isFileURL, folder.lastPathComponent == name else { throw SkillError.invalidName }
        let parent = folder.deletingLastPathComponent()
        let parentFD = try parent.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { throw Self.posixError() }
            return descriptor
        }
        defer { close(parentFD) }

        let stage = ".pairfinder-skill-\(UUID().uuidString)"
        guard mkdirat(parentFD, stage, 0o755) == 0 else { throw Self.posixError() }
        var published = false
        defer { if !published { unlinkat(parentFD, stage, AT_REMOVEDIR) } }

        let stageFD = openat(parentFD, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stageFD >= 0 else { throw Self.posixError() }
        defer { close(stageFD) }

        let documentName = "SKILL.md"
        let documentFD = openat(stageFD, documentName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard documentFD >= 0 else { throw Self.posixError() }
        defer { if !published { unlinkat(stageFD, documentName, 0) } }
        let handle = FileHandle(fileDescriptor: documentFD, closeOnDealloc: true)
        try handle.write(contentsOf: document)
        try handle.close()

        if renameatx_np(parentFD, stage, parentFD, name, UInt32(RENAME_EXCL)) != 0 {
            let failure = errno
            if failure == EEXIST { throw SkillError.destinationExists }
            throw Self.posixError(failure)
        }
        published = true
    }

    private static func posixError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    fileprivate static func matchingExport(_ text: String) -> Self? {
        let contents = Data(text.utf8)
        guard contents.count <= 4096 else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let prefix = "name: \""
        guard lines.count > 1, lines[1].hasPrefix(prefix), lines[1].hasSuffix("\"") else {
            return nil
        }
        let name = String(lines[1].dropFirst(prefix.count).dropLast())

        // Replay only byte-for-byte version 1 exports. The text preview cannot authorize replay.
        for draftsWithCustomers in [false, true] {
            if let skill = try? Self(name: name, draftsWithCustomers: draftsWithCustomers),
               skill.document == contents {
                return skill
            }
        }
        return nil
    }
}

enum SkillImport {
    case replay(SpringCleaningSkill)
    case review(SkillReview)

    enum ReadError: LocalizedError {
        case missing
        case unsupported

        var errorDescription: String? {
            switch self {
            case .missing:
                return "The selected SKILL.md could not be found."
            case .unsupported:
                return "Choose a local SKILL.md that is a regular UTF-8 file of 64 KB or less."
            }
        }
    }

    static func open(from url: URL) throws -> Self {
        let review = try inspect(from: url)
        if let skill = review.portableSkill { return .replay(skill) }
        return .review(review)
    }

    static func inspect(from url: URL) throws -> SkillReview {
        guard url.isFileURL, url.lastPathComponent == "SKILL.md" else { throw ReadError.unsupported }
        let folder = url.deletingLastPathComponent()
        let directory = folder.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard directory >= 0 else { throw ReadError.unsupported }
        defer { close(directory) }
        var volume = statfs()
        guard fstatfs(directory, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ReadError.unsupported
        }

        let text = try readText("SKILL.md", in: directory)
        let licenses: [SkillReview.License] = ["LICENSE", "LICENSE.txt", "LICENSE.md", "COPYING"]
            .compactMap { filename in
                do {
                    let text = try readText(filename, in: directory)
                    return .init(filename: filename, text: text)
                } catch ReadError.missing {
                    return nil
                } catch {
                    return .init(filename: filename, text: nil)
                }
            }
        return SkillReview(source: url.standardizedFileURL, document: text, licenses: licenses)
    }

    private static func readText(_ filename: String, in directory: Int32) throws -> String {
        let limit = 64 * 1024
        let descriptor = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT ? ReadError.missing : ReadError.unsupported
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= limit else { throw ReadError.unsupported }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, String(data: data, encoding: .utf8) != nil else {
            throw ReadError.unsupported
        }
        // Keep a byte-order mark in the text so it cannot turn a modified export into an exact match.
        return String(decoding: data, as: UTF8.self)
    }
}

struct SkillReview: Identifiable {
    struct Declaration {
        let label: String
        let text: String?
    }

    struct License {
        let filename: String
        let text: String?
    }

    let id = UUID()
    let source: URL
    let document: String
    let licenses: [License]
    let hasFrontMatter: Bool
    let declarations: [Declaration]

    var portableSkill: SpringCleaningSkill? { SpringCleaningSkill.matchingExport(document) }

    var compatibility: Result<SpringCleaningSkill, CompatibilityError> {
        Self.compatibility(of: document)
    }

    init(source: URL, document: String, licenses: [License]) {
        self.source = source
        self.document = document
        self.licenses = licenses
        let lines = document.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let fields: [Field]
        if lines.first == "---" || lines.first == "\u{feff}---",
           let closing = lines.dropFirst().firstIndex(of: "---") {
            hasFrontMatter = true
            fields = Self.fields(in: lines[1..<closing])
        } else {
            hasFrontMatter = false
            fields = []
        }
        // Simple common declarations only. Keep complex YAML and host-specific data available as text.
        let metadata = fields.filter { $0.key == "metadata" }.flatMap { field in
            let lines = field.value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard lines.first?.allSatisfy(\.isWhitespace) == true else { return [Field]() }
            let parts = lines.dropFirst().filter { !$0.allSatisfy(\.isWhitespace) }
            let indent = parts.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
            return indent > 0 ? Self.fields(in: parts.map { $0.dropFirst(indent) }) : []
        }

        let labels: [(String, [String])] = [
            ("Name", ["name"]),
            ("Description", ["description"]),
            ("Origin", ["source", "origin", "repository", "homepage"]),
            ("Revision", ["revision", "commit"]),
            ("Version", ["version"]),
            ("License", ["license"]),
            ("Compatibility", ["compatibility"]),
            ("Workflow", ["pairfinder-workflow"]),
            ("Draft grouping", ["pairfinder-grouping"]),
            ("Dependencies", ["dependencies", "requires"]),
            ("Allowed tools", ["allowed-tools", "required-tools", "tools"]),
            ("Capabilities", ["capabilities", "permissions"]),
            ("Effects", ["effects"]),
            ("Host metadata", ["metadata"])
        ]
        declarations = labels.map { label, keys in
            let matching = (fields + metadata).filter { keys.contains($0.key) }
            let values = matching.map { field in
                let value = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? "Empty declaration" : value
            }
            return Declaration(label: label, text: values.isEmpty ? nil : values.joined(separator: "\n"))
        }
    }

    enum CompatibilityError: LocalizedError {
        case format, field(String), tool, scope, grouping, name

        var errorDescription: String? {
            switch self {
            case .format:
                return "Testing requires a PairFinder version 1 Spring Cleaning declaration with single-line fields."
            case .field(let key):
                return "PairFinder does not support this declaration for testing: \(key)."
            case .tool: return "The only supported required tool is pairfinder-cleaning."
            case .scope: return "Testing requires folder-metadata capability and preview-only effects."
            case .grouping: return "Draft grouping must be customer or together."
            case .name: return "Enter a skill name with up to 64 lowercase letters, digits and single hyphens."
            }
        }
    }

    // Parse the runnable subset independently from the display-only declarations.
    fileprivate static func compatibility(of document: String) -> Result<SpringCleaningSkill, CompatibilityError> {
        if let skill = SpringCleaningSkill.matchingExport(document) { return .success(skill) }
        let keys = Set([
            "name", "description", "source", "revision", "version", "license", "required-tools", "capabilities",
            "effects", "pairfinder-format", "pairfinder-workflow", "pairfinder-grouping"
        ])
        let lines = document.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "---" || lines.first == "\u{feff}---",
              let closing = lines.dropFirst().firstIndex(of: "---") else { return .failure(.format) }
        var values: [String: String] = [:]
        for line in lines[1..<closing] where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return .failure(.format) }
            let key = String(line[..<colon])
            guard keys.contains(key) else { return .failure(.field(key.trimmingCharacters(in: .whitespaces))) }
            let scalar = line[line.index(after: colon)...]
            guard values[key] == nil, scalar.first == " ",
                  !scalar.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return .failure(.format) }
            var value = scalar.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count > 1 {
                value = String(value.dropFirst().dropLast())
            }
            guard let first = value.first, !"'\"[]{}|>&*!#".contains(first),
                  !value.contains("\""), !value.contains("\\") else { return .failure(.format) }
            values[key] = value
        }
        guard values["pairfinder-format"] == "1", values["pairfinder-workflow"] == "spring-cleaning" else {
            return .failure(.format)
        }
        guard values["required-tools"] == "pairfinder-cleaning" else { return .failure(.tool) }
        guard values["capabilities"] == "folder-metadata", values["effects"] == "preview-only" else {
            return .failure(.scope)
        }
        guard let grouping = values["pairfinder-grouping"], ["customer", "together"].contains(grouping) else {
            return .failure(.grouping)
        }
        guard let name = values["name"], let skill = try? SpringCleaningSkill(
            name: name, draftsWithCustomers: grouping == "customer"
        ) else { return .failure(.name) }
        return .success(skill)
    }

    private struct Field {
        let key: String
        var value: String
    }

    // Extract display text without interpreting YAML quotes, references, lists or tags.
    private static func fields(in lines: some Sequence<Substring>) -> [Field] {
        var fields: [Field] = []
        var current: Int?
        for line in lines {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon]
                let value = line[line.index(after: colon)...]
                if !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 }),
                   value.isEmpty || value.first?.isWhitespace == true {
                    fields.append(Field(key: String(key), value: String(value)))
                    current = fields.indices.last
                    continue
                }
            }
            if let current, line.first?.isWhitespace == true {
                fields[current].value += "\n" + line
            } else {
                current = nil
            }
        }
        return fields
    }
}

final class SkillSampleSelection {
    struct Preview {
        fileprivate let reviewID: UUID
        let entries: [CleaningReport.Entry]
    }

    enum PreviewError: LocalizedError {
        case incomplete

        var errorDescription: String? { "The reviewer did not return the complete sample selection." }
    }

    static let names = ["Example signed.pdf", "Example draft.docx"]
    let folder: URL
    let request: SpringCleaningRequest
    private let reviewID: UUID

    init(review: SkillReview) throws {
        let skill = try review.compatibility.get()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("pairfinder-skill-sample-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            for name in Self.names {
                try Data().write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        self.folder = folder
        request = SpringCleaningRequest(root: Data(folder.path.utf8), skill: skill)
        reviewID = review.id
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func preview(from output: Data) throws -> Preview {
        let report = try CleaningCommands.decode(CleaningReport.self, from: output)
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              report.rootIdentity == .init(device: UInt64(truncatingIfNeeded: info.st_dev), inode: info.st_ino),
              !report.limited, report.entries.count == Self.names.count,
              report.entries.allSatisfy({
                  !$0.directory && $0.proposed != nil && [.preserve, .archiveCandidate].contains($0.status)
              }),
              Set(report.entries.map(\.path)) == Set(Self.names.map { [$0] }) else {
            throw PreviewError.incomplete
        }
        return Preview(reviewID: reviewID, entries: report.entries)
    }
}

struct ReviewedSkills: Codable {
    struct Snapshot: Codable, Equatable {
        let source: URL
        let document: String
        let revision: String?

        var skill: SpringCleaningSkill? { try? SkillReview.compatibility(of: document).get() }

        init(_ review: SkillReview) {
            source = review.source
            document = review.document
            revision = review.declarations.first { $0.label == "Revision" }?.text
        }
    }

    struct Entry: Codable, Equatable, Identifiable {
        var current: Snapshot
        var previous: Snapshot?
        var enabled = true

        var id: URL { current.source }
    }

    enum UpdateError: LocalizedError {
        case changed, nameChanged, sampleRequired

        var errorDescription: String? {
            switch self {
            case .changed: return "The saved skill changed while you were reviewing it. Open it again to continue."
            case .nameChanged: return "A reload must keep the enabled skill’s name."
            case .sampleRequired: return "Try a sample of this skill before saving it."
            }
        }
    }

    private(set) var entries: [Entry] = []

    subscript(source: URL) -> Entry? { entries.first { $0.id == source } }

    mutating func enable(
        _ review: SkillReview, replacing expected: Entry?, sample: SkillSampleSelection.Preview?
    ) throws {
        let skill = try review.compatibility.get()
        guard sample?.reviewID == review.id else { throw UpdateError.sampleRequired }
        guard self[review.source] == expected else { throw UpdateError.changed }
        let snapshot = Snapshot(review)
        if let index = entries.firstIndex(where: { $0.id == review.source }) {
            let current = entries[index].current
            guard current.skill?.name == skill.name else { throw UpdateError.nameChanged }
            if current != snapshot {
                entries[index].previous = current
                entries[index].current = snapshot
            }
            entries[index].enabled = true
        } else {
            entries.append(Entry(current: snapshot))
        }
    }

    mutating func restore(at source: URL) {
        guard let index = entries.firstIndex(where: { $0.id == source }),
              let previous = entries[index].previous else { return }
        entries[index].current = previous
        entries[index].previous = nil
    }

    mutating func setEnabled(_ enabled: Bool, at source: URL) {
        guard let index = entries.firstIndex(where: { $0.id == source }) else { return }
        entries[index].enabled = enabled
    }

    mutating func remove(at source: URL) {
        entries.removeAll { $0.id == source }
    }
}
