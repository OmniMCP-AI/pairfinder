import Darwin
import Foundation

public enum TagCollections {
    public struct Location: Identifiable, Sendable {
        public enum State: Equatable, Sendable { case complete, partial, unavailable, revoked }

        public let path: String
        public let state: State
        public let files: [URL]
        public var id: String { path }
    }

    /// Reads native tags on regular files within each currently approved folder.
    public static func scan(_ id: UUID, in library: TagCollectionLibrary,
                            entriesPerLocation: Int = 20_000) throws -> [Location] {
        let rule = try library.rule(id)
        let revokedPaths = Set(rule.sources.filter { !$0.isGranted }.map(\.path))
        let locations = try rule.sources.map { source in
            try Task.checkCancellation()
            guard !revokedPaths.contains(where: { contains($0, source.path) }) else {
                return Location(path: source.path, state: .revoked, files: [])
            }
            let fd = source.openGrantedDirectory()
            guard fd >= 0 else { return Location(path: source.path, state: .unavailable, files: []) }
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                close(fd)
                return Location(path: source.path, state: .unavailable, files: [])
            }
            var scan = Scan(rule: rule, device: info.st_dev, revokedPaths: revokedPaths,
                            remaining: min(max(0, entriesPerLocation), 20_000))
            guard scan.visit(fd, at: URL(fileURLWithPath: source.path, isDirectory: true), depth: 0) else {
                return Location(path: source.path, state: .unavailable, files: [])
            }
            let current = source.openGrantedDirectory()
            guard current >= 0 else { return Location(path: source.path, state: .unavailable, files: []) }
            close(current)
            return Location(path: source.path, state: scan.partial ? .partial : .complete,
                            files: scan.files.sorted { $0.path < $1.path })
        }
        try Task.checkCancellation()
        let current = try library.rule(id)
        let currentRevokedPaths = Set(current.sources.filter { !$0.isGranted }.map(\.path))
        let changedAccess = revokedPaths.symmetricDifference(currentRevokedPaths)
        return current.sources.map { source in
            guard !currentRevokedPaths.contains(where: { contains($0, source.path) }) else {
                return Location(path: source.path, state: .revoked, files: [])
            }
            guard !changedAccess.contains(where: { contains(source.path, $0) || contains($0, source.path) }) else {
                return Location(path: source.path, state: .partial, files: [])
            }
            return zip(rule.sources, locations).first(where: { $0.0 == source })?.1
                ?? Location(path: source.path, state: .partial, files: [])
        }
    }

    private static func contains(_ directory: String, _ path: String) -> Bool {
        directory == "/" || path == directory || path.hasPrefix(directory + "/")
    }

    private struct Scan {
        let rule: TagCollectionRule
        let device: dev_t
        let revokedPaths: Set<String>
        var remaining: Int
        var partial = false
        var files: [URL] = []

        // Takes ownership of the descriptor. Child opens stay relative to already validated directories.
        mutating func visit(_ fd: Int32, at folder: URL, depth: Int) -> Bool {
            guard let stream = fdopendir(fd) else {
                close(fd)
                return false
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    partial = partial || errno != 0
                    return true
                }
                let capacity = Int(entry.pointee.d_namlen) + 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                    pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
                }
                if name == "." || name == ".." { continue }
                guard remaining > 0, files.count < 500, !Task.isCancelled else {
                    partial = true
                    return true
                }
                remaining -= 1
                guard let name else {
                    partial = true
                    continue
                }
                inspect(name, in: fd, at: folder, depth: depth)
            }
        }

        private mutating func inspect(_ name: String, in fd: Int32, at folder: URL, depth: Int) {
            let folderPath = folder.path
            let path = folderPath == "/" ? "/" + name : folderPath + "/" + name
            guard !revokedPaths.contains(path) else { return }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                partial = true
                return
            }
            guard info.st_dev == device else { return }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard depth < 32 else {
                    partial = true
                    return
                }
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else {
                    partial = true
                    return
                }
                guard fstat(child, &info) == 0, info.st_dev == device else {
                    close(child)
                    partial = true
                    return
                }
                if !visit(child, at: folder.appendingPathComponent(name, isDirectory: true), depth: depth + 1) {
                    partial = true
                }
            case S_IFREG:
                guard rule.filenameContains.isEmpty || name.localizedCaseInsensitiveContains(rule.filenameContains) else { return }
                let child = openat(fd, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else {
                    partial = true
                    return
                }
                defer { close(child) }
                guard fstat(child, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == S_IFREG else {
                    partial = true
                    return
                }
                do {
                    let tags = try FinderTags.read(fromDescriptor: child)
                    if tags.contains(where: { $0.name.caseInsensitiveCompare(rule.tag) == .orderedSame &&
                        (rule.color == nil || rule.color == $0.color) }) {
                        files.append(folder.appendingPathComponent(name, isDirectory: false))
                    }
                } catch { partial = true }
            default:
                break
            }
        }
    }
}
