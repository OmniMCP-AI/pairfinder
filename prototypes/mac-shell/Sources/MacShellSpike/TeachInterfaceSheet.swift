import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct SelectionStatusInput: Identifiable {
    static let previewLimit = 20

    let items: [ListingRow]
    let count: Int
    let id = UUID()

    var duration: SelectionDurationInput {
        let samples = items.prefix(SelectionVideoDuration.limit).map { item in
            let file = !item.directory && String(data: item.path, encoding: .utf8) != nil ? item.fileURL : nil
            return SelectionVideoDuration.Sample(name: item.name, file: file)
        }
        return SelectionDurationInput(samples: samples, count: count)
    }

    var fileSamples: [SelectionFileSize.Sample] {
        items.map { SelectionFileSize.Sample(name: $0.name, path: $0.path) }
    }
}

struct SelectionStatusReadouts: View {
    let labels: [SelectionFieldKind: String]
    let selection: SelectionStatusInput
    var showsSampleDetails = false

    var body: some View {
        if let label = labels[.videoDuration] {
            SelectionDurationReadout(label: label, selection: selection.duration, showsSampleDetails: showsSampleDetails)
        }
        if labels[.fileSize] != nil || labels[.fileCount] != nil {
            SelectionFileReadouts(sizeLabel: labels[.fileSize], countLabel: labels[.fileCount],
                                  samples: selection.fileSamples, showsSampleDetails: showsSampleDetails)
        }
    }
}

@MainActor
struct TeachInterfaceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var preferences: BrowserPreferences
    let selection: SelectionStatusInput

    private struct Draft {
        let kind: SelectionFieldKind
        var label: String

        var definition: SelectionFieldDefinition? { SelectionFieldDefinition(kind: kind, label: label) }
    }

    private struct ModelRequest: Identifiable {
        let prompt: String
        var id: String { prompt }
    }

    @State private var request = ""
    @State private var draft: Draft?
    @State private var unsupportedRequest = false
    @State private var modelRequest: ModelRequest?
    @State private var modelTask: Task<Void, Never>?
    @State private var generationError: String?
    @State private var importing = false
    @State private var exporting = false
    @State private var exportDocument: InterfaceFeatureDocument?
    @State private var fileError: String?

    private var description: String { request.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Teach Interface").font(.headline)
            Form {
                ForEach(SelectionFieldKind.allCases, id: \.self) { kind in
                    if let field = preferences.selectionField(kind) {
                        savedField(kind, field: field)
                    }
                }
                Section("Feature Request") {
                    TextField("Describe a field or paste a reference excerpt", text: $request, axis: .vertical)
                        .lineLimit(2...4)
                        .onChange(of: request) { _ in
                            draft = nil
                            clearGeneration()
                        }
                    Text("Try “Show the total size of selected files.”")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Generate Preview") {
                            clearGeneration()
                            if let kind = BrowserPreferences.suggestSelectionField(description) {
                                preview(kind)
                            } else {
                                draft = nil
                                unsupportedRequest = true
                            }
                        }
                        .disabled(description.isEmpty)
                        Button("Generate with Ollama…") { modelRequest = ModelRequest(prompt: description) }
                            .disabled(description.isEmpty || modelTask != nil)
                    }
                    HStack {
                        Menu("Choose a Field") {
                            ForEach(SelectionFieldKind.allCases, id: \.self) { kind in
                                Button(kind.title) { preview(kind) }
                            }
                        }
                        Button("Import Field…") {
                            clearGeneration()
                            fileError = nil
                            importing = true
                        }
                        Button("Export Request…") {
                            export(Data(description.utf8), as: .plainText)
                        }
                        .disabled(description.isEmpty)
                    }
                    if modelTask != nil {
                        HStack {
                            ProgressView("Waiting for Ollama…").controlSize(.small)
                            Button("Cancel", action: clearGeneration)
                        }
                    }
                    if unsupportedRequest {
                        Text("Teach supports status fields for total video duration, total selected file size, and selected file count. Export your request to share another feature idea.")
                            .foregroundStyle(.secondary)
                    }
                    if let generationError { Text(generationError).foregroundStyle(.red) }
                }
                if let draft {
                    let definition = draft.definition
                    Section("Preview") {
                        switch draft.kind {
                        case .videoDuration:
                            Text("This field totals video durations in the active pane using your video inspection preferences. It checks up to \(SelectionVideoDuration.limit) selected rows.")
                        case .fileSize, .fileCount:
                            Text(draft.kind == .fileSize
                                 ? "This field adds the logical sizes of selected regular files. Folders and links are skipped."
                                 : "This field counts selected regular files. Folders, links, and special files are skipped.")
                            if selection.count > selection.items.count {
                                Text("The preview shows \(selection.items.count) of \(selection.count) selected rows. The enabled field checks the full selection.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        TextField("Display name", text: Binding(get: { draft.label }, set: { self.draft?.label = $0 }))
                        if definition == nil {
                            Text("Enter a display name of up to \(SelectionFieldDefinition.maximumLabelLength) characters that fits in the 4 KB definition.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        SelectionStatusReadouts(labels: [draft.kind: draft.label], selection: selection, showsSampleDetails: true)
                        HStack {
                            Button("Discard Preview") { self.draft = nil }
                            Button("Export Preview…") {
                                guard let definition else { return }
                                exportField(definition)
                            }
                            .disabled(definition == nil)
                            Button(preferences.selectionField(draft.kind) == nil ? "Enable Field" : "Save Edit") {
                                guard let definition else { return }
                                preferences.applySelectionField(definition)
                                self.draft = nil
                                request = ""
                            }
                            .disabled(definition == nil)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            if let fileError { Text(fileError).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 650, height: 480)
        .onDisappear(perform: clearGeneration)
        .sheet(item: $modelRequest) { request in
            OllamaConsentSheet(title: "Send Feature Request to Ollama", prompt: request.prompt, sendTitle: "Generate Preview") { model in
                modelRequest = nil
                generate(request.prompt, model: model)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], onCompletion: importField)
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: exportDocument?.contentType ?? .plainText,
                      defaultFilename: exportDocument?.contentType == .json ? "PairFinder Status Field" : "PairFinder Feature Request") { result in
            if case .failure(let error) = result { fileError = error.localizedDescription }
        }
    }

    private func savedField(_ kind: SelectionFieldKind, field: BrowserPreferences.SelectionField) -> some View {
        Section(kind.title) {
            LabeledContent(field.label, value: field.isEnabled ? "Enabled" : "Disabled")
            HStack {
                Button("Edit and Preview…") { preview(kind) }
                Button(field.isEnabled ? "Disable" : "Enable") {
                    preferences.setSelectionFieldEnabled(kind, !field.isEnabled)
                }
                Button("Roll Back Edit") {
                    if draft?.kind == kind { draft = nil }
                    preferences.rollbackSelectionField(kind)
                }
                .disabled(!preferences.canRollBackSelectionField(kind))
                Button("Export Field…") {
                    guard let definition = SelectionFieldDefinition(kind: kind, label: field.label) else {
                        fileError = "Edit the status field's display name before exporting it."
                        return
                    }
                    exportField(definition)
                }
                Button("Remove", role: .destructive) {
                    if draft?.kind == kind { draft = nil }
                    preferences.removeSelectionField(kind)
                }
            }
        }
    }

    private func preview(_ kind: SelectionFieldKind) {
        clearGeneration()
        draft = Draft(kind: kind, label: preferences.selectionField(kind)?.label ?? kind.title)
    }

    private func generate(_ prompt: String, model: String) {
        clearGeneration()
        draft = nil
        modelTask = Task { @MainActor in
            do {
                let field = try await LocalQuestionModel.selectionField(description: prompt, model: model)
                guard !Task.isCancelled else { return }
                modelTask = nil
                preview(field)
            } catch {
                guard !Task.isCancelled else { return }
                modelTask = nil
                switch error {
                case LocalQuestionModel.Failure.unsupported:
                    unsupportedRequest = true
                case LocalQuestionModel.Failure.invalidInput:
                    generationError = "Use up to 1,024 bytes of text and the name of an installed local model."
                case LocalQuestionModel.Failure.invalidReply:
                    generationError = "Ollama did not return a valid status field. Choose a field to preview it directly."
                default:
                    generationError = error.localizedDescription
                }
            }
        }
    }

    private func clearGeneration() {
        modelTask?.cancel()
        modelTask = nil
        generationError = nil
        unsupportedRequest = false
    }

    private func importField(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadUnknown)
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: SelectionFieldDefinition.maximumFileSize + 1) ?? Data()
            let definition = try SelectionFieldDefinition(data: data)
            draft = Draft(kind: definition.kind, label: definition.label)
            unsupportedRequest = false
        } catch {
            fileError = error.localizedDescription
        }
    }

    private func exportField(_ definition: SelectionFieldDefinition) {
        export(definition.encoded(), as: .json)
    }

    private func export(_ data: Data, as contentType: UTType) {
        fileError = nil
        exportDocument = InterfaceFeatureDocument(data: data, contentType: contentType)
        exporting = true
    }
}

private struct InterfaceFeatureDocument: FileDocument {
    static let readableContentTypes = [UTType.plainText, .json]
    let data: Data
    let contentType: UTType

    init(data: Data, contentType: UTType) {
        self.data = data
        self.contentType = contentType
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(data: data, contentType: configuration.contentType)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
