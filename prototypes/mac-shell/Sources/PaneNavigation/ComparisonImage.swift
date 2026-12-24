import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public struct ComparisonImage: Sendable {
    private static let featurePrintRevision = VNGenerateImageFeaturePrintRequestRevision1

    public let image: CGImage
    public let width: Int
    public let height: Int
    public let contentType: UTType

    /// Compare only the decoded previews. Smaller distances mean more similar visual features.
    public func visualDistance(to other: Self) throws -> Float {
        try Self.visualDistance(featurePrint(), other.featurePrint())
    }

    static func visualDistance(_ left: VNFeaturePrintObservation, _ right: VNFeaturePrintObservation) throws -> Float {
        var distance: Float = 0
        try left.computeDistance(&distance, to: right)
        guard distance.isFinite, distance >= 0 else {
            throw ImageLoadError.reason("Visual similarity is unavailable for these images.")
        }
        return distance
    }

    /// A conservative review heuristic for revision 1. Distances are visual evidence.
    static func hasCloseVariantDistance(_ distance: Float) -> Bool {
        featurePrintRevision == VNGenerateImageFeaturePrintRequestRevision1 && distance <= 15
    }

    func featurePrint() throws -> VNFeaturePrintObservation {
        try Self.featurePrint(of: image)
    }

    static func featurePrint(of image: CGImage) throws -> VNFeaturePrintObservation {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = featurePrintRevision
        request.imageCropAndScaleOption = .scaleFit
        try VNImageRequestHandler(cgImage: image).perform([request])
        guard let observation = request.results?.first else {
            throw ImageLoadError.reason("Visual similarity is unavailable for this image.")
        }
        return observation
    }

    public static func load(_ url: URL) throws -> Self {
        try load(url, thumbnailLimit: 1_600)
    }

    static func load(_ url: URL, thumbnailLimit: Int, localOnly: Bool = false) throws -> Self {
        try load(url, thumbnailLimit: thumbnailLimit, localOnly: localOnly,
                 checkCancellation: { try Task.checkCancellation() })
    }

    public static func localThumbnail(at path: String, checkCancellation: () throws -> Void) throws -> CGImage {
        try checkCancellation()
        // The worker borrows a thread. Restore its policy even if a file is unavailable.
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let policy = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
        guard policy >= 0, setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { _ = setiopolicy_np(kind, IOPOL_SCOPE_THREAD, policy) }

        let url = URL(fileURLWithPath: path, isDirectory: false)
        return try load(url, thumbnailLimit: 32, localOnly: true, automaticThumbnail: true,
                        checkCancellation: checkCancellation).image
    }

    private static func load(_ url: URL, thumbnailLimit: Int, localOnly: Bool, automaticThumbnail: Bool = false,
                             checkCancellation: () throws -> Void) throws -> Self {
        try checkCancellation()
        guard url.isFileURL else { throw ImageLoadError.reason("Select a regular image file.") }
        let openFlags = automaticThumbnail ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | openFlags | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw ImageLoadError.reason("Can’t open the selected image file.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ImageLoadError.reason("Select a regular image file.")
        }
        if localOnly {
            var volume = statfs()
            guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                throw ImageLoadError.reason("Photo review requires files on a local volume.")
            }
        }
        let maximumMiB = automaticThumbnail ? 8 : 32
        let limit = maximumMiB * 1024 * 1024
        guard info.st_size <= limit else {
            throw ImageLoadError.reason("Choose an image smaller than \(maximumMiB) MiB.")
        }
        var bytes = Data()
        while bytes.count <= limit {
            try checkCancellation()
            let next = try handle.read(upToCount: min(64 * 1024, limit + 1 - bytes.count))
            guard let next, !next.isEmpty else { break }
            bytes.append(next)
        }
        guard bytes.count <= limit else {
            throw ImageLoadError.reason("Choose an image smaller than \(maximumMiB) MiB.")
        }
        return try decode(bytes, thumbnailLimit: thumbnailLimit, cacheImmediately: automaticThumbnail,
                          checkCancellation: checkCancellation)
    }

    static func decode(_ bytes: Data, thumbnailLimit: Int, acceptedTypes: Set<UTType>? = nil,
                       cacheImmediately: Bool = false, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> Self {
        try checkCancellation()
        let settings = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, settings),
              let kind = CGImageSourceGetType(source),
              let contentType = UTType(kind as String), contentType.conforms(to: .image),
              acceptedTypes?.contains(contentType) != false,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, settings) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            throw ImageLoadError.reason("Choose a supported image, such as PNG or JPEG.")
        }
        guard width <= 80_000_000 / height else {
            throw ImageLoadError.reason("Choose an image smaller than 80 megapixels.")
        }
        try checkCancellation()
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailLimit,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: cacheImmediately,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw ImageLoadError.reason("The image could not be decoded. Try exporting it as PNG.")
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        return Self(image: image, width: rotated ? height : width,
                    height: rotated ? width : height, contentType: contentType)
    }
}

private enum ImageLoadError: LocalizedError {
    case reason(String)

    var errorDescription: String? {
        switch self {
        case .reason(let message): return message
        }
    }
}
