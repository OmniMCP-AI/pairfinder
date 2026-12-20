import CoreGraphics
import Foundation
import ImageIO
import PaneNavigation
import UniformTypeIdentifiers

func require(_ condition: @autoclosure () -> Bool) throws {
    if !condition() { throw CocoaError(.fileReadCorruptFile) }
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
}

try run()
print("Image overlay checks passed")
