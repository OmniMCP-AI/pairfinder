import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct SelectionDurationInput: Hashable, Identifiable, Sendable {
    let samples: [SelectionVideoDuration.Sample]
    let count: Int

    var id: Self { self }
}

struct SelectionDurationReadout: View {
    let label: String
    let selection: SelectionDurationInput
    var showsSampleDetails = false

    @AppStorage("videoInspector") private var preferredTool = ""
    @AppStorage("videoInspectorUnixOnly") private var unixOnly = false
    @AppStorage("videoInspectorOfflineOnly") private var offlineOnly = true
    @State private var result: (Request, SelectionVideoDuration.Report)?

    private struct Request: Hashable {
        let selection: SelectionDurationInput
        let preferred: LocalVideoInspector.Tool?
        let unixOnly: Bool
        let offlineOnly: Bool
    }

    var body: some View {
        let request = Request(selection: selection, preferred: LocalVideoInspector.Tool(rawValue: preferredTool),
                              unixOnly: unixOnly, offlineOnly: offlineOnly)
        let report = result.flatMap { $0.0 == request ? $0.1 : nil }
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(label, value: summary(report))
            if let report, showsSampleDetails {
                Text(report.tool.explanation)
                    .foregroundStyle(.secondary)
                if selection.count > 0 {
                    ForEach(Array(report.entries.enumerated()), id: \.offset) { _, entry in
                        LabeledContent(entry.name, value: description(entry.result))
                    }
                }
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            result = nil
            guard showsSampleDetails || selection.count > 0 else { return }
            do {
                if !showsSampleDetails { try await Task.sleep(for: .milliseconds(200)) }
                let work = Task.detached(priority: .userInitiated) {
                    try SelectionVideoDuration.inspect(request.selection.samples, preferred: request.preferred,
                                                       unixOnly: request.unixOnly, offlineOnly: request.offlineOnly)
                }
                let report = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                if !Task.isCancelled { result = (request, report) }
            } catch {
                // Cancelling the selection also cancels its inspection process.
            }
        }
    }

    private func summary(_ report: SelectionVideoDuration.Report?) -> String {
        guard selection.count > 0 else { return "Select files to measure duration." }
        guard let report else { return "Checking selected files…" }
        var parts: [String] = []
        if let total = report.total {
            parts.append(duration(total))
            parts.append("\(report.measuredCount) of \(selection.count) measured")
        } else if report.tool.command == nil {
            parts.append(report.tool.explanation)
        } else {
            parts.append("No duration available")
        }
        if report.unsupportedCount > 0 { parts.append("\(report.unsupportedCount) unsupported") }
        if report.unavailableCount > 0 { parts.append("\(report.unavailableCount) unavailable") }
        let omitted = selection.count - report.entries.count
        if omitted > 0 { parts.append("\(omitted) unchecked") }
        return parts.joined(separator: " · ")
    }

    private func description(_ result: SelectionVideoDuration.Result) -> String {
        switch result {
        case .duration(let seconds): return duration(seconds)
        case .unsupported: return "Requires a downloaded local MP4, M4V, or MOV file."
        case .unavailable(let reason): return reason
        }
    }

    private func duration(_ seconds: Double) -> String {
        seconds.formatted(.number.precision(.fractionLength(0...3))) + " s"
    }
}

@MainActor
struct TeachInterfaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var preferences: BrowserPreferences
    let selection: SelectionDurationInput

    @State private var request = ""
    @State private var draftLabel: String?
    @State private var unsupportedRequest = false
    @State private var exporting = false
    @State private var exportError: String?

    private var description: String { request.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Teach Interface").font(.headline)
            Form {
                if let field = preferences.selectionDurationField {
                    Section("Saved Status Field") {
                        LabeledContent(field.label, value: field.isEnabled ? "Enabled" : "Disabled")
                        HStack {
                            Button("Edit and Preview…") { draftLabel = field.label }
                            Button(field.isEnabled ? "Disable" : "Enable") {
                                preferences.setSelectionDurationEnabled(!field.isEnabled)
                            }
                            Button("Roll Back Edit") {
                                draftLabel = nil
                                preferences.rollbackSelectionDuration()
                            }
                            .disabled(!preferences.canRollBackSelectionDuration)
                            Button("Remove", role: .destructive) {
                                draftLabel = nil
                                preferences.removeSelectionDuration()
                            }
                        }
                    }
                }
                Section("Feature Request") {
                    TextField("Describe a field or paste a reference excerpt", text: $request, axis: .vertical)
                        .lineLimit(2...4)
                        .onChange(of: request) { _ in
                            draftLabel = nil
                            unsupportedRequest = false
                        }
                    Text("Try “Show the total duration of selected videos.”")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Generate Preview") {
                            draftLabel = BrowserPreferences.suggestSelectionDuration(description)
                            unsupportedRequest = draftLabel == nil
                            if draftLabel != nil, let field = preferences.selectionDurationField { draftLabel = field.label }
                        }
                        .disabled(description.isEmpty)
                        Button("Export Request…") { exporting = true }
                            .disabled(description.isEmpty)
                    }
                    if unsupportedRequest {
                        Text("This version can add a status field that totals video duration. Export your request to share another feature idea.")
                            .foregroundStyle(.secondary)
                    }
                    if let exportError { Text(exportError).foregroundStyle(.red) }
                }
                if let draftLabel {
                    let label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    Section("Preview") {
                        Text("This status field totals video durations in the active pane. It reads local metadata with your existing video inspection preferences.")
                        TextField("Display name", text: Binding(get: { draftLabel }, set: { self.draftLabel = $0 }))
                        SelectionDurationReadout(label: draftLabel, selection: selection, showsSampleDetails: true)
                        Text("Select up to \(SelectionVideoDuration.limit) files in the active pane to test a mix of supported and unsupported files.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Discard Preview") { self.draftLabel = nil }
                            Button(preferences.selectionDurationField == nil ? "Enable Field" : "Save Edit") {
                                preferences.applySelectionDuration(draftLabel)
                                self.draftLabel = nil
                                request = ""
                            }
                            .disabled(label.isEmpty || label.count > BrowserPreferences.SelectionDurationField.maximumLabelLength)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 650, height: 480)
        .fileExporter(isPresented: $exporting, document: InterfaceFeatureRequest(text: description),
                      contentType: .plainText, defaultFilename: "PairFinder Feature Request") { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
            else { exportError = nil }
        }
    }
}

private struct InterfaceFeatureRequest: FileDocument {
    static let readableContentTypes = [UTType.plainText]
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8)
        else { throw CocoaError(.fileReadCorruptFile) }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
