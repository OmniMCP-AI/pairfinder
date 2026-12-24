import PaneNavigation
import SwiftUI
import UniformTypeIdentifiers

struct PhotoVariantReviewRequest: Identifiable {
    let id = UUID()
    let files: [URL]
}

struct PhotoVariantReviewSheet: View {
    let request: PhotoVariantReviewRequest
    @Environment(\.dismiss) private var dismiss
    @State private var report: PhotoVariantReview.Report?
    @State private var error: String?
    @State private var selectedPair: PhotoVariantReview.Pair?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Photo Variants").font(.headline)
            if let report {
                if report.pairs.isEmpty {
                    Text("No visual comparisons were available for this selection.")
                } else {
                    Text("Suggested groups share close visual features across every pair. Use the overlay to check framing and edits before choosing what to keep.")
                        .foregroundStyle(.secondary)
                }
                List {
                    ForEach(report.groups) { group in
                        Section("Possible variants · \(group.files.count) files") {
                            ForEach(group.pairs) { pair in pairRow(pair) }
                        }
                    }
                    if !report.otherPairs.isEmpty {
                        Section("Other comparisons") {
                            ForEach(report.otherPairs) { pair in pairRow(pair) }
                        }
                    }
                    if !report.skipped.isEmpty {
                        Section("Skipped files") {
                            ForEach(report.skipped) { skipped in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(skipped.url.lastPathComponent)
                                    Text(skipped.reason).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if report.unavailablePairs > 0 {
                    Text("Visual distance unavailable for \(report.unavailablePairs) pairs.")
                        .foregroundStyle(.secondary)
                }
            } else if let error {
                Text(error).textSelection(.enabled)
                Spacer()
            } else {
                ProgressView("Analyzing \(request.files.count) selected files…")
                Spacer()
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 420)
        .sheet(item: $selectedPair) { pair in
            PhotoVariantPairSheet(pair: pair)
        }
        .task(id: request.id) {
            let files = request.files
            let worker = Task.detached(priority: .userInitiated) {
                try PhotoVariantReview.analyze(files)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                if !Task.isCancelled { report = result }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func pairRow(_ pair: PhotoVariantReview.Pair) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                photoLabel(pair.left)
                photoLabel(pair.right)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(pair.hasCloseVisualEvidence ? "Close visual features" : "Limited visual evidence")
                Text("Vision distance \(pair.distance, specifier: "%.2f")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Button("Compare…") { selectedPair = pair }
                .accessibilityLabel("Compare \(pair.left.url.lastPathComponent) and \(pair.right.url.lastPathComponent)")
        }
        .padding(.vertical, 4)
    }
}

private struct PhotoVariantPairSheet: View {
    let pair: PhotoVariantReview.Pair
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Photo Variant Overlay").font(.headline)
            HStack(alignment: .top, spacing: 24) {
                photoLabel(pair.left, side: "Left")
                photoLabel(pair.right, side: "Right")
            }
            AlignedImageOverlay(left: pair.left.image, right: pair.right.image)
            if let candidate = pair.higherResolutionWithMatchingAspectRatio {
                Text("If the framing and edits match, consider keeping \(candidate.url.lastPathComponent) for its higher resolution.")
            }
            Text("Compare crop, edits, and image quality. Keep versions with meaningful differences. All selected files are preserved.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 580, minHeight: 480)
    }
}

private func photoLabel(_ photo: PhotoVariantReview.Photo, side: String? = nil) -> some View {
    let image = photo.image
    let format = image.contentType.localizedDescription ?? image.contentType.identifier
    return VStack(alignment: .leading, spacing: 2) {
        if let side { Text(side).font(.caption).foregroundStyle(.secondary) }
        Text(photo.url.lastPathComponent)
        Text("\(image.width) × \(image.height) px · \(format)")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
    .help(photo.url.path)
}
