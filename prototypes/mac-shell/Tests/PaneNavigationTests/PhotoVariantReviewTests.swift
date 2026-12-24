import CoreGraphics
import Darwin
import Foundation
import ImageIO
import PaneNavigation
import UniformTypeIdentifiers
import XCTest

final class PhotoVariantReviewTests: XCTestCase {
    func testRanksResizedAndCroppedImagesAheadOfUnrelatedSameSizeImage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }

        let original = try save(draw(width: 192), in: folder, name: "original.png", as: .png)
        let resized = try save(draw(width: 96), in: folder, name: "resized.jpg", as: .jpeg)
        let crop = try XCTUnwrap(draw(width: 192).cropping(to: CGRect(x: 20, y: 6, width: 156, height: 116)))
        let cropped = try save(crop, in: folder, name: "cropped.png", as: .png)
        let unrelated = try save(draw(width: 192, unrelated: true), in: folder, name: "unrelated.png", as: .png)
        let unreadable = folder.appendingPathComponent("corrupt.jpg")
        try Data("broken".utf8).write(to: unreadable)
        let files = [original, resized, cropped, unrelated, unreadable]
        let before = try files.map { try Data(contentsOf: $0) }

        let report = try PhotoVariantReview.analyze(files)

        XCTAssertEqual(report.groups.map { Set($0.files) }, [Set([original, resized, cropped])])
        XCTAssertEqual(report.groups.first?.pairs.count, 3)
        XCTAssertEqual(Set(report.otherPairs.flatMap(\.id)), [original, resized, cropped, unrelated])
        XCTAssertTrue(report.otherPairs.allSatisfy { $0.id.contains(unrelated) && !$0.hasCloseVisualEvidence })

        let againstOriginal = report.pairs.filter { $0.left.url == original }
        XCTAssertEqual(Set(againstOriginal.map { $0.right.url }), [resized, cropped, unrelated])
        XCTAssertEqual(againstOriginal.last?.right.url, unrelated)
        let resizePair = try XCTUnwrap(againstOriginal.first { $0.right.url == resized })
        XCTAssertEqual(resizePair.left.image.width, 192)
        XCTAssertEqual(resizePair.right.image.width, 96)
        XCTAssertEqual(resizePair.left.image.contentType, .png)
        XCTAssertEqual(resizePair.right.image.contentType, .jpeg)
        XCTAssertEqual(resizePair.higherResolutionWithMatchingAspectRatio?.url, original)
        let cropPair = try XCTUnwrap(againstOriginal.first { $0.right.url == cropped })
        XCTAssertEqual(cropPair.right.image.width, 156)
        XCTAssertTrue(cropPair.hasCloseVisualEvidence)
        XCTAssertNil(cropPair.higherResolutionWithMatchingAspectRatio)
        XCTAssertEqual(againstOriginal.last?.right.image.width, 192)
        XCTAssertNil(againstOriginal.last?.higherResolutionWithMatchingAspectRatio)
        let unrelatedResizePair = try XCTUnwrap(report.pairs.first {
            Set($0.id) == [resized, unrelated]
        })
        XCTAssertNil(unrelatedResizePair.higherResolutionWithMatchingAspectRatio)
        XCTAssertEqual(report.skipped.map(\.url), [unreadable])
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
    }

    func testRejectsOversizedSelection() {
        let files = (0...PhotoVariantReview.maximumFiles).map { URL(fileURLWithPath: "/unused-photo-\($0).png") }
        XCTAssertThrowsError(try PhotoVariantReview.analyze(files))
    }

    func testSkipsASymbolicLinkAndAFifo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let photo = try save(draw(width: 96), in: folder, name: "photo.png", as: .png)
        let alias = folder.appendingPathComponent("alias.png")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: photo)
        let pipe = folder.appendingPathComponent("pipe.png")
        XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)

        let report = try PhotoVariantReview.analyze([photo, alias, pipe])
        XCTAssertTrue(report.pairs.isEmpty)
        XCTAssertEqual(report.skipped.map(\.url), [alias, pipe])
    }

    func testCancelledReviewReturnsCancellation() async {
        let worker = Task {
            while !Task.isCancelled { await Task.yield() }
            return try PhotoVariantReview.analyze([
                URL(fileURLWithPath: "/unused-photo-1.png"),
                URL(fileURLWithPath: "/unused-photo-2.png"),
            ])
        }
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("A cancelled review should stop before analyzing its files.")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func draw(width: Int, unrelated: Bool = false) throws -> CGImage {
        let height = width * 2 / 3
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: CGFloat(width) / 96, y: CGFloat(height) / 64)
        context.setFillColor(red: 0.14, green: 0.32, blue: 0.58, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        if unrelated {
            context.setFillColor(red: 0.93, green: 0.58, blue: 0.1, alpha: 1)
            for x in stride(from: 2, to: 96, by: 12) {
                context.fill(CGRect(x: x, y: 0, width: 6, height: 64))
            }
        } else {
            context.setFillColor(red: 0.98, green: 0.72, blue: 0.24, alpha: 1)
            context.fillEllipse(in: CGRect(x: 52, y: 23, width: 36, height: 36))
            context.setFillColor(red: 0.13, green: 0.7, blue: 0.37, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 21))
            context.setFillColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1)
            context.fill(CGRect(x: 13, y: 13, width: 18, height: 28))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func save(_ image: CGImage, in folder: URL, name: String, as type: UTType) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }
}
