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

        let files = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".pairfinder-merge-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("draft", isDirectory: false)
        try Data(preview.utf8).write(to: temporary, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try temporary.withUnsafeFileSystemRepresentation { source in
            try destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { throw POSIXError(.EINVAL) }
                guard renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 else {
                    let code = errno
                    if code == EEXIST { throw SaveError.exists }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
            }
        }
        return true
    }

    enum SaveError: LocalizedError {
        case unresolved, exists

        var errorDescription: String? {
            switch self {
            case .unresolved: "Resolve every conflict before saving."
            case .exists: "A file already has that name. Choose a different name."
            }
        }
    }
}
