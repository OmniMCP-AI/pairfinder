import PaneNavigation
import SwiftUI

struct ScheduledPairReviewView: View {
    @ObservedObject var model: ScheduledReviewsModel
    @EnvironmentObject private var space: SpaceModel
    @AppStorage(SavedComparisonPair.storageKey) private var savedPairData = Data()
    @State private var proposedPair: SavedComparisonPair?
    @State private var pairToReview: SavedComparisonPair?
    @StateObject private var overlay = ImageOverlayModel()

    private var availablePairs: [SavedComparisonPair] {
        let pairs = (try? JSONDecoder().decode([SavedComparisonPair].self, from: savedPairData)) ?? []
        return pairs.filter { $0.recheckArguments != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let pair = model.pairReview.pair {
                pairDetails(pair)
                HStack {
                    if let next = model.pairReview.nextRun, !model.review.isStopped, !model.pairReview.isChecking {
                        LabeledContent("Next recheck", value: next.formatted(date: .abbreviated, time: .shortened))
                    }
                    Spacer()
                    Button("Recheck Now", action: model.recheckPairNow)
                        .disabled(model.review.isStopped || model.pairReview.isChecking)
                    Button("Revoke Schedule", role: .destructive, action: model.revokePair)
                }
            } else if availablePairs.isEmpty {
                Text("Save a folder pair in Compare Folders to schedule a recheck.").foregroundStyle(.secondary)
            } else {
                Menu("Choose Saved Pair…") {
                    ForEach(availablePairs) { pair in
                        Button("\(SavedComparisonPair.display(pair.left)) ↔ \(SavedComparisonPair.display(pair.right))") {
                            proposedPair = pair
                        }
                    }
                }
            }

            if let message = model.pairReview.message ?? model.pairError {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            }
            if model.pairReview.isChecking { ProgressView("Checking the saved folders…") }
            if let pair = model.pairReview.pair, let preview = model.pairReview.preview {
                impact(preview, for: pair)
            } else {
                Spacer()
            }
        }
        .padding()
        .sheet(item: $pairToReview) { pair in
            ComparisonSheet(leftPath: pair.left, rightPath: pair.right, selectedPair: nil,
                            recoveryFolder: nil, refresh: { space.sample() }, imageOverlay: overlay,
                            initialPair: pair)
        }
        .alert("Schedule a read-only recheck?", isPresented: Binding(
            get: { proposedPair != nil },
            set: { if !$0 { proposedPair = nil } }
        ), presenting: proposedPair) { pair in
            Button("Authorize Hourly Recheck") { model.authorizePair(pair); proposedPair = nil }
            Button("Cancel", role: .cancel) { proposedPair = nil }
        } message: { pair in
            Text("""
                Left folder: \(SavedComparisonPair.display(pair.left))
                Right folder: \(SavedComparisonPair.display(pair.right))
                Direction: \(pair.direction.label)

                While PairFinder is open, it rechecks these folders hourly using the saved settings. \(pair.verifyContents ? "This includes reading matching files. " : "")Open the saved pair in Compare Folders to review and approve any copies.
                """)
        }
    }

    private func pairDetails(_ pair: SavedComparisonPair) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Left folder", value: SavedComparisonPair.display(pair.left))
            LabeledContent("Right folder", value: SavedComparisonPair.display(pair.right))
            LabeledContent("Copy direction", value: pair.direction.label)
        }
        .textSelection(.enabled)
    }

    private func impact(_ preview: ScheduledPairReview.Preview, for pair: SavedComparisonPair) -> some View {
        let candidates = preview.entries.filter { $0.copy != nil }.count
        let entries = preview.entries.filter { $0.status != "Equal" }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(candidates) \(candidates == 1 ? "file eligible" : "files eligible") to copy").font(.headline)
                Spacer()
                if let checked = model.pairReview.checkedAt {
                    Text(checked.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
            }
            if !preview.complete {
                Text("Some entries could not be inspected or were outside the scan.").foregroundStyle(.secondary)
            }
            Button("Open Fresh Copy Review…") { pairToReview = pair }
                .disabled(!availablePairs.contains(pair))
            List {
                ForEach(preview.errors.indices, id: \.self) { index in
                    let failure = preview.errors[index]
                    Text("\(failure.side), \(failure.path): \(failure.message)").foregroundStyle(.red)
                }
                ForEach(entries.indices, id: \.self) { index in
                    let entry = entries[index]
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(entry.path, value: entry.status)
                        if let copy = entry.copy {
                            LabeledContent("Source", value: copy.source)
                            LabeledContent("New copy", value: copy.destination)
                        } else if let issue = entry.copyIssue {
                            Text(issue).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        }
    }
}
