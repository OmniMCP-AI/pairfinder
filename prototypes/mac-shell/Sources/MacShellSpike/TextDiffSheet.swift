import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct TextDiffRequest: Identifiable {
    enum Source {
        case files(left: Data, right: Data)
        case documentFiles(left: Data, right: Data, bodyText: BodyText)
        case reviewedRevisions(root: Data, selection: Data, bodyText: BodyText)
    }

    enum BodyText {
        case word
        case includesOpenDocument
        case includesPDF

        var title: String {
            switch self {
            case .word: return "Word Body Text Diff"
            case .includesOpenDocument: return "Document Body Text Diff"
            case .includesPDF: return "Extracted Text Diff"
            }
        }

        var summary: String {
            switch self {
            case .word:
                return "Compares extracted body text, including supported table text. Formatting, tracked-change history, headers, footers, comments and embedded objects are omitted."
            case .includesOpenDocument:
                return "Compares extracted body text. OpenDocument extraction includes supported paragraphs, headings and lists, and omits tables. Formatting, tracked-change history, headers, footers, comments and embedded objects are omitted."
            case .includesPDF:
                return "Compares embedded PDF text and supported Word body text. Line breaks can vary with layout. Use the original previews to check formatting, scanned pages and signatures."
            }
        }
    }

    let id = UUID()
    let source: Source
    let leftName: String
    let rightName: String

    var bodyText: BodyText? {
        switch source {
        case .files: return nil
        case let .documentFiles(_, _, bodyText), let .reviewedRevisions(_, _, bodyText): return bodyText
        }
    }

    static func selectedPair(left: Item, right: Item) -> TextDiffRequest {
        let types = [left, right].map { $0.fileURL.pathExtension.lowercased() }
        let source: Source
        if types.allSatisfy({ $0 == "docx" || $0 == "odt" }) {
            let format: BodyText = types.contains("odt") ? .includesOpenDocument : .word
            source = .documentFiles(left: left.path, right: right.path, bodyText: format)
        } else {
            source = .files(left: left.path, right: right.path)
        }
        return TextDiffRequest(source: source, leftName: left.name, rightName: right.name)
    }

    static var executable: String {
        AdapterLocator.executable("pairfinder-diff", override: "PAIRFINDER_DIFF")
    }
}

private struct TextDiffReport: Decodable {
    enum CodingKeys: String, CodingKey {
        case status, identical, rows, inputs, milliseconds
        case leftIssue = "left_issue"
        case rightIssue = "right_issue"
    }

    enum Status: String, Decodable {
        case compared, skipped, cancelled
        case workLimit = "work_limit"
    }

    struct Row: Decodable {
        enum Kind: String, Decodable { case equal, delete, insert, replace }
        struct Line: Decodable {
            enum Ending: String, Decodable {
                case lf, crlf
                case noNewline = "no_newline"
            }
            let number: Int
            let text: String
            let ending: Ending
        }

        let kind: Kind
        let left: Line?
        let right: Line?
    }

    struct SkippedInput: Decodable {
        enum Side: String, Decodable { case left, right }
        let side: Side
        let reason: String
    }

    let status: Status
    let identical: Bool?
    let rows: [Row]?
    let inputs: [SkippedInput]?
    let milliseconds: Int?
    let leftIssue: String?
    let rightIssue: String?
}

struct TextDiffSheet: View {
    let request: TextDiffRequest
    let worker: ListingWorker
    let saved: () -> Void
    var allowsMerge = true

    @Environment(\.dismiss) private var dismiss
    @State private var report: TextDiffReport?
    @State private var error: String?
    @State private var waiting = false
    @State private var base: URL?
    @State private var visible = false

    var body: some View {
        Group {
            if let base {
                TextMergeSheet(request: request, base: base, worker: worker, saved: saved)
            } else {
                diffContent
            }
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            worker.cancel()
        }
    }

    private var diffContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.bodyText?.title ?? "Text Diff").font(.headline)
            if let bodyText = request.bodyText {
                Text(bodyText.summary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                fileHeader("Left", name: request.leftName)
                fileHeader("Right", name: request.rightName)
            }
            if let report {
                reportContent(report)
            } else if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else {
                ProgressView(waiting ? "Waiting for the previous comparison to stop…" : "Comparing text…")
            }
            Spacer(minLength: 0)
            HStack {
                if allowsMerge && request.bodyText == nil {
                    Button("Choose Base for Three-Way Merge…", action: chooseBase)
                }
                Spacer()
                Button(report == nil && error == nil ? "Cancel" : "Close") {
                    worker.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 740, minHeight: 440)
        .onAppear(perform: load)
    }

    private func fileHeader(_ title: String, name: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func reportContent(_ report: TextDiffReport) -> some View {
        if let issue = report.leftIssue {
            Text("Left file, \(request.leftName) — \(issue)").foregroundStyle(.secondary)
        }
        if let issue = report.rightIssue {
            Text("Right file, \(request.rightName) — \(issue)").foregroundStyle(.secondary)
        }
        switch report.status {
        case .compared:
            if report.identical == true {
                Text(request.bodyText == nil ? "The files are identical." : "The extracted body text matches.")
                    .foregroundStyle(.secondary)
            }
            if let rows = report.rows, !rows.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(rows.indices, id: \.self) { index in
                            let row = rows[index]
                            HStack(alignment: .top, spacing: 1) {
                                lineCell(row.left, marker: row.kind == .equal ? "" : "−", color: .red)
                                lineCell(row.right, marker: row.kind == .equal ? "" : "+", color: .green)
                            }
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        case .skipped:
            Text("Comparison skipped. No diff was generated.")
            ForEach(Array((report.inputs ?? []).enumerated()), id: \.offset) { _, input in
                let left = input.side == .left
                Text("\(left ? "Left" : "Right") file, \(left ? request.leftName : request.rightName) — \(input.reason)")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        case .workLimit:
            if let milliseconds = report.milliseconds {
                Text("Comparison skipped. Aligning the files exceeded the \(milliseconds) ms time limit.")
            } else {
                Text("Comparison skipped. Aligning the files exceeded the time limit.")
            }
        case .cancelled:
            Text("Comparison cancelled.")
        }
        if request.bodyText != nil, report.status == .skipped || report.status == .workLimit {
            Text(request.bodyText == .includesPDF
                 ? "Use the side-by-side preview to inspect the originals."
                 : "Open the originals in a document editor to inspect their contents.")
                .foregroundStyle(.secondary)
        }
    }

    private func lineCell(_ line: TextDiffReport.Row.Line?, marker: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let line {
                Text(marker)
                    .frame(width: 12)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                Text(verbatim: String(line.number))
                    .frame(width: 38, alignment: .trailing)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: line.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(marker.isEmpty ? line.text : "\(marker == "+" ? "Added" : "Removed") line, \(line.text)")
                    if line.ending == .crlf {
                        Text("CRLF").foregroundStyle(.secondary)
                    } else if line.ending == .noNewline {
                        Text("No newline at end of file").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .font(.system(.body, design: .monospaced))
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(line == nil || marker.isEmpty ? Color.clear : color.opacity(0.13))
    }

    private func chooseBase() {
        let panel = NSOpenPanel()
        panel.title = "Choose the common base file"
        panel.prompt = "Compare"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.resolvesAliases = false
        panel.begin { response in
            guard visible, response == .OK, let url = panel.url else { return }
            base = url
        }
    }

    private func load() {
        let executable: String
        let arguments: [Data]
        switch request.source {
        case let .files(left, right):
            executable = TextDiffRequest.executable
            arguments = [left, right]
        case let .documentFiles(left, right, _):
            executable = DocumentRevisionsRequest.executable
            arguments = [Data("--compare-document-files".utf8), left, right]
        case let .reviewedRevisions(root, selection, _):
            executable = DocumentRevisionsRequest.executable
            arguments = [Data("--compare-reviewed-body".utf8), root, selection]
        }
        waiting = worker.submit(executable: executable, arguments: arguments, onStart: {
            waiting = false
        }) { result in
            do { report = try JSONDecoder().decode(TextDiffReport.self, from: result.get()) }
            catch { self.error = "Unable to compare text. \(error.localizedDescription)" }
        }
    }
}
