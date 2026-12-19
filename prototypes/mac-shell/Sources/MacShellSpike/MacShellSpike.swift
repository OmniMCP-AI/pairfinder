import AppKit
import SwiftUI
import PaneNavigation

private struct Item: Identifiable, Hashable {
    let id: String
    let path: Data
    let directory: Bool
    let name: String
}

private final class PaneModel: ObservableObject {
    @Published var navigation: PaneNavigation
    @Published var items: [Item] = []
    @Published var selection: String?
    @Published var error: String?
    @Published var loading = false
    @Published var waiting = false
    private var generation = 0
    private let worker = ListingWorker()

    init(path: String) { navigation = PaneNavigation(path: path); reload() }
    func open(_ path: String) { navigation.open(path); reload() }
    func open(rawPath: Data) { navigation.open(rawPath: rawPath); reload() }
    func back() { guard navigation.canGoBack else { return }; navigation.back(); reload() }
    func forward() { guard navigation.canGoForward else { return }; navigation.forward(); reload() }
    func up() {
        var path = navigation.rawPath
        while path.count > 1 && path.last == 47 { path.removeLast() }
        guard let slash = path.lastIndex(of: 47) else { open("."); return }
        open(rawPath: Data(path.prefix(max(1, slash))))
    }
    func activate() {
        guard let item = items.first(where: { $0.id == selection }) else { return }
        if item.directory { open(rawPath: item.path) }
        else {
            var bytes = item.path.map { CChar(bitPattern: $0) } + [0]
            bytes.withUnsafeMutableBufferPointer { buffer in
                guard let address = buffer.baseAddress else { return }
                NSWorkspace.shared.open(URL(fileURLWithFileSystemRepresentation: address, isDirectory: false, relativeTo: nil))
            }
        }
    }

    func stop() { generation += 1; worker.cancel() }

    func reload() {
        generation += 1
        let request = generation
        loading = true
        error = nil
        items = []
        selection = nil
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_LIST"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-list").path
        waiting = worker.submit(executable: executable, rawPath: navigation.rawPath, onStart: { [weak self] in
            guard let self, self.generation == request else { return }
            self.waiting = false
        }) { [weak self] result in
            guard let self, self.generation == request else { return }
            self.loading = false
            self.waiting = false
            switch result {
            case .success(let data):
                self.items = data.split(separator: 0).map { record in
                    let bytes = Data(record.dropFirst())
                    let id = bytes.map { String(format: "%02x", $0) }.joined()
                    let component = bytes.split(separator: 47).last.map(Data.init) ?? bytes
                    let name = String(data: component, encoding: .utf8)
                        ?? "[non-UTF-8 name: \(component.map { String(format: "%02x", $0) }.joined())]"
                    return Item(id: id, path: bytes, directory: record.first == 100, name: name)
                }
            case .failure(let error): self.error = error.localizedDescription
            }
        }
    }
}

@main
struct MacShellSpike: App {
    var body: some Scene {
        WindowGroup("PairFinder") { ShellView().frame(minWidth: 700, minHeight: 400) }
    }
}

private struct ShellView: View {
    private enum Pane: Hashable { case left, right }
    @StateObject private var left = PaneModel(path: NSHomeDirectory())
    @StateObject private var right = PaneModel(path: NSHomeDirectory())
    @FocusState private var focus: Pane?
    @State private var keyMonitor: Any?
    @State private var window: NSWindow?

    var body: some View {
        HSplitView {
            pane("Left", model: left, pane: .left)
            pane("Right", model: right, pane: .right)
        }
        .background(WindowReader { window = $0 })
        .onAppear {
            focus = .left
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard let window, NSApp.keyWindow === window, event.window === window,
                      Self.isPaneResponder(window.firstResponder), let active = focus else { return event }
                let model = active == .left ? left : right
                if event.keyCode == 48 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.shift).isEmpty {
                    focus = active == .left ? .right : .left
                    return nil
                }
                if event.keyCode == 36 { model.activate(); return nil }
                if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                    switch event.keyCode {
                    case 123: model.back(); return nil
                    case 124: model.forward(); return nil
                    case 126: model.up(); return nil
                    case 15: model.reload(); return nil
                    case 31: model.activate(); return nil
                    default: break
                    }
                }
                return event
            }
        }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            left.stop()
            right.stop()
        }
    }

    private static func isPaneResponder(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let value = current {
            if value is NSTextView { return false }
            if value is NSTableView { return true }
            current = value.nextResponder
        }
        return false
    }

    private func pane(_ title: String, model: PaneModel, pane: Pane) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(title)\(focus == pane ? " — Active" : "")").font(.headline)
                Button("Back") { model.back() }.disabled(!model.navigation.canGoBack)
                Button("Forward") { model.forward() }.disabled(!model.navigation.canGoForward)
                Button("Up") { model.up() }
                Button("Volumes") { model.open("/Volumes") }
                Button("Refresh") { model.reload() }
            }.padding(.horizontal, 8)
            PathField(path: model.navigation.path, editablePath: String(data: model.navigation.rawPath, encoding: .utf8), onOpen: model.open).padding(.horizontal, 8)
            if model.loading { ProgressView(model.waiting ? "Waiting for previous listing to stop or finish…" : "Loading…").padding(8) }
            if let error = model.error { Text(error).foregroundColor(.red).textSelection(.enabled).padding(8) }
            List(model.items, selection: Binding(get: { model.selection }, set: { model.selection = $0; focus = pane })) { item in
                HStack {
                    Image(systemName: item.directory ? "folder" : "doc")
                    Text(item.name)
                }
                .tag(item.id)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.selection = item.id; model.activate() }
            }
            .focused($focus, equals: pane)
            .accessibilityLabel("\(title) pane\(focus == pane ? ", active" : "")")
        }
        .padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(focus == pane ? Color.accentColor : Color.clear, lineWidth: 3))
        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> WindowView { WindowView(onWindow: onWindow) }
    func updateNSView(_ view: WindowView, context: Context) { view.onWindow = onWindow }

    final class WindowView: NSView {
        var onWindow: (NSWindow?) -> Void
        init(onWindow: @escaping (NSWindow?) -> Void) { self.onWindow = onWindow; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let current = window
            DispatchQueue.main.async { self.onWindow(current) }
        }
    }
}

private struct PathField: View {
    let path: String
    let editablePath: String?
    let onOpen: (String) -> Void
    @State private var text = ""
    var body: some View {
        TextField("Path", text: $text, onCommit: {
            if editablePath != nil || text != path { onOpen((text as NSString).expandingTildeInPath) }
        })
            .accessibilityLabel("Location path")
            .onAppear { text = path }
            .onChange(of: path) { text = $0 }
    }
}
