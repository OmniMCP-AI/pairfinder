import CryptoKit
import Darwin
import Foundation
import PaneNavigation

enum CachedMounts {
    struct Source: Equatable {
        let fileSystem: Data
        let name: Data

        var smbFingerprint: Data? {
            guard fileSystem == Data("smbfs".utf8) else { return nil }
            // Keep raw kernel source strings, which can include usernames, out of saved workspaces.
            return Data(SHA256.hash(data: fileSystem + Data([0]) + name))
        }
    }

    static func read() -> ArraySlice<statfs> {
        // MNT_NOWAIT asks the kernel for cached records without touching a share.
        let count = Int(getfsstat(nil, 0, MNT_NOWAIT))
        let stride = MemoryLayout<statfs>.stride
        guard count > 0, count < Int(Int32.max) / stride - 8 else { return [] }
        var mounts: [statfs] = Array(repeating: .init(), count: count + 8)
        let filled = mounts.withUnsafeMutableBufferPointer {
            Int(getfsstat($0.baseAddress, Int32($0.count * stride), MNT_NOWAIT))
        }
        return mounts.prefix(max(0, filled))
    }

    static func isNetworkFolder(_ folder: URL) -> Bool {
        isNetworkPath(Data(folder.path.utf8))
    }

    static func isNetworkPath(_ path: Data) -> Bool {
        guard let comparable = MountedVolumePath.comparablePath(path),
              let flags = flags(containing: comparable) else { return false }
        return flags & UInt32(MNT_LOCAL) == 0
    }

    static func source(at path: String) -> Source? {
        guard let path = MountedVolumePath.comparablePath(path) else { return nil }
        for mount in read() where root(of: mount) == path {
            let fileSystem = withUnsafeBytes(of: mount.f_fstypename) { Data($0.prefix { $0 != 0 }) }
            let source = withUnsafeBytes(of: mount.f_mntfromname) { bytes in
                bytes.firstIndex(of: 0).map { Data(bytes.prefix($0)) }
            }
            guard !fileSystem.isEmpty, let source, !source.isEmpty else { return nil }
            // Treat the kernel's source bytes as opaque and never show them in the UI.
            return Source(fileSystem: fileSystem, name: source)
        }
        return nil
    }

    static func flags(containing path: Data) -> UInt32? {
        var closest = 0
        var flags: UInt32?
        for mount in read() {
            guard let root = root(of: mount), root.count > closest,
                  path == root || path.starts(with: root.last == 47 ? root : root + Data([47])) else { continue }
            closest = root.count
            flags = mount.f_flags
        }
        return flags
    }

    private static func root(of mount: statfs) -> Data? {
        withUnsafeBytes(of: mount.f_mntonname) { bytes in
            guard let end = bytes.firstIndex(of: 0) else { return nil }
            return MountedVolumePath.comparablePath(Data(bytes.prefix(end)))
        }
    }
}

struct LocalSpaceVolume: Identifiable {
    let id: String
    let name: String
    let url: URL

    struct Counters: Encodable {
        let capacity: UInt64
        let free: UInt64
    }

    private init?(url: URL) {
        let url = URL(fileURLWithPath: url.path, isDirectory: true)
        guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
              let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey]),
              let id = values.volumeUUIDString, !id.isEmpty else { return nil }
        self.url = url
        self.id = id
        self.name = values.volumeName ?? url.lastPathComponent
    }

    static func mounted() -> (startup: Self?, additional: [Self]) {
        let startup = Self(url: URL(fileURLWithPath: "/", isDirectory: true))
        // The free-space monitor runs automatically. Filter cached mount flags before
        // requesting any filesystem metadata, which can prompt for access to a share.
        var seen = Set(startup.map { [$0.id] } ?? [])
        let additional = CachedMounts.read().compactMap(visibleLocalMount)
            .compactMap(Self.init(url:)).filter { seen.insert($0.id).inserted }
        return (startup, additional.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    static func visibleLocalMount(_ mount: statfs) -> URL? {
        guard mount.f_flags & UInt32(MNT_LOCAL) != 0,
              mount.f_flags & UInt32(MNT_DONTBROWSE) == 0 else { return nil }
        return withUnsafeBytes(of: mount.f_mntonname) { bytes in
            guard bytes.first == 47, bytes.contains(0),
                  let path = bytes.bindMemory(to: CChar.self).baseAddress else { return nil }
            return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        }
    }

    static func contains(_ folder: String, id: String) -> Bool {
        Self.id(containing: folder) == id
    }

    static func id(containing folder: String) -> String? {
        Self(url: URL(fileURLWithPath: folder, isDirectory: true))?.id
    }

    func counters() -> Counters? {
        // A detached mount path may belong to a different filesystem.
        guard Self(url: url)?.id == id,
              let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let capacity = (attributes[.systemSize] as? NSNumber)?.uint64Value,
              let free = (attributes[.systemFreeSize] as? NSNumber)?.uint64Value,
              capacity > 0, free <= capacity,
              Self(url: url)?.id == id else { return nil }
        return Counters(capacity: capacity, free: free)
    }
}
