import Foundation

/// The schedule holds one exact saved-pair grant and a read-only result.
public struct ScheduledPairReview {
    public struct Request {
        fileprivate let id: UUID
        public let arguments: [Data]
    }

    public struct Preview: Decodable {
        public struct Entry: Decodable {
            public struct Impact: Decodable {
                public let direction: CopyDirection
                public let source: String
                public let destination: String
            }

            public let path: String
            public let status: String
            public let copy: Impact?
            public let copyIssue: String?
        }

        public struct Failure: Decodable {
            public let path: String
            public let side: String
            public let message: String
        }

        public let complete: Bool
        public let entries: [Entry]
        public let errors: [Failure]
    }

    private enum AuthorizationError: LocalizedError {
        case invalidPair

        var errorDescription: String? { "Authorize the folders in Compare Folders before scheduling a recheck." }
    }

    private static let interval: TimeInterval = 3600
    private var active: UUID?
    public private(set) var pair: SavedComparisonPair?
    public private(set) var nextRun: Date?
    public private(set) var checkedAt: Date?
    public private(set) var preview: Preview?
    public private(set) var message: String?
    public var isChecking: Bool { active != nil }

    public init() {}

    public mutating func authorize(_ pair: SavedComparisonPair, at now: Date) throws {
        guard pair.recheckArguments != nil else { throw AuthorizationError.invalidPair }
        cancel()
        self.pair = pair
        nextRun = now
    }

    public mutating func revoke() {
        cancel()
        pair = nil
        nextRun = nil
    }

    public mutating func cancel() {
        active = nil
        preview = nil
        checkedAt = nil
        message = nil
    }

    public mutating func resume(at now: Date) {
        if pair != nil { nextRun = now }
    }

    @discardableResult
    public mutating func volumeUnmounted(_ path: String, at now: Date) -> Bool {
        guard coversVolume(path) else { return false }
        cancel()
        message = "A saved folder’s volume disconnected."
        nextRun = now.addingTimeInterval(Self.interval)
        return true
    }

    public mutating func volumeMounted(_ path: String, at now: Date) {
        if coversVolume(path), !isChecking { resume(at: now) }
    }

    private func coversVolume(_ path: String) -> Bool {
        guard let pair, !path.isEmpty else { return false }
        let volume = Data(path.utf8)
        let prefix = path == "/" ? volume : Data((path + "/").utf8)
        return [pair.left, pair.right].contains { $0 == volume || $0.starts(with: prefix) }
    }

    public mutating func validate(against savedPairs: [SavedComparisonPair]) {
        guard let pair, !savedPairs.contains(pair) else { return }
        revoke()
        message = "The saved pair changed or was removed. Authorize its schedule again."
    }

    public mutating func start(at now: Date, savedPairs: [SavedComparisonPair], isStopped: Bool,
                               immediately: Bool = false) -> Request? {
        validate(against: savedPairs)
        guard !isStopped, !isChecking, let nextRun, immediately || nextRun <= now,
              let arguments = pair?.recheckArguments else { return nil }
        cancel()
        let id = UUID()
        active = id
        return Request(id: id, arguments: arguments + [Data("--scheduled-preview".utf8)])
    }

    public mutating func finish(_ request: Request, result: Result<Data, Error>, at now: Date,
                                savedPairs: [SavedComparisonPair], isStopped: Bool) {
        validate(against: savedPairs)
        guard active == request.id else { return }
        cancel()
        guard !isStopped else { return }
        nextRun = now.addingTimeInterval(Self.interval)
        checkedAt = now
        do {
            preview = try JSONDecoder().decode(Preview.self, from: result.get())
        } catch {
            message = error.localizedDescription
        }
    }
}
