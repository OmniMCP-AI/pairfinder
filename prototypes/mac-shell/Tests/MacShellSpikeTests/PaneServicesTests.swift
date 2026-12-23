import AppKit
import SwiftUI
import XCTest
@testable import MacShellSpike
@testable import PaneNavigation

final class PaneServicesTests: XCTestCase {
    @MainActor
    func testFinalListingSortPreservesTheViewportWherePossible() throws {
        _ = NSApplication.shared
        let sorted = (0..<40).map { number in
            let name = String(format: "File %02d.txt", number)
            let path = Data("/fixtures/\(name)".utf8)
            return ListingRow(id: path.base64EncodedString(), path: path, kind: .file,
                              name: name, rawName: Data(name.utf8))
        }
        let firstBatch = Array(sorted[0..<3]) + [sorted[24]] + Array(sorted[3..<15])
        let streamed = firstBatch + Array(sorted[15..<24]) + Array(sorted[25...])
        func pane(_ rows: [ListingRow], order: Int) -> some View {
            PaneTable(label: "File pane", rows: rows, order: order, selection: [sorted[7].id],
                      rowHeight: 20, wantsFocus: false,
                      onFocus: {}, onSelect: { _ in }, onOpen: { _ in },
                      onDrop: { _, _ in false }, buildMenu: { _, _, _ in })
                .frame(width: 320, height: 160)
        }
        let host = NSHostingController(rootView: pane(firstBatch, order: 0))
        let window = HiddenWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 320, height: 160))
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fileTable(in: content))

        func publish(_ rows: [ListingRow], order: Int) {
            host.rootView = pane(rows, order: order)
            content.layoutSubtreeIfNeeded()
        }

        let offset: CGFloat = 6
        let streamOrigin = table.rect(ofRow: 3).minY + offset
        table.scroll(NSPoint(x: 0, y: streamOrigin))
        XCTAssertEqual(table.visibleRect.minY, streamOrigin, accuracy: 0.5)

        publish(streamed, order: 0)
        XCTAssertEqual(table.numberOfRows, 40)
        XCTAssertEqual(table.visibleRect.minY, streamOrigin, accuracy: 0.5)

        publish(sorted, order: 1)
        let visible = table.visibleRect
        let first = table.row(at: NSPoint(x: visible.midX, y: visible.minY))
        let firstCell = table.view(atColumn: 0, row: first, makeIfNecessary: false) as? NSTableCellView
        XCTAssertEqual(firstCell?.textField?.stringValue, "File 24.txt")
        XCTAssertEqual(visible.minY - table.rect(ofRow: 24).minY, offset, accuracy: 0.5)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 7))

        table.scroll(.zero)
        publish([sorted[39]] + Array(sorted.dropLast()), order: 2)
        XCTAssertEqual(table.visibleRect.minY, 0, accuracy: 0.5)

        table.scroll(NSPoint(x: 0, y: offset))
        XCTAssertEqual(table.visibleRect.minY, offset, accuracy: 0.5)
        publish(sorted, order: 3)
        XCTAssertEqual(table.visibleRect.maxY, table.bounds.maxY, accuracy: 0.5)
    }

    @MainActor
    func testAccessiblePaneRowsIdentifyTheItemNameAndKindAfterReload() throws {
        _ = NSApplication.shared
        let items: [(String, ListingRow.Kind)] = [("Projects", .directory), ("README", .file), ("Pipe", .unsupported)]
        let rows = items.map { name, kind in
            ListingRow(id: name, path: Data("/fixtures/\(name)".utf8), kind: kind,
                       name: name, rawName: Data(name.utf8))
        }
        var menuSelections: [[String]] = []
        func pane(_ rows: [ListingRow], order: Int) -> PaneTable {
            PaneTable(label: "File pane", rows: rows, order: order, selection: ["README"],
                      rowHeight: 20, wantsFocus: false,
                      onFocus: {}, onSelect: { _ in }, onOpen: { _ in },
                      onDrop: { _, _ in false }, buildMenu: { items, menu, _ in
                menuSelections.append(items.map(\.name))
                menu.addAction("Fixture action") {}
            })
        }
        let host = NSHostingController(rootView: pane(rows, order: 0).frame(width: 320, height: 240))
        let window = HiddenWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 320, height: 240))
        defer {
            window.pretendsToBeKey = false
            window.close()
        }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fileTable(in: content))
        XCTAssertEqual(try accessibleNamesAndKinds(in: table),
                       [["Projects", "Folder"], ["README", "File"], ["Pipe", "Unsupported item"]])
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))

        host.rootView = pane([rows[1], rows[2], rows[0]], order: 1).frame(width: 320, height: 240)
        content.layoutSubtreeIfNeeded()

        XCTAssertEqual(try accessibleNamesAndKinds(in: table),
                       [["README", "File"], ["Pipe", "Unsupported item"], ["Projects", "Folder"]])
        let requested = try XCTUnwrap(table.rowView(atRow: 2, makeIfNecessary: true))
        XCTAssertTrue(requested.accessibilityPerformShowMenu())
        XCTAssertEqual(menuSelections, [["Projects"]])
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 0))
    }

    @MainActor
    func testAccessibleFileRowBuildsTheContextMenuForTheRequestedFiles() throws {
        _ = NSApplication.shared
        let names = ["First.txt", "Second.txt", "Third.txt"]
        let rows = names.map { name in
            ListingRow(id: name, path: Data("/fixtures/\(name)".utf8), kind: .file,
                       name: name, rawName: Data(name.utf8))
        }
        var menuSelections: [[String]] = []
        let pane = PaneTable(label: "File pane", rows: rows, order: 0, selection: [],
                             rowHeight: 20, wantsFocus: false,
                             onFocus: {}, onSelect: { _ in }, onOpen: { _ in },
                             onDrop: { _, _ in false }, buildMenu: { items, menu, _ in
            menuSelections.append(items.map(\.name))
            menu.addAction("Fixture action") {}
        })
        let host = NSHostingController(rootView: pane.frame(width: 320, height: 240))
        let window = HiddenWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer {
            window.pretendsToBeKey = false
            window.close()
        }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fileTable(in: content))
        table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)

        let selected = try XCTUnwrap(table.rowView(atRow: 1, makeIfNecessary: true))
        let unselected = try XCTUnwrap(table.rowView(atRow: 2, makeIfNecessary: true))
        XCTAssertTrue(selected.accessibilityPerformShowMenu())
        XCTAssertTrue(unselected.accessibilityPerformShowMenu())
        XCTAssertEqual(menuSelections, [["First.txt", "Second.txt"], ["Third.txt"]])
        XCTAssertEqual(table.selectedRowIndexes, IndexSet([0, 1]))
    }

    @MainActor
    func testAccessibleFileMenuDeclinesASelectionThatHasChangedBeforePresentation() async throws {
        _ = NSApplication.shared
        let rows = ["First.txt", "Second.txt", "Third.txt"].map { name in
            ListingRow(id: name, path: Data("/fixtures/\(name)".utf8), kind: .file,
                       name: name, rawName: Data(name.utf8))
        }
        let pane = PaneTable(label: "File pane", rows: rows, order: 0, selection: [],
                             rowHeight: 20, wantsFocus: false,
                             onFocus: {}, onSelect: { _ in }, onOpen: { _ in },
                             onDrop: { _, _ in false }, buildMenu: { items, menu, _ in
            for item in items { menu.addAction(item.name) {} }
        })
        let host = NSHostingController(rootView: pane.frame(width: 320, height: 240))
        let window = HiddenWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer {
            window.pretendsToBeKey = false
            window.close()
        }
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fileTable(in: content) as? PaneTable.FileTable)
        var presentedNames: [[String]] = []
        table.presentRowMenu = { menu, _, _ in presentedNames.append(menu.items.map(\.title)) }

        table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        let requested = try XCTUnwrap(table.rowView(atRow: 1, makeIfNecessary: true))
        XCTAssertTrue(requested.accessibilityPerformShowMenu())
        table.selectRowIndexes(IndexSet([1, 2]), byExtendingSelection: false)
        XCTAssertEqual(table.row(for: requested), 1)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(presentedNames, [])

        XCTAssertTrue(requested.accessibilityPerformShowMenu())
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(presentedNames, [["Second.txt", "Third.txt"]])
    }

    @MainActor
    func testServicesReceivesBothSelectedFilesFromTheHostedFirstResponder() throws {
        _ = NSApplication.shared
        let files = ["/Selection/First draft #é.txt", "/Selection/Approved.txt"]
        let paths = files.map { URL(fileURLWithPath: $0) }
        let items = paths.map { ($0, ListingRow.Kind.file) } + [
            (URL(fileURLWithPath: "/Selection/Named pipe"), .unsupported)
        ]
        let rows = items.map { url, kind in
            ListingRow(id: url.path, path: Data(url.path.utf8), kind: kind,
                       name: url.lastPathComponent, rawName: Data(url.lastPathComponent.utf8))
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

        table.selectRowIndexes(IndexSet([0, 2]), byExtendingSelection: false)
        XCTAssertNil(firstResponder.validRequestor(forSendType: .fileURL, returnType: nil))
        XCTAssertNil(firstResponder.validRequestor(forSendType: legacy, returnType: nil))
        XCTAssertEqual(urlsRequestor.writeSelection?(to: pasteboard, types: [.fileURL]), false)
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)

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

    @MainActor
    private func accessibleNamesAndKinds(in table: NSTableView) throws -> [[String?]] {
        let accessibleRows = table.accessibilityArrayAttributeValues(.visibleRows, index: 0, maxCount: table.numberOfRows)
        return try accessibleRows.map { element in
            let row = try XCTUnwrap(element as? NSObject)
            XCTAssertEqual(attribute(.role, of: row) as? String, NSAccessibility.Role.row.rawValue)
            let cells = try XCTUnwrap(attribute(.children, of: row) as? [NSObject])
            let cell = try XCTUnwrap(cells.first)
            let children = try XCTUnwrap(attribute(.children, of: cell) as? [NSObject])
            let name = children.first { attribute(.role, of: $0) as? String == NSAccessibility.Role.staticText.rawValue }
            let icon = children.first { attribute(.role, of: $0) as? String == NSAccessibility.Role.image.rawValue }
            return [name.flatMap { attribute(.value, of: $0) as? String },
                    icon.flatMap { attribute(.description, of: $0) as? String }]
        }
    }

    private func attribute(_ attribute: NSAccessibility.Attribute, of element: NSObject) -> Any? {
        // AppKit returns accessibility proxies that do not conform to the typed Swift row protocol.
        element.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: attribute.rawValue)?
            .takeUnretainedValue()
    }

    // Keep the AppKit responder chain and row selection while avoiding fronting a test window.
    private final class HiddenWindow: NSWindow {
        var pretendsToBeKey = true
        override var isKeyWindow: Bool { pretendsToBeKey }
    }
}
