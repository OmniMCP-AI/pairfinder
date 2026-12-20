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
    private struct Inputs: Equatable {
        var refreshing = false
        var topic = ""
        var sources: [URL] = []
        var vault: URL?
        var priorNote: URL?
        var filename = ""

        var noteName: String {
            filename.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var canPreview: Bool {
            !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !sources.isEmpty && vault != nil &&
                (!refreshing || priorNote != nil) &&
                !noteName.hasPrefix(".") && !noteName.contains("/") &&
                !noteName.contains(":") && noteName.hasSuffix(".md") && noteName.count > 3 &&
                !noteName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }

        func arguments(vault: URL, expectedPreview: String?) -> [Data] {
            var arguments = expectedPreview.map { ["--expect-preview", $0].map { Data($0.utf8) } } ?? []
            if refreshing, let priorNote {
                arguments += [Data("refresh".utf8), filePath(vault), Data(priorNote.lastPathComponent.utf8)]
                if expectedPreview != nil {
                    arguments += [Data("--save-as".utf8), Data(noteName.utf8)]
                }
            } else if expectedPreview != nil {
                arguments += [Data("publish".utf8), filePath(vault), Data(noteName.utf8)]
            } else {
                arguments.append(Data("preview".utf8))
            }
            arguments.append(Data(topic.utf8))
            arguments += sources.map(filePath)
            return arguments
        }

        private func filePath(_ url: URL) -> Data {
            url.withUnsafeFileSystemRepresentation { bytes in
                guard let bytes else { return Data(url.path.utf8) }
                return Data(bytes: bytes, count: strlen(bytes))
            }
        }
    }

    private enum Activity {
        case previewing, saving
    }

    @State private var inputs = Inputs()
    @State private var worker = ListingWorker()
    @State private var activity: Activity?
    @State private var review: (inputs: Inputs, text: String, digest: String)?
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
                if activity == .previewing {
                    ProgressView("Preparing preview…").controlSize(.small)
                    Button("Cancel") { cancelPreview() }
                } else if activity == .saving {
                    ProgressView("Saving note…").controlSize(.small)
                }
                Spacer()
                if let savedNote {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([savedNote])
                    }
                }
                Button("Preview") { run() }
                    .disabled(!inputs.canPreview || activity != nil)
                Button(inputs.refreshing ? "Save Revision" : "Publish Note") {
                    guard let review, review.inputs == inputs else { return }
                    run(expectedPreview: review.digest)
                }
                .disabled(review?.inputs != inputs || activity != nil)
            }
        }
        .padding(16)
        .frame(minWidth: 610, minHeight: 535)
        .onChange(of: inputs) { _ in
            review = nil
            error = nil
            savedNote = nil
        }
        .onDisappear { cancelPreview() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Workflow", selection: $inputs.refreshing) {
                Text("New Topic").tag(false)
                Text("Refresh Topic").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            TextField("Topic title", text: $inputs.topic)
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
            HStack {
                Button("Choose Vault…", action: chooseVault)
                pathLabel(inputs.vault, empty: "Select a vault folder separate from the source files.")
            }
            if inputs.refreshing {
                HStack {
                    Button("Choose Starting Note…", action: choosePriorNote)
                        .disabled(inputs.vault == nil)
                    pathLabel(inputs.priorNote, empty: "Select a Markdown note in the vault’s root folder.")
                }
            }
            TextField(inputs.refreshing ? "New revision filename" : "New note filename", text: $inputs.filename,
                      prompt: Text(inputs.refreshing ? "Topic revised.md" : "Topic.md"))
        }
    }

    private var evidence: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(inputs.refreshing ? "Source Changes and Diff" : "Markdown Preview")
                .font(.headline)
            ScrollView {
                if let review {
                    Text(verbatim: review.text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Preview the evidence before saving a new note.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(10)
            .frame(minHeight: 160)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
        }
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
        guard panel.runModal() == .OK, let vault = panel.url else { return }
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

    private func run(expectedPreview: String? = nil) {
        guard activity == nil, inputs.canPreview, let vault = inputs.vault else { return }
        let inputs = inputs
        let saving = expectedPreview != nil
        let destination = vault.appendingPathComponent(inputs.noteName)
        activity = saving ? .saving : .previewing
        if !saving { review = nil }
        error = nil
        savedNote = nil
        worker.submit(executable: AdapterLocator.executable("pairfinder-wiki"),
                      arguments: inputs.arguments(vault: vault, expectedPreview: expectedPreview)) { result in
            activity = nil
            switch result {
            case .success(let data):
                if saving {
                    review = nil
                    savedNote = destination
                } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    review = (inputs, text, digest)
                } else {
                    error = "PairFinder returned an unreadable preview."
                }
            case .failure(let failure):
                review = nil
                error = failure.localizedDescription
            }
        }
    }

    private func cancelPreview() {
        guard activity == .previewing else { return }
        worker.cancel()
        activity = nil
    }
}
