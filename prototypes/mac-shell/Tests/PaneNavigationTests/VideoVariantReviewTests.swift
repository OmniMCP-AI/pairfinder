import AVFoundation
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import PaneNavigation
import XCTest

final class VideoVariantReviewTests: XCTestCase {
    func testPreviewReportsDurationAndVideoDimensions() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("preview.mp4")
        try await writeVideo(movie, codec: .h264, width: 160)

        let file = try PreviewDetails.inspect(rawPath: Data(movie.path.utf8))
        let metadata = await file.loadMediaMetadata()

        XCTAssertEqual(try XCTUnwrap(metadata?.duration), 2, accuracy: 0.05)
        XCTAssertEqual(metadata?.dimensions?.width, 160)
        XCTAssertEqual(metadata?.dimensions?.height, 120)
    }

    func testPreviewReportsAudioDurationWithoutDimensions() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("preview.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 16_000)
        do {
            let writer = try AVAudioFile(forWriting: audio, settings: format.settings)
            try writer.write(from: buffer)
        }

        let file = try PreviewDetails.inspect(rawPath: Data(audio.path.utf8))
        let metadata = await file.loadMediaMetadata()

        XCTAssertEqual(try XCTUnwrap(metadata?.duration), 2, accuracy: 0.05)
        XCTAssertNil(metadata?.dimensions)
    }

    func testRanksTranscodedResizeAheadOfUnrelatedVideoWithSameDuration() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let original = folder.appendingPathComponent("original.mov")
        let smaller = folder.appendingPathComponent("smaller.mp4")
        let unrelated = folder.appendingPathComponent("unrelated.mp4")
        let edited = folder.appendingPathComponent("edited.mp4")
        try await writeVideo(original, codec: .proRes422, width: 320)
        try await writeVideo(smaller, codec: .h264, width: 160)
        try await writeVideo(unrelated, codec: .h264, width: 160, unrelated: true)
        try await writeVideo(edited, codec: .h264, width: 160, editedPhase: 1)
        let files = [original, smaller, unrelated, edited]
        let before = try files.map { try Data(contentsOf: $0) }

        let report = try await VideoVariantReview.analyze(files)

        XCTAssertTrue(report.skipped.isEmpty, "\(report.skipped)")
        XCTAssertEqual(report.pairs.count, 6)
        XCTAssertEqual(report.groups.map { Set($0.files) }, [Set([original, smaller])])
        XCTAssertEqual(report.groups.first?.pairs.count, 1)
        XCTAssertEqual(report.otherPairs.count, 5)
        for other in [unrelated, edited] {
            let pair = try XCTUnwrap(report.otherPairs.first { Set($0.id) == [original, other] })
            XCTAssertEqual(pair.samples.count, 3)
            XCTAssertFalse(pair.hasCloseVisualEvidence)
            XCTAssertNil(pair.higherResolutionCandidate)
        }
        let best = try XCTUnwrap(report.groups.first?.pairs.first)
        XCTAssertEqual(best.left.url, original)
        XCTAssertEqual(best.right.url, smaller)
        XCTAssertEqual(best.left.width, 320)
        XCTAssertEqual(best.left.height, 240)
        XCTAssertEqual(best.right.width, 160)
        XCTAssertEqual(best.right.height, 120)
        XCTAssertEqual(best.left.duration, 2, accuracy: 0.05)
        XCTAssertEqual(best.right.duration, 2, accuracy: 0.05)
        XCTAssertEqual(best.left.encoding, "ProRes 422")
        XCTAssertEqual(best.right.encoding, "H.264")
        XCTAssertEqual(best.samples.count, 3)
        XCTAssertEqual(best.higherResolutionCandidate?.url, original)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
    }

    func testShowsDifferentDurationsAndSkipsUnavailableFiles() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let short = folder.appendingPathComponent("short.mp4")
        let long = folder.appendingPathComponent("long.mov")
        let alias = folder.appendingPathComponent("alias.mp4")
        let pipe = folder.appendingPathComponent("pipe.mov")
        let broken = folder.appendingPathComponent("broken.m4v")
        try await writeVideo(short, codec: .h264, width: 160, frames: 12)
        try await writeVideo(long, codec: .h264, width: 320)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: short)
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
        try Data("Invalid movie".utf8).write(to: broken)

        let report = try await VideoVariantReview.analyze([short, long, alias, pipe, broken])

        XCTAssertEqual(report.skipped.map(\.url), [alias, pipe, broken])
        XCTAssertTrue(report.groups.isEmpty)
        XCTAssertEqual(report.otherPairs.count, 1)
        let pair = try XCTUnwrap(report.pairs.first)
        XCTAssertFalse(pair.hasSimilarDuration)
        XCTAssertEqual(pair.durationDifference, 1, accuracy: 0.05)
        XCTAssertTrue(pair.samples.isEmpty)
        XCTAssertNil(pair.distance)
        XCTAssertNil(pair.higherResolutionCandidate)
    }

    func testSamplesVideoLargerThanTheReadBudget() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let padded = folder.appendingPathComponent("padded.mp4")
        let small = folder.appendingPathComponent("small.mp4")
        try await writeVideo(padded, codec: .h264, width: 320)
        try await writeVideo(small, codec: .h264, width: 160)
        try appendFreeSpace(to: padded)

        let report = try await VideoVariantReview.analyze([padded, small])

        XCTAssertTrue(report.skipped.isEmpty, "\(report.skipped)")
        XCTAssertEqual(report.pairs.first?.samples.count, 3)
    }

    func testCancelledReviewReturnsCancellation() async throws {
        let worker = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await VideoVariantReview.analyze([
                URL(fileURLWithPath: "/unused-video-1.mov"),
                URL(fileURLWithPath: "/unused-video-2.mp4"),
            ])
        }
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("A cancelled review should stop before analyzing its files.")
        } catch is CancellationError {
            // Expected.
        }
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderVideoVariantTests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func appendFreeSpace(to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let padding = UInt32(80 * 1024 * 1024)
        let offset = try handle.seekToEnd()
        var atomSize = padding.bigEndian
        try handle.write(contentsOf: Data(bytes: &atomSize, count: MemoryLayout<UInt32>.size))
        try handle.write(contentsOf: Data("free".utf8))
        try handle.truncate(atOffset: offset + UInt64(padding))
    }

    private func writeVideo(_ file: URL, codec: AVVideoCodecType, width: Int,
                            unrelated: Bool = false, editedPhase: Int? = nil, frames: Int = 24) async throws {
        let height = width * 3 / 4
        let writer = try AVAssetWriter(outputURL: file, fileType: file.pathExtension == "mov" ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw try XCTUnwrap(writer.error) }
        defer {
            if writer.status == .writing { writer.cancelWriting() }
        }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData {
                if let error = writer.error { throw error }
                guard ContinuousClock.now < deadline else { throw FixtureError.timedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
            let phase = index / 8
            let buffer = try draw(pool: pool, phase: phase, unrelated: unrelated || phase == editedPhase)
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 12)) else {
                throw try XCTUnwrap(writer.error)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: 12))
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        XCTAssertEqual(writer.status, .completed)
    }

    private func draw(pool: CVPixelBufferPool, phase: Int, unrelated: Bool) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        let buffer = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let context = try XCTUnwrap(CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                              bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue))
        context.scaleBy(x: CGFloat(width) / 160, y: CGFloat(height) / 120)
        if unrelated {
            context.setFillColor(red: 0.94, green: 0.55, blue: 0.08, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            context.setFillColor(red: 0.12, green: 0.08, blue: 0.22, alpha: 1)
            for x in stride(from: 0, to: 160, by: 16) {
                context.fill(CGRect(x: x, y: 0, width: 8, height: 120))
            }
        } else {
            context.setFillColor(red: 0.11, green: 0.22, blue: 0.61, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
            context.setFillColor(red: 0.13, green: 0.7, blue: 0.37, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 30))
            context.setFillColor(red: 0.98, green: 0.72, blue: 0.24, alpha: 1)
            context.fillEllipse(in: CGRect(x: 30 + 30 * phase, y: 48, width: 48, height: 48))
        }
        return buffer
    }

    private enum FixtureError: Error {
        case timedOut
    }
}
