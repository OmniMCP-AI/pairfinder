import CoreGraphics
import Darwin
import Foundation
import PaneNavigation

enum FileThumbnail {
    // Limit automatic reads to common raster formats.
    private static let extensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "jpeg", "jpg", "png", "tif", "tiff", "webp",
    ]

    static func supports(_ item: ListingRow) -> Bool {
        guard item.supportsFileHandoff, !item.directory, let dot = item.rawName.lastIndex(of: 46) else { return false }
        let suffix = item.rawName[item.rawName.index(after: dot)...]
        guard (3...4).contains(suffix.count) else { return false }
        return extensions.contains(String(decoding: suffix, as: UTF8.self).lowercased())
    }

    static func load(_ itemPath: Data, isCancelled: () -> Bool) -> CGImage? {
        guard !isCancelled(), let path = String(data: itemPath, encoding: .utf8),
              let comparablePath = MountedVolumePath.comparablePath(path),
              let flags = CachedMounts.flags(containing: comparablePath),
              flags & UInt32(MNT_LOCAL) != 0 else { return nil }

        let comparable = String(decoding: comparablePath, as: UTF8.self)
        // Re-expand macOS's standard aliases so the file open can refuse all symlinks.
        let physical = ["/tmp/", "/var/", "/etc/"].contains(where: { comparable.hasPrefix($0) })
            ? "/private" + comparable : comparable
        return try? ComparisonImage.localThumbnail(at: physical) {
            if isCancelled() { throw CancellationError() }
        }
    }
}
