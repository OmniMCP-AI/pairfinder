import PaneNavigation
import SwiftUI

struct SelectionDurationInput: Hashable, Sendable {
    let samples: [SelectionVideoDuration.Sample]
    let count: Int
}

struct SelectionDurationReadout: View {
    let label: String
    let selection: SelectionDurationInput
    var showsSampleDetails = false

    @AppStorage("videoInspector") private var preferredTool = ""
    @AppStorage("videoInspectorUnixOnly") private var unixOnly = false
    @AppStorage("videoInspectorOfflineOnly") private var offlineOnly = true
    @State private var result: (Request, SelectionVideoDuration.Report)?

    private struct Request: Hashable {
        let selection: SelectionDurationInput
        let preferred: LocalVideoInspector.Tool?
        let unixOnly: Bool
        let offlineOnly: Bool
    }

    var body: some View {
        let request = Request(selection: selection, preferred: LocalVideoInspector.Tool(rawValue: preferredTool),
                              unixOnly: unixOnly, offlineOnly: offlineOnly)
        let report = result.flatMap { $0.0 == request ? $0.1 : nil }
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(label, value: summary(report))
            if let report, showsSampleDetails {
                Text(report.tool.explanation)
                    .foregroundStyle(.secondary)
                if selection.count > 0 {
                    ForEach(Array(report.entries.enumerated()), id: \.offset) { _, entry in
                        LabeledContent(entry.name, value: description(entry.result))
                    }
                }
            }
        }
        .task(id: request) {
            guard !Task.isCancelled else { return }
            result = nil
            guard showsSampleDetails || selection.count > 0 else { return }
            do {
                if !showsSampleDetails { try await Task.sleep(for: .milliseconds(200)) }
                let work = Task.detached(priority: .userInitiated) {
                    try SelectionVideoDuration.inspect(request.selection.samples, preferred: request.preferred,
                                                       unixOnly: request.unixOnly, offlineOnly: request.offlineOnly)
                }
                let report = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                if !Task.isCancelled { result = (request, report) }
            } catch {
                // Cancelling the selection also cancels its inspection process.
            }
        }
    }

    private func summary(_ report: SelectionVideoDuration.Report?) -> String {
        guard selection.count > 0 else { return "Select files to measure duration." }
        guard let report else { return "Checking selected files…" }
        var parts: [String] = []
        if let total = report.total {
            parts.append(duration(total))
            parts.append("\(report.measuredCount) of \(selection.count) measured")
        } else if report.tool.command == nil {
            parts.append(report.tool.explanation)
        } else {
            parts.append("No duration available")
        }
        if report.unsupportedCount > 0 { parts.append("\(report.unsupportedCount) unsupported") }
        if report.unavailableCount > 0 { parts.append("\(report.unavailableCount) unavailable") }
        let omitted = selection.count - report.entries.count
        if omitted > 0 { parts.append("\(omitted) unchecked") }
        return parts.joined(separator: " · ")
    }

    private func description(_ result: SelectionVideoDuration.Result) -> String {
        switch result {
        case .duration(let seconds): return duration(seconds)
        case .unsupported: return "Requires a downloaded local MP4, M4V, or MOV file."
        case .unavailable(let reason): return reason
        }
    }

    private func duration(_ seconds: Double) -> String {
        seconds.formatted(.number.precision(.fractionLength(0...3))) + " s"
    }
}
