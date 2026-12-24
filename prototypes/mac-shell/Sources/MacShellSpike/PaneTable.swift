import AppKit
import PaneNavigation
import SwiftUI

@MainActor
struct PaneTable: NSViewRepresentable {
    typealias RowMenu = (menu: NSMenu, isCurrent: () -> Bool)

    private static let fileKindDescription = "File"

    let label: String
    let rows: [Item]
    let order: Int
    let selection: Set<Item.ID>
    let rowHeight: CGFloat
    let wantsFocus: Bool
    var focusRequest = 0
    var showsThumbnails = true
    var onScrollableRowCountChange: (Int) -> Void = { _ in }
    let onFocus: () -> Void
    let onSelect: ([Item]) -> Void
    let onOpen: (Item) -> Void
    let onDrop: ([URL], FinderTransfer.DropMode) -> Bool
    let buildMenu: ([Item], NSMenu, @escaping ([URL]) -> Void) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FileTable()
        let column = NSTableColumn(identifier: .init("Name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = rowHeight
        table.rowSizeStyle = .custom
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.setAccessibilityLabel(label)
        table.setAccessibilityIdentifier(label)

        let coordinator = context.coordinator
        table.delegate = coordinator
        table.dataSource = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.openClickedRow(_:))
        table.onFocus = { [weak coordinator] in coordinator?.view.onFocus() }
        table.selectedFileURLs = { [weak coordinator, weak table] in
            guard let coordinator, let table else { return [] }
            let selected = coordinator.selectedItems(in: table)
            guard selected.allSatisfy(\.supportsFileHandoff) else { return [] }
            return selected.map(\.fileURL)
        }
        table.menuForRow = { [weak coordinator, weak table] row in
            guard let table else { return nil }
            return coordinator?.menu(for: row, in: table)
        }
        table.registerForDraggedTypes([.fileURL])
        // NSTableView's legacy drag source can report Command as .generic.
        table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)

        let scroll = PaneScrollView()
        scroll.onScrollableRowCountChange = { [weak coordinator] count in
            coordinator?.view.onScrollableRowCountChange(count)
        }
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? FileTable else { return }
        if table.rowHeight != rowHeight { table.rowHeight = rowHeight }
        context.coordinator.update(self, table: table)
        (scroll as? PaneScrollView)?.reportScrollableRowCount()
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let table = scroll.documentView as? FileTable {
            coordinator.cancelThumbnails(in: table)
        }
    }

    private final class PaneScrollView: NSScrollView {
        var onScrollableRowCountChange: ((Int) -> Void)?
        private var scrollableRowCount: Int?

        override func tile() {
            super.tile()
            reportScrollableRowCount()
        }

        func reportScrollableRowCount() {
            guard let table = documentView as? NSTableView else { return }
            let height = contentView.bounds.height
            let stride = table.rowHeight + table.intercellSpacing.height
            guard height.isFinite, height > 0, stride.isFinite, stride > 0 else { return }
            let count = Int(height / stride) + 1
            guard count != scrollableRowCount else { return }
            scrollableRowCount = count
            onScrollableRowCountChange?(count)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var view: PaneTable
        private var rows: [Item] = []
        private var order: Int?
        private var updatingSelection = false
        private var requestedFocus: Int?
        private var sharingPicker: NSSharingServicePicker?
        private let rowID = NSUserInterfaceItemIdentifier("FileRow")
        private let cellID = NSUserInterfaceItemIdentifier("File")
        private let folderIcon = NSImage(systemSymbolName: "folder", accessibilityDescription: "Folder")
        private let fileIcon = NSImage(systemSymbolName: "doc", accessibilityDescription: PaneTable.fileKindDescription)
        private let unsupportedIcon = NSImage(systemSymbolName: "doc", accessibilityDescription: "Unsupported item")
        private var thumbnailQueue: OperationQueue?

        init(_ view: PaneTable) { self.view = view }

        deinit { thumbnailQueue?.cancelAllOperations() }

        func cancelThumbnails(in table: NSTableView) {
            guard let thumbnailQueue else { return }
            thumbnailQueue.cancelAllOperations()
            table.enumerateAvailableRowViews { row, _ in
                (row.view(atColumn: 0) as? FileCell)?.cancelThumbnail()
            }
        }

        func update(_ view: PaneTable, table: FileTable) {
            let thumbnailsChanged = self.view.showsThumbnails != view.showsThumbnails
            self.view = view
            updatingSelection = true
            defer { updatingSelection = false }

            let oldCount = rows.count
            if order != view.order || thumbnailsChanged {
                let visible = table.visibleRect
                let first = table.rows(in: visible).location
                let anchor: (id: Item.ID, offset: CGFloat)?
                if visible.minY > table.bounds.minY, rows.indices.contains(first) {
                    anchor = (rows[first].id, visible.minY - table.rect(ofRow: first).minY)
                } else {
                    anchor = nil
                }
                rows = view.rows
                order = view.order
                cancelThumbnails(in: table)
                table.reloadData()
                if let anchor, let row = rows.firstIndex(where: { $0.id == anchor.id }) {
                    table.scroll(NSPoint(x: visible.minX, y: table.rect(ofRow: row).minY + anchor.offset))
                }
            } else if oldCount < view.rows.count {
                rows = view.rows
                table.insertRows(at: IndexSet(integersIn: oldCount..<rows.count), withAnimation: [])
            }

            if selectedIDs(in: table) != view.selection {
                let indexes = view.selection.isEmpty ? IndexSet() : IndexSet(
                    rows.indices.filter { view.selection.contains(rows[$0].id) }
                )
                table.selectRowIndexes(indexes, byExtendingSelection: false)
            }

            if view.wantsFocus && requestedFocus != view.focusRequest {
                DispatchQueue.main.async { [weak self, weak table] in
                    guard let self, self.view.wantsFocus, let table, let window = table.window,
                          window.attachedSheet == nil, window.firstResponder !== table else { return }
                    window.makeFirstResponder(table)
                }
            }
            requestedFocus = view.wantsFocus ? view.focusRequest : nil
        }

        private func selectedIDs(in table: NSTableView) -> Set<Item.ID> {
            Set(selectedItems(in: table).map(\.id))
        }

        func selectedItems(in table: NSTableView) -> [Item] {
            table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rowView = tableView.makeView(withIdentifier: rowID, owner: nil) as? FileRow ?? FileRow()
            rowView.identifier = rowID
            rowView.table = tableView as? FileTable
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let item = rows[row]
            let cell = tableView.makeView(withIdentifier: cellID, owner: nil) as? FileCell ?? makeCell()
            cell.cancelThumbnail()
            if item.directory {
                cell.imageView?.image = folderIcon
            } else if item.supportsFileHandoff {
                cell.imageView?.image = fileIcon
            } else {
                cell.imageView?.image = unsupportedIcon
            }
            cell.textField?.stringValue = item.name
            if view.showsThumbnails, FileThumbnail.supports(item) {
                if thumbnailQueue == nil {
                    let queue = OperationQueue()
                    queue.name = "PairFinder.paneThumbnails"
                    queue.qualityOfService = .utility
                    queue.maxConcurrentOperationCount = 2
                    thumbnailQueue = queue
                }
                if let thumbnailQueue { cell.loadThumbnail(for: item, on: thumbnailQueue) }
            }
            return cell
        }

        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            (rowView.view(atColumn: 0) as? FileCell)?.cancelThumbnail()
        }

        private func makeCell() -> FileCell {
            let cell = FileCell()
            cell.identifier = cellID
            let icon = NSImageView()
            let name = NSTextField(labelWithString: "")
            name.lineBreakMode = .byTruncatingMiddle
            icon.translatesAutoresizingMaskIntoConstraints = false
            name.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.addSubview(name)
            cell.imageView = icon
            cell.textField = name
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                name.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                name.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updatingSelection, let table = notification.object as? NSTableView else { return }
            view.onSelect(selectedItems(in: table))
        }

        @objc func openClickedRow(_ table: NSTableView) {
            let row = table.clickedRow
            if rows.indices.contains(row) { view.onOpen(rows[row]) }
        }

        private func menuItems(for row: Int, in table: NSTableView) -> [Item] {
            table.selectedRowIndexes.contains(row) ? selectedItems(in: table) : [rows[row]]
        }

        func menu(for row: Int, in table: NSTableView) -> RowMenu? {
            guard rows.indices.contains(row) else { return nil }
            let requested = rows[row]
            let targets = menuItems(for: row, in: table)
            let menu = NSMenu()
            menu.autoenablesItems = false
            view.buildMenu(targets, menu) { [weak self, weak table] urls in
                guard let self, let table, rows.indices.contains(row) else { return }
                let picker = NSSharingServicePicker(items: urls)
                sharingPicker = picker
                picker.show(relativeTo: table.rect(ofRow: row), of: table, preferredEdge: .maxY)
            }
            guard !menu.items.isEmpty else { return nil }
            return (menu, { [weak self, weak table] in
                guard let self, let table, rows.indices.contains(row), rows[row] == requested else { return false }
                return menuItems(for: row, in: table) == targets
            })
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            rows.indices.contains(row) ? rows[row].fileURL as NSURL : nil
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard info.draggingPasteboard.availableType(from: [.fileURL]) != nil,
                  let mode = dropMode(info) else { return [] }
            tableView.setDropRow(-1, dropOperation: .on)
            return mode.operation(offered: info.draggingSourceOperationMask)
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            let urls = FinderTransfer.readDrop(from: info.draggingPasteboard)
            guard !urls.isEmpty, let mode = dropMode(info) else { return false }
            return view.onDrop(urls, mode)
        }

        private func dropMode(_ info: NSDraggingInfo) -> FinderTransfer.DropMode? {
            FinderTransfer.dropMode(modifiers: NSEvent.modifierFlags, operations: info.draggingSourceOperationMask,
                                    sourceIsPane: info.draggingSource is FileTable)
        }
    }

    private final class FileCell: NSTableCellView {
        private var thumbnail: BlockOperation?

        deinit { thumbnail?.cancel() }

        func cancelThumbnail() {
            thumbnail?.cancel()
            thumbnail = nil
        }

        func loadThumbnail(for item: Item, on queue: OperationQueue) {
            let request = BlockOperation()
            request.addExecutionBlock { [weak self, weak request] in
                guard let request,
                      let image = FileThumbnail.load(item.path, isCancelled: { request.isCancelled }) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.thumbnail === request, !request.isCancelled else { return }
                    self.thumbnail = nil
                    let thumbnail = NSImage(cgImage: image, size: .zero)
                    thumbnail.accessibilityDescription = PaneTable.fileKindDescription
                    self.imageView?.image = thumbnail
                }
            }
            thumbnail = request
            queue.addOperation(request)
        }
    }

    private final class FileRow: NSTableRowView {
        weak var table: FileTable?

        override func accessibilityPerformShowMenu() -> Bool {
            table?.showMenu(for: self) ?? false
        }
    }

    final class FileTable: NSTableView, @preconcurrency NSServicesMenuRequestor {
        private static let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        var onFocus: (() -> Void)?
        var menuForRow: ((Int) -> RowMenu?)?
        var selectedFileURLs: () -> [URL] = { [] }
        var presentRowMenu: (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
            menu.popUp(positioning: nil, at: point, in: view)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                NSApp.registerServicesMenuSendTypes([.fileURL, Self.filenames], returnTypes: [])
            }
        }

        override func validRequestor(
            forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?
        ) -> Any? {
            if returnType?.rawValue.isEmpty ?? true, let sendType {
                if sendType == .fileURL {
                    let urls = focusedFileURLs
                    if !urls.isEmpty, urls.allSatisfy({ FinderTransfer.path(for: $0) != nil }) { return self }
                } else if sendType == Self.filenames, legacyNames(for: focusedFileURLs) != nil {
                    return self
                }
            }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
            let urls = focusedFileURLs
            if types.contains(.fileURL), FinderTransfer.write(urls, to: pasteboard) { return true }
            guard types.contains(Self.filenames), let names = legacyNames(for: urls) else { return false }
            pasteboard.clearContents()
            pasteboard.declareTypes([Self.filenames], owner: nil)
            return pasteboard.setPropertyList(names, forType: Self.filenames)
        }

        private var focusedFileURLs: [URL] {
            guard let window, window.isKeyWindow, window.attachedSheet == nil,
                  window.firstResponder === self else { return [] }
            return selectedFileURLs()
        }

        private func legacyNames(for urls: [URL]) -> [String]? {
            guard !urls.isEmpty else { return nil }
            let names = urls.compactMap { url in
                FinderTransfer.path(for: url).flatMap { String(data: $0, encoding: .utf8) }
            }
            return names.count == urls.count ? names : nil
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            onFocus?()
            return true
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            menuForRow?(row(at: convert(event.locationInWindow, from: nil)))?.menu
        }

        func showMenu(for rowView: NSTableRowView) -> Bool {
            let row = row(for: rowView)
            guard let window, window.isKeyWindow, window.attachedSheet == nil, row >= 0,
                  let request = menuForRow?(row) else { return false }

            // Let the accessibility call return before tracking events. AppKit
            // can reuse a row view while the request waits on the main queue.
            DispatchQueue.main.async { [weak self, weak rowView, weak window] in
                guard let self, let rowView, let window, self.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, self.row(for: rowView) == row, request.isCurrent() else { return }
                let bounds = rect(ofRow: row)
                presentRowMenu(request.menu, NSPoint(x: bounds.minX, y: bounds.maxY), self)
            }
            return true
        }
    }
}

@MainActor
private final class ActionMenuItem: NSMenuItem {
    var run: (() -> Void)?
    @objc func invoke() { run?() }
}

@MainActor
extension NSMenu {
    func addAction(_ title: String, enabled: Bool = true, perform: @escaping () -> Void) {
        let item = ActionMenuItem(title: title, action: #selector(ActionMenuItem.invoke), keyEquivalent: "")
        item.target = item
        item.run = perform
        item.isEnabled = enabled
        addItem(item)
    }

    func addSubmenu(_ title: String, build: (NSMenu) -> Void) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        build(submenu)
        item.submenu = submenu
        addItem(item)
    }
}
