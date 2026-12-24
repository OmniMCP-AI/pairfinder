import PaneNavigation
import SwiftUI

struct FolderQuestionRequest: Identifiable {
    let id = UUID()
    let root: Data
    let selection: Data?
    let pane: PreviewPaneFocus.Pane
    let generation: Int
}

struct FolderQuestionSheet: View {
    let request: FolderQuestionRequest
    let isFolderCurrent: () -> Bool
    let onFileChange: () -> Void
    let revealFolder: (Data) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var cleaningWorker = ListingWorker()
    @State private var cleaning: SpringCleaningRequest?
    @State private var prompt = ""
    @State private var useTextSources = false
    @State private var searching = false
    @State private var error: String?
    @State private var result: SearchResult?
    @State private var file: Evidence?
    @State private var dateFilter: DateInterval?
    @State private var selected: [UInt8]?
    @State private var modelQuestion: String?
    @State private var modelConsent = false
    @State private var modelTask: Task<Void, Never>?
    @State private var requestID = UUID()

    private struct Evidence: Decodable, Identifiable {
        let path: [UInt8]
        let logicalBytes: UInt64
        let allocatedBytes: UInt64
        let modified: TimeInterval
        var id: [UInt8] { path }
    }

    private struct SearchResult: Decodable {
        let files: [Evidence]
        let visited: Int
        let unavailable: Int
        let skipped: Int
        let limited: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask PairFinder").font(.headline)
            Text(questionPathLabel(request.root)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Picker("Question mode", selection: $useTextSources) {
                Text("Files and Actions").tag(false)
                Text("Folder Text").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if useTextSources {
                FolderSourceQuestionView(root: request.root, isFolderCurrent: isFolderCurrent,
                                         executable: queryExecutable) { dismiss() }
            } else {
                fileQuestionControls
            }
        }
        .padding(16)
        .frame(width: 610, height: useTextSources ? 480 : 420)
        .onChange(of: useTextSources) { _ in reset() }
        .onChange(of: prompt) { _ in reset() }
        .onDisappear { reset(); cleaningWorker.cancel() }
        .sheet(isPresented: $modelConsent, onDismiss: { modelQuestion = nil }) {
            if let question = modelQuestion {
                OllamaConsentSheet(title: "Send Question to Ollama", prompt: question, sendTitle: "Send Question") { model in
                    modelConsent = false
                    askModel(question, model: model)
                }
            }
        }
        .sheet(item: $cleaning) { request in
            SpringCleaningSheet(request: request, worker: cleaningWorker, onChange: onFileChange)
        }
    }

    @ViewBuilder
    private var fileQuestionControls: some View {
        Text("Ask uses local filenames and file properties.").foregroundStyle(.secondary)
        HStack {
            TextField("Find last month’s invoices", text: $prompt)
                .accessibilityLabel("Question about this folder")
                .onSubmit(run)
            Button("Ask", action: run).disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || searching)
            Button("Ask with Ollama…") {
                modelQuestion = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                modelConsent = true
            }
            .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || searching)
        }
        if let error { Text(error).textSelection(.enabled) }
        if searching { ProgressView(modelTask == nil ? "Checking local files…" : "Waiting for Ollama…") }
        if let result {
            Text("Checked \(result.visited) entries · \(result.skipped) skipped · \(result.unavailable) unavailable")
                .foregroundStyle(.secondary)
            if result.limited { Text("Search limit reached. Results are partial.") }
            if let range = dateFilter {
                Text("Matched filenames containing invoice and modification dates from \(range.start.formatted(.dateTime.month().day().year())) up to \(range.end.formatted(.dateTime.month().day().year())).")
                    .foregroundStyle(.secondary)
            }
            if result.files.isEmpty {
                Text("No matches in the locations checked.")
            } else {
                List(result.files, selection: $selected) { file in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(questionPathLabel(Data(file.path))).lineLimit(1).truncationMode(.middle)
                        Text(date(file)).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(file.id)
                }
            }
        }
        if let file {
            VStack(alignment: .leading, spacing: 4) {
                Text(questionPathLabel(Data(file.path))).font(.headline).textSelection(.enabled)
                Text("\(size(file.logicalBytes)) file size · \(size(file.allocatedBytes)) allocated")
                Text("Modified \(date(file))")
                Text("Allocated space comes from the filesystem’s block count. Compression, sparse files and shared blocks can affect space accounting.")
                    .foregroundStyle(.secondary)
            }
        }
        Spacer(minLength: 0)
        HStack {
            Spacer()
            if let selected {
                Button("Show Containing Folder") {
                    let parts = selected.split(separator: 47, omittingEmptySubsequences: false)
                    guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && !$0.contains(0) && $0 != [46] && $0 != [46, 46] }) else {
                        error = "The result has an invalid relative path."
                        return
                    }
                    let parent = selected.lastIndex(of: 47).map { Data(selected.prefix(upTo: $0)) } ?? Data()
                    if revealFolder(parent) { dismiss() }
                    else { error = "That pane has moved. Ask again in the folder you want to browse." }
                }
            }
            Button(searching ? "Cancel Search" : "Close") {
                if searching { reset() } else { dismiss() }
            }
            .keyboardShortcut(.cancelAction)
        }
    }

    private var queryExecutable: String {
        AdapterLocator.executable("pairfinder-query", override: "PAIRFINDER_QUERY")
    }

    private func run() {
        guard !searching else { return }
        reset()
        guard let question = FolderQuestion(text: prompt) else {
            error = "Try “Find last month’s invoices”, “Find files named report”, “Explain this file”, or “Organize this folder”."
            return
        }
        run(question)
    }

    private func askModel(_ question: String, model: String) {
        reset()
        let id = requestID
        searching = true
        modelTask = Task { @MainActor in
            do {
                let intent = try await LocalQuestionModel.interpret(question: question, model: model)
                guard id == requestID, !Task.isCancelled else { return }
                modelTask = nil
                searching = false
                run(intent)
            } catch let failure {
                guard id == requestID, !Task.isCancelled else { return }
                modelTask = nil
                searching = false
                error = failure.localizedDescription
            }
        }
    }

    private func run(_ question: FolderQuestion) {
        if question == .organize {
            cleaning = SpringCleaningRequest(root: request.root)
            return
        }
        guard let arguments = question.arguments(root: request.root, selectedName: request.selection) else {
            error = "Select one file in the pane before asking about it."
            return
        }
        let explaining = question == .explainSelection
        if case .invoices(let interval) = question { dateFilter = interval }
        searching = true
        worker.submit(executable: queryExecutable, arguments: arguments) { response in
            searching = false
            do {
                let data = try response.get()
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                if explaining { file = try decoder.decode(Evidence.self, from: data) }
                else { result = try decoder.decode(SearchResult.self, from: data) }
            } catch let failure { error = failure.localizedDescription }
        }
    }

    private func reset() {
        requestID = UUID()
        modelTask?.cancel()
        modelTask = nil
        worker.cancel()
        searching = false
        error = nil
        result = nil
        file = nil
        dateFilter = nil
        selected = nil
    }

    private func date(_ file: Evidence) -> String { Date(timeIntervalSince1970: file.modified).formatted() }
    private func size(_ bytes: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file) }
}

struct OllamaConsentSheet: View {
    let title: String
    let prompt: String
    let sendTitle: String
    let send: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("PairFinder.localQuestionModel") private var model = ""
    @State private var localOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text("PairFinder sends the text below and classification instructions to 127.0.0.1:11434. Ollama’s settings control where the model runs.")
            ScrollView {
                Text(verbatim: prompt)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 90)
            TextField("Installed model name", text: $model)
            Toggle("Ollama is running in local-only mode", isOn: $localOnly)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(sendTitle) { send(model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!localOnly || model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 430)
    }
}

func questionPathLabel(_ bytes: Data) -> String {
    if let text = String(data: bytes, encoding: .utf8),
       !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) { return text }
    return "0x" + bytes.map { String(format: "%02x", $0) }.joined()
}
