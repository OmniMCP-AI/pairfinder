import AppKit
import SwiftUI
import XCTest
@testable import MacShellSpike
@testable import PaneNavigation

final class PaneThumbnailTests: XCTestCase {
    @MainActor
    func testPaneDisplaysLocalThumbnailAndDiscardsReplacedRows() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: folder)) }

        let red = try makeImage(.red, name: "Red.png", in: folder)
        let pending = try makeImage(.red, name: "Pending.png", in: folder)
        let green = try makeImage(.green, name: "Green.png", in: folder)
        let unsupportedPath = Data(folder.path.utf8) + Data([47, 255]) + Data(".png".utf8)
        var decoder = ListingDecoder()
        let unsupported = try XCTUnwrap(decoder.consume(Data([102]) + unsupportedPath + Data([0])).first)
        XCTAssertEqual(unsupported.id, unsupportedPath.base64EncodedString())
        XCTAssertEqual(unsupported.name, "[non-UTF-8 name: ff2e706e67]")

        let host = NSHostingController(rootView: pane([red], order: 0).frame(width: 320, height: 80))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(table(in: content))

        XCTAssertTrue(cell(in: table, at: 0)?.imageView?.image?.isTemplate == true)
        let displayedRed = try await waitForThumbnail(in: table)
        XCTAssertGreaterThan(displayedRed.redComponent - displayedRed.greenComponent, 0.7)
        XCTAssertEqual(cell(in: table, at: 0)?.imageView?.image?.accessibilityDescription, "File")

        host.rootView = pane([red], order: 0, showsThumbnails: false).frame(width: 320, height: 80)
        content.layoutSubtreeIfNeeded()
        XCTAssertTrue(cell(in: table, at: 0)?.imageView?.image?.isTemplate == true)

        host.rootView = pane([pending], order: 1).frame(width: 320, height: 80)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell(in: table, at: 0)?.textField?.stringValue, pending.name)
        XCTAssertTrue(cell(in: table, at: 0)?.imageView?.image?.isTemplate == true)

        host.rootView = pane([green, unsupported], order: 2).frame(width: 320, height: 80)
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(cell(in: table, at: 0)?.textField?.stringValue, green.name)
        XCTAssertEqual(cell(in: table, at: 1)?.textField?.stringValue, unsupported.name)
        let displayedGreen = try await waitForThumbnail(in: table)
        XCTAssertGreaterThan(displayedGreen.greenComponent - displayedGreen.redComponent, 0.7)
        XCTAssertTrue(cell(in: table, at: 1)?.imageView?.image?.isTemplate == true)

        host.rootView = pane([pending], order: 3).frame(width: 320, height: 80)
        content.layoutSubtreeIfNeeded()
        XCTAssertTrue(cell(in: table, at: 0)?.imageView?.image?.isTemplate == true)
        host.rootView = pane([pending], order: 3, showsThumbnails: false).frame(width: 320, height: 80)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(cell(in: table, at: 0)?.imageView?.image?.isTemplate == true)
    }

    @MainActor
    private func pane(_ rows: [ListingRow], order: Int, showsThumbnails: Bool = true) -> PaneTable {
        PaneTable(label: "Thumbnail fixture", rows: rows, order: order, selection: [], rowHeight: 20,
                  wantsFocus: false, showsThumbnails: showsThumbnails, onFocus: {}, onSelect: { _ in }, onOpen: { _ in },
                  onDrop: { _, _ in false }, buildMenu: { _, _, _ in })
    }

    @MainActor
    private func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }

    @MainActor
    private func cell(in table: NSTableView, at row: Int) -> NSTableCellView? {
        table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
    }

    @MainActor
    private func waitForThumbnail(in table: NSTableView) async throws -> NSColor {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if let icon = cell(in: table, at: 0)?.imageView?.image, !icon.isTemplate,
               let image = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let pixels = NSBitmapImageRep(cgImage: image)
                return try XCTUnwrap(pixels.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB))
            }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        throw CocoaError(.fileReadUnknown)
    }

    private func makeImage(_ color: NSColor, name: String, in folder: URL) throws -> ListingRow {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(color.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(canvas.makeImage()))
        let url = folder.appendingPathComponent(name)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: url)
        let path = Data(url.path.utf8)
        var decoder = ListingDecoder()
        return try XCTUnwrap(decoder.consume(Data([102]) + path + Data([0])).first)
    }
}
