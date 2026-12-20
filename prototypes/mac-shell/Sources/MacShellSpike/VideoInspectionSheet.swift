import AppKit
import PaneNavigation
import SwiftUI

struct VideoInspectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("videoInspector") private var preferredTool = ""
    @AppStorage("videoInspectorUnixOnly") private var unixOnly = false
    @AppStorage("videoInspectorOfflineOnly") private var offlineOnly = true
    @State private var lastSelection: LocalVideoInspector.Selection?
    @State private var confirmsInstallation = false
    @State private var request: LocalVideoInspector.Command?
    @State private var attempted: LocalVideoInspector.Command?
    @State private var details: LocalVideoInspector.Details?
    @State private var failure: String?

    let file: URL
    private let inspector = LocalVideoInspector()

    var body: some View {
        let selection = lastSelection ?? resolve()
        let commands = [selection.command].compactMap { $0 } + selection.alternatives
        VStack(alignment: .leading, spacing: 12) {
            Text("Video Details").font(.headline)
            Text(file.lastPathComponent).textSelection(.enabled)
            Form {
                Picker("Preferred tool", selection: $preferredTool) {
                    Text("Automatic").tag("")
                    ForEach(LocalVideoInspector.Tool.allCases) { tool in
                        Text(tool.name).tag(tool.rawValue)
                    }
                }
                Toggle("Unix tools only", isOn: $unixOnly)
                    .help("Allow ffprobe and exclude the macOS Spotlight index.")
                Toggle("Offline only", isOn: $offlineOnly)
                    .help("Keep inspection local and prevent opening online installation options.")
            }
            .disabled(request != nil)

            if let attempted, attempted != selection.command {
                Text("\(attempted.tool.name) was selected for this inspection.")
            } else {
                Text(selection.explanation)
            }
            Text("Reads local metadata offline.").foregroundStyle(.secondary)
            if let command = attempted ?? selection.command {
                Text(command.path)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            if !commands.isEmpty {
                DisclosureGroup("Command Details") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(commands, id: \.tool) { command in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(command.tool.name)
                                Text(command.executablePath)
                                Text(command.arguments(for: file).debugDescription)
                            }
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 4)
                }
            }
            if request != nil {
                ProgressView("Inspecting…").controlSize(.small)
            } else if let details {
                LabeledContent("Duration", value: details.duration.formatted(.number.precision(.fractionLength(0...3))) + " s")
                LabeledContent("Resolution", value: "\(details.width) × \(details.height)")
            } else if let failure {
                Text(failure).foregroundStyle(.red).textSelection(.enabled)
            }

            switch selection.installation {
            case .blockedOffline:
                Text("ffprobe is unavailable. Turn off Offline only to open installation options.")
                    .foregroundStyle(.secondary)
            case .available:
                Button("Get ffprobe…") { confirmsInstallation = true }
                    .disabled(request != nil)
            case nil:
                EmptyView()
            }

            HStack {
                ForEach(selection.alternatives, id: \.tool) { alternative in
                    Button("Use \(alternative.tool.name)") { start(alternative) }
                        .disabled(request != nil)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if let command = selection.command {
                    Button("Inspect") { start(command) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(request != nil)
                }
            }
        }
        .padding()
        .frame(width: 480)
        .onChange(of: preferredTool) { _ in refreshPreferences() }
        .onChange(of: unixOnly) { _ in refreshPreferences() }
        .onChange(of: offlineOnly) { _ in refreshPreferences() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            lastSelection = resolve()
        }
        .alert("Open ffprobe installation options?", isPresented: $confirmsInstallation) {
            Button("Cancel", role: .cancel) {}
            Button("Open FFmpeg Website") {
                guard let guide = resolve().installation?.guide(confirmed: true) else { return }
                openURL(guide) { accepted in
                    if !accepted { failure = "Could not open the FFmpeg website." }
                }
            }
        } message: {
            Text("Your browser will open the FFmpeg download page. Choose how to install ffprobe there.")
        }
        .task(id: request?.path) {
            guard let request else { return }
            let task = Task.detached(priority: .userInitiated) { [file, inspector] in
                try inspector.inspect(file, using: request)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                if !Task.isCancelled { details = result }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
            if !Task.isCancelled {
                lastSelection = resolve()
                self.request = nil
            }
        }
    }

    private func resolve() -> LocalVideoInspector.Selection {
        inspector.resolve(preferred: LocalVideoInspector.Tool(rawValue: preferredTool),
                          unixOnly: unixOnly, offlineOnly: offlineOnly)
    }

    private func refreshPreferences() {
        lastSelection = resolve()
        if request == nil { clearResult() }
    }

    private func start(_ command: LocalVideoInspector.Command) {
        clearResult()
        attempted = command
        request = command
    }

    private func clearResult() {
        attempted = nil
        details = nil
        failure = nil
    }
}
