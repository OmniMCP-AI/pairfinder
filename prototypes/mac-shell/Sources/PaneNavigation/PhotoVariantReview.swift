import Foundation
import Vision

/// Read-only, local review of explicitly selected still images.
public enum PhotoVariantReview {
    public static let maximumFiles = 12

    public struct Photo: Sendable {
        public let url: URL
        public let image: ComparisonImage
    }

    public struct Pair: Identifiable, Sendable {
        public let left: Photo
        public let right: Photo
        public let distance: Float

        public var id: [URL] { [left.url, right.url] }
        public var hasCloseVisualEvidence: Bool { ComparisonImage.hasCloseVariantDistance(distance) }

        /// A candidate only if the user confirms the same framing and edits.
        public var higherResolutionWithMatchingAspectRatio: Photo? {
            let a = left.image
            let b = right.image
            guard hasCloseVisualEvidence, a.width != b.width, a.width * b.height == b.width * a.height else { return nil }
            return a.width > b.width ? left : right
        }
    }

    public struct Skipped: Identifiable, Sendable {
        public let url: URL
        public let reason: String
        public var id: URL { url }
    }

    public struct Report: Sendable {
        public let pairs: [Pair]
        public let groups: [MediaVariantGroup<Pair>]
        public let otherPairs: [Pair]
        public let skipped: [Skipped]
        public let unavailablePairs: Int
    }

    /// Group close matches and keep all measurable pairs available for inspection.
    public static func analyze(_ files: [URL]) throws -> Report {
        try Task.checkCancellation()
        guard (2...maximumFiles).contains(files.count), Set(files).count == files.count else {
            throw ReviewError.selection
        }
        var photos: [(Photo, VNFeaturePrintObservation)] = []
        var skipped: [Skipped] = []
        for file in files {
            try Task.checkCancellation()
            do {
                let result = try autoreleasepool {
                    let image = try ComparisonImage.load(file, thumbnailLimit: 768, localOnly: true)
                    try Task.checkCancellation()
                    return (Photo(url: file, image: image), try image.featurePrint())
                }
                photos.append(result)
            } catch {
                try Task.checkCancellation()
                skipped.append(Skipped(url: file, reason: error.localizedDescription))
            }
        }

        var pairs: [Pair] = []
        var unavailablePairs = 0
        for (index, left) in photos.enumerated() {
            for right in photos.dropFirst(index + 1) {
                try Task.checkCancellation()
                if let distance = try? ComparisonImage.visualDistance(left.1, right.1) {
                    pairs.append(Pair(left: left.0, right: right.0, distance: distance))
                } else {
                    unavailablePairs += 1
                }
            }
        }
        try Task.checkCancellation()
        pairs.sort { $0.distance < $1.distance }
        let review = MediaVariantGroup.review(pairs: pairs, files: files, supportsGrouping: \.hasCloseVisualEvidence)
        return Report(pairs: pairs, groups: review.groups, otherPairs: review.otherPairs,
                      skipped: skipped, unavailablePairs: unavailablePairs)
    }

    private enum ReviewError: LocalizedError {
        case selection

        var errorDescription: String? {
            "Select 2 to \(maximumFiles) distinct local images to compare."
        }
    }
}
