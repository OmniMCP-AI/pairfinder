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
            guard let name = String(data: item.rawName, encoding: .utf8) else {
                throw ExternalHarness.Failure.invalidSelection
            }
            return name
        }
    }
}

private struct HarnessRenameApproval: Decodable {
    let sourceBytes: [UInt8]
    let destinationBytes: [UInt8]
    let review: String

    var arguments: [Data] {
        [Data("rename-reviewed".utf8), Data(sourceBytes), Data(destinationBytes), Data(review.utf8)]
    }
}

@MainActor
struct ExternalHarnessSheet: View {
    let request: ExternalHarnessRequest
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var closed = false
    @State private var review: ExternalHarness.Review?
    @State private var originals: [String] = []
    @State private var worker = ListingWorker()
    @State private var phase = Phase.choose

    private enum Work: Equatable, Sendable {
        case prepare(URL), run
    }

    private enum Phase {
        case choose, review, working(Work), revoking, proposal(HarnessRenameApproval), applying, result(String)

        var work: Work? {
            switch self {
            case .working(let work): work
            // Keep the same SwiftUI task until it has observed revocation and finished.
            case .revoking: .run
            default: nil
            }
        }

        var isRevoking: Bool {
            if case .revoking = self { return true }
            return false
        }

        var isApplying: Bool {
            if case .applying = self { return true }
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
            case .working(.prepare):
                ProgressView("Checking the adapter and selected files…")
            case .review, .working(.run), .revoking:
                if let review {
                    Text("Local adapter").font(.caption)
                    Text(verbatim: review.executable.path).textSelection(.enabled)
                    Text("PairFinder sends this JSON to the adapter. It contains only the selected filenames.")
                    ScrollView {
                        Text(verbatim: review.payload).font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 135)
                    if phase.isRevoking {
                        ProgressView("Cancelling the harness attempt…")
                    } else if phase.work == .run {
                        ProgressView("Waiting for a proposal…")
                    }
                }
            case .proposal(let approval):
                Text("Proposed Rename").font(.subheadline.weight(.semibold))
                LabeledContent("Current path") { Text(FileAction.display(Data(approval.sourceBytes))).textSelection(.enabled) }
                LabeledContent("Proposed path") { Text(FileAction.display(Data(approval.destinationBytes))).textSelection(.enabled) }
                Text("Undo is available in Manual Change History.").foregroundStyle(.secondary)
            case .applying:
                ProgressView("Renaming the approved file…")
            case .result(let message):
                Text(message).textSelection(.enabled)
            }
            HStack {
                Spacer()
                if phase.work == .run {
                    Button("Revoke and Cancel", action: cancelAttempt).keyboardShortcut(.cancelAction)
                        .disabled(phase.isRevoking)
                } else {
                    Button("Close", action: close).keyboardShortcut(.cancelAction).disabled(phase.isApplying)
                }
                if case .review = phase {
                    Button("Approve and Run") { phase = .working(.run) }
                }
                if case .proposal(let approval) = phase {
                    Button("Approve Rename") { apply(approval) }
                }
            }
        }
        .padding(18)
        .frame(width: 520)
        .interactiveDismissDisabled(phase.work == .run || phase.isApplying)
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
            switch work {
            case .prepare(let adapter):
                let task = Task.detached(priority: .userInitiated) { [items = request.items] in
                    let names = try ExternalHarnessRequest.names(for: items)
                    return try ExternalHarness.Review(executable: adapter, names: names)
                }
                let prepared = try await withTaskCancellationHandler {
                    try await task.value
                } onCancel: {
                    task.cancel()
                }
                try checkCurrent(work)
                let captured: [String] = try await inspect([Data("capture-rename-sources".utf8)] + request.items.map(\.path))
                try checkCurrent(work)
                guard captured.count == request.items.count else { throw ExternalHarness.Failure.invalidSelection }
                originals = captured
                review = prepared
                phase = .review
            case .run:
                guard let review else { throw ExternalHarness.Failure.revoked }
                let rename = try await review.run()
                try checkCurrent(work)
                guard let rename else {
                    phase = .result("The adapter declined to propose a change.")
                    return
                }
                guard let index = request.items.firstIndex(where: { $0.rawName == Data(rename.source.utf8) }),
                      let separator = request.items[index].path.lastIndex(of: 47) else {
                    throw ExternalHarness.Failure.outsideSelection
                }
                let source = request.items[index].path
                let destination = source.prefix(through: separator) + Data(rename.destination.utf8)
                let approval: HarnessRenameApproval = try await inspect([
                    Data("review-rename".utf8), source, destination, Data(originals[index].utf8)
                ])
                try checkCurrent(work)
                phase = .proposal(approval)
            }
        } catch {
            guard !Task.isCancelled, !closed, phase.work == work else { return }
            if phase.isRevoking {
                phase = .result("The harness attempt was cancelled.")
                return
            }
            let error = request.isCurrent() ? error : ExternalHarness.Failure.revoked
            phase = .result(error.localizedDescription)
        }
    }

    private func inspect<T: Decodable>(_ arguments: [Data]) async throws -> T {
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            do {
                try FileOperations.submit(worker: worker, arguments: arguments, withHistory: false) {
                    continuation.resume(with: $0)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func apply(_ approval: HarnessRenameApproval) {
        guard !closed, case .proposal = phase else { return }
        guard request.isCurrent() else {
            phase = .result(ExternalHarness.Failure.revoked.localizedDescription)
            return
        }
        phase = .applying
        do {
            try FileOperations.submit(worker: worker, arguments: approval.arguments) { result in
                onChange()
                do {
                    let outcome = try JSONDecoder().decode(FileActionResult.self, from: result.get())
                    switch outcome.status {
                    case "moved":
                        phase = .result("Renamed to \(outcome.displayPath). Undo in Recovery → Manual Change History.")
                    case "skipped":
                        phase = .result("The proposed destination is already in use. The rename was skipped.")
                    default:
                        phase = .result("PairFinder could not confirm the rename. Check Manual Change History.")
                    }
                } catch {
                    phase = .result(error.localizedDescription)
                }
            }
        } catch {
            phase = .result(error.localizedDescription)
        }
    }

    private func checkCurrent(_ work: Work) throws {
        try Task.checkCancellation()
        guard !closed, !phase.isRevoking, phase.work == work, request.isCurrent() else {
            throw ExternalHarness.Failure.revoked
        }
    }

    private func cancelAttempt() {
        guard case .working(.run) = phase, let review else { return }
        phase = .revoking
        Task { await review.revoke() }
    }

    private func close() {
        closed = true
        if let review { Task { await review.revoke() } }
        dismiss()
    }
}
