import Darwin
import Foundation

struct ScheduledReviewFolder: Codable, Sendable {
    enum Access: LocalizedError {
        case unavailable, expired

        var errorDescription: String? {
            switch self {
            case .unavailable: return "Choose an accessible folder on a local volume."
            case .expired: return "Access expired. Choose the folder again to authorize a new review."
            }
        }
    }

    struct Identity: Codable, Hashable, Sendable {
        let inode: ino_t
        let born: Int
        let bornNanoseconds: Int

        init(_ info: stat) {
            inode = info.st_ino
            born = info.st_birthtimespec.tv_sec
            bornNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    struct Version: Equatable, Sendable {
        let modified: Int
        let modifiedNanoseconds: Int
        let changed: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            modified = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    struct Snapshot: Sendable {
        struct File: Hashable, Sendable {
            let name: Data
            let identity: Identity
        }

        let version: Version
        var files = Set<File>()
        var folders = 0
        var partial = false

        func additions(since last: Snapshot?) -> Int? {
            guard let last, !last.partial, !partial else { return nil }
            return files.subtracting(last.files).count
        }
    }

    let path: String
    let mountPath: String
    private let volumeUUID: Data
    private let identity: Identity

    init(approving folder: URL) throws {
        let selected = folder.path
        var picked = stat()
        guard folder.isFileURL, [nil, "", "localhost"].contains(folder.host), !selected.utf8.contains(0),
              lstat(selected, &picked) == 0, picked.st_mode & S_IFMT == S_IFDIR,
              let resolved = realpath(selected, nil) else { throw Access.unavailable }
        defer { free(resolved) }
        guard let path = String(validatingUTF8: resolved) else { throw Access.unavailable }
        let fd = openDirectory(at: path)
        guard fd >= 0 else { throw Access.unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, picked.st_dev == info.st_dev, Identity(picked) == Identity(info),
              let volume = Self.localVolume(of: fd) else { throw Access.unavailable }
        self.path = path
        self.mountPath = volume.mountPath
        self.volumeUUID = volume.uuid
        self.identity = Identity(info)
    }

    func inspect(previous: Snapshot?) throws -> Snapshot {
        try Task.checkCancellation()
        let (fd, info) = try openApprovedDirectory()
        let version = Version(info)
        if let previous, previous.version == version {
            close(fd)
            return previous
        }
        guard let stream = fdopendir(fd) else {
            close(fd)
            throw Access.unavailable
        }
        defer { closedir(stream) }
        var result = Snapshot(version: version)
        var remaining = 10_000
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                result.partial = result.partial || errno != 0
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let nameType = entry.pointee.d_type
            let counted = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: length + 1) { name in
                    if name[0] == 46 && (length == 1 || (length == 2 && name[1] == 46)) { return false }
                    guard remaining > 0 else { return true }
                    // Never follow links or inspect the contents of an entry, even if its type changes.
                    guard nameType == DT_DIR || nameType == DT_REG || nameType == DT_UNKNOWN else { return true }
                    var child = stat()
                    guard fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                        result.partial = true
                        return true
                    }
                    guard child.st_dev == info.st_dev else { return true }
                    switch child.st_mode & S_IFMT {
                    case S_IFREG: result.files.insert(.init(name: Data(bytes: name, count: length), identity: Identity(child)))
                    case S_IFDIR: result.folders += 1
                    default: break
                    }
                    return true
                }
            }
            if counted {
                guard remaining > 0 else {
                    result.partial = true
                    break
                }
                remaining -= 1
            }
        }
        try Task.checkCancellation()
        let (current, currentInfo) = try openApprovedDirectory()
        close(current)
        result.partial = result.partial || Version(currentInfo) != version
        return result
    }

    private func openApprovedDirectory() throws -> (fd: Int32, info: stat) {
        let fd = openDirectory(at: path)
        guard fd >= 0 else {
            if errno == EACCES || errno == EPERM || errno == ELOOP || errno == ENOTDIR { throw Access.expired }
            throw Access.unavailable
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw Access.unavailable
        }
        guard let volume = Self.localVolume(of: fd) else {
            close(fd)
            throw Access.expired
        }
        guard volume.uuid == volumeUUID, Identity(info) == identity else {
            defer { close(fd) }
            // A detached mount root can expose a directory on its parent's filesystem.
            var parent = stat()
            if volume.uuid != volumeUUID,
               let approved = MountedVolumePath.comparablePath(mountPath),
               MountedVolumePath.comparablePath(path) == approved,
               let current = MountedVolumePath.comparablePath(volume.mountPath),
               current != approved,
               fstatat(fd, "..", &parent, AT_SYMLINK_NOFOLLOW) == 0,
               parent.st_dev == info.st_dev {
                throw Access.unavailable
            }
            throw Access.expired
        }
        return (fd, info)
    }

    private static func localVolume(of fd: Int32) -> (uuid: Data, mountPath: String)? {
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let mountPath = withUnsafeBytes(of: fs.f_mntonname) {
            String(validatingUTF8: $0.bindMemory(to: CChar.self).baseAddress!)
        }
        var attributes = attrlist(bitmapcount: UInt16(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: 0,
                                  volattr: UInt32(ATTR_VOL_UUID) | UInt32(ATTR_VOL_INFO), dirattr: 0, fileattr: 0, forkattr: 0)
        // The volume UUID follows the four-byte response length.
        var buffer = [UInt32](repeating: 0, count: 5)
        guard let mountPath, fgetattrlist(fd, &attributes, &buffer, 20, 0) == 0, buffer[0] == 20,
              buffer.dropFirst().contains(where: { $0 != 0 }) else { return nil }
        return (buffer.withUnsafeBytes { Data($0.dropFirst(4)) }, mountPath)
    }
}
