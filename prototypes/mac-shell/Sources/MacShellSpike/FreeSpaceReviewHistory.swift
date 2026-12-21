import Foundation
import PaneNavigation

struct FreeSpaceReviewHistory: Codable {
    private struct Review: Codable {
        let volume: String
        let source: TagCollectionSource
    }

    private static let limit = 32
    private var reviews: [Review] = []
    private var dismissedPaths: [String] = []
    private var legacyReview: TagCollectionSource?

    init(stored: Data, legacyDismissal: String) {
        if let history = try? JSONDecoder().decode(Self.self, from: stored) {
            self = history
        } else {
            // Older records have no volume identity. The caller checks the live volume before offering one.
            legacyReview = try? JSONDecoder().decode(TagCollectionSource.self, from: stored)
            if !legacyDismissal.isEmpty { dismissedPaths = [legacyDismissal] }
        }
    }

    func suggestion(on volume: String) -> TagCollectionSource? {
        guard let source = reviews.first(where: { $0.volume == volume })?.source ?? legacyReview,
              source.isGranted, !dismissedPaths.contains(source.path) else { return nil }
        return source
    }

    mutating func record(_ source: TagCollectionSource, on volume: String) {
        reviews.removeAll { $0.volume == volume }
        reviews.insert(Review(volume: volume, source: source), at: 0)
        if reviews.count > Self.limit { reviews.removeLast() }
        if legacyReview == source { legacyReview = nil }
    }

    mutating func dismiss(_ source: TagCollectionSource) {
        dismissedPaths.removeAll { $0 == source.path }
        dismissedPaths.insert(source.path, at: 0)
        if dismissedPaths.count > Self.limit { dismissedPaths.removeLast() }
    }
}
