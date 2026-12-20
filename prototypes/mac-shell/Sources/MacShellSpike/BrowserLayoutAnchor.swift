import AppKit
import SwiftUI

/// Connects the primary browser's window and pane split to AppKit layout restoration.
@MainActor
struct BrowserLayoutAnchor: NSViewRepresentable {
    var name = "PairFinder.Browser"

    func makeNSView(context: Context) -> AnchorView { AnchorView(name: name) }
    func updateNSView(_ view: AnchorView, context: Context) {}

    final class AnchorView: NSView {
        private let name: String
        private weak var observedWindow: NSWindow?
        private weak var restoredSplit: NSSplitView?
        private var frameName: String { name + ".Frame" }
        private var dividerName: String { name + ".Panes" }

        init(name: String) {
            self.name = name
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard observedWindow !== window else { return }
            releaseWindow()
            guard let window else { return }
            observedWindow = window
            NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
            DispatchQueue.main.async { [weak self] in self?.restoreLayout() }
        }

        private func restoreLayout() {
            guard let window, observedWindow === window, let split = containingSplit, split.isVertical,
                  split.arrangedSubviews.count == 2 else { return }
            if window.frameAutosaveName != frameName {
                // Keep another browser independent, even while one window is hidden.
                guard NSApp.windows.allSatisfy({ $0 === window || $0.frameAutosaveName != frameName }),
                      window.setFrameAutosaveName(frameName) else { return }
            }
            if split.autosaveName != dividerName { split.autosaveName = dividerName }
            restoredSplit = split
        }

        @objc private func windowWillClose(_ notification: Notification) {
            releaseWindow()
        }

        private func releaseWindow() {
            guard let observedWindow else { return }
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification,
                                                       object: observedWindow)
            if restoredSplit?.autosaveName == dividerName { restoredSplit?.autosaveName = nil }
            if observedWindow.frameAutosaveName == frameName {
                // A closed window can stay retained by SwiftUI. Free the name
                // so a newly opened browser can restore the saved geometry.
                observedWindow.saveFrame(usingName: frameName)
                _ = observedWindow.setFrameAutosaveName("")
            }
            self.observedWindow = nil
            restoredSplit = nil
        }

        private var containingSplit: NSSplitView? {
            var ancestor = superview
            while let view = ancestor {
                // The anchor sits inside a browser pane. Its nearest split is
                // the file-pane split, inside the separate Quick Look split.
                if let split = view as? NSSplitView { return split }
                ancestor = view.superview
            }
            return nil
        }
    }
}
