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

    fileprivate static func matchingExport(_ contents: Data, text: String) -> Self? {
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
    case review(ThirdPartySkillReview)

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

        let (contents, text) = try readText("SKILL.md", in: directory)
        if let skill = SpringCleaningSkill.matchingExport(contents, text: text) {
            return .replay(skill)
        }
        let licenses: [ThirdPartySkillReview.License] = ["LICENSE", "LICENSE.txt", "LICENSE.md", "COPYING"]
            .compactMap { filename in
                do {
                    let (_, text) = try readText(filename, in: directory)
                    return .init(filename: filename, text: text)
                } catch ReadError.missing {
                    return nil
                } catch {
                    return .init(filename: filename, text: nil)
                }
            }
        return .review(ThirdPartySkillReview(document: text, licenses: licenses))
    }

    private static func readText(_ filename: String, in directory: Int32) throws -> (Data, String) {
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
        guard data.count <= limit, let text = String(data: data, encoding: .utf8) else {
            throw ReadError.unsupported
        }
        return (data, text)
    }
}

struct ThirdPartySkillReview: Identifiable {
    struct Declaration {
        let label: String
        let text: String?
    }

    struct License {
        let filename: String
        let text: String?
    }

    let id = UUID()
    let document: String
    let licenses: [License]
    let hasFrontMatter: Bool
    let declarations: [Declaration]

    init(document: String, licenses: [License]) {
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
