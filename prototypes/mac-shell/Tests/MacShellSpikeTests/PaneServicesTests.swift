import AppKit
import SwiftUI
import XCTest
@testable import MacShellSpike
@testable import PaneNavigation

final class PaneServicesTests: XCTestCase {
    @MainActor
    func testServicesReceivesBothSelectedFilesFromTheHostedFirstResponder() throws {
        _ = NSApplication.shared
        let files = ["/Selection/First draft #é.txt", "/Selection/Approved.txt"]
        let paths = files.map { URL(fileURLWithPath: $0) }
        let rows = (paths + [URL(fileURLWithPath: "/Selection/Unselected.txt")]).map {
            ListingRow(id: $0.path, path: Data($0.path.utf8), directory: false,
                       name: $0.lastPathComponent, rawName: Data($0.lastPathComponent.utf8))
        }
        let pane = PaneTable(label: "File pane", rows: rows, order: 0, selection: [],
                             rowHeight: 20, wantsFocus: false,
                             onFocus: {}, onSelect: { _ in }, onOpen: { _ in },
                             onDrop: { _, _ in false }, buildMenu: { _, _, _ in })
        let host = NSHostingController(rootView: pane.frame(width: 320, height: 240))
        let window = HiddenWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fileTable(in: content))
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)

        let firstResponder = try XCTUnwrap(window.firstResponder)
        let legacy = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let urlsRequestor = try XCTUnwrap(
            firstResponder.validRequestor(forSendType: .fileURL, returnType: nil) as? NSServicesMenuRequestor
        )
        XCTAssertEqual(urlsRequestor.writeSelection?(to: pasteboard, types: [.fileURL]), true)
        XCTAssertEqual(pasteboard.readObjects(forClasses: [NSURL.self],
                                              options: [.urlReadingFileURLsOnly: true]) as? [URL], paths)
        let legacyRequestor = try XCTUnwrap(
            firstResponder.validRequestor(forSendType: legacy, returnType: nil) as? NSServicesMenuRequestor
        )
        XCTAssertEqual(legacyRequestor.writeSelection?(to: pasteboard, types: [legacy]), true)
        XCTAssertEqual(pasteboard.propertyList(forType: legacy) as? [String], files)
        XCTAssertNil(firstResponder.validRequestor(forSendType: .fileURL, returnType: .string))
        XCTAssertNil(firstResponder.validRequestor(forSendType: .string, returnType: nil))

        window.pretendsToBeKey = false
        XCTAssertNil(firstResponder.validRequestor(forSendType: .fileURL, returnType: nil))
        window.pretendsToBeKey = true
        table.deselectAll(nil)
        XCTAssertNil(firstResponder.validRequestor(forSendType: .fileURL, returnType: nil))
        XCTAssertEqual(urlsRequestor.writeSelection?(to: pasteboard, types: [.fileURL]), false)
    }

    @MainActor
    private func fileTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.fileTable(in: $0) }.first
    }

    // Keep the AppKit responder chain and row selection while avoiding fronting a test window.
    private final class HiddenWindow: NSWindow {
        var pretendsToBeKey = true
        override var isKeyWindow: Bool { pretendsToBeKey }
    }
}
