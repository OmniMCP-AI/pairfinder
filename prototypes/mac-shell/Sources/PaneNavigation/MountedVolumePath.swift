import Foundation

/// Compare mounted paths without accessing the filesystem after an unmount.
public struct MountedVolumePath: Equatable {
    private let root: Data

    public init(_ mountPath: String) {
        var bytes = Data(mountPath.utf8)
        while bytes.count > 1 && bytes.last == 47 { bytes.removeLast() }
        root = bytes
    }

    public func contains(_ path: Data) -> Bool {
        let prefix = root.last == 47 ? root : root + Data([47])
        return path == root || path.starts(with: prefix)
    }
}
