@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

public struct PreviewDetails {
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

    /// Optional media properties can arrive after the file details and Quick Look are shown.
    public func loadMediaMetadata() async -> MediaMetadata? {
        guard !isDirectory, let contentType = LocalMediaInput.contentType(for: url), !Task.isCancelled,
              (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return nil }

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
