import CoreGraphics
import Foundation
import ImageIO
import PaneNavigation
import UniformTypeIdentifiers

func require(_ condition: @autoclosure () -> Bool) throws {
    if !condition() { throw CocoaError(.fileReadCorruptFile) }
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
}

try run()
print("Image overlay checks passed")
