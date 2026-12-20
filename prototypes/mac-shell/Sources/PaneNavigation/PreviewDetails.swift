@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

public struct PreviewDetails {
    public enum Content {
        case quickLook
        case text(String)
        case image(CGImage)
        case pdfFirstPage(CGImage)
        case unavailable(String)
    }

    public struct MediaMetadata: Sendable {
        public struct Dimensions: Sendable {
            public let width: Int
            public let height: Int
        }

        public let duration: Double?
        public let dimensions: Dimensions?
    }

    public let url: URL
    public let name: String
    public let size: Int64?
    public let modified: Date?
    public let isDirectory: Bool
    public let volumeURL: URL?
    public internal(set) var content: Content
    private let isLocalVolume: Bool?

    public static func inspect(rawPath: Data) throws -> PreviewDetails {
        try inspect(rawPath: rawPath, isLocalVolume: { $0.volumeIsLocal })
    }

    static func inspect(rawPath: Data, isLocalVolume: (URLResourceValues) -> Bool?) throws -> PreviewDetails {
        var bytes = rawPath.map { CChar(bitPattern: $0) } + [0]
        let url = bytes.withUnsafeMutableBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil)
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey,
                                                      .isReadableKey, .volumeIsLocalKey, .volumeURLKey])
        guard values.isReadable != false else {
            throw CocoaError(.fileReadNoPermission)
        }
        let local = isLocalVolume(values)
        let isDirectory = values.isDirectory ?? false
        let content: Content
        if isDirectory {
            content = .unavailable("Folder preview is unavailable.")
        } else if local == nil {
            content = .unavailable("The file’s volume could not be identified.")
        } else if local == true, let type = UTType(filenameExtension: url.pathExtension),
                  type.conforms(to: .text) || type.conforms(to: .image) || type.conforms(to: .pdf) || type.conforms(to: .audiovisualContent) {
            content = .quickLook
        } else {
            content = .unavailable("No preview is available for this file type.")
        }
        return PreviewDetails(url: url, name: url.lastPathComponent, size: values.fileSize.map(Int64.init),
                              modified: values.contentModificationDate, isDirectory: isDirectory,
                              volumeURL: values.allValues[.volumeURLKey] as? URL, content: content, isLocalVolume: local)
    }

    mutating func prepareShareContent(isCurrent: () -> Bool) {
        guard isLocalVolume == false, !isDirectory else { return }
        content = MountedSharePreview.load(url, size: size, isCurrent: isCurrent)
    }

    /// Optional media properties can arrive after the file details and Quick Look are shown.
    public func loadMediaMetadata() async -> MediaMetadata? {
        guard isLocalVolume == true, !isDirectory, let contentType = LocalMediaInput.contentType(for: url),
              !Task.isCancelled else { return nil }

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        guard !Task.isCancelled,
              let input = try? LocalMediaInput(url, maximumReadBytes: 8 * 1024 * 1024, deadline: deadline) else { return nil }
        if contentType.conforms(to: .audio) {
            guard !Task.isCancelled, let duration = input.estimateAudioDuration(), !Task.isCancelled else { return nil }
            return MediaMetadata(duration: duration, dimensions: nil)
        }
        let asset = input.makeAsset(preciseTiming: false)
        defer { withExtendedLifetime(input) {} }

        return await withTaskCancellationHandler {
            let timeout = Task {
                do { try await ContinuousClock().sleep(until: deadline) }
                catch { return }
                asset.cancelLoading()
            }
            defer { timeout.cancel() }

            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            let duration = (try? await asset.load(.duration))?.seconds
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            let dimensions = await Self.videoDimensions(asset)
            guard !Task.isCancelled, input.isUnchanged else { return nil }
            let usableDuration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            guard usableDuration != nil || dimensions != nil else { return nil }
            return MediaMetadata(duration: usableDuration, dimensions: dimensions)
        } onCancel: {
            DispatchQueue.global(qos: .userInitiated).async { asset.cancelLoading() }
        }
    }

    private static func videoDimensions(_ asset: AVAsset) async -> MediaMetadata.Dimensions? {
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first, !Task.isCancelled,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let display = CGRect(origin: .zero, size: size).applying(transform)
        guard let width = Int(exactly: display.width.rounded()), let height = Int(exactly: display.height.rounded()),
              width > 0, height > 0 else { return nil }
        return MediaMetadata.Dimensions(width: width, height: height)
    }
}
