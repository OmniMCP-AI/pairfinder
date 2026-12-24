import Darwin
import Foundation

public struct TagCollectionRule: Codable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let tag: String
    public let color: FinderTagColor?
    public let filenameContains: String
    public fileprivate(set) var sources: [TagCollectionSource]
}

public struct TagCollectionSource: Codable, Identifiable, Equatable, Sendable {
    public let path: String
    public var id: String { path }
    public var isGranted: Bool { identity != nil }
    fileprivate var identity: DirectoryIdentity?

    public func isAvailable() -> Bool {
        let fd = openGrantedDirectory()
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    public static func approve(_ folder: URL) throws -> Self {
        let selected = folder.path
        var info = stat()
        guard folder.isFileURL, [nil, "", "localhost"].contains(folder.host), !selected.utf8.contains(0),
              lstat(selected, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw TagCollectionError.unavailable
        }
        let picked = DirectoryIdentity(info)
        guard let resolved = realpath(selected, nil) else {
            throw TagCollectionError.unavailable
        }
        defer { free(resolved) }
        guard let path = String(validatingUTF8: resolved) else { throw TagCollectionError.unavailable }
        let fd = openDirectory(at: path)
        guard fd >= 0 else { throw TagCollectionError.unavailable }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, picked.matches(info, at: fd) else { throw TagCollectionError.unavailable }
        return Self(path: path, identity: DirectoryIdentity(info, volumeID: readVolumeUUID(from: fd)))
    }

    func openGrantedDirectory() -> Int32 {
        guard let identity else { return -1 }
        let fd = openDirectory(at: path)
        guard fd >= 0 else { return -1 }
        var info = stat()
        guard fstat(fd, &info) == 0, identity.matches(info, at: fd) else {
            close(fd)
            return -1
        }
        return fd
    }
}

private struct DirectoryIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int
    let volumeID: Data?

    init(_ info: stat, volumeID: Data? = nil) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        self.volumeID = volumeID
    }

    func matches(_ info: stat, at fd: Int32) -> Bool {
        guard inode == info.st_ino, birthSeconds == info.st_birthtimespec.tv_sec,
              birthNanoseconds == info.st_birthtimespec.tv_nsec else { return false }
        // Device numbers change across mounts. Old grants and volumes without a UUID still use the device number.
        if let volumeID { return volumeID == readVolumeUUID(from: fd) }
        return device == info.st_dev
    }
}

func readVolumeUUID(from fd: Int32) -> Data? {
    var attributes = attrlist(bitmapcount: UInt16(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: 0,
                              volattr: UInt32(ATTR_VOL_UUID) | UInt32(ATTR_VOL_INFO), dirattr: 0, fileattr: 0, forkattr: 0)
    // The volume UUID follows the four-byte response length.
    var buffer = [UInt32](repeating: 0, count: 5)
    guard fgetattrlist(fd, &attributes, &buffer, 20, 0) == 0, buffer[0] == 20,
          buffer.dropFirst().contains(where: { $0 != 0 }) else { return nil }
    return buffer.withUnsafeBytes { Data($0.dropFirst(4)) }
}

/// Reopens an approved absolute path one component at a time, refusing replaced symlinks in ancestors.
func openDirectory(at path: String) -> Int32 {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return -1 }
    let components = path.split(separator: "/")
    let flags = O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    var fd = open("/", flags | (components.isEmpty ? O_RDONLY : O_EVTONLY))
    for (index, component) in components.enumerated() {
        guard fd >= 0 else { return -1 }
        guard component != ".", component != ".." else {
            close(fd)
            return -1
        }
        let mode = index == components.count - 1 ? O_RDONLY : O_EVTONLY
        let next = openat(fd, String(component), flags | mode)
        let failure = errno
        close(fd)
        if next < 0 { errno = failure }
        fd = next
    }
    return fd
}

public struct TagCollectionLibrary: Sendable {
    public static let sourceLimit = 16
    private let file: URL

    public init(file: URL) { self.file = file }

    public func list() throws -> [TagCollectionRule] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return try JSONDecoder().decode([TagCollectionRule].self, from: data)
    }

    @discardableResult
    public func save(name: String, tag: String, color: FinderTagColor?, filenameContains: String,
                     sources: [TagCollectionSource]) throws -> TagCollectionRule {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw TagCollectionError.emptyName }
        guard !tag.isEmpty, tag.rangeOfCharacter(from: .newlines) == nil, !tag.utf8.contains(0) else {
            throw TagCollectionError.invalidTag
        }
        guard !sources.isEmpty, sources.count <= Self.sourceLimit, sources.allSatisfy(\.isGranted),
              Set(sources.map(\.path)).count == sources.count else { throw TagCollectionError.invalidSources }
        let rule = TagCollectionRule(id: UUID(), name: name, tag: tag, color: color,
                                     filenameContains: filenameContains.trimmingCharacters(in: .whitespacesAndNewlines),
                                     sources: sources)
        try update { collections in
            guard !collections.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw TagCollectionError.duplicateName
            }
            collections.append(rule)
        }
        return rule
    }

    public func revokeAccess(in id: UUID, to path: String? = nil) throws {
        try update { collections in
            guard let index = collections.firstIndex(where: { $0.id == id }) else { throw TagCollectionError.missingRule }
            for source in collections[index].sources.indices where path == nil || collections[index].sources[source].path == path {
                collections[index].sources[source].identity = nil
            }
        }
    }

    public func restoreAccess(in id: UUID, to source: TagCollectionSource) throws {
        try update { collections in
            guard let index = collections.firstIndex(where: { $0.id == id }) else { throw TagCollectionError.missingRule }
            guard source.isGranted, let location = collections[index].sources.firstIndex(where: { $0.path == source.path }) else {
                throw TagCollectionError.wrongSource
            }
            collections[index].sources[location] = source
        }
    }

    func rule(_ id: UUID) throws -> TagCollectionRule {
        guard let rule = try list().first(where: { $0.id == id }) else { throw TagCollectionError.missingRule }
        return rule
    }

    private func update(_ change: (inout [TagCollectionRule]) throws -> Void) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = file.appendingPathExtension("lock")
        let fd = open(lock.path, O_WRONLY | O_CREAT | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        var collections = try list()
        try change(&collections)
        try JSONEncoder().encode(collections).write(to: file, options: .atomic)
    }
}

private enum TagCollectionError: LocalizedError {
    case unavailable, emptyName, invalidTag, duplicateName, invalidSources, missingRule, wrongSource

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The selected folder is unavailable."
        case .emptyName: return "Enter a collection name."
        case .invalidTag: return "Enter a Finder tag name on one line."
        case .duplicateName: return "A collection already uses that name."
        case .invalidSources: return "Choose up to \(TagCollectionLibrary.sourceLimit) distinct folders."
        case .missingRule: return "This collection is no longer saved."
        case .wrongSource: return "Choose the collection’s original folder to restore access."
        }
    }
}
