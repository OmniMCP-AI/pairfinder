import CoreGraphics
import Darwin
import Foundation
import ImageIO
@testable import PaneNavigation
import UniformTypeIdentifiers
import XCTest

final class PreviewWorkerTests: XCTestCase {
    func testReplacementPipeDoesNotReachQuickLook() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID())", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try files.removeItem(at: folder) }

        let file = folder.appendingPathComponent("Document.txt")
        let link = folder.appendingPathComponent("Link.txt")
        try Data("local document".utf8).write(to: file)
        try files.createSymbolicLink(at: link, withDestinationURL: file)

        let worker = PreviewWorker()
        let linkedDocument = expectation(description: "A link to a regular file supports Quick Look")
        worker.submit(rawPath: Data(link.path.utf8)) { result in
            defer { linkedDocument.fulfill() }
            guard let details = try? result.get(), case .quickLook = details.content else {
                return XCTFail("Expected native Quick Look for a link to a regular local file")
            }
            XCTAssertEqual(details.name, "Link.txt")
            let target = try? details.url.resourceValues(forKeys: [.isRegularFileKey])
            XCTAssertEqual(target?.isRegularFile, true)
        }
        wait(for: [linkedDocument], timeout: 5)

        try files.removeItem(at: file)
        try file.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            guard mkfifo(path, 0o600) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        for selected in [file, link] {
            let delivered = expectation(description: "\(selected.lastPathComponent) shows details only")
            worker.submit(rawPath: Data(selected.path.utf8)) { result in
                defer { delivered.fulfill() }
                guard let details = try? result.get(), case .unavailable = details.content else {
                    return XCTFail("Expected details without Quick Look for a named pipe")
                }
                XCTAssertEqual(details.name, selected.lastPathComponent)
            }
            wait(for: [delivered], timeout: 5)
        }
    }

    func testLinkUsesTargetFileTypeForQuickLook() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID())", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try files.removeItem(at: folder) }

        let archive = folder.appendingPathComponent("Archive.zip")
        let link = folder.appendingPathComponent("Document.txt")
        // An empty ZIP consists of the end-of-central-directory record.
        try Data([0x50, 0x4b, 0x05, 0x06] + Array(repeating: 0, count: 18)).write(to: archive)
        try files.createSymbolicLink(at: link, withDestinationURL: archive)

        let worker = PreviewWorker()
        let delivered = expectation(description: "An archive with a text link shows details only")
        worker.submit(rawPath: Data(link.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard let details = try? result.get(), case .unavailable = details.content else {
                return XCTFail("Expected details only for an archive reached through a text link")
            }
            XCTAssertEqual(details.name, "Document.txt")
        }
        wait(for: [delivered], timeout: 5)
    }

    func testShareTextPreviewUsesContentsWithoutHandingOffItsURL() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).txt")
        try Data("hello from the share".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let worker = PreviewWorker { path in
            try PreviewDetails.inspect(rawPath: path, isLocalVolume: { _ in false })
        }
        let delivered = expectation(description: "Share text preview")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard let details = try? result.get(), case .text(let text) = details.content else {
                return XCTFail("Expected a text preview independent of the source path")
            }
            XCTAssertEqual(text, "hello from the share")
        }
        wait(for: [delivered], timeout: 5)
    }

    func testSharePDFPreviewRendersItsFirstPage() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).pdf")
        var box = CGRect(x: 0, y: 0, width: 100, height: 200)
        let pdf = try XCTUnwrap(CGContext(file as CFURL, mediaBox: &box, nil))
        defer { try? FileManager.default.removeItem(at: file) }
        pdf.beginPDFPage(nil)
        pdf.fill(CGRect(x: 10, y: 10, width: 80, height: 180))
        pdf.endPDFPage()
        pdf.closePDF()

        let worker = PreviewWorker { path in
            try PreviewDetails.inspect(rawPath: path, isLocalVolume: { _ in false })
        }
        let delivered = expectation(description: "Share PDF preview")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard let details = try? result.get(), case .pdfFirstPage(let page) = details.content else {
                return XCTFail("Expected a preview of the first PDF page")
            }
            XCTAssertEqual(page.height, 2 * page.width)
        }
        wait(for: [delivered], timeout: 5)
    }

    func testShareImagePreviewDecodesRasterData() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 8, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let worker = PreviewWorker { path in
            try PreviewDetails.inspect(rawPath: path, isLocalVolume: { _ in false })
        }
        let delivered = expectation(description: "Share raster preview")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard let details = try? result.get(), case .image(let image) = details.content else {
                return XCTFail("Expected a decoded image preview")
            }
            XCTAssertEqual(image.width, 8)
            XCTAssertEqual(image.height, 4)
        }
        wait(for: [delivered], timeout: 5)
    }

    func testOversizedSharePreviewKeepsTheFileDetails() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).txt")
        try Data(repeating: 65, count: 256 * 1024).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let worker = PreviewWorker { path in
            try PreviewDetails.inspect(rawPath: path, isLocalVolume: { _ in false })
        }
        let delivered = expectation(description: "File details with a size fallback")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard let details = try? result.get(), case .unavailable(let message) = details.content else {
                return XCTFail("Expected a fallback for oversized share content")
            }
            XCTAssertEqual(details.size, 262_144)
            XCTAssertEqual(message, "This file exceeds the mounted-share preview limit.")
        }
        wait(for: [delivered], timeout: 5)
    }

    func testMissingSelectionReportsAnError() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).txt")
        let worker = PreviewWorker()
        let delivered = expectation(description: "Missing file reported unavailable")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard case .failure = result else { return XCTFail("Expected an error for a missing file") }
        }
        wait(for: [delivered], timeout: 5)
    }

    func testLatestFileDetailsArriveWhilePreviousLookupIsBlocked() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("PairFinderPreview-\(UUID()).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let stalledPath = Data("stalled".utf8)
        let lookupStarted = DispatchSemaphore(value: 0)
        let releaseLookup = DispatchSemaphore(value: 0)
        let worker = PreviewWorker { path in
            if path == stalledPath {
                lookupStarted.signal()
                releaseLookup.wait()
                throw CocoaError(.fileReadUnknown)
            }
            return try PreviewDetails.inspect(rawPath: path)
        }
        defer {
            worker.cancel()
            releaseLookup.signal()
        }

        worker.submit(rawPath: stalledPath) { _ in XCTFail("An obsolete result was delivered") }
        guard lookupStarted.wait(timeout: .now() + 5) == .success else {
            return XCTFail("The first lookup did not start")
        }

        worker.cancel()
        let delivered = expectation(description: "Latest file details")
        worker.submit(rawPath: Data(file.path.utf8)) { result in
            defer { delivered.fulfill() }
            guard let details = try? result.get(), case .quickLook = details.content else {
                return XCTFail("Expected native Quick Look for the current local file")
            }
            XCTAssertEqual(details.name, file.lastPathComponent)
            XCTAssertEqual(details.size, 5)
        }
        wait(for: [delivered], timeout: 5)
    }

    func testStalledShareStopsLoadingBeforeLookupReturns() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let worker = PreviewWorker(timeout: 0.2) { _ in
            started.signal()
            release.wait()
            throw CocoaError(.fileReadUnknown)
        }
        defer { release.signal() }

        let stopped = expectation(description: "Preview reported a timeout while the share was stalled")
        worker.submit(rawPath: Data("/Volumes/Unresponsive/example.txt".utf8)) { result in
            guard case .failure(let error) = result else { return XCTFail("Expected a preview timeout") }
            XCTAssertEqual(error.localizedDescription, "The file didn’t respond in time.")
            stopped.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        wait(for: [stopped], timeout: 5)
    }
}
