import Foundation

public struct PreviewDetails {
    public let url: URL
    public let name: String
    public let size: Int64?
    public let modified: Date?
    public let isDirectory: Bool

    public static func inspect(rawPath: Data) throws -> PreviewDetails {
        var bytes = rawPath.map { CChar(bitPattern: $0) } + [0]
        let url = bytes.withUnsafeMutableBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil)
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey, .isReadableKey])
        guard values.isReadable != false else {
            throw CocoaError(.fileReadNoPermission)
        }
        return PreviewDetails(url: url, name: url.lastPathComponent, size: values.fileSize.map(Int64.init), modified: values.contentModificationDate, isDirectory: values.isDirectory ?? false)
    }
}
