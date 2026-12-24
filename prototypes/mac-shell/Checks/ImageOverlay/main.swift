import CoreGraphics
import Foundation
import ImageIO
import PaneNavigation
import UniformTypeIdentifiers

func require(_ condition: @autoclosure () -> Bool, line: Int = #line) throws {
    if !condition() {
        throw CocoaError(.fileReadCorruptFile,
                         userInfo: [NSLocalizedDescriptionKey: "Overlay check failed at line \(line)."])
    }
}

func makeVariant(at url: URL, width: Int, unrelated: Bool = false) throws {
    let height = width * 2 / 3
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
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
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    try require(CGImageDestinationFinalize(destination))
}

func makePDF(at url: URL, size: CGSize, pageCount: Int, password: String? = nil) throws {
    var box = CGRect(origin: .zero, size: size)
    let settings = password.map {
        [kCGPDFContextOwnerPassword: "fixture-owner", kCGPDFContextUserPassword: $0,
         kCGPDFContextEncryptionKeyLength: 128] as CFDictionary
    }
    guard let context = CGContext(url as CFURL, mediaBox: &box, settings) else {
        throw CocoaError(.fileWriteUnknown)
    }
    for page in 1...pageCount {
        context.beginPDFPage(nil)
        context.setFillColor(gray: page == 1 ? 0.15 : 0.75, alpha: 1)
        context.fill(CGRect(x: 12, y: 12, width: 48, height: 48))
        context.endPDFPage()
    }
    context.closePDF()
}

func checkPDFOverlay(in folder: URL) throws {
    let left = folder.appendingPathComponent("left.pdf")
    let right = folder.appendingPathComponent("right.pdf")
    try makePDF(at: left, size: CGSize(width: 612, height: 792), pageCount: 2)
    try makePDF(at: right, size: CGSize(width: 360, height: 240), pageCount: 1)
    let originalBytes = try [left, right].map { try Data(contentsOf: $0) }
    let comparison = try PDFComparison(left: left, right: right)
    try require(comparison.leftPageCount == 2 && comparison.rightPageCount == 1)
    let first = try comparison.overlay(leftPage: 1, rightPage: 1)
    let second = try comparison.overlay(leftPage: 2, rightPage: 1)
    try require(first.leftSize == CGSize(width: 612, height: 792))
    try require(first.rightSize == CGSize(width: 360, height: 240))
    try require(first.left.width == 1_224 && first.left.height == 1_584)
    try require(first.left.width == first.right.width && first.left.height == first.right.height)
    guard let leftPixels = first.left.dataProvider?.data, let rightPixels = first.right.dataProvider?.data else {
        throw CocoaError(.fileReadCorruptFile)
    }
    try require((leftPixels as Data).prefix(4).allSatisfy { $0 == 255 })
    try require((rightPixels as Data).prefix(4).allSatisfy { $0 == 0 })
    try require(first.left.dataProvider?.data != second.left.dataProvider?.data)
    try require(first.right.dataProvider?.data == second.right.dataProvider?.data)
    try require((try? comparison.overlay(leftPage: 1, rightPage: 2)) == nil)
    let currentBytes = try [left, right].map { try Data(contentsOf: $0) }
    try require(currentBytes == originalBytes)

    let alias = folder.appendingPathComponent("linked.pdf")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: left)
    try require((try? PDFComparison(left: left, right: alias)) == nil)
    let locked = folder.appendingPathComponent("locked.pdf")
    try makePDF(at: locked, size: CGSize(width: 72, height: 72), pageCount: 1, password: "fixture-password")
    try require((try? PDFComparison(left: left, right: locked)) == nil)
}

func run() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let imageURL = folder.appendingPathComponent("sample.png")
    let context = CGContext(data: nil, width: 24, height: 12, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(red: 0.2, green: 0.7, blue: 0.6, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 24, height: 12))
    let destination = CGImageDestinationCreateWithURL(imageURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    try require(CGImageDestinationFinalize(destination))
    let original = try Data(contentsOf: imageURL)
    let decoded = try ComparisonImage.load(imageURL)
    try require(decoded.width == 24 && decoded.height == 12)
    let after = try Data(contentsOf: imageURL)
    try require(after == original)
    let invalidURL = folder.appendingPathComponent("invalid.png")
    try Data("not a PNG".utf8).write(to: invalidURL)
    try require((try? ComparisonImage.load(invalidURL)) == nil)

    let originalURL = folder.appendingPathComponent("original.png")
    let resizedURL = folder.appendingPathComponent("resized.png")
    let cropURL = folder.appendingPathComponent("crop.png")
    let unrelatedURL = folder.appendingPathComponent("unrelated.png")
    try makeVariant(at: originalURL, width: 96)
    try makeVariant(at: resizedURL, width: 192)
    try makeVariant(at: unrelatedURL, width: 96, unrelated: true)
    let reference = try ComparisonImage.load(originalURL)
    let crop = reference.image.cropping(to: CGRect(x: 39, y: 0, width: 57, height: 64))!
    let cropFile = CGImageDestinationCreateWithURL(cropURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(cropFile, crop, nil)
    try require(CGImageDestinationFinalize(cropFile))
    let originals = [originalURL, resizedURL, cropURL, unrelatedURL]
    let beforeAnalysis = try originals.map { try Data(contentsOf: $0) }
    let sameImageDistance = try reference.visualDistance(to: reference)
    let resizedDistance = try reference.visualDistance(to: ComparisonImage.load(resizedURL))
    let unrelatedDistance = try reference.visualDistance(to: ComparisonImage.load(unrelatedURL))
    let cropped = try ComparisonImage.load(cropURL)
    let cropDistance = try reference.visualDistance(to: cropped)
    try require(sameImageDistance < 0.001 && resizedDistance < unrelatedDistance)
    try require(cropped.width != reference.width && cropDistance > sameImageDistance)
    let afterAnalysis = try originals.map { try Data(contentsOf: $0) }
    try require(beforeAnalysis == afterAnalysis)
    try checkPDFOverlay(in: folder)
}

do {
    try run()
    print("Image and PDF overlay checks passed")
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
