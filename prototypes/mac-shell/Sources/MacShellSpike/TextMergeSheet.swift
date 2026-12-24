import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct TextMergeSheet: View {
    let request: TextDiffRequest
    let base: URL
    let worker: ListingWorker
    let saved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: TextMergeDraft?
    @State private var error: String?
    @State private var saveError: String?
    @State private var edits: [Int: String] = [:]
    @State private var name = "Merged.txt"
    @State private var saving = false
    @State private var visible = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Three-Way Text Merge").font(.headline)
            HStack(spacing: 12) {
                header("Left", name: request.leftName)
                header("Base", name: base.lastPathComponent)
                header("Right", name: request.rightName)
            }
            if let draft {
                mergeContent(draft)
            } else if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else {
                ProgressView("Comparing both files with the base…")
            }
            Spacer(minLength: 0)
            if let saveError {
                Text(saveError).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Spacer()
                if let draft {
                    TextField("New Filename", text: $name)
                        .labelsHidden()
                        .accessibilityLabel("New Filename")
                        .frame(width: 180)
                        .disabled(saving)
                    Button(saving ? "Saving…" : "Save New File…") { chooseFolder() }
                        .disabled(saving || draft.unresolvedCount > 0 || !edits.isEmpty || !validName)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 780, minHeight: 510)
        .interactiveDismissDisabled(saving)
        .onAppear {
            visible = true
            load()
        }
        .onDisappear {
            visible = false
            worker.cancel()
        }
    }

    private var validName: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    private func header(_ title: String, name: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle).help(name)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func mergeContent(_ draft: TextMergeDraft) -> some View {
        let changes = draft.chunks.indices.filter { draft.chunks[$0].kind == .change }
        return VSplitView {
            if !changes.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(changes, id: \.self) { index in
                            let chunk = draft.chunks[index]
                            if chunk.conflict {
                                conflictContent(chunk, at: index)
                            } else {
                                DisclosureGroup(changeTitle("Merged Change", chunk)) { versions(chunk) }
                            }
                        }
                    }
                }
                .frame(minHeight: 120)
            }
            VStack(alignment: .leading, spacing: 6) {
                if draft.unresolvedCount > 0 {
                    Text("\(draft.unresolvedCount) unresolved conflicts").foregroundStyle(.secondary)
                } else {
                    Text(changes.isEmpty ? "The three files are identical." : "Ready to save a new file.")
                        .foregroundStyle(.secondary)
                }
                Text("Merged Preview").font(.subheadline.weight(.semibold))
                ScrollView {
                    Text(verbatim: draft.preview)
                        .font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
            .frame(minHeight: 120)
        }
    }

    private func conflictContent(_ chunk: TextMergeReport.Chunk, at index: Int) -> some View {
        let resolution = draft?.resolution(for: index)
        let title = resolution == nil ? "Unresolved Conflict" : "Resolved Conflict"
        return GroupBox(changeTitle(title, chunk)) {
            VStack(alignment: .leading, spacing: 8) {
                versions(chunk)
                HStack {
                    Button("Use Left") { resolve(index, with: chunk.left) }
                    Button("Use Right") { resolve(index, with: chunk.right) }
                    Button("Use Base") { resolve(index, with: chunk.base) }
                    Button("Edit Resolution") { edits[index] = resolution ?? chunk.base ?? "" }
                        .disabled(edits[index] != nil)
                    if resolution != nil {
                        Button("Clear Resolution") { resolve(index, with: nil) }
                    }
                }
                if edits[index] != nil {
                    TextEditor(text: Binding(
                        get: { edits[index] ?? "" },
                        set: { edits[index] = $0 }
                    ))
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Conflict Resolution")
                    .frame(height: 68)
                    .border(.quaternary)
                    HStack {
                        Button("Apply Edit") { resolve(index, with: edits[index]) }
                        Button("Cancel Edit") { edits.removeValue(forKey: index) }
                    }
                } else if let resolution {
                    version("Resolution", resolution)
                }
            }
        }
    }

    private func changeTitle(_ title: String, _ chunk: TextMergeReport.Chunk) -> String {
        guard let line = chunk.baseLine else { return title }
        return "\(title) at Base Line \(line)"
    }

    private func resolve(_ index: Int, with text: String?) {
        draft?.resolve(index, with: text)
        edits.removeValue(forKey: index)
    }

    private func versions(_ chunk: TextMergeReport.Chunk) -> some View {
        HStack(alignment: .top, spacing: 12) {
            version("Left", chunk.left)
            version("Base", chunk.base)
            version("Right", chunk.right)
        }
    }

    private func version(_ title: String, _ text: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: text.flatMap { $0.isEmpty ? nil : $0 } ?? "(empty)")
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() {
        guard case let .files(leftPath, rightPath) = request.source else { return }
        guard let basePath = base.withUnsafeFileSystemRepresentation({ pointer in
            pointer.map { Data(bytes: $0, count: strlen($0)) }
        }) else {
            error = "Unable to read the base file path."
            return
        }
        let paths = [basePath, leftPath, rightPath]
        worker.submit(executable: TextDiffRequest.executable, arguments: [Data("--three-way".utf8)] + paths) { result in
            do {
                let report = try JSONDecoder().decode(TextMergeReport.self, from: result.get())
                switch report.status {
                case .compared:
                    guard let chunks = report.chunks else { throw CocoaError(.fileReadCorruptFile) }
                    let inputs = paths.map { path in
                        let bytes = path.map { CChar(bitPattern: $0) } + [0]
                        return bytes.withUnsafeBufferPointer {
                            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil)
                        }
                    }
                    draft = TextMergeDraft(chunks: chunks, inputs: inputs)
                case .skipped:
                    error = report.inputs?.map { "\($0.side.capitalized) file. \($0.reason)" }.joined(separator: "\n")
                        ?? "Unable to compare the files."
                case .workLimit:
                    error = "The text comparison exceeded the work limit."
                case .cancelled:
                    error = "Text comparison cancelled."
                }
            } catch {
                self.error = "Unable to compare text. \(error.localizedDescription)"
            }
        }
    }

    private func chooseFolder() {
        guard let draft, draft.unresolvedCount == 0, edits.isEmpty, validName else { return }
        let name = name
        let panel = NSOpenPanel()
        panel.title = "Choose a folder for \(name)"
        panel.prompt = "Save Here"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.begin { response in
            guard visible, response == .OK, let folder = panel.url else { return }
            saveError = nil
            saving = true
            let destination = folder.appendingPathComponent(name, isDirectory: false)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try draft.save(to: destination) }
                DispatchQueue.main.async {
                    saving = false
                    switch result {
                    case .success:
                        saved()
                        dismiss()
                    case .failure(let error):
                        saveError = error.localizedDescription
                    }
                }
            }
        }
    }
}
