import Foundation
import PaneNavigation
import SwiftUI

struct TextDiffRequest: Identifiable {
    let id = UUID()
    let leftPath: Data
    let leftName: String
    let rightPath: Data
    let rightName: String
}

private struct TextDiffReport: Decodable {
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
}

struct TextDiffSheet: View {
    let request: TextDiffRequest
    let worker: ListingWorker

    @Environment(\.dismiss) private var dismiss
    @State private var report: TextDiffReport?
    @State private var error: String?
    @State private var waiting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Text Diff").font(.headline)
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
        .onDisappear { worker.cancel() }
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
        switch report.status {
        case .compared:
            if report.identical == true {
                Text("The files are identical.").foregroundStyle(.secondary)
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

    private func load() {
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_DIFF"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-diff").path
        waiting = worker.submit(executable: executable, arguments: [request.leftPath, request.rightPath], onStart: {
            waiting = false
        }) { result in
            do { report = try JSONDecoder().decode(TextDiffReport.self, from: result.get()) }
            catch { self.error = "Unable to compare text. \(error.localizedDescription)" }
        }
    }
}
