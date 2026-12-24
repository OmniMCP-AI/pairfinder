import AppKit
import CryptoKit
import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct WikiTopicCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Wiki Topic…") { openWindow(id: "wiki-topic") }
        }
    }
}

struct WikiTopicView: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var schedule: ScheduledReviewsModel

    private enum Workflow: String, CaseIterable {
        case new = "New Topic"
        case revision = "Refresh Topic"
        case saved = "Saved Sources"
    }

    private struct Inputs: Equatable {
        var workflow = Workflow.new
        var topic = ""
        var sources: [URL] = []
        var vault: URL?
        var priorNote: URL?
        var filename = ""

        var noteName: String {
            filename.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var refreshTarget: WikiRefreshTarget? {
            guard let vault, let priorNote else { return nil }
            return WikiRefreshTarget(vault: vault, note: priorNote)
        }

        var hasTopic: Bool {
            !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        var canPreviewEditableNote: Bool {
            workflow != .saved && hasTopic && !sources.isEmpty && vault != nil &&
                (workflow == .new || refreshTarget != nil) &&
                !noteName.hasPrefix(".") && !noteName.contains("/") &&
                !noteName.contains(":") && noteName.hasSuffix(".md") && noteName.count > 3 &&
                !noteName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }

        func arguments(vault: URL, expectedPreview: String?) -> [Data] {
            var arguments = expectedPreview.map { ["--expect-preview", $0].map { Data($0.utf8) } } ?? []
            if workflow == .revision, let refreshTarget {
                arguments += refreshTarget.arguments(command: "refresh")
                if expectedPreview != nil {
                    arguments += [Data("--save-as".utf8), Data(noteName.utf8)]
                }
            } else if expectedPreview != nil {
                arguments += [Data("publish".utf8), wikiFilePath(vault), Data(noteName.utf8)]
            } else {
                arguments.append(Data("preview".utf8))
            }
            arguments.append(Data(topic.utf8))
            arguments += sources.map(wikiFilePath)
            return arguments
        }
    }

    private enum Activity {
        case reviewingScope, previewing, saving
    }

    @State private var inputs = Inputs()
    @State private var worker = ListingWorker()
    @State private var activity: Activity?
    @State private var review: (inputs: Inputs, text: String, digest: String?)?
    @State private var savedScope: WikiSavedSourceScope?
    @State private var error: String?
    @State private var savedNote: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            form
                .disabled(activity != nil)
            Divider()
            evidence
            if let error {
                Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let savedNote {
                Label {
                    Text(verbatim: "Created \(savedNote.path)").textSelection(.enabled)
                } icon: {
                    Image(systemName: "checkmark.circle").foregroundStyle(.green)
                }
            }
            HStack {
                if let activity {
                    switch activity {
                    case .reviewingScope:
                        ProgressView("Reading saved paths…").controlSize(.small)
                    case .previewing:
                        ProgressView("Preparing preview…").controlSize(.small)
                    case .saving:
                        ProgressView("Saving note…").controlSize(.small)
                    }
                    if activity != .saving {
                        Button("Cancel") { cancelRead() }
                    }
                }
                Spacer()
                if let savedNote {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([savedNote])
                    }
                }
                if inputs.workflow == .saved {
                    Button("Preview Saved Sources") { previewSavedSources() }
                        .disabled(currentScope == nil || !inputs.hasTopic || activity != nil)
                } else {
                    Button("Preview") { runEditableNote() }
                        .disabled(!inputs.canPreviewEditableNote || activity != nil)
                    Button(inputs.workflow == .revision ? "Save Revision" : "Publish Note") {
                        guard let review, review.inputs == inputs, let digest = review.digest else { return }
                        runEditableNote(expectedPreview: digest)
                    }
                    .disabled(review?.inputs != inputs || activity != nil)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 610, minHeight: 535)
        .onChange(of: inputs) { _ in
            if currentScope == nil { savedScope = nil }
            review = nil
            error = nil
            savedNote = nil
        }
        .onDisappear {
            cancelRead()
            savedScope = nil
            review = nil
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Workflow", selection: $inputs.workflow) {
                ForEach(Workflow.allCases, id: \.self) { workflow in
                    Text(workflow.rawValue).tag(workflow)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            TextField("Topic title", text: $inputs.topic)
            if inputs.workflow != .saved {
                sourcePicker
            }
            HStack {
                Button("Choose Vault…", action: chooseVault)
                pathLabel(inputs.vault, empty: "Select a vault folder separate from the source files.")
            }
            if inputs.workflow != .new {
                HStack {
                    Button("Choose Starting Note…", action: choosePriorNote)
                        .disabled(inputs.vault == nil)
                    pathLabel(inputs.priorNote, empty: "Select a Markdown note in the vault’s root folder.")
                }
            }
            if inputs.workflow == .saved {
                Button("Review Saved Paths", action: reviewSavedPaths)
                    .disabled(inputs.refreshTarget == nil)
                if let currentScope {
                    ScrollView { reportText(currentScope.report) }
                        .padding(10)
                        .frame(height: 110)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    if schedule.wikiReview.scope == nil {
                        Button("Schedule Hourly Check") {
                            schedule.authorizeWiki(currentScope, topic: inputs.topic)
                        }
                        .disabled(!inputs.hasTopic)
                        Text("Check these sources for changes hourly while PairFinder is open.")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Manage Scheduled Reviews…") { openWindow(id: "scheduled-reviews") }
                    }
                }
                Text("Review the recorded paths before previewing. Read-only previews skip missing files and symbolic links. Use Refresh Topic to save a revision.")
                    .foregroundStyle(.secondary)
            } else {
                TextField(inputs.workflow == .revision ? "New revision filename" : "New note filename",
                          text: $inputs.filename,
                          prompt: Text(inputs.workflow == .revision ? "Topic revised.md" : "Topic.md"))
            }
        }
    }

    private var sourcePicker: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Button("Choose Sources…", action: chooseSources)
                Text(inputs.sources.isEmpty ? "Select up to 32 Markdown or plain-text files." :
                    "\(inputs.sources.count) selected")
                    .foregroundStyle(.secondary)
            }
            if !inputs.sources.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(inputs.sources, id: \.self) { source in
                            pathLabel(source, empty: "")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(72, CGFloat(inputs.sources.count * 18)))
            }
        }
    }

    private var evidence: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(inputs.workflow == .new ? "Markdown Preview" : "Source Changes and Diff")
                .font(.headline)
            ScrollView {
                if let review {
                    let text = review.inputs.workflow == .revision
                        ? review.text.replacingOccurrences(
                            of: #"\nSource version fingerprint: [0-9a-f]{64}\n\z"#,
                            with: "",
                            options: .regularExpression
                        )
                        : review.text
                    reportText(text)
                } else {
                    Text(inputs.workflow == .saved ? "Preview against the reviewed paths to see changes." :
                        "Preview the evidence before saving a new note.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .frame(minHeight: 160)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private var currentScope: WikiSavedSourceScope? {
        guard inputs.workflow == .saved, savedScope?.target == inputs.refreshTarget else { return nil }
        return savedScope
    }

    private func reportText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pathLabel(_ url: URL?, empty: String) -> some View {
        Text(verbatim: url?.path ?? empty)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(url?.path ?? empty)
    }

    private func chooseSources() {
        let panel = NSOpenPanel()
        panel.title = "Choose Wiki Sources"
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        let extensions = ["md", "markdown", "txt"]
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK else { return }
        guard (1...32).contains(panel.urls.count) else {
            error = "Choose between 1 and 32 source files."
            return
        }
        guard panel.urls.allSatisfy({ extensions.contains($0.pathExtension.lowercased()) }) else {
            error = "Choose source files ending in .md, .markdown or .txt."
            return
        }
        inputs.sources = panel.urls
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.title = "Choose the Obsidian Vault"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = inputs.vault
        guard panel.runModal() == .OK, let selection = panel.url else { return }
        guard let vault = resolvedWikiVault(selection) else {
            error = "PairFinder could not resolve the selected vault path."
            return
        }
        if inputs.vault != vault {
            inputs.vault = vault
            inputs.priorNote = nil
        }
    }

    private func choosePriorNote() {
        guard let vault = inputs.vault else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a Starting Wiki Note"
        panel.directoryURL = vault
        panel.resolvesAliases = false
        panel.allowedContentTypes = [UTType(filenameExtension: "md")].compactMap { $0 }
        guard panel.runModal() == .OK, let note = panel.url else { return }
        guard note.deletingLastPathComponent().resolvingSymlinksInPath().path == vault.resolvingSymlinksInPath().path,
              note.pathExtension == "md", !note.lastPathComponent.hasPrefix(".") else {
            error = "Choose a .md note in the selected vault’s root folder."
            return
        }
        inputs.priorNote = note
    }

    private func reviewSavedPaths() {
        guard activity == nil, inputs.workflow == .saved, let target = inputs.refreshTarget else { return }
        savedScope = nil
        run(.reviewingScope, arguments: target.scopeArguments) { data in
            guard let scope = WikiSavedSourceScope(target: target, data: data) else {
                error = "PairFinder returned an unreadable list of saved paths."
                return
            }
            savedScope = scope
        }
    }

    private func previewSavedSources() {
        guard activity == nil, inputs.hasTopic, let currentScope else { return }
        let inputs = inputs
        run(.previewing, arguments: currentScope.previewArguments(topic: inputs.topic)) { data in
            recordPreview(data, inputs: inputs)
        }
    }

    private func runEditableNote(expectedPreview: String? = nil) {
        guard activity == nil, inputs.canPreviewEditableNote, let vault = inputs.vault else { return }
        let inputs = inputs
        let saving = expectedPreview != nil
        run(saving ? .saving : .previewing,
            arguments: inputs.arguments(vault: vault, expectedPreview: expectedPreview)) { data in
            if saving {
                savedNote = vault.appendingPathComponent(inputs.noteName)
            } else {
                recordPreview(data, inputs: inputs)
            }
        }
    }

    private func recordPreview(_ data: Data, inputs: Inputs) {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            error = "PairFinder returned an unreadable preview."
            return
        }
        let digest = inputs.workflow == .saved ? nil : SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        review = (inputs, text, digest)
    }

    private func run(_ nextActivity: Activity, arguments: [Data], completion: @escaping (Data) -> Void) {
        activity = nextActivity
        review = nil
        error = nil
        savedNote = nil
        worker.submit(executable: AdapterLocator.executable("pairfinder-wiki"),
                      arguments: arguments) { result in
            activity = nil
            switch result {
            case .success(let data):
                completion(data)
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }

    private func cancelRead() {
        guard let activity, activity != .saving else { return }
        worker.cancel()
        self.activity = nil
    }
}
