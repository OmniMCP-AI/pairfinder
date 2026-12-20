import Darwin
import Foundation
import UniformTypeIdentifiers

struct CleaningReport: Decodable {
    struct Entry: Decodable {
        let path: [String]
        let status: Status
        let directory: Bool
        let size: Int64?
        let cleanupEligible: Bool?
        let reason: String
        let proposed: [String]?
        fileprivate let previewStamp: CleaningPreviewSource.Stamp?

        struct Revision: Codable, Equatable {
            let stamp: CleaningPreviewSource.Stamp
            let size: Int64
        }

        var revision: Revision? {
            guard let previewStamp, let size else { return nil }
            return Revision(stamp: previewStamp, size: size)
        }

        var pathBytes: [Data] { path.map { Data($0.utf8) } }
    }

    enum Status: String, Decodable {
        case folder, preserve, missing, uncertain, unavailable, excluded, unchecked
        case archiveCandidate = "archive_candidate"

        var label: String {
            switch self {
            case .folder: return "Folder"
            case .preserve: return "Keep"
            case .missing: return "No agreement in checked locations"
            case .uncertain: return "Uncertain"
            case .unavailable: return "Unreadable"
            case .excluded: return "Excluded"
            case .unchecked: return "Unchecked"
            case .archiveCandidate: return "Archive candidate"
            }
        }
    }

    struct Purpose: Decodable {
        let source: String
        let purpose: String
    }

    let entries: [Entry]
    let limited: Bool
    let savedPurpose: Purpose?
    let suggestedPurpose: String?
    let purposeEvidence: [[String]]
    let purposeError: String?
    let plan: CleaningPlan?
    let rootIdentity: CleaningPreviewSource.RootIdentity?

    func previewSource(root: Data, entryAt index: Int) -> CleaningPreviewSource? {
        guard let rootIdentity, entries.indices.contains(index) else { return nil }
        let entry = entries[index]
        guard [.preserve, .uncertain, .archiveCandidate].contains(entry.status), !entry.directory,
              let stamp = entry.previewStamp, let size = entry.size else { return nil }
        return CleaningPreviewSource(root: root, rootIdentity: rootIdentity, components: entry.path, stamp: stamp, size: size)
    }

    func archiveSource(root: Data, entryAt index: Int) -> CleaningPreviewSource? {
        guard entries.indices.contains(index), entries[index].status == .archiveCandidate else { return nil }
        return previewSource(root: root, entryAt: index)
    }
}

struct CleaningPreviewSource: Sendable {
    struct RootIdentity: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    struct Stamp: Codable, Equatable, Sendable {
        let inode: UInt64
        let modified: [Int64]
        let changed: [Int64]
    }

    private struct ArchiveReview: Encodable {
        let root_identity: RootIdentity
        let preview_stamp: Stamp
        let size: Int64
    }

    private enum Unavailable: LocalizedError {
        case changed
        case unsupported
        case unreadable
        case notDownloaded

        var errorDescription: String? {
            switch self {
            case .changed: return "The original or its folder changed. Review the folder again to preview it."
            case .unsupported: return "Content preview is unavailable for this file type."
            case .unreadable: return "The original could not be read."
            case .notDownloaded: return "Download the original before previewing it."
            }
        }
    }

    fileprivate let root: Data
    fileprivate let rootIdentity: RootIdentity
    fileprivate let components: [String]
    fileprivate let stamp: Stamp
    fileprivate let size: Int64

    init(root: Data, rootIdentity: RootIdentity, components: [String], stamp: Stamp, size: Int64) {
        self.root = root
        self.rootIdentity = rootIdentity
        self.components = components
        self.stamp = stamp
        self.size = size
    }

    func inspect() throws -> URL {
        guard let name = components.last else { throw Unavailable.changed }
        let fileExtension = (name as NSString).pathExtension
        guard fileExtension.lowercased() == "docx" || UTType(filenameExtension: fileExtension).map({
            $0.conforms(to: .text) || $0.conforms(to: .image) || $0.conforms(to: .pdf) || $0.conforms(to: .audiovisualContent)
        }) == true else { throw Unavailable.unsupported }
        return try checkedURL()
    }

    func archiveSelection() throws -> (path: Data, review: Data) {
        _ = try checkedURL()
        let review = try JSONEncoder().encode(ArchiveReview(root_identity: rootIdentity, preview_stamp: stamp, size: size))
        return (Data(components.joined(separator: "/").utf8), review)
    }

    private func checkedURL() throws -> URL {
        guard root.first == 47, !root.contains(0), !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(47) && !$0.utf8.contains(0) }) else {
            throw Unavailable.changed
        }
        var rootPath = root.map { CChar(bitPattern: $0) }
        while rootPath.count > 1 && rootPath.last == 47 { rootPath.removeLast() }
        rootPath.append(0)
        let descriptor = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Unavailable.changed }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, matchesRoot(info) else { throw Unavailable.changed }

        var canonical = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &canonical) == 0 else { throw Unavailable.changed }
        let relative = components.joined(separator: "/")
        let noLinks = AT_SYMLINK_NOFOLLOW_ANY
        guard fstatat(descriptor, relative, &info, noLinks) == 0, matches(info) else {
            throw Unavailable.changed
        }
        guard info.st_flags & UInt32(SF_DATALESS) == 0 else { throw Unavailable.notDownloaded }
        guard faccessat(descriptor, relative, R_OK, AT_EACCESS | noLinks) == 0 else {
            throw Unavailable.unreadable
        }

        var absolute = Array(canonical.prefix { $0 != 0 })
        if absolute.last != 47 { absolute.append(47) }
        absolute.append(contentsOf: relative.utf8.map { CChar(bitPattern: $0) })
        absolute.append(0)
        // Recheck the same file through the live path before handing it off.
        guard lstat(rootPath, &info) == 0, matchesRoot(info),
              fstatat(AT_FDCWD, canonical, &info, noLinks) == 0, matchesRoot(info),
              fstatat(AT_FDCWD, absolute, &info, noLinks) == 0, matches(info) else {
            throw Unavailable.changed
        }
        return URL(fileURLWithFileSystemRepresentation: absolute, isDirectory: false, relativeTo: nil)
    }

    private func matchesRoot(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && UInt64(truncatingIfNeeded: info.st_dev) == rootIdentity.device
            && info.st_ino == rootIdentity.inode
    }

    private func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && UInt64(truncatingIfNeeded: info.st_dev) == rootIdentity.device
            && info.st_ino == stamp.inode && info.st_size == size
            && stamp.modified == [Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
            && stamp.changed == [Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    }
}
