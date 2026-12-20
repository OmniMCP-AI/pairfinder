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
        case invalidDefinition
        case destinationExists

        var errorDescription: String? {
            switch self {
            case .invalidName: return "Use up to 64 lowercase letters, digits and single hyphens for the skill name."
            case .invalidDefinition: return "Choose a SKILL.md exported by PairFinder for Spring Cleaning."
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

    static func load(from url: URL) throws -> Self {
        let limit = 4096
        guard url.isFileURL, url.lastPathComponent == "SKILL.md" else { throw SkillError.invalidDefinition }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw SkillError.invalidDefinition }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let contents = try file.read(upToCount: limit + 1), contents.count <= limit,
              let text = String(data: contents, encoding: .utf8) else {
            throw SkillError.invalidDefinition
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let prefix = "name: \""
        guard lines.count > 1, lines[1].hasPrefix(prefix), lines[1].hasSuffix("\"") else {
            throw SkillError.invalidDefinition
        }
        let name = String(lines[1].dropFirst(prefix.count).dropLast())

        // Accept only version 1 documents produced by this exporter. Never interpret Markdown or YAML.
        for draftsWithCustomers in [false, true] {
            if let skill = try? Self(name: name, draftsWithCustomers: draftsWithCustomers),
               skill.document == contents {
                return skill
            }
        }
        throw SkillError.invalidDefinition
    }
}
