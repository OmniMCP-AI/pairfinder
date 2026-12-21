import XCTest
@testable import MacShellSpike

final class ImageOverlayModelTests: XCTestCase {
    @MainActor
    func testImageFallbackIdentifiesTheFailingFileAndPreservesTheSources() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-overlay-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }

        let left = fixture.appendingPathComponent("Original.png")
        let right = fixture.appendingPathComponent("Unsupported.png")
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNoOPAAAAPkAiGWyzkGAAAAAElFTkSuQmCC"))
        let unsupported = Data("unsupported image".utf8)
        try png.write(to: left)
        try unsupported.write(to: right)

        let model = ImageOverlayModel()
        try await load(model, left: left, right: right)

        XCTAssertNil(model.pair)
        XCTAssertEqual(model.failure?.title, "Right image “Unsupported.png”")
        XCTAssertEqual(model.failure?.reason, "Choose a supported image, such as PNG or JPEG.")
        XCTAssertEqual(model.failure?.file, right)
        XCTAssertEqual(try Data(contentsOf: left), png)
        XCTAssertEqual(try Data(contentsOf: right), unsupported)

        let oversized = fixture.appendingPathComponent("Oversized.png")
        try png.write(to: oversized)
        let oversizedLength = 32 * 1_024 * 1_024 + 1
        do {
            let handle = try FileHandle(forWritingTo: oversized)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(oversizedLength))
        }
        try await load(model, left: oversized, right: left)
        XCTAssertNil(model.pair)
        XCTAssertEqual(model.failure?.title, "Left image “Oversized.png”")
        XCTAssertEqual(model.failure?.reason, "Choose an image smaller than 32 MiB.")
        XCTAssertEqual(model.failure?.file, oversized)
        XCTAssertEqual(try oversized.resourceValues(forKeys: [.fileSizeKey]).fileSize, oversizedLength)
        XCTAssertEqual(try Data(contentsOf: left), png)
    }

    @MainActor
    private func load(_ model: ImageOverlayModel, left: URL, right: URL) async throws {
        model.load(left: left, right: right)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while model.loading && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.loading)
    }
}
