@preconcurrency import AVFoundation
import Darwin
import Foundation
import UniformTypeIdentifiers
import Vision

/// Read-only review of short frame samples from explicitly selected local videos.
public enum VideoVariantReview {
    public static let maximumFiles = 6
    private static let durationTolerance = 0.25
    private static let samplePositions = [0.2, 0.5, 0.8]
    public static let sampleCount = samplePositions.count

    public struct Video: Sendable {
        public let url: URL
        public let width: Int
        public let height: Int
        public let duration: Double
        public let encoding: String
    }

    public struct Frame: Sendable {
        public let image: CGImage
        public let time: Double
    }

    public struct Sample: Identifiable, Sendable {
        public let id: Int
        public let left: Frame
        public let right: Frame
        public let distance: Float
    }

    public struct Pair: Identifiable, Sendable {
        public let left: Video
        public let right: Video
        public let samples: [Sample]

        public var id: [URL] { [left.url, right.url] }
        public var durationDifference: Double { abs(left.duration - right.duration) }
        public var hasSimilarDuration: Bool { durationDifference <= durationTolerance }

        public var distance: Float? {
            guard samples.count == sampleCount else { return nil }
            return samples.reduce(0) { $0 + $1.distance } / Float(samples.count)
        }

        /// A candidate only if playback confirms the same content, framing and audio.
        public var higherResolutionCandidate: Video? {
            guard distance != nil, left.width != right.width,
                  left.width * right.height == right.width * left.height else { return nil }
            return left.width > right.width ? left : right
        }
    }

    public struct Skipped: Identifiable, Sendable {
        public let url: URL
        public let reason: String
        public var id: URL { url }
    }

    public struct Report: Sendable {
        public let pairs: [Pair]
        public let skipped: [Skipped]
    }

    private struct InspectedVideo {
        let metadata: Video
        let samples: [SampledFrame?]
    }

    private struct SampledFrame {
        let frame: Frame
        let featurePrint: VNFeaturePrintObservation
    }

    public static func analyze(_ files: [URL]) async throws -> Report {
        try Task.checkCancellation()
        guard (2...maximumFiles).contains(files.count), Set(files).count == files.count else {
            throw Failure.selection
        }
        var inspected: [InspectedVideo] = []
        var skipped: [Skipped] = []
        for file in files {
            try Task.checkCancellation()
            do {
                inspected.append(try await inspect(file))
            } catch {
                try Task.checkCancellation()
                let failure = error as? Failure ?? .unreadable
                skipped.append(Skipped(url: file, reason: failure.localizedDescription))
            }
        }

        var pairs: [Pair] = []
        for (index, left) in inspected.enumerated() {
            for right in inspected.dropFirst(index + 1) {
                try Task.checkCancellation()
                let samples = abs(left.metadata.duration - right.metadata.duration) <= durationTolerance
                    ? compare(left.samples, right.samples) : []
                pairs.append(Pair(left: left.metadata, right: right.metadata, samples: samples))
            }
        }
        try Task.checkCancellation()
        pairs.sort { ($0.distance ?? .infinity) < ($1.distance ?? .infinity) }
        return Report(pairs: pairs, skipped: skipped)
    }

    private static func compare(_ left: [SampledFrame?], _ right: [SampledFrame?]) -> [Sample] {
        zip(left, right).enumerated().compactMap { index, frames in
            guard let left = frames.0, let right = frames.1,
                  abs(left.frame.time - right.frame.time) <= durationTolerance,
                  let distance = try? ComparisonImage.visualDistance(left.featurePrint, right.featurePrint) else { return nil }
            return Sample(id: index, left: left.frame, right: right.frame, distance: distance)
        }
    }

    private static func inspect(_ file: URL) async throws -> InspectedVideo {
        let input = try OpenVideo(file)
        let asset = AVURLAsset(url: input.url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue),
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
        ])
        asset.resourceLoader.setDelegate(input, queue: DispatchQueue(label: "PairFinder.VideoVariantInput"))
        defer { withExtendedLifetime(input) {} }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let duration = try await asset.load(.duration).seconds
            try Task.checkCancellation()
            let tracks = try await asset.loadTracks(withMediaType: .video)
            try Task.checkCancellation()
            guard duration.isFinite, duration > 0, tracks.count == 1, let track = tracks.first else {
                throw Failure.unsupportedTracks
            }
            let (size, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
            try Task.checkCancellation()
            let display = CGRect(origin: .zero, size: size).applying(transform)
            guard (1...8192).contains(display.width), (1...8192).contains(display.height), !formats.isEmpty,
                  formats.allSatisfy({ format in
                      let size = CMVideoFormatDescriptionGetDimensions(format)
                      return (1...8192).contains(size.width) && (1...8192).contains(size.height)
                          && Int(size.width) * Int(size.height) <= 33_554_432
                  }) else { throw Failure.unsupportedTracks }

            let encoding = Set(formats.map { format in
                encodingName(CMFormatDescriptionGetMediaSubType(format))
            }).sorted().joined(separator: ", ")
            let video = Video(url: file, width: Int(display.width.rounded()), height: Int(display.height.rounded()),
                              duration: duration, encoding: encoding)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 480)
            let tolerance = CMTime(seconds: min(duration * 0.1, durationTolerance), preferredTimescale: 60_000)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance

            var samples: [SampledFrame?] = []
            for position in samplePositions {
                try Task.checkCancellation()
                let time = CMTime(seconds: duration * position, preferredTimescale: 60_000)
                do {
                    let frame = try await sample(generator, at: time)
                    try Task.checkCancellation()
                    let featurePrint = try ComparisonImage.featurePrint(of: frame.image)
                    samples.append(SampledFrame(frame: frame, featurePrint: featurePrint))
                } catch {
                    try Task.checkCancellation()
                    samples.append(nil)
                }
            }
            try input.verifyUnchanged()
            return InspectedVideo(metadata: video, samples: samples)
        } onCancel: {
            asset.cancelLoading()
        }
    }

    private static func encodingName(_ code: FourCharCode) -> String {
        let fourCC = String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
        switch fourCC {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "apco": return "ProRes 422 Proxy"
        case "apcs": return "ProRes 422 LT"
        case "apcn": return "ProRes 422"
        case "apch": return "ProRes 422 HQ"
        case "ap4h": return "ProRes 4444"
        case "ap4x": return "ProRes 4444 XQ"
        default: return fourCC
        }
    }

    private static func sample(_ generator: AVAssetImageGenerator, at time: CMTime) async throws -> Frame {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImageAsynchronously(for: time) { image, actual, error in
                    guard let image, actual.seconds.isFinite else {
                        continuation.resume(throwing: error ?? Failure.unreadable)
                        return
                    }
                    continuation.resume(returning: Frame(image: image, time: actual.seconds))
                }
                // Cover cancellation that arrives before AVFoundation registers the request.
                if Task.isCancelled { generator.cancelAllCGImageGeneration() }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }

    fileprivate enum Failure: LocalizedError {
        case selection
        case invalidFile
        case unsupportedTracks
        case unreadable
        case changedFile

        var errorDescription: String? {
            switch self {
            case .selection: return "Select 2 to \(maximumFiles) distinct local videos to compare."
            case .invalidFile: return "Choose a downloaded MP4, M4V, or MOV regular file on a local volume."
            case .unsupportedTracks: return "Review requires one supported video track with a known duration, within the supported frame size."
            case .unreadable: return "The video could not be read within the review limits."
            case .changedFile: return "The video changed during review. Select it again when it is ready."
            }
        }
    }
}

/// Supplies AVFoundation with only the validated open file, independent of subsequent path changes.
private final class OpenVideo: NSObject, AVAssetResourceLoaderDelegate {
    let url: URL
    private let file: FileHandle
    private let size: Int64
    private let modified: timespec
    private let type: UTType
    // The delegate uses a serial queue. Bound cumulative reads, including repeated seeks.
    private var remainingBytes = 64 * 1024 * 1024

    init(_ selected: URL) throws {
        guard selected.isFileURL, LocalVideoInspector.supports(filename: selected.lastPathComponent) else {
            throw VideoVariantReview.Failure.invalidFile
        }
        var entry = stat()
        let descriptor = selected.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path, lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG,
                  entry.st_flags & UInt32(SF_DATALESS) == 0 else { return -1 }
            return open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw VideoVariantReview.Failure.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        var volume = statfs()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_dev == entry.st_dev, info.st_ino == entry.st_ino,
              info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw VideoVariantReview.Failure.invalidFile
        }

        // Restrict the input to QuickTime/ISO media boxes before invoking AVFoundation.
        guard let header = try handle.read(upToCount: 8), header.count == 8,
              ["ftyp", "moov", "wide", "mdat", "free", "skip", "uuid", "pnot"]
                  .contains(String(decoding: header.suffix(4), as: UTF8.self)) else {
            throw VideoVariantReview.Failure.unreadable
        }

        let ext = selected.pathExtension.lowercased()
        url = URL(string: "pairfinder-video://\(UUID().uuidString)/input.\(ext)")!
        file = handle
        size = info.st_size
        modified = info.st_mtimespec
        type = ext == "mov" ? .quickTimeMovie : .mpeg4Movie
    }

    func verifyUnchanged() throws {
        var current = stat()
        guard fstat(file.fileDescriptor, &current) == 0, current.st_size == size,
              current.st_mtimespec.tv_sec == modified.tv_sec,
              current.st_mtimespec.tv_nsec == modified.tv_nsec else { throw VideoVariantReview.Failure.changedFile }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == url else { return false }
        if let information = request.contentInformationRequest {
            if let allowed = information.allowedContentTypes, !allowed.isEmpty, !allowed.contains(type.identifier) {
                request.finishLoading(with: VideoVariantReview.Failure.unreadable)
                return true
            }
            information.contentType = type.identifier
            information.contentLength = size
            information.isByteRangeAccessSupported = true
            information.isEntireLengthAvailableOnDemand = true
        }
        do {
            if let data = request.dataRequest { try respond(to: data) }
            request.finishLoading()
        } catch {
            request.finishLoading(with: error)
        }
        return true
    }

    private func respond(to request: AVAssetResourceLoadingDataRequest) throws {
        let offset = request.currentOffset
        guard request.requestedOffset >= 0, offset >= request.requestedOffset, offset <= size,
              request.requestedLength >= 0 else { throw VideoVariantReview.Failure.unreadable }
        let remaining = Int(size - offset)
        let consumed = Int(offset - request.requestedOffset)
        var count = remaining
        if !request.requestsAllDataToEndOfResource {
            count = min(remaining, max(0, request.requestedLength - consumed))
        }
        guard count <= remainingBytes else { throw VideoVariantReview.Failure.unreadable }
        try file.seek(toOffset: UInt64(offset))
        while count > 0 {
            guard let bytes = try file.read(upToCount: min(count, 256 * 1024)), !bytes.isEmpty else {
                throw VideoVariantReview.Failure.unreadable
            }
            remainingBytes -= bytes.count
            count -= bytes.count
            request.respond(with: bytes)
        }
    }
}
