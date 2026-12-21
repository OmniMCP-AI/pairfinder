import PaneNavigation
import SwiftUI

struct VideoVariantReviewRequest: Identifiable {
    let id = UUID()
    let files: [URL]
}

struct VideoVariantReviewSheet: View {
    let request: VideoVariantReviewRequest
    @Environment(\.dismiss) private var dismiss
    @State private var report: VideoVariantReview.Report?
    @State private var error: String?
    @State private var selectedPair: VideoVariantReview.Pair?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Video Variants").font(.headline)
            if let report {
                if report.pairs.isEmpty {
                    Text("No video pairs were available for this selection.")
                } else {
                    Text("Suggested groups have similar durations and close visual features in all three sampled frames of every pair. Play the full clips to check edits, audio, and quality.")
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
            } else if let error {
                Text(error).textSelection(.enabled)
                Spacer()
            } else {
                ProgressView("Sampling \(request.files.count) selected videos…")
                Spacer()
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 650, minHeight: 420)
        .sheet(item: $selectedPair) { pair in
            VideoVariantFramesSheet(pair: pair)
        }
        .task(id: request.id) {
            do {
                let result = try await VideoVariantReview.analyze(request.files)
                if !Task.isCancelled { report = result }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func pairRow(_ pair: VideoVariantReview.Pair) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                videoLabel(pair.left)
                videoLabel(pair.right)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                if let distance = pair.distance {
                    Text(pair.hasCloseVisualEvidence ? "Close sampled frames" : "Limited visual evidence")
                    Text("Mean distance \(distance, specifier: "%.2f")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !pair.hasSimilarDuration {
                    Text("Durations differ by \(pair.durationDifference, specifier: "%.2f") s")
                } else {
                    Text("\(pair.samples.count) of \(VideoVariantReview.sampleCount) frame pairs compared")
                }
                if !pair.samples.isEmpty {
                    Button("Review Frames…") { selectedPair = pair }
                        .accessibilityLabel("Review frames from \(pair.left.url.lastPathComponent) and \(pair.right.url.lastPathComponent)")
                }
            }
            .monospacedDigit()
        }
        .padding(.vertical, 4)
    }
}

private struct VideoVariantFramesSheet: View {
    let pair: VideoVariantReview.Pair
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Video Frame Samples").font(.headline)
            HStack(alignment: .top, spacing: 12) {
                videoLabel(pair.left).frame(maxWidth: .infinity, alignment: .leading)
                videoLabel(pair.right).frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(pair.samples) { sample in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Frame distance \(sample.distance, specifier: "%.2f")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(alignment: .top, spacing: 12) {
                                preview(sample.left, side: "Left")
                                preview(sample.right, side: "Right")
                            }
                        }
                    }
                }
            }
            if let candidate = pair.higherResolutionCandidate {
                Text("If playback confirms matching content, framing, and audio, consider keeping \(candidate.url.lastPathComponent) for its higher resolution.")
            }
            Text("Keep versions with meaningful differences. All selected files are preserved.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 550)
    }

    private func preview(_ frame: VideoVariantReview.Frame, side: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Image(decorative: frame.image, scale: 1)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 142)
            Text("\(side) at \(frame.time, specifier: "%.2f") s").font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func videoLabel(_ video: VideoVariantReview.Video) -> some View {
    VStack(alignment: .leading, spacing: 2) {
        Text(video.url.lastPathComponent)
        Text("\(video.width) × \(video.height) px · \(video.duration, specifier: "%.2f") s · \(video.encoding)")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
    .help(video.url.path)
}
