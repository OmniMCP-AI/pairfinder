import AppKit
import SwiftUI
import PaneNavigation

private struct Item: Identifiable, Hashable {
    let path: String
    let directory: Bool
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

private final class PaneModel: ObservableObject {
    @Published var navigation: PaneNavigation
    @Published var items: [Item] = []
    @Published var selection: String?
    @Published var error: String?
    @Published var loading = false
    private var generation = 0

    init(path: String) { navigation = PaneNavigation(path: path); reload() }
    func open(_ path: String) { navigation.open(path); reload() }
    func back() { guard navigation.canGoBack else { return }; navigation.back(); reload() }
    func forward() { guard navigation.canGoForward else { return }; navigation.forward(); reload() }
    func up() { open(URL(fileURLWithPath: navigation.path).deletingLastPathComponent().path) }
    func activate() {
        guard let item = items.first(where: { $0.path == selection }) else { return }
        if item.directory { open(item.path) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: item.path)) }
    }

    func reload() {
        generation += 1
        let request = generation
        let path = navigation.path
        loading = true
        error = nil
        items = []
        selection = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.list(path)
            DispatchQueue.main.async {
                guard let self, self.generation == request else { return }
                self.loading = false
                switch result {
                case .success(let items): self.items = items
                case .failure(let error): self.error = error.localizedDescription
                }
            }
        }
    }

    private static func list(_ path: String) -> Result<[Item], Error> {
        do {
            let executable = ProcessInfo.processInfo.environment["PAIRFINDER_LIST"]
                ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent("target/debug/pairfinder-list").path
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = [path]
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let errorData = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                throw NSError(domain: "PairFinder", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message?.isEmpty == false ? message! : "Unable to read this location."])
            }
            return .success(data.split(separator: 0).compactMap { record in
                guard let kind = record.first, let path = String(data: Data(record.dropFirst()), encoding: .utf8) else { return nil }
                return Item(path: path, directory: kind == 100)
            })
        } catch { return .failure(error) }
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

    var body: some View {
        HSplitView {
            pane("Left", model: left, pane: .left)
            pane("Right", model: right, pane: .right)
        }
        .onAppear {
            focus = .left
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard !(NSApp.keyWindow?.firstResponder is NSTextView), let active = focus else { return event }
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
        .onDisappear { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; keyMonitor = nil }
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
            PathField(path: model.navigation.path, onOpen: model.open).padding(.horizontal, 8)
            if model.loading { ProgressView("Loading…").padding(8) }
            if let error = model.error { Text(error).foregroundColor(.red).textSelection(.enabled).padding(8) }
            List(model.items, selection: Binding(get: { model.selection }, set: { model.selection = $0; focus = pane })) { item in
                HStack {
                    Image(systemName: item.directory ? "folder" : "doc")
                    Text(item.name)
                }
                .tag(item.path)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.selection = item.path; model.activate() }
            }
            .focused($focus, equals: pane)
            .accessibilityLabel("\(title) pane\(focus == pane ? ", active" : "")")
        }
        .padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(focus == pane ? Color.accentColor : Color.clear, lineWidth: 3))
        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PathField: View {
    let path: String
    let onOpen: (String) -> Void
    @State private var text = ""
    var body: some View {
        TextField("Path", text: $text, onCommit: { onOpen((text as NSString).expandingTildeInPath) })
            .accessibilityLabel("Location path")
            .onAppear { text = path }
            .onChange(of: path) { text = $0 }
    }
}
