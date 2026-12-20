import AppKit
import SwiftUI
import PaneNavigation
import QuickLookUI
import UniformTypeIdentifiers

private struct Item: Identifiable, Hashable, Sendable {
    let id: String
    let path: Data
    let directory: Bool
    let name: String
    let rawName: Data

    var fileURL: URL {
        let bytes = path.map { CChar(bitPattern: $0) } + [0]
        return bytes.withUnsafeBufferPointer { buffer in
            URL(fileURLWithFileSystemRepresentation: buffer.baseAddress!, isDirectory: directory, relativeTo: nil)
        }
    }
}

private struct RecoveryRequest: Identifiable {
    let id = UUID()
    let selectedFile: Data?
}

private final class PaneModel: ObservableObject {
    @Published var navigation: PaneNavigation
    @Published var items: [Item] = []
    @Published var selection: String?
    @Published var error: String?
    @Published var loading = false
    @Published var waiting = false
    private var generation = 0
    private var partialRecord = Data()
    private var sorting: Task<Void, Never>?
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
        activate(item)
    }

    func activate(_ item: Item) {
        if item.directory { open(rawPath: item.path) }
        else {
            NSWorkspace.shared.open(item.fileURL, configuration: .init()) { [weak self] _, failure in
                if let failure {
                    DispatchQueue.main.async { self?.error = failure.localizedDescription }
                }
            }
        }
    }

    func stop() {
        generation += 1
        sorting?.cancel()
        worker.cancel()
    }

    func reload() {
        generation += 1
        let request = generation
        sorting?.cancel()
        loading = true
        error = nil
        items = []
        partialRecord = Data()
        selection = nil
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_LIST"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-list").path
        waiting = worker.submit(executable: executable, rawPath: navigation.rawPath, onStart: { [weak self] in
            guard let self, self.generation == request else { return }
            self.waiting = false
        }, onData: { [weak self] chunk in
            guard let self, self.generation == request else { return }
            self.partialRecord.append(chunk)
            guard let end = self.partialRecord.lastIndex(of: 0) else { return }
            let records = self.partialRecord.prefix(through: end).split(separator: 0)
            let added: [Item] = records.map { record in
                let bytes = Data(record.dropFirst())
                let id = bytes.base64EncodedString()
                let component = bytes.lastIndex(of: 47).map { separator in
                    Data(bytes[bytes.index(after: separator)...])
                } ?? bytes
                let name = String(data: component, encoding: .utf8)
                    ?? "[non-UTF-8 name: \(component.map { String(format: "%02x", $0) }.joined())]"
                return Item(id: id, path: bytes, directory: record.first == 100, name: name, rawName: component)
            }
            self.partialRecord.removeSubrange(...end)
            self.items.append(contentsOf: added)
        }) { [weak self] result in
            guard let self, self.generation == request else { return }
            self.waiting = false
            switch result {
            case .success:
                if !self.partialRecord.isEmpty { self.error = "Incomplete listing: invalid output." }
            case .failure(let error): self.error = "Incomplete listing: \(error.localizedDescription)"
            }
            self.sorting = Task.detached(priority: .userInitiated) { [weak self, items = self.items] in
                guard let sorted = try? items.sorted(by: { first, second in
                    try Task.checkCancellation()
                    return first.rawName.lexicographicallyPrecedes(second.rawName)
                }) else { return }
                await self?.finishSorting(sorted, request: request)
            }
        }
    }

    @MainActor
    private func finishSorting(_ sorted: [Item], request: Int) {
        guard generation == request else { return }
        items = sorted
        loading = false
        sorting = nil
    }
}

@main
struct MacShellSpike: App {
    var body: some Scene {
        WindowGroup("PairFinder") { ShellView().frame(minWidth: 700, minHeight: 400) }
    }
}

private struct ShellView: View {
    private typealias Pane = PreviewPaneFocus.Pane
    @StateObject private var left = PaneModel(path: NSHomeDirectory())
    @StateObject private var right = PaneModel(path: NSHomeDirectory())
    @FocusState private var focus: Pane?
    @State private var keyMonitor: Any?
    @State private var window: NSWindow?
    @State private var previewOpen = false
    @State private var lastActive = PreviewPaneFocus()
    @State private var previewWorker = PreviewWorker()
    @State private var purposeFolder: String?
    @State private var compareOpen = false
    @State private var textDiffRequest: TextDiffRequest?
    @State private var textDiffWorker = ListingWorker()
    @StateObject private var imageOverlay = ImageOverlayModel()
    @State private var openWithItem: Item?
    @State private var recoveryRequest: RecoveryRequest?
    @State private var fileAction: FileAction?

    private var previewPath: Data? {
        let model = lastActive.active == .right ? right : left
        return model.items.first(where: { $0.id == model.selection })?.path
    }

    private var selectedFiles: (left: Item, right: Item)? {
        guard let leftID = left.selection, let rightID = right.selection,
              let leftFile = left.items.first(where: { $0.id == leftID && !$0.directory }),
              let rightFile = right.items.first(where: { $0.id == rightID && !$0.directory })
        else { return nil }
        return (leftFile, rightFile)
    }

    var body: some View {
        HSplitView {
            HSplitView {
                pane("Left", model: left, pane: .left)
                pane("Right", model: right, pane: .right)
            }
            if previewOpen {
                PreviewPane(path: previewPath, worker: previewWorker, close: { previewOpen = false })
                    .frame(minWidth: 220, idealWidth: 320, maxWidth: 500)
            }
        }
        .background(WindowReader { window = $0 })
        .toolbar {
            Button("Compare") { compareOpen = true }
            Button("Recovery") {
                let active = lastActive.active == .right ? right : left
                let path = active.items.first { $0.id == active.selection && !$0.directory }?.path
                recoveryRequest = RecoveryRequest(selectedFile: path)
            }
            Button("New File") {
                let active = lastActive.active == .right ? right : left
                fileAction = FileAction(kind: .create, source: nil,
                                        destinationFolder: active.navigation.rawPath,
                                        initialName: Data("Untitled".utf8))
            }
            Button("Text Diff…") {
                guard let files = selectedFiles else { return }
                textDiffRequest = TextDiffRequest(
                    leftPath: files.left.path, leftName: files.left.name,
                    rightPath: files.right.path, rightName: files.right.name
                )
            }
            .disabled(selectedFiles == nil)
            .help("Select a file in each pane to compare their text")
        }
        .sheet(item: $textDiffRequest) { request in
            TextDiffSheet(request: request, worker: textDiffWorker)
        }
        .sheet(isPresented: $compareOpen) {
            ComparisonSheet(
                leftPath: left.navigation.rawPath,
                rightPath: right.navigation.rawPath,
                imagePair: selectedFiles.map { ($0.left.fileURL, $0.right.fileURL) },
                imageOverlay: imageOverlay
            )
        }
        .sheet(item: $openWithItem) { item in
            OpenWithSheet(file: item.fileURL, name: item.name)
        }
        .sheet(item: $recoveryRequest) { request in
            RecoverySheet(selectedFile: request.selectedFile) {
                left.reload()
                right.reload()
            }
        }
        .sheet(item: $fileAction) { action in
            FileActionSheet(action: action) {
                left.reload()
                right.reload()
            }
        }
        .sheet(item: Binding(get: { purposeFolder.map(PurposeFolder.init) }, set: { purposeFolder = $0?.path })) { folder in
            PurposeSheet(folder: folder.path)
        }
        .onChange(of: focus) { lastActive.record($0) }
        .onAppear {
            focus = .left
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard let window, NSApp.keyWindow === window, event.window === window,
                      Self.isPaneResponder(window.firstResponder), let active = focus else { return event }
                let model = active == .left ? left : right
                if event.keyCode == 49 && event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
                    previewOpen.toggle()
                    return nil
                }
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
            previewWorker.cancel()
            textDiffWorker.cancel()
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
                Button("Purpose") { purposeFolder = String(data: model.navigation.rawPath, encoding: .utf8) }
                    .disabled(String(data: model.navigation.rawPath, encoding: .utf8) == nil)
            }.padding(.horizontal, 8)
            PathField(path: model.navigation.path, editablePath: String(data: model.navigation.rawPath, encoding: .utf8), onOpen: model.open).padding(.horizontal, 8)
            if model.loading { ProgressView(model.waiting ? "Waiting for previous listing to stop or finish…" : "Listing incomplete — loading…").padding(8) }
            if let error = model.error { Text(error).foregroundColor(.red).textSelection(.enabled).padding(8) }
            List(model.items, selection: Binding(get: { model.selection }, set: { model.selection = $0; lastActive.record(pane); focus = pane })) { item in
                HStack {
                    Image(systemName: item.directory ? "folder" : "doc")
                    Text(item.name)
                }
                .tag(item.id)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.selection = item.id; model.activate() }
                .contextMenu {
                    Button("Open") { model.activate(item) }
                    if !item.directory {
                        Button("Open With…") { openWithItem = item }
                    }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.fileURL]) }
                    ShareLink(item: item.fileURL)
                    Divider()
                    Button("Rename…") {
                        fileAction = FileAction(kind: .rename, source: item.path,
                                                destinationFolder: model.navigation.rawPath,
                                                initialName: item.rawName)
                    }
                    if !item.directory {
                        Button("Copy to Other Pane…") {
                            let other = pane == .left ? right : left
                            fileAction = FileAction(kind: .copy, source: item.path,
                                                    destinationFolder: other.navigation.rawPath,
                                                    initialName: item.rawName)
                        }
                    }
                    Button("Move to Other Pane…") {
                        let other = pane == .left ? right : left
                        fileAction = FileAction(kind: .move, source: item.path,
                                                destinationFolder: other.navigation.rawPath,
                                                initialName: item.rawName)
                    }
                }
            }
            .focused($focus, equals: pane)
            .accessibilityLabel("\(title) pane\(focus == pane ? ", active" : "")")
        }
        .padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(focus == pane ? Color.accentColor : Color.clear, lineWidth: 3))
        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PreviewPane: View {
    let path: Data?
    let worker: PreviewWorker
    let close: () -> Void
    @State private var details: PreviewDetails?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Preview").font(.headline)
                Spacer()
                Button("Close", action: close)
            }
            if loading {
                ProgressView("Loading preview…")
            } else if let error {
                Text("Preview unavailable: \(error)").textSelection(.enabled)
            } else if let details {
                Text(details.name).font(.headline).lineLimit(2).textSelection(.enabled)
                if let size = details.size, !details.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                if let modified = details.modified {
                    Text("Modified \(modified.formatted(date: .abbreviated, time: .shortened))")
                }
                if supportsPreview(details) {
                    QuickLookView(url: details.url)
                } else {
                    Text(details.isDirectory ? "Folder preview is unavailable." : "No preview is available for this file type.")
                    Spacer()
                }
            } else {
                Text("Select a file to preview.")
                Spacer()
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { load(path) }
        .onChange(of: path) { load($0) }
        .onDisappear { worker.cancel() }
    }

    private func load(_ path: Data?) {
        worker.cancel()
        details = nil
        error = nil
        guard let path else { loading = false; return }
        loading = true
        worker.submit(rawPath: path) { result in
            loading = false
            switch result {
            case .success(let value): details = value
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func supportsPreview(_ details: PreviewDetails) -> Bool {
        guard !details.isDirectory,
              let type = UTType(filenameExtension: details.url.pathExtension) else { return false }
        return type.conforms(to: .text) || type.conforms(to: .image) || type.conforms(to: .pdf) || type.conforms(to: .audiovisualContent)
    }
}

private struct QuickLookView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        QLPreviewView(frame: .zero, style: .normal)!
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {
        view.previewItem = url as NSURL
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
