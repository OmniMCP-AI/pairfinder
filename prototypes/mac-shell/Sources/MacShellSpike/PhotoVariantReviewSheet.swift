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
                    Text("Pairs are ranked by Vision distance. Lower values indicate closer visual features. Verify framing and edits in the overlay.")
                        .foregroundStyle(.secondary)
                }
                List {
                    ForEach(report.pairs) { pair in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                photoLabel(pair.left)
                                photoLabel(pair.right)
                            }
                            Spacer()
                            Text("Distance \(pair.distance, specifier: "%.2f")")
                                .monospacedDigit()
                            Button("Compare…") { selectedPair = pair }
                                .accessibilityLabel("Compare \(pair.left.url.lastPathComponent) and \(pair.right.url.lastPathComponent)")
                        }
                        .padding(.vertical, 4)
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
            Text("Review cropped or edited versions individually. All selected files are preserved.")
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
