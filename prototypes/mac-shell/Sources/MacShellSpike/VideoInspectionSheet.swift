import PaneNavigation
import SwiftUI

struct VideoInspectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("videoInspector") private var preferredTool = ""
    @AppStorage("videoInspectorUnixOnly") private var unixOnly = false
    @State private var request: LocalVideoInspector.Command?
    @State private var attempted: LocalVideoInspector.Command?
    @State private var details: LocalVideoInspector.Details?
    @State private var failure: String?

    let file: URL
    private let inspector = LocalVideoInspector()

    var body: some View {
        let selection = inspector.resolve(preferred: LocalVideoInspector.Tool(rawValue: preferredTool), unixOnly: unixOnly)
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
            if request != nil {
                ProgressView("Inspecting…").controlSize(.small)
            } else if let details {
                LabeledContent("Duration", value: details.duration.formatted(.number.precision(.fractionLength(0...3))) + " s")
                LabeledContent("Resolution", value: "\(details.width) × \(details.height)")
            } else if let failure {
                Text(failure).foregroundStyle(.red).textSelection(.enabled)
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
        .onChange(of: preferredTool) { _ in
            if request == nil { clearResult() }
        }
        .onChange(of: unixOnly) { _ in
            if request == nil { clearResult() }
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
            if !Task.isCancelled { self.request = nil }
        }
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
