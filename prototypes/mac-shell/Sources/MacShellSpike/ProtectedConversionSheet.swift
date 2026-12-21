import AppKit
import Foundation
import PaneNavigation
import SwiftUI

enum ProtectedConversionRecipe {
    case textToRTF
    case textToHTML
    case gzip
    case gunzip
    case plistToJSON

    var title: String {
        switch self {
        case .gzip: return "Compress to Gzip"
        case .gunzip: return "Extract Gzip"
        case .plistToJSON: return "Convert Property List to JSON"
        default: return "Convert Text to \(format)"
        }
    }
    var format: String {
        switch self {
        case .textToRTF: return "RTF"
        case .textToHTML: return "HTML"
        case .gzip, .gunzip: return "Gzip"
        case .plistToJSON: return "JSON"
        }
    }
    var outputExtension: String? {
        switch self {
        case .gzip: return "gz"
        case .gunzip: return nil
        case .textToRTF, .textToHTML, .plistToJSON: return format.lowercased()
        }
    }
    var setting: (label: String, defaultValue: String)? {
        switch self {
        case .gzip: return ("Level (1–9)", "6")
        case .gunzip, .plistToJSON: return nil
        case .textToRTF, .textToHTML: return ("Font size (pt)", "12")
        }
    }
    var previewCommand: String {
        switch self {
        case .textToRTF: return "preview"
        case .textToHTML: return "preview-html"
        case .gzip: return "preview-gzip"
        case .gunzip: return "preview-gunzip"
        case .plistToJSON: return "preview-plist-json"
        }
    }
}

struct ProtectedConversionRequest: Identifiable {
    let id = UUID()
    let source: URL
    let recipe: ProtectedConversionRecipe
}

private struct ConversionPreview: Decodable {
    enum Content {
        case text(String, Font)
        case sourceCode(title: String, sample: String, bytes: UInt64?)
        case gzip(original: UInt64, compressed: UInt64)
        case gunzip(compressed: UInt64, expanded: UInt64)
    }

    let argv: [String]
    let destination: String
    let evidence: String
    let content: Content

    private enum CodingKeys: String, CodingKey {
        case argv, destination, evidence, sampleRtf, sampleHtml, sampleJson, jsonBytes
        case originalBytes, compressedBytes, expandedBytes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        argv = try values.decode([String].self, forKey: .argv)
        destination = try values.decode(String.self, forKey: .destination)
        evidence = try values.decode(String.self, forKey: .evidence)
        if let rtf = try values.decodeIfPresent(String.self, forKey: .sampleRtf) {
            guard let rendered = NSAttributedString(rtf: Data(rtf.utf8), documentAttributes: nil) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .sampleRtf, in: values, debugDescription: "PairFinder could not display the RTF preview."
                )
            }
            let font = rendered.length > 0 ? rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
            content = .text(rendered.string, font.map { .custom($0.fontName, size: $0.pointSize) } ?? .body)
        } else if let html = try values.decodeIfPresent(String.self, forKey: .sampleHtml) {
            content = .sourceCode(title: "HTML source preview", sample: html, bytes: nil)
        } else if let json = try values.decodeIfPresent(String.self, forKey: .sampleJson) {
            content = .sourceCode(title: "JSON preview sample", sample: json,
                                  bytes: try values.decode(UInt64.self, forKey: .jsonBytes))
        } else if let expanded = try values.decodeIfPresent(UInt64.self, forKey: .expandedBytes) {
            content = .gunzip(compressed: try values.decode(UInt64.self, forKey: .compressedBytes), expanded: expanded)
        } else {
            content = .gzip(
                original: try values.decode(UInt64.self, forKey: .originalBytes),
                compressed: try values.decode(UInt64.self, forKey: .compressedBytes)
            )
        }
    }

    var literalArguments: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .prettyPrinted]
        guard let bytes = try? encoder.encode(argv) else { return "" }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private struct ConversionOutcome: Decodable {
    let status: String
    let destination: String
    let message: String?
    let undo: String?
    let recoveryID: String?

    var summary: String {
        switch status {
        case "copied": return "Saved \(destination)"
        case "undone": return "Moved the copy to Recovery. ID \(recoveryID ?? "")"
        case "cancelled": return "Conversion cancelled."
        case "inspect": return "Check \(destination) and any Recovery location before retrying."
        case "undo_blocked": return "The copy could not be moved to Recovery."
        default: return "The conversion could not be saved."
        }
    }
}

struct ProtectedConversionSheet: View {
    let source: URL
    let recipe: ProtectedConversionRecipe
    let recoveryFolder: Data?
    let refresh: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var destinationFolder: URL
    @State private var outputName: String
    @State private var setting: String
    @State private var worker = ListingWorker()
    @State private var preview: ConversionPreview?
    @State private var reviewedArguments: [Data]?
    @State private var outcome: ConversionOutcome?
    @State private var error: String?
    @State private var progress: String?
    @State private var session: Pipe?
    @State private var visible = false
    @State private var utilityStarted = false
    @State private var stopping = false
    @State private var undoReceipt: String?
    @State private var undoRoot: Data?
    @State private var confirmUndo = false

    init(source: URL, recipe: ProtectedConversionRecipe, recoveryFolder: Data?, refresh: @escaping () -> Void) {
        self.source = source
        self.recipe = recipe
        self.recoveryFolder = recoveryFolder
        self.refresh = refresh
        _destinationFolder = State(initialValue: source.deletingLastPathComponent())
        let stem = source.deletingPathExtension().lastPathComponent
        let name: String
        switch recipe.outputExtension {
        case "gz": name = source.lastPathComponent + ".gz"
        case let suffix?: name = stem + " Copy." + suffix
        case nil: name = stem
        }
        _outputName = State(initialValue: name)
        _setting = State(initialValue: recipe.setting?.defaultValue ?? "")
    }

    private var finished: Bool {
        guard let outcome else { return false }
        return ["copied", "inspect", "undone", "undo_blocked"].contains(outcome.status)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(recipe.title).font(.headline)
            Text(verbatim: source.path).textSelection(.enabled)
            switch recipe {
            case .gzip:
                Text("PairFinder will save a compressed copy. The original stays in place.")
                    .foregroundStyle(.secondary)
            case .gunzip:
                Text("Extract a single file up to 32 MiB.").foregroundStyle(.secondary)
            case .plistToJSON:
                Text("Save a JSON copy of a property list up to 2 MiB. The original stays in place.")
                    .foregroundStyle(.secondary)
            default:
                Text("The \(recipe.format) copy will use Helvetica. The original stays in place.")
                    .foregroundStyle(.secondary)
            }
            settings.disabled(progress != nil || finished)
            if let preview { previewContent(preview) }
            if let outcome { Text(outcome.summary).textSelection(.enabled) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let progress { ProgressView(progress) }
            HStack {
                if session != nil {
                    Button("Stop Conversion") { stop() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(!utilityStarted || stopping)
                } else {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(progress != nil)
                }
                Spacer()
                if !finished {
                    Button("Preview", action: review)
                        .disabled(progress != nil)
                    Button(recipe == .gunzip ? "Approve and Extract" : "Approve and Save \(recipe.format)", action: apply)
                        .keyboardShortcut(.defaultAction)
                        .disabled(preview == nil || reviewedArguments != previewArguments || progress != nil)
                }
                if undoReceipt != nil {
                    Button("Undo…", action: prepareUndo)
                        .disabled(progress != nil)
                }
            }
        }
        .padding(16)
        .frame(width: 570)
        .interactiveDismissDisabled(progress != nil)
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            if session != nil { stop() }
        }
        .onChange(of: outputName) { _ in invalidatePreview() }
        .onChange(of: destinationFolder) { _ in invalidatePreview() }
        .onChange(of: setting) { _ in invalidatePreview() }
        .alert("Move the converted copy to Recovery?", isPresented: $confirmUndo) {
            Button("Cancel", role: .cancel) {}
            Button("Choose Recovery Folder…", action: chooseUndoFolder)
            Button("Move Copy to Recovery", action: undo)
        } message: {
            if let undoRoot {
                Text(verbatim: String(decoding: undoRoot, as: UTF8.self))
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(recipe == .gunzip ? "Extracted filename" : "\(recipe.format) filename", text: $outputName)
                if let label = recipe.setting?.label {
                    TextField(label, text: $setting)
                        .frame(width: 125)
                }
            }
            HStack {
                Button("Choose Output Folder…") {
                    let message = recipe == .gunzip ? "Choose the extraction folder" : "Choose the folder for the \(recipe.format) copy"
                    chooseFolder(message, startingAt: destinationFolder) {
                        destinationFolder = $0
                    }
                }
                Text(verbatim: destinationFolder.path)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
        }
    }

    private func previewContent(_ preview: ConversionPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch preview.content {
            case let .text(sample, font):
                Text("RTF preview sample").font(.subheadline.weight(.semibold))
                ScrollView {
                    Text(verbatim: sample)
                        .font(font)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 88)
            case let .sourceCode(title, sample, bytes):
                Text(title).font(.subheadline.weight(.semibold))
                if let bytes {
                    LabeledContent("JSON size", value: "\(bytes.formatted()) bytes")
                }
                ScrollView {
                    Text(verbatim: sample)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 140)
            case let .gzip(original, compressed):
                LabeledContent("Original size", value: "\(original.formatted()) bytes")
                LabeledContent("Compressed size", value: "\(compressed.formatted()) bytes")
            case let .gunzip(compressed, expanded):
                LabeledContent("Compressed size", value: "\(compressed.formatted()) bytes")
                LabeledContent("Extracted size", value: "\(expanded.formatted()) bytes")
            }
            Text(verbatim: preview.destination)
                .textSelection(.enabled)
                .lineLimit(2)
                .help(preview.destination)
            DisclosureGroup("Exact command arguments for saving") {
                ScrollView {
                    Text(verbatim: preview.literalArguments)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 125)
                Text("PairFinder captures the command’s output privately and saves it only if the destination is available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var destination: URL? {
        guard !outputName.isEmpty, outputName != ".", outputName != "..",
              !outputName.contains("/"), !outputName.utf8.contains(0)
        else { return nil }
        if let ext = recipe.outputExtension {
            let suffix = "." + ext
            guard outputName.lowercased().hasSuffix(suffix), outputName.count > suffix.count else { return nil }
        }
        return destinationFolder.appendingPathComponent(outputName)
    }

    private func helper(_ name: String) -> String {
        AdapterLocator.executable(name)
    }

    private var previewArguments: [Data]? {
        guard let destination, let sourcePath = rawPath(source), let outputPath = rawPath(destination) else { return nil }
        let arguments = [Data(recipe.previewCommand.utf8), sourcePath, outputPath]
        return recipe.setting == nil ? arguments : arguments + [Data(setting.utf8)]
    }

    private func protection(includeRecovery: Bool = true) throws -> [Data] {
        let journal = try FileOperations.journalURL()
        let storage = journal.deletingLastPathComponent().appendingPathComponent("PairFinder", isDirectory: true)
        let roots = [Data(journal.path.utf8), Data(storage.path.utf8)]
        let recovery = includeRecovery ? (recoveryFolder.map { [$0] } ?? []) : []
        return (roots + recovery).flatMap { [Data("--protect".utf8), $0] }
    }

    private func invalidatePreview() {
        preview = nil
        reviewedArguments = nil
        error = nil
        if !finished { outcome = nil }
    }

    private func review() {
        guard progress == nil else { return }
        invalidatePreview()
        guard destination != nil else {
            error = recipe.outputExtension.map { "Enter a filename ending in .\($0) without slashes." }
                ?? "Enter a valid filename without slashes."
            return
        }
        guard let requested = previewArguments else {
            error = "The source or output path could not be read."
            return
        }
        do {
            let arguments = requested + (try protection())
            progress = "Checking the source and destination…"
            worker.submit(executable: helper("pairfinder-convert"), arguments: arguments, inheritEnvironment: false) { result in
                progress = nil
                guard visible, requested == previewArguments else { return }
                do {
                    preview = try JSONDecoder().decode(ConversionPreview.self, from: result.get())
                    reviewedArguments = requested
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply() {
        guard let preview, reviewedArguments == previewArguments, progress == nil else { return }
        do {
            let arguments = [Data("apply".utf8), Data(preview.evidence.utf8)] + (try protection())
            let pipe = Pipe()
            session = pipe
            self.preview = nil
            error = nil
            progress = "Converting a private copy…"
            worker.submit(executable: helper("pairfinder-convert"), arguments: arguments, input: pipe, inheritEnvironment: false, onStart: {
                utilityStarted = true
            }) { result in
                try? pipe.fileHandleForWriting.close()
                session = nil
                utilityStarted = false
                stopping = false
                finish(result, destination: preview.destination)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stop() {
        guard let session else { return }
        try? session.fileHandleForWriting.close()
        stopping = true
        progress = "Stopping conversion and clearing temporary files…"
    }

    private func finish(_ result: Result<Data, Error>, destination: String) {
        progress = nil
        refresh()
        guard visible else { return }
        do {
            let report = try JSONDecoder().decode(ConversionOutcome.self, from: result.get())
            outcome = report
            if report.status != "undo_blocked" { undoReceipt = report.undo }
            error = report.message
        } catch {
            outcome = ConversionOutcome(status: "inspect", destination: destination, message: nil, undo: nil, recoveryID: nil)
            undoReceipt = nil
            self.error = error.localizedDescription
        }
    }

    private func prepareUndo() {
        if let root = undoRoot ?? recoveryFolder {
            undoRoot = root
            confirmUndo = true
        } else {
            chooseUndoFolder()
        }
    }

    private func chooseUndoFolder() {
        chooseFolder("Choose a private Recovery folder on the copy’s volume", startingAt: destinationFolder) { folder in
            undoRoot = rawPath(folder)
            confirmUndo = undoRoot != nil
        }
    }

    private func undo() {
        guard let undoReceipt, let undoRoot, let outcome, progress == nil else { return }
        do {
            let arguments = [Data("--undo-copy".utf8), Data(undoReceipt.utf8), undoRoot]
                + (try protection(includeRecovery: false))
            progress = "Moving the copy to Recovery…"
            worker.submit(executable: helper("pairfinder-compare"), arguments: arguments, inheritEnvironment: false) { result in
                finish(result, destination: outcome.destination)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func rawPath(_ url: URL) -> Data? {
        url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { Data(bytes: $0, count: strlen($0)) }
        }
    }

    private func chooseFolder(_ title: String, startingAt: URL, selection: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.directoryURL = startingAt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.begin { response in
            if visible, response == .OK, let folder = panel.url { selection(folder) }
        }
    }
}
