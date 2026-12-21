import Foundation
import PaneNavigation

struct FreeSpaceReviewHistory: Codable {
    private struct Review: Codable, Equatable {
        let volume: String
        let source: TagCollectionSource
    }

    private static let limit = 32
    private var reviews: [Review] = []
    private var dismissals: [Review] = []
    private var legacyReview: TagCollectionSource?
    private var legacyDismissedPath: String?

    init(stored: Data, legacyDismissal: String) {
        if let history = try? JSONDecoder().decode(Self.self, from: stored) {
            self = history
        } else {
            // Older records have no volume identity. The caller checks the live volume before offering one.
            legacyReview = try? JSONDecoder().decode(TagCollectionSource.self, from: stored)
            if !legacyDismissal.isEmpty { legacyDismissedPath = legacyDismissal }
        }
    }

    func suggestion(on volume: String) -> TagCollectionSource? {
        guard let source = reviews.first(where: { $0.volume == volume })?.source ?? legacyReview,
              source.isGranted,
              source.path != legacyDismissedPath,
              !dismissals.contains(Review(volume: volume, source: source)) else { return nil }
        return source
    }

    mutating func record(_ source: TagCollectionSource, on volume: String) {
        reviews.removeAll { $0.volume == volume }
        reviews.insert(Review(volume: volume, source: source), at: 0)
        if reviews.count > Self.limit { reviews.removeLast() }
        if legacyReview == source { legacyReview = nil }
    }

    mutating func dismiss(_ source: TagCollectionSource, on volume: String) {
        let dismissed = Review(volume: volume, source: source)
        dismissals.removeAll { $0 == dismissed }
        dismissals.insert(dismissed, at: 0)
        if dismissals.count > Self.limit { dismissals.removeLast() }
    }
}
