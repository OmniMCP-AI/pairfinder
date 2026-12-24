@preconcurrency import AVFoundation
import CoreFoundation
import CoreGraphics
import Darwin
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
    private let isLocalRegularFile: Bool

    public static func inspect(rawPath: Data) throws -> PreviewDetails {
        try inspect(rawPath: rawPath, isLocalVolume: { $0.volumeIsLocal })
    }

    static func inspect(rawPath: Data, isLocalVolume: (URLResourceValues) -> Bool?) throws -> PreviewDetails {
        guard !rawPath.isEmpty, !rawPath.contains(0), let url = rawPath.withUnsafeBytes({
            CFURLCreateFromFileSystemRepresentation(nil, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, false)
        }) as URL? else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let name = filename(of: url)
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey,
                                                      .isReadableKey, .volumeIsLocalKey, .volumeURLKey])
        guard values.isReadable != false else {
            throw CocoaError(.fileReadNoPermission)
        }
        let local = isLocalVolume(values)
        let isDirectory = values.isDirectory ?? false
        let localFile = local == true && !isDirectory ? localRegularFile(at: url) : nil
        let content: Content
        if isDirectory {
            content = .unavailable("Folder preview is unavailable.")
        } else if local == nil {
            content = .unavailable("The file’s volume could not be identified.")
        } else if local == true && localFile == nil {
            content = .unavailable("Preview requires a regular file on a local volume.")
        } else if let localFile, let type = UTType(filenameExtension: (filename(of: localFile) as NSString).pathExtension),
                  type.conforms(to: .text) || type.conforms(to: .image) || type.conforms(to: .pdf) || type.conforms(to: .audiovisualContent) {
            content = .quickLook
        } else {
            content = .unavailable("No preview is available for this file type.")
        }
        let targetVolume = localFile.flatMap { file -> URL? in
            guard file != url, let targetValues = try? file.resourceValues(forKeys: [.volumeURLKey]) else { return nil }
            return targetValues.allValues[.volumeURLKey] as? URL
        }
        return PreviewDetails(url: localFile ?? url, name: name, size: values.fileSize.map(Int64.init),
                              modified: values.contentModificationDate, isDirectory: isDirectory,
                              volumeURL: targetVolume ?? values.allValues[.volumeURLKey] as? URL,
                              content: content, isLocalVolume: local,
                              isLocalRegularFile: localFile != nil)
    }

    private static func filename(of url: URL) -> String {
        let name = url.lastPathComponent
        guard name.isEmpty else { return name }
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return "" }
            return String(cString: path).split(separator: "/").last.map(String.init) ?? ""
        }
    }

    private static func localRegularFile(at url: URL) -> URL? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            var entry = stat()
            guard lstat(path, &entry) == 0 else { return nil }

            let isLink = entry.st_mode & S_IFMT == S_IFLNK
            let resolved = isLink ? realpath(path, nil) : nil
            defer { free(resolved) }
            if isLink {
                guard let resolved, lstat(resolved, &entry) == 0 else { return nil }
            }

            let target = resolved.map { UnsafePointer($0) } ?? path
            var volume = statfs()
            guard entry.st_mode & S_IFMT == S_IFREG, statfs(target, &volume) == 0,
                  volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            guard resolved != nil else { return url }
            // A retargeted link cannot change the path handed to native readers.
            return CFURLCreateFromFileSystemRepresentation(nil, UnsafeRawPointer(target).assumingMemoryBound(to: UInt8.self),
                                                           strlen(target), false) as URL?
        }
    }

    mutating func prepareShareContent(isCurrent: () -> Bool) {
        guard isLocalVolume == false, !isDirectory else { return }
        content = MountedSharePreview.load(url, size: size, isCurrent: isCurrent)
    }

    /// Optional media properties can arrive after the file details and Quick Look are shown.
    public func loadMediaMetadata() async -> MediaMetadata? {
        guard isLocalRegularFile, let contentType = LocalMediaInput.contentType(for: url),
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
