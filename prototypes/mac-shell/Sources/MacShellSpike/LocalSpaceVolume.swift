import Darwin
import Foundation

enum CachedMounts {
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

    static func comparablePath(_ path: String) -> Data? {
        guard path.first == "/" else { return nil }
        var parts = path.split(separator: "/").filter { $0 != "." }
        // Resolving ".." across symlinks could read an unresponsive filesystem.
        guard !parts.contains("..") else { return nil }
        if parts.count >= 2, parts[0] == "private", ["etc", "tmp", "var"].contains(parts[1]) {
            parts.removeFirst()
        }
        return Data(("/" + parts.joined(separator: "/")).utf8)
    }

    static func isNetworkFolder(_ folder: URL) -> Bool {
        guard let path = comparablePath(folder.path) else { return false }
        var closest = 0
        var network = false
        for mount in read() {
            let name = withUnsafeBytes(of: mount.f_mntonname) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name, let root = comparablePath(name), root.count > closest,
                  path == root || path.starts(with: root.last == 47 ? root : root + Data([47])) else { continue }
            closest = root.count
            network = mount.f_flags & UInt32(MNT_LOCAL) == 0
        }
        return network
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
