import Foundation
import PaneNavigation
import SwiftUI

private struct FieldComparisonReport: Decodable {
    enum Status: String, Decodable {
        case compared, skipped, cancelled
        case workLimit = "work_limit"
    }

    struct Change: Decodable {
        let path: String
        let left: String?
        let right: String?
    }

    struct Input: Decodable {
        enum Side: String, Decodable { case left, right }
        let side: Side
        let reason: String
    }

    let status: Status
    let rows: [Change]?
    let inputs: [Input]?
    let reason: String?
}

struct FieldComparisonSheet: View {
    enum Format: String, Identifiable {
        case json = "JSON"
        case csv = "CSV"

        var id: Self { self }
        var title: String { self == .json ? "JSON Fields" : "CSV Cells" }
    }

    let format: Format
    let left: URL
    let right: URL

    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var report: FieldComparisonReport?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(format.title).font(.headline)
            LabeledContent("Left", value: left.lastPathComponent).textSelection(.enabled)
            LabeledContent("Right", value: right.lastPathComponent).textSelection(.enabled)
            if format == .csv {
                Text("Matches cells by record and column position. Record 1 includes the header when present.")
                    .foregroundStyle(.secondary)
            }
            if let report {
                content(report)
            } else if let error {
                Text(error).textSelection(.enabled)
            } else {
                ProgressView("Comparing \(format.rawValue) files…")
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(report == nil && error == nil ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 680, minHeight: 440)
        .onAppear(perform: load)
        .onDisappear { worker.cancel() }
    }

    @ViewBuilder
    private func content(_ report: FieldComparisonReport) -> some View {
        switch report.status {
        case .compared:
            if let rows = report.rows, !rows.isEmpty {
                HStack {
                    columnHeader("Left")
                    columnHeader("Right")
                }
                List(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: row.path)
                            .fontWeight(.semibold)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(alignment: .top) {
                            valueCell(row.left, side: "Left")
                            valueCell(row.right, side: "Right")
                        }
                    }
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.vertical, 4)
                }
            } else if report.rows?.isEmpty == true {
                Text(format == .json ? "The selected JSON values match." : "The selected CSV cells match.")
                    .foregroundStyle(.secondary)
            } else {
                Text("The comparison report is incomplete.")
            }
        case .skipped:
            ForEach(Array((report.inputs ?? []).enumerated()), id: \.offset) { _, input in
                Text("\(input.side == .left ? "Left" : "Right") — \(input.reason)")
                    .textSelection(.enabled)
            }
        case .workLimit:
            Text(report.reason ?? "The comparison report exceeds the limit.")
                .textSelection(.enabled)
        case .cancelled:
            Text("Comparison cancelled.")
        }
    }

    private func columnHeader(_ label: String) -> some View {
        Text(label).fontWeight(.medium).foregroundStyle(.secondary)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func valueCell(_ value: String?, side: String) -> some View {
        Text(verbatim: value ?? "Missing")
            .foregroundStyle(value == nil ? .secondary : .primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("\(side), \(value ?? "Missing")")
    }

    private func load() {
        let paths = [left, right].compactMap { url in
            url.withUnsafeFileSystemRepresentation { $0.map { Data(bytes: $0, count: strlen($0)) } }
        }
        guard paths.count == 2 else {
            error = "Couldn’t open both selected paths. Select two .\(format.rawValue.lowercased()) files."
            return
        }
        let mode = Data("--\(format.rawValue.lowercased())".utf8)
        worker.submit(executable: TextDiffRequest.executable, arguments: [mode] + paths) { result in
            do { report = try JSONDecoder().decode(FieldComparisonReport.self, from: result.get()) }
            catch { self.error = "Couldn’t compare the selected files. \(error.localizedDescription)" }
        }
    }
}
