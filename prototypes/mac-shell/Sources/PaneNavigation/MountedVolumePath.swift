import Foundation

/// Compare mounted paths without accessing the filesystem after an unmount.
public struct MountedVolumePath: Hashable {
    private let root: Data

    public init(_ mountPath: String) {
        var bytes = Data(mountPath.utf8)
        while bytes.count > 1 && bytes.last == 47 { bytes.removeLast() }
        root = bytes
    }

    public static func comparablePath(_ path: String) -> Data? {
        guard path.first == "/" else { return nil }
        var parts = path.split(separator: "/").filter { $0 != "." }
        // Resolving ".." across symlinks could read an unresponsive filesystem.
        guard !parts.contains("..") else { return nil }
        if parts.count >= 2, parts[0] == "private", ["etc", "tmp", "var"].contains(parts[1]) {
            parts.removeFirst()
        }
        return Data(("/" + parts.joined(separator: "/")).utf8)
    }

    public func contains(_ path: Data) -> Bool {
        let prefix = root.last == 47 ? root : root + Data([47])
        return path == root || path.starts(with: prefix)
    }

    public static func deepest(containing path: Data, in mounts: some Sequence<Self>) -> Self? {
        mounts.lazy.filter { $0.contains(path) }.max { $0.root.count < $1.root.count }
    }
}
