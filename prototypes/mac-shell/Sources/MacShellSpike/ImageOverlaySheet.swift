import AppKit
import CoreGraphics
import PaneNavigation
import SwiftUI

@MainActor
final class ImageOverlayModel: ObservableObject {
    struct Pair {
        let left: ComparisonImage
        let right: ComparisonImage
    }

    struct Failure: Error {
        let side: String
        let file: URL
        let reason: String

        var title: String { "\(side) image “\(file.lastPathComponent)”" }
    }

    @Published private(set) var pair: Pair?
    @Published private(set) var failure: Failure?
    @Published private(set) var loading = false

    func load(left: URL, right: URL) {
        guard !loading else { return }
        loading = true
        pair = nil
        failure = nil
        Task {
            let result = await Task.detached {
                Self.loadImage(left, side: "Left").flatMap { leftImage in
                    Self.loadImage(right, side: "Right").map { Pair(left: leftImage, right: $0) }
                }
            }.value
            loading = false
            switch result {
            case .success(let pair): self.pair = pair
            case .failure(let failure): self.failure = failure
            }
        }
    }

    nonisolated private static func loadImage(_ file: URL, side: String) -> Result<ComparisonImage, Failure> {
        Result { try ComparisonImage.load(file) }.mapError {
            Failure(side: side, file: file, reason: $0.localizedDescription)
        }
    }
}

struct ImageOverlaySheet: View {
    @ObservedObject var model: ImageOverlayModel
    @Environment(\.dismiss) private var dismiss
    @State private var distance: Float?
    @State private var assessing = false
    @State private var assessmentUnavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Image Overlay").font(.headline)
            if model.loading {
                ProgressView("Reading images…")
                Spacer()
            } else if let pair = model.pair {
                Text("Left \(pair.left.width) × \(pair.left.height) px · Right \(pair.right.width) × \(pair.right.height) px")
                AlignedImageOverlay(left: pair.left, right: pair.right)
                if let distance {
                    Text("Visual distance \(distance, specifier: "%.2f"). Lower values indicate closer visual features.")
                    Text("Use the overlay to check crops and edits. Resolution and similarity alone cannot identify the original.")
                        .foregroundStyle(.secondary)
                } else if assessmentUnavailable {
                    Text("Visual similarity is unavailable. You can still compare the images in the overlay.")
                        .foregroundStyle(.secondary)
                } else {
                    Button(assessing ? "Assessing…" : "Assess Visual Similarity") {
                        assessing = true
                    }
                    .disabled(assessing)
                    .task(id: assessing) {
                        guard assessing else { return }
                        let result = await Task.detached(priority: .userInitiated) {
                            try? pair.left.visualDistance(to: pair.right)
                        }.value
                        guard !Task.isCancelled else { return }
                        assessing = false
                        distance = result
                        assessmentUnavailable = result == nil
                    }
                }
            } else if let failure = model.failure {
                VStack(alignment: .leading, spacing: 4) {
                    Text(failure.title).font(.subheadline.weight(.semibold))
                    Text(failure.reason)
                }
                .textSelection(.enabled)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([failure.file])
                }
                Spacer()
            } else {
                Text("Select an image in each pane and try again.")
                Spacer()
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 460)
    }
}

struct AlignedImageOverlay: View {
    let left: CGImage
    let right: CGImage
    @State private var opacity = 0.5
    @State private var horizontalOffset = 0.0
    @State private var verticalOffset = 0.0

    init(left: ComparisonImage, right: ComparisonImage) {
        self.init(left: left.image, right: right.image)
    }

    init(left: CGImage, right: CGImage) {
        self.left = left
        self.right = right
    }

    var body: some View {
        ZStack {
            Image(decorative: left, scale: 1)
                .resizable().scaledToFit()
            Image(decorative: right, scale: 1)
                .resizable().scaledToFit()
                .opacity(opacity)
                .offset(x: horizontalOffset, y: verticalOffset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityLabel("Centered comparison overlay")
        Slider(value: $opacity, in: 0...1) { Text("Right image opacity") }
            .accessibilityLabel("Right image opacity")
        Slider(value: $horizontalOffset, in: -120...120) { Text("Horizontal alignment") }
            .accessibilityLabel("Horizontal alignment")
        Slider(value: $verticalOffset, in: -120...120) { Text("Vertical alignment") }
            .accessibilityLabel("Vertical alignment")
        Button("Reset Alignment") {
            horizontalOffset = 0
            verticalOffset = 0
        }
    }
}
