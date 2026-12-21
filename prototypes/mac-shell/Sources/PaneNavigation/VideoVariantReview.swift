@preconcurrency import AVFoundation
import Foundation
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

        public var hasCloseVisualEvidence: Bool {
            hasSimilarDuration && samples.count == sampleCount
                && samples.allSatisfy { ComparisonImage.hasCloseVariantDistance($0.distance) }
        }

        /// A candidate only if playback confirms the same content, framing and audio.
        public var higherResolutionCandidate: Video? {
            guard hasCloseVisualEvidence, left.width != right.width,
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
        public let groups: [MediaVariantGroup<Pair>]
        public let otherPairs: [Pair]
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
        let review = MediaVariantGroup.review(pairs: pairs, files: files, supportsGrouping: \.hasCloseVisualEvidence)
        return Report(pairs: pairs, groups: review.groups, otherPairs: review.otherPairs, skipped: skipped)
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
        guard LocalVideoInspector.supports(filename: file.lastPathComponent) else { throw Failure.invalidFile }
        let input: LocalMediaInput
        do {
            input = try LocalMediaInput(file)
        } catch LocalMediaInput.Failure.invalidFile {
            throw Failure.invalidFile
        }
        let asset = input.makeAsset(preciseTiming: true)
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
            guard input.isUnchanged else { throw Failure.changedFile }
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

    private enum Failure: LocalizedError {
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
