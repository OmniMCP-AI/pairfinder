import AppKit
import SwiftUI

struct BrowserToolbar: NSViewRepresentable {
    struct Item {
        let title: String
        var symbol: String?
        var help: String?
        var isEnabled = true
        var menuVersion: Data?
        var menu: (() -> [MenuEntry])?
        var action: (() -> Void)?

        var identifier: NSToolbarItem.Identifier { .init(title) }
    }

    indirect enum MenuEntry {
        case button(String, enabled: Bool = true, action: () -> Void)
        case submenu(String, [MenuEntry])
        case label(String)
        case separator
    }

    let items: [Item]
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> Attachment {
        Attachment(items: items, onWindow: onWindow)
    }

    func updateNSView(_ view: Attachment, context: Context) {
        view.onWindow = onWindow
        view.update(items)
    }

    static func dismantleNSView(_ view: Attachment, coordinator: ()) {
        view.detachToolbar()
    }

    final class Attachment: NSView, NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation {
        private static var startupWindowCount = 0
        private var startupWindow: Int?
        private let toolbar = NSToolbar(identifier: "PairFinder.BrowserToolbar")
        private weak var attachedWindow: NSWindow?
        private var previousToolbar: NSToolbar?
        private var items: [Item]
        var onWindow: (NSWindow?) -> Void

        init(items: [Item], onWindow: @escaping (NSWindow?) -> Void) {
            self.items = items
            self.onWindow = onWindow
            super.init(frame: .zero)
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if attachedWindow !== newWindow { detachToolbar() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, window !== attachedWindow {
                attachedWindow = window
                if NativeStartupTrace.enabled {
                    Self.startupWindowCount += 1
                    let number = Self.startupWindowCount
                    startupWindow = number
                    NativeStartupTrace.mark("app.window.\(number).toolbar.begin")
                    if window.isKeyWindow { NativeStartupTrace.mark("app.window.\(number).alreadyKey") }
                    NotificationCenter.default.addObserver(self, selector: #selector(traceWindowBecameKey),
                                                           name: NSWindow.didBecomeKeyNotification, object: window)
                }
                previousToolbar = window.toolbar
                window.toolbar = toolbar
                if let startupWindow { NativeStartupTrace.mark("app.window.\(startupWindow).toolbar.end") }
            }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, self.window === window else { return }
                self.onWindow(window)
            }
        }

        @objc private func traceWindowBecameKey(_ notification: Notification) {
            if let startupWindow { NativeStartupTrace.mark("app.window.\(startupWindow).becameKey") }
        }

        func detachToolbar() {
            let oldWindow = attachedWindow
            if let startupWindow {
                NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: oldWindow)
                NativeStartupTrace.mark("app.window.\(startupWindow).detached")
            }
            startupWindow = nil
            let oldToolbar = previousToolbar
            attachedWindow = nil
            previousToolbar = nil
            if let oldWindow, oldWindow.toolbar === toolbar { oldWindow.toolbar = oldToolbar }
        }

        func update(_ items: [Item]) {
            let previous = self.items
            self.items = items
            for (item, old) in zip(items, previous) {
                guard item.help != old.help || item.isEnabled != old.isEnabled
                        || item.symbol != old.symbol || item.menuVersion != old.menuVersion,
                      let nativeItem = toolbar.items.first(where: { $0.itemIdentifier == item.identifier })
                else { continue }
                if item.help != old.help { nativeItem.toolTip = item.help }
                if item.isEnabled != old.isEnabled { nativeItem.isEnabled = item.isEnabled }
                if item.symbol != old.symbol { setImage(on: nativeItem, for: item) }
                if item.menuVersion != old.menuVersion, let nativeMenu = nativeItem as? NSMenuToolbarItem,
                   let menu = item.menu {
                    nativeMenu.menu = makeMenu(menu(), title: item.title)
                }
            }
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            toolbarDefaultItemIdentifiers(toolbar)
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace] + items.map(\.identifier)
        }

        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                     willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
            guard let item = item(for: identifier) else { return nil }
            let nativeItem: NSToolbarItem
            if let menu = item.menu {
                let nativeMenu = NSMenuToolbarItem(itemIdentifier: identifier)
                nativeMenu.menu = makeMenu(menu(), title: item.title)
                nativeItem = nativeMenu
            } else {
                nativeItem = NSToolbarItem(itemIdentifier: identifier)
                nativeItem.target = self
                nativeItem.action = #selector(performToolbarAction(_:))
                let overflow = NSMenuItem(title: item.title, action: #selector(performOverflowAction(_:)),
                                          keyEquivalent: "")
                overflow.target = self
                overflow.representedObject = identifier.rawValue
                nativeItem.menuFormRepresentation = overflow
            }
            nativeItem.label = item.title
            nativeItem.paletteLabel = item.title
            nativeItem.title = item.symbol == nil ? item.title : ""
            nativeItem.toolTip = item.help
            nativeItem.isBordered = true
            nativeItem.isEnabled = item.isEnabled
            setImage(on: nativeItem, for: item)
            return nativeItem
        }

        func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
            self.item(for: item.itemIdentifier)?.isEnabled ?? false
        }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            guard let title = menuItem.representedObject as? String else { return menuItem.isEnabled }
            return item(for: .init(title))?.isEnabled ?? false
        }

        @objc private func performToolbarAction(_ sender: NSToolbarItem) {
            guard let item = item(for: sender.itemIdentifier), item.isEnabled else { return }
            item.action?()
        }

        @objc private func performOverflowAction(_ sender: NSMenuItem) {
            guard let title = sender.representedObject as? String,
                  let item = item(for: .init(title)), item.isEnabled else { return }
            item.action?()
        }

        @objc private func performMenuAction(_ sender: NSMenuItem) {
            guard sender.isEnabled, let action = sender.representedObject as? () -> Void else { return }
            action()
        }

        private func item(for identifier: NSToolbarItem.Identifier) -> Item? {
            items.first { $0.title == identifier.rawValue }
        }

        private func setImage(on nativeItem: NSToolbarItem, for item: Item) {
            nativeItem.image = item.symbol.flatMap {
                NSImage(systemSymbolName: $0, accessibilityDescription: item.title)
            }
        }

        private func makeMenu(_ entries: [MenuEntry], title: String) -> NSMenu {
            let menu = NSMenu(title: title)
            menu.autoenablesItems = false
            for entry in entries {
                switch entry {
                case let .button(title, enabled, action):
                    let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = action
                    item.isEnabled = enabled
                    menu.addItem(item)
                case let .submenu(title, children):
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    item.submenu = makeMenu(children, title: title)
                    menu.addItem(item)
                case let .label(title):
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    menu.addItem(item)
                case .separator:
                    menu.addItem(.separator())
                }
            }
            return menu
        }
    }
}
