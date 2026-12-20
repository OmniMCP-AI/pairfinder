import AppKit
import SwiftUI

@main
@MainActor
struct BrowserLayoutChecks {
    private static let name = "PairFinder.LayoutCheck"
    private static let targetSize = NSSize(width: 980, height: 480)
    private static let targetDivider: CGFloat = 390

    static func main() async {
        do { try await run() }
        catch {
            fputs("Browser layout check failed: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func run() async throws {
        guard CommandLine.arguments.count == 2,
              let appID = Bundle.main.bundleIdentifier,
              ["save", "restore"].contains(CommandLine.arguments[1]) else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        let saving = CommandLine.arguments[1] == "save"
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = await makeWindow()
        var closed = false
        defer {
            if !closed { window.close() }
            if !saving { UserDefaults.standard.removePersistentDomain(forName: appID) }
        }

        let splits = descendants(of: window.contentView!).compactMap { $0 as? NSSplitView }
        guard let panes = splits.first(where: { $0.autosaveName == name + ".Panes" }),
              window.frameAutosaveName == name + ".Frame" else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        try require(splits.filter { $0 !== panes }.allSatisfy { $0.autosaveName == nil })

        if saving {
            window.setContentSize(targetSize)
            window.contentView?.layoutSubtreeIfNeeded()
            panes.setPosition(targetDivider, ofDividerAt: 0)
            panes.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            let second = await makeWindow()
            defer { second.close() }
            try require(second.frameAutosaveName.isEmpty)
            try require(descendants(of: second.contentView!).compactMap { $0 as? NSSplitView }
                .allSatisfy { $0.autosaveName == nil })
        }

        try requireGeometry(window)
        if saving {
            window.close()
            closed = true
            let reopened = await makeWindow()
            defer { reopened.close() }
            try requireGeometry(reopened)
            print("Saved browser geometry, checked the second window, and restored after reopening.")
        } else {
            print("Restored window size and divider in a new process.")
        }
    }

    private static func requireGeometry(_ window: NSWindow) throws {
        let size = window.contentRect(forFrameRect: window.frame).size
        try require(window.frameAutosaveName == name + ".Frame")
        try require(abs(size.width - targetSize.width) < 2 && abs(size.height - targetSize.height) < 2)
        let panes = descendants(of: window.contentView!).compactMap { $0 as? NSSplitView }
            .first { $0.autosaveName == name + ".Panes" }
        try require(panes?.arrangedSubviews.first.map { abs($0.frame.width - targetDivider) < 2 } == true)
    }

    private static func makeWindow() async -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 20, y: 20, width: 900, height: 440),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView:
            HSplitView {
                HSplitView {
                    Text("Left").background(BrowserLayoutAnchor(name: name)).frame(minWidth: 250, maxWidth: .infinity)
                    Text("Right").frame(minWidth: 250, maxWidth: .infinity)
                }
            }
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        return window
    }

    private static func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private static func require(_ condition: Bool) throws {
        guard condition else { throw CocoaError(.validationMissingMandatoryProperty) }
    }
}
