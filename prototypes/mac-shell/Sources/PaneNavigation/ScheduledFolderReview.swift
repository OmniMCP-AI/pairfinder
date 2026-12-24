import Foundation

/// One explicit grant for hourly and event-driven, metadata-only reviews.
public struct ScheduledFolderReview: Codable, Sendable {
    public enum Trigger: String, Codable, Sendable {
        case scheduled, newFiles, volumeArrival, folderUnavailable, accessRevoked
    }

    public enum Outcome: Codable, Equatable, Sendable {
        case reviewed(files: Int, folders: Int, added: Int?, partial: Bool)
        case offline, expired, revoked
    }

    public struct Entry: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public let folder: String
        public let timestamp: Date
        public let trigger: Trigger
        public let outcome: Outcome
    }

    private static let interval: TimeInterval = 3600
    private enum VolumeArrival: Sendable { case pending, reported }

    private var grant: ScheduledReviewFolder?
    private var due: Date?
    private var offline = false
    private var volumeArrival: VolumeArrival?
    private var snapshot: ScheduledReviewFolder.Snapshot?
    private var lastCompleteSnapshot: ScheduledReviewFolder.Snapshot?
    public private(set) var isPaused = false
    public private(set) var isStopped = false
    public private(set) var history: [Entry] = []

    private enum CodingKeys: String, CodingKey {
        case grant, due, offline, isPaused, isStopped, history
    }

    public init() {}

    public var folder: String? { grant?.path }
    public var isActive: Bool { grant != nil && !isPaused && !isStopped }
    public var nextRun: Date? { isActive ? due : nil }

    public mutating func authorize(_ folder: URL, at now: Date) throws {
        let folder = try ScheduledReviewFolder(approving: folder)
        grant = folder
        isPaused = false
        due = now
        offline = false
        volumeArrival = nil
        snapshot = nil
        lastCompleteSnapshot = nil
    }

    public mutating func pause() {
        guard grant != nil else { return }
        isPaused = true
    }

    public mutating func resume(at now: Date) {
        guard grant != nil, isPaused else { return }
        isPaused = false
        due = now
    }

    public mutating func stop() { isStopped = true }

    public mutating func enable(at now: Date) {
        guard isStopped else { return }
        isStopped = false
        if grant != nil { due = now }
    }

    public mutating func revoke(at now: Date) {
        guard let grant else { return }
        record(.revoked, triggeredBy: .accessRevoked, folder: grant.path, at: now)
        clearGrant()
    }

    @discardableResult
    public mutating func volumeMounted(at path: String) -> Bool {
        guard isActive, grant?.mountPath == path, volumeArrival == nil else { return false }
        volumeArrival = .pending
        return true
    }

    @discardableResult
    public mutating func volumeUnmounted(at path: String, time now: Date) -> Bool {
        guard let grant, path == grant.mountPath else { return false }
        if isActive { markOffline(folder: grant.path, at: now) }
        else { volumeArrival = nil }
        return true
    }

    public mutating func inspect(at now: Date) throws {
        guard isActive, let grant else { return }
        let current: ScheduledReviewFolder.Snapshot
        do {
            current = try grant.inspect(previous: snapshot)
        } catch ScheduledReviewFolder.Access.unavailable {
            markOffline(folder: grant.path, at: now)
            if let due, due <= now { self.due = now.addingTimeInterval(Self.interval) }
            return
        } catch ScheduledReviewFolder.Access.expired {
            record(.expired, triggeredBy: .folderUnavailable, folder: grant.path, at: now)
            clearGrant()
            return
        }
        let added = current.additions(since: lastCompleteSnapshot)
        let scheduled = due.map { $0 <= now } ?? true
        let trigger: Trigger?
        if offline || volumeArrival == .pending {
            trigger = .volumeArrival
            volumeArrival = .reported
        }
        else if let added, added > 0 { trigger = .newFiles }
        else { trigger = scheduled ? .scheduled : nil }
        offline = false
        snapshot = current
        if !current.partial { lastCompleteSnapshot = current }
        if let trigger {
            record(.reviewed(files: current.files.count, folders: current.folders, added: added, partial: current.partial),
                   triggeredBy: trigger, folder: grant.path, at: now)
        }
        if scheduled { due = now.addingTimeInterval(Self.interval) }
    }

    private mutating func markOffline(folder: String, at now: Date) {
        volumeArrival = nil
        guard !offline else { return }
        offline = true
        record(.offline, triggeredBy: .folderUnavailable, folder: folder, at: now)
    }

    private mutating func clearGrant() {
        grant = nil
        due = nil
        offline = false
        volumeArrival = nil
        snapshot = nil
        lastCompleteSnapshot = nil
        isPaused = false
    }

    private mutating func record(_ outcome: Outcome, triggeredBy trigger: Trigger, folder: String, at time: Date) {
        history.insert(Entry(id: UUID(), folder: folder, timestamp: time, trigger: trigger, outcome: outcome), at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
    }
}
