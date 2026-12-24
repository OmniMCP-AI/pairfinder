import Foundation

/// One in-memory grant for a read-only check of a reviewed note and its saved sources.
struct ScheduledWikiReview {
    struct Request {
        fileprivate let id: UUID
        let arguments: [Data]
    }

    private static let interval: TimeInterval = 3600
    private var active: UUID?
    private(set) var scope: WikiSavedSourceScope?
    private(set) var topic = ""
    private(set) var nextRun: Date?
    private(set) var checkedAt: Date?
    private(set) var preview: String?
    private(set) var error: String?
    var isChecking: Bool { active != nil }
    var isPaused: Bool { scope != nil && nextRun == nil }

    mutating func authorize(_ scope: WikiSavedSourceScope, topic: String, at now: Date) {
        cancel()
        self.scope = scope
        self.topic = topic
        nextRun = now
    }

    mutating func pause() {
        cancel()
        nextRun = nil
    }

    mutating func resume(at now: Date) {
        if scope != nil { nextRun = now }
    }

    mutating func revoke() {
        pause()
        scope = nil
        topic = ""
    }

    mutating func cancel() {
        active = nil
        checkedAt = nil
        preview = nil
        error = nil
    }

    mutating func start(at now: Date, isStopped: Bool) -> Request? {
        guard !isStopped, !isChecking, let scope, let nextRun, nextRun <= now else { return nil }
        let id = UUID()
        active = id
        return Request(id: id, arguments: scope.previewArguments(topic: topic))
    }

    mutating func finish(_ request: Request, result: Result<Data, Error>, at now: Date, isStopped: Bool) {
        guard active == request.id else { return }
        cancel()
        guard !isStopped else { return }
        nextRun = now.addingTimeInterval(Self.interval)
        checkedAt = now
        switch result {
        case .success(let data):
            if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                preview = text
            } else {
                error = "PairFinder returned an unreadable preview."
            }
        case .failure(let failure):
            error = failure.localizedDescription
        }
    }
}
