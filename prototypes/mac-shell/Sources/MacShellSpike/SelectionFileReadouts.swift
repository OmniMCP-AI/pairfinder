import PaneNavigation
import SwiftUI

struct SelectionFileReadouts: View {
    let sizeLabel: String?
    let countLabel: String?
    let samples: [SelectionFileSize.Sample]
    var showsSampleDetails = false

    private static let detailLimit = 20
    @State private var result: ([SelectionFileSize.Sample], SelectionFileSize.Report)?

    var body: some View {
        let report = result.flatMap { $0.0 == samples ? $0.1 : nil }
        VStack(alignment: .leading, spacing: 6) {
            if let sizeLabel { LabeledContent(sizeLabel, value: summary(report, showingSize: true)) }
            if let countLabel { LabeledContent(countLabel, value: summary(report, showingSize: false)) }
            if showsSampleDetails, let report {
                ForEach(Array(report.entries.prefix(Self.detailLimit).enumerated()), id: \.offset) { _, entry in
                    LabeledContent(entry.name, value: description(entry.result))
                }
                if report.entries.count > Self.detailLimit {
                    Text("Showing the first \(Self.detailLimit) rows. The total includes measured files across the selection.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: samples) {
            guard !Task.isCancelled else { return }
            result = nil
            guard !samples.isEmpty else { return }
            do {
                if !showsSampleDetails { try await Task.sleep(for: .milliseconds(200)) }
                let work = Task.detached(priority: .userInitiated) { try SelectionFileSize.inspect(samples) }
                let report = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                if !Task.isCancelled { result = (samples, report) }
            } catch {
                // Changing the selection stops the remaining metadata reads.
            }
        }
    }

    private func summary(_ report: SelectionFileSize.Report?, showingSize: Bool) -> String {
        guard !samples.isEmpty else { return showingSize ? "Select files to measure size." : "Select files to count." }
        guard let report else { return "Checking selected files…" }
        var parts: [String] = []
        if !showingSize {
            let noun = report.measuredCount == 1 ? "file" : "files"
            parts.append("\(report.measuredCount.formatted()) regular \(noun)")
        } else if let total = report.total {
            parts.append(size(total))
            parts.append("\(report.measuredCount) of \(samples.count) measured")
        } else {
            parts.append(report.measuredCount > 0 ? "Total exceeds supported range" : "No file size available")
        }
        if report.directoryCount > 0 {
            let folders = report.directoryCount == 1 ? "folder" : "folders"
            parts.append("\(report.directoryCount) \(folders) skipped")
        }
        if report.unsupportedCount > 0 { parts.append("\(report.unsupportedCount) unsupported") }
        if report.unavailableCount > 0 { parts.append("\(report.unavailableCount) unavailable") }
        return parts.joined(separator: " · ")
    }

    private func description(_ result: SelectionFileSize.Result) -> String {
        switch result {
        case .size(let bytes): return sizeLabel == nil ? "Regular file" : size(bytes)
        case .directory: return "Folder contents are skipped."
        case .unsupported: return "Requires a regular file."
        case .unavailable: return "File size unavailable."
        }
    }

    private func size(_ bytes: UInt64) -> String {
        if let count = Int64(exactly: bytes) {
            return ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
        }
        return "\(bytes.formatted()) bytes"
    }
}
