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
        comparablePath(Data(path.utf8))
    }

    public static func comparablePath(_ path: Data) -> Data? {
        let slash: UInt8 = 47
        guard path.first == slash, !path.contains(0) else { return nil }
        var parts = path.split(separator: slash).filter { !$0.elementsEqual([46]) }
        // Resolving ".." across symlinks could read an unresponsive filesystem.
        guard !parts.contains(where: { $0.elementsEqual([46, 46]) }) else { return nil }
        if parts.count >= 2, parts[0].elementsEqual("private".utf8),
           ["etc", "tmp", "var"].contains(where: { parts[1].elementsEqual($0.utf8) }) {
            parts.removeFirst()
        }
        return Data([slash]) + Data(parts.joined(separator: [slash]))
    }

    public func contains(_ path: Data) -> Bool {
        let prefix = root.last == 47 ? root : root + Data([47])
        return path == root || path.starts(with: prefix)
    }

    public static func deepest(containing path: Data, in mounts: some Sequence<Self>) -> Self? {
        mounts.lazy.filter { $0.contains(path) }.max { $0.root.count < $1.root.count }
    }
}
