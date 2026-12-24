import Foundation
import PaneNavigation
import SwiftUI

struct PDFOverlaySheet: View {
    private struct Pages: Equatable {
        var left = 1
        var right = 1
    }

    let left: URL
    let right: URL
    @Environment(\.dismiss) private var dismiss
    @State private var pages = Pages()
    @State private var document: PDFComparison?
    @State private var overlay: PDFComparison.Overlay?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PDF Overlay").font(.headline)
            LabeledContent("Left", value: left.lastPathComponent).textSelection(.enabled)
            LabeledContent("Right", value: right.lastPathComponent).textSelection(.enabled)
            if let document {
                HStack {
                    Stepper("Left page \(pages.left) of \(document.leftPageCount)",
                            value: $pages.left, in: 1...document.leftPageCount)
                    Stepper("Right page \(pages.right) of \(document.rightPageCount)",
                            value: $pages.right, in: 1...document.rightPageCount)
                }
                .disabled(loading)
            }
            ZStack {
                if let overlay {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Left \(dimensions(overlay.leftSize)) · Right \(dimensions(overlay.rightSize))")
                            .foregroundStyle(.secondary)
                        AlignedImageOverlay(left: overlay.left, right: overlay.right)
                    }
                    .opacity(loading ? 0.25 : 1)
                    .disabled(loading)
                    .accessibilityHidden(loading)
                }
                if loading {
                    ProgressView(document == nil ? "Reading PDFs…" : "Rendering selected pages…")
                } else if let error {
                    Text(error).textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 540)
        .task(id: pages) { await preview(pages) }
    }

    private func dimensions(_ size: CGSize) -> String {
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
        return "\(Double(size.width).formatted(format)) × \(Double(size.height).formatted(format)) pt"
    }

    @MainActor
    private func preview(_ selection: Pages) async {
        guard !Task.isCancelled, selection == pages else { return }
        loading = true
        error = nil
        let existing = document
        let left = left
        let right = right
        let task = Task.detached(priority: .userInitiated) {
            let comparison = try existing ?? PDFComparison(left: left, right: right)
            return (comparison, Result { try comparison.overlay(leftPage: selection.left, rightPage: selection.right) })
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, selection == pages else { return }
        loading = false
        do {
            let (comparison, rendered) = try result.get()
            document = comparison
            overlay = try rendered.get()
        } catch {
            overlay = nil
            self.error = error.localizedDescription
        }
    }
}
