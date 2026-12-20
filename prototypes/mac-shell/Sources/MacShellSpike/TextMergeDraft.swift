import Darwin
import Foundation

struct TextMergeReport: Decodable {
    enum Status: String, Decodable {
        case compared, skipped, cancelled
        case workLimit = "work_limit"
    }

    struct Chunk: Decodable {
        enum Kind: String, Decodable { case unchanged, change }
        let kind: Kind
        let text: String?
        let baseLine: Int?
        let base: String?
        let left: String?
        let right: String?

        private enum CodingKeys: String, CodingKey {
            case kind, text, base, left, right
            case baseLine = "base_line"
        }

        var conflict: Bool { kind == .change && text == nil }
    }

    struct SkippedInput: Decodable {
        let side: String
        let reason: String
    }

    let status: Status
    let chunks: [Chunk]?
    let inputs: [SkippedInput]?
}

struct TextMergeDraft {
    let chunks: [TextMergeReport.Chunk]
    let inputs: [URL]
    private var resolutions: [Int: String] = [:]

    var unresolvedCount: Int {
        chunks.indices.filter { chunks[$0].conflict && resolutions[$0] == nil }.count
    }

    var preview: String {
        chunks.indices.map { index in
            resolutions[index] ?? chunks[index].text ?? "⟪Unresolved conflict⟫\n"
        }.joined()
    }

    init(chunks: [TextMergeReport.Chunk], inputs: [URL]) {
        self.chunks = chunks
        self.inputs = inputs
    }

    func resolution(for index: Int) -> String? { resolutions[index] }

    mutating func resolve(_ index: Int, with text: String?) {
        guard chunks.indices.contains(index), chunks[index].conflict else { return }
        resolutions[index] = text
    }

    func save(to destination: URL?) throws -> Bool {
        guard let destination else { return false }
        guard unresolvedCount == 0 else { throw SaveError.unresolved }
        let outputPath = destination.standardizedFileURL.resolvingSymlinksInPath().path
        guard !inputs.contains(where: {
            let inputPath = $0.standardizedFileURL.resolvingSymlinksInPath().path
            return inputPath.compare(outputPath, options: .caseInsensitive) == .orderedSame
        }) else { throw SaveError.exists }

        let parent = destination.deletingLastPathComponent()
        let parentFD = try parent.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw Self.posixError() }
            return fd
        }
        defer { close(parentFD) }

        let stage = ".pairfinder-merge-\(UUID().uuidString)"
        guard mkdirat(parentFD, stage, 0o700) == 0 else { throw Self.posixError() }
        defer { unlinkat(parentFD, stage, AT_REMOVEDIR) }
        let stageFD = openat(parentFD, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stageFD >= 0 else { throw Self.posixError() }
        defer { close(stageFD) }
        try Self.requirePrivateDirectory(stageFD)

        let draftFD = openat(stageFD, "draft", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard draftFD >= 0 else { throw Self.posixError() }
        defer { unlinkat(stageFD, "draft", 0) }
        let handle = FileHandle(fileDescriptor: draftFD, closeOnDealloc: true)
        try handle.write(contentsOf: Data(preview.utf8))
        try handle.close()
        guard renameatx_np(stageFD, "draft", parentFD, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw SaveError.exists }
            throw Self.posixError(code)
        }
        return true
    }

    private static func requirePrivateDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw SaveError.privateStaging
        }
        // An inherited macOS ACL can grant access independently of mode bits.
        if let acl = acl_get_fd(fd) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw SaveError.privateStaging
        }
        guard errno == ENOENT else { throw SaveError.privateStaging }
    }

    private static func posixError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    enum SaveError: LocalizedError {
        case unresolved, exists, privateStaging

        var errorDescription: String? {
            switch self {
            case .unresolved: "Resolve every conflict before saving."
            case .exists: "A file already has that name. Choose a different name."
            case .privateStaging: "PairFinder couldn’t prepare a private draft in this folder. Choose another folder."
            }
        }
    }
}
