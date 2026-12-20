import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct ExternalHarnessRequest: Identifiable {
    let id = UUID()
    let items: [Item]
    let isCurrent: @MainActor () -> Bool

    static func names(for items: [Item]) throws -> [String] {
        try items.map { item in
            try Task.checkCancellation()
            guard let name = String(data: item.rawName, encoding: .utf8),
                  FinderTransfer.movableIdentity(at: item.path)?.kind == S_IFREG else {
                throw ExternalHarness.Failure.invalidSelection
            }
            return name
        }
    }
}

@MainActor
struct ExternalHarnessSheet: View {
    let request: ExternalHarnessRequest
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var closed = false
    @State private var review: ExternalHarness.Review?
    @State private var phase = Phase.choose

    private enum Work: Equatable, Sendable {
        case prepare(URL), run
    }

    private enum Phase {
        case choose, review, working(Work), proposal(ExternalHarness.Rename), result(String)

        var work: Work? {
            if case .working(let work) = self { return work }
            return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delegate to Local Harness").font(.headline)
            switch phase {
            case .choose:
                Text("Choose a compatible adapter to review \(request.items.count) selected files.")
                Button("Choose Adapter…") { choosing = true }
            case .working(.prepare):
                ProgressView("Checking the adapter and selected files…")
            case .review, .working(.run):
                if let review {
                    Text("Local adapter").font(.caption)
                    Text(verbatim: review.executable.path).textSelection(.enabled)
                    Text("PairFinder sends this JSON to the adapter. It contains only the selected filenames.")
                    ScrollView {
                        Text(verbatim: review.payload).font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 135)
                    if phase.work == .run { ProgressView("Waiting for a proposal…") }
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
                if phase.work == .run {
                    Button("Revoke and Cancel", action: close).keyboardShortcut(.cancelAction)
                } else {
                    Button("Close", action: close).keyboardShortcut(.cancelAction)
                }
                if case .review = phase {
                    Button("Approve and Run") { phase = .working(.run) }
                }
            }
        }
        .padding(18)
        .frame(width: 520)
        .interactiveDismissDisabled(phase.work == .run)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.item], onCompletion: choose)
        .task(id: phase.work) { [work = phase.work] in
            guard let work else { return }
            await perform(work)
        }
    }

    private func choose(_ result: Result<URL, Error>) {
        guard !closed, case .choose = phase else { return }
        do {
            guard request.isCurrent() else { throw ExternalHarness.Failure.revoked }
            phase = .working(.prepare(try result.get()))
        } catch {
            phase = .result(error.localizedDescription)
        }
    }

    private func perform(_ work: Work) async {
        do {
            try checkCurrent(work)
            let worker = Task.detached(priority: .userInitiated) { [items = request.items] () throws -> ExternalHarness.Review? in
                let names = try ExternalHarnessRequest.names(for: items)
                try Task.checkCancellation()
                if case .prepare(let adapter) = work {
                    return try ExternalHarness.Review(executable: adapter, names: names)
                }
                return nil
            }
            let prepared = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            try checkCurrent(work)
            if let prepared {
                review = prepared
                phase = .review
            } else if let review {
                let result = try await review.run()
                try checkCurrent(work)
                phase = result.map(Phase.proposal) ?? .result("The adapter declined to propose a change.")
            }
        } catch {
            guard !Task.isCancelled, !closed, phase.work == work else { return }
            let error = request.isCurrent() ? error : ExternalHarness.Failure.revoked
            phase = .result(error.localizedDescription)
        }
    }

    private func checkCurrent(_ work: Work) throws {
        try Task.checkCancellation()
        guard !closed, phase.work == work, request.isCurrent() else { throw ExternalHarness.Failure.revoked }
    }

    private func close() {
        closed = true
        if let review { Task { await review.revoke() } }
        dismiss()
    }
}
