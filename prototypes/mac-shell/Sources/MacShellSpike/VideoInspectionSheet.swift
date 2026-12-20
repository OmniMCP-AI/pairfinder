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
    @State private var installationReview: LocalVideoInspector.Installation?
    @State private var openingTerminal = false
    @State private var installationStatus: String?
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
            case .available, .homebrew:
                Button("Get ffprobe…") {
                    installationReview = resolve().installation
                    confirmsInstallation = installationReview != nil && installationReview != .blockedOffline
                }
                .disabled(request != nil || openingTerminal)
            case nil:
                EmptyView()
            }
            if let installationStatus {
                Text(installationStatus).foregroundStyle(.secondary)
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
        .alert("Get ffprobe?", isPresented: $confirmsInstallation, presenting: installationReview) { review in
            Button("Cancel", role: .cancel) {}
            if case .homebrew(let homebrew) = review {
                Button("Install in Terminal") { install(homebrew) }
            }
            Button("Open FFmpeg Website") {
                guard let guide = resolve().installation?.guide(confirmed: true) else { return }
                openURL(guide) { accepted in
                    if !accepted { failure = "Could not open the FFmpeg website." }
                }
            }
        } message: { review in
            if case .homebrew(let homebrew) = review {
                Text("Homebrew will run in Terminal and may download or update packages.\n\n\(homebrew.path) install ffmpeg")
            } else {
                Text("Your browser will open the FFmpeg download page. Choose how to install ffprobe there.")
            }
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

    private func install(_ review: LocalVideoInspector.HomebrewReview) {
        guard !openingTerminal else { return }
        guard let arguments = inspector.approvedHomebrewArguments(
            reviewing: review, confirmed: true, offlineOnly: offlineOnly
        ) else {
            lastSelection = resolve()
            installationStatus = "Installation options changed. Review them again."
            return
        }
        openingTerminal = true
        installationStatus = nil
        Task {
            defer { openingTerminal = false }
            do {
                try await ContextualTerminal.open(approvedCommand: arguments)
                installationStatus = "Follow installation in Terminal. Return here to check for ffprobe."
            } catch {
                installationStatus = error.localizedDescription
            }
        }
    }

    private func resolve() -> LocalVideoInspector.Selection {
        inspector.resolve(preferred: LocalVideoInspector.Tool(rawValue: preferredTool),
                          unixOnly: unixOnly, offlineOnly: offlineOnly)
    }

    private func refreshPreferences() {
        lastSelection = resolve()
        installationStatus = nil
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
