import Darwin
import Foundation
import UniformTypeIdentifiers

/// Read only the selected file and give the preview renderer bytes instead of a share URL.
enum MountedSharePreview {
    private static let rasterTypes: Set<UTType> = [.png, .jpeg, .tiff, .gif, .heic, .heif, .bmp, .webP]

    static func load(_ url: URL, size: Int64?, isCurrent: () -> Bool) -> PreviewDetails.Content {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .text) || type.conforms(to: .pdf) || rasterTypes.contains(type) else {
            return .unavailable("Content preview is unavailable for this file type on mounted shares.")
        }
        let limit = type.conforms(to: .text) ? 128 * 1024 : 8 * 1024 * 1024
        guard let size, size <= limit else {
            return .unavailable("This file exceeds the mounted-share preview limit.")
        }
        guard let bytes = try? read(url, limit: limit, isCurrent: isCurrent), isCurrent() else {
            return .unavailable("The file could not be read from the mounted share.")
        }
        if type.conforms(to: .pdf) {
            guard let page = try? PDFComparison.firstPagePreview(of: bytes) else {
                return .unavailable("The first page of this PDF could not be displayed.")
            }
            return .pdfFirstPage(page)
        }
        if rasterTypes.contains(type) {
            guard let image = try? ComparisonImage.decode(bytes, thumbnailLimit: 1_600, acceptedTypes: rasterTypes) else {
                return .unavailable("The image could not be displayed.")
            }
            return .image(image.image)
        }
        let unicodeMark = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff])
        let text = unicodeMark ? String(data: bytes, encoding: .utf16) : String(data: bytes, encoding: .utf8)
        guard let text, !text.utf8.contains(0) else {
            return .unavailable("The text encoding is unsupported.")
        }
        return .text(text)
    }

    private static func read(_ url: URL, limit: Int, isCurrent: () -> Bool) throws -> Data {
        let failure = CocoaError(.fileReadUnknown)
        guard isCurrent() else { throw CancellationError() }
        var entry = stat()
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path, lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
                  entry.st_flags & UInt32(SF_DATALESS) == 0, isCurrent() else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw failure }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var initial = stat()
        guard isCurrent(), fstat(descriptor, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG,
              initial.st_dev == entry.st_dev, initial.st_ino == entry.st_ino,
              initial.st_flags & UInt32(SF_DATALESS) == 0, (0...Int64(limit)).contains(initial.st_size) else {
            throw failure
        }
        var bytes = Data()
        let expectedSize = Int(initial.st_size)
        while bytes.count < expectedSize {
            guard isCurrent() else { throw CancellationError() }
            guard let chunk = try handle.read(upToCount: min(64 * 1024, expectedSize - bytes.count)),
                  !chunk.isEmpty else { break }
            bytes.append(chunk)
        }

        var final = stat()
        guard isCurrent(), bytes.count == expectedSize,
              fstat(descriptor, &final) == 0, final.st_size == initial.st_size,
              final.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec else { throw failure }
        return bytes
    }
}
