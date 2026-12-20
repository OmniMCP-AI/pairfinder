import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct ExternalHarnessRequest: Identifiable {
    let id = UUID()
    let items: [Item]
    let isCurrent: () -> Bool

    func names() throws -> [String] {
        try items.map { item in
            guard let name = String(data: item.rawName, encoding: .utf8),
                  FinderTransfer.movableIdentity(at: item.path)?.kind == S_IFREG else {
                throw ExternalHarness.Failure.invalidSelection
            }
            return name
        }
    }
}

struct ExternalHarnessSheet: View {
    let request: ExternalHarnessRequest
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var review: ExternalHarness.Review?
    @State private var phase = Phase.choose

    private enum Phase {
        case choose, review, running, proposal(ExternalHarness.Rename), result(String)

        var running: Bool {
            if case .running = self { return true }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delegate to Local Harness").font(.headline)
            switch phase {
            case .choose:
                Text("Choose a compatible adapter to review \(request.items.count) selected files.")
                Button("Choose Adapter…") { choosing = true }
            case .review, .running:
                if let review {
                    Text("Local adapter").font(.caption)
                    Text(verbatim: review.executable.path).textSelection(.enabled)
                    Text("PairFinder sends this JSON to the adapter. It contains only the selected filenames.")
                    ScrollView {
                        Text(verbatim: review.payload).font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 135)
                    if phase.running { ProgressView("Waiting for a proposal…") }
                }
            case .proposal(let rename):
                Text("Proposed Rename").font(.subheadline.weight(.semibold))
                LabeledContent("Current name") { Text(verbatim: rename.source).textSelection(.enabled) }
                LabeledContent("Suggested name") { Text(verbatim: rename.destination).textSelection(.enabled) }
                Text("The selected file is unchanged.").foregroundStyle(.secondary)
            case .result(let message):
                Text(message).textSelection(.enabled)
            }
            HStack {
                Spacer()
                if phase.running {
                    Button("Revoke and Cancel", action: close).keyboardShortcut(.cancelAction)
                } else {
                    Button("Close", action: close).keyboardShortcut(.cancelAction)
                }
                if case .review = phase {
                    Button("Approve and Run") { phase = .running }
                }
            }
        }
        .padding(18)
        .frame(width: 520)
        .interactiveDismissDisabled(phase.running)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item], onCompletion: choose)
        .task(id: phase.running) {
            guard phase.running, let review else { return }
            do {
                guard request.isCurrent() else { throw ExternalHarness.Failure.revoked }
                _ = try request.names()
                let result = try await review.run()
                try Task.checkCancellation()
                guard request.isCurrent() else { throw ExternalHarness.Failure.revoked }
                phase = result.map(Phase.proposal) ?? .result("The adapter declined to propose a change.")
            } catch {
                if !Task.isCancelled { phase = .result(error.localizedDescription) }
            }
        }
    }

    private func choose(_ result: Result<URL, Error>) {
        do {
            guard request.isCurrent() else { throw ExternalHarness.Failure.revoked }
            let adapter = try result.get()
            review = try ExternalHarness.Review(executable: adapter, names: request.names())
            phase = .review
        } catch {
            phase = .result(error.localizedDescription)
        }
    }

    private func close() {
        if let review { Task { await review.revoke() } }
        dismiss()
    }
}
