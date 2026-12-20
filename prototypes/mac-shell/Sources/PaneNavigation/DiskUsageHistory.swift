import Combine
import Foundation

public struct DiskUsageTotals: Decodable {
    public var logicalBytes: UInt64 = 0
    public var allocatedBytes: UInt64 = 0
    public var files: UInt64 = 0
    public var entries: UInt64 = 0
    public var gaps: UInt64 = 0

    public init() {}
}

public struct DiskUsageSummary: Decodable {
    public enum Status: String, Decodable { case complete, partial, cancelled }
    public let status: Status
    public let totals: DiskUsageTotals
    fileprivate let localRoot: LocalRoot?
    fileprivate let subtrees: [SubtreeSample]?

    public var localIdentity: (device: UInt64, inode: UInt64)? {
        localRoot.map { ($0.device, $0.inode) }
    }
}

fileprivate struct LocalRoot: Codable, Equatable {
    let device: UInt64
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let volume: [UInt32]?

    func matches(_ current: LocalRoot) -> Bool {
        device == current.device && inode == current.inode && birthSeconds == current.birthSeconds
            && birthNanoseconds == current.birthNanoseconds && (volume == nil || volume == current.volume)
    }
}

fileprivate struct SubtreeSample: Codable {
    let name: Data
    let identity: LocalRoot?
    let logical: UInt64
    let allocated: UInt64
    let hasHardLinks: Bool

    private enum CodingKeys: String, CodingKey { case name, identity, logical, allocated, hasHardLinks }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // The adapter sends raw Unix filename bytes. History stores them as base64.
        if let encoded = try? values.decode(Data.self, forKey: .name) {
            name = encoded
        } else {
            name = Data(try values.decode([UInt8].self, forKey: .name))
        }
        identity = try values.decodeIfPresent(LocalRoot.self, forKey: .identity)
        logical = try values.decode(UInt64.self, forKey: .logical)
        allocated = try values.decode(UInt64.self, forKey: .allocated)
        hasHardLinks = try values.decode(Bool.self, forKey: .hasHardLinks)
    }
}

@MainActor
public final class DiskUsageHistory: ObservableObject {
    public static let shared = DiskUsageHistory(defaults: .standard)

    public enum Observation: Equatable {
        case baselineSaved
        case change(Change)
        case overlappingBaselineKept
    }

    public struct Change: Equatable {
        public let previousDate: Date
        public let logical: Bytes
        public let allocated: Bytes
        /// Nil when the scans lack comparable child folders. Unchanged folders are omitted.
        public let subtrees: [SubtreeChange]?

        public init(previousDate: Date, logical: Bytes, allocated: Bytes, subtrees: [SubtreeChange]? = nil) {
            self.previousDate = previousDate
            self.logical = logical
            self.allocated = allocated
            self.subtrees = subtrees
        }
    }

    public struct SubtreeChange: Equatable, Identifiable {
        public enum Unavailable: Equatable {
            case absentBefore, absentNow, replaced, identityUnavailable, hardLinks
        }

        public enum Result: Equatable {
            case change(logical: Bytes, allocated: Bytes)
            case unavailable(Unavailable)
        }

        public let name: Data
        public let result: Result
        public var id: Data { name }
    }

    public enum Bytes: Equatable {
        case increased(UInt64), decreased(UInt64), unchanged

        fileprivate init(previous: UInt64, current: UInt64) {
            if current > previous { self = .increased(current - previous) }
            else if current < previous { self = .decreased(previous - current) }
            else { self = .unchanged }
        }
    }

    private struct Sample: Codable {
        let root: LocalRoot
        let date: Date
        let logical: UInt64
        let allocated: UInt64
        let subtrees: [SubtreeSample]?

        func changes(from previous: Sample) -> [SubtreeChange]? {
            guard let volume = root.volume, volume == previous.root.volume,
                  let subtrees, let previousSubtrees = previous.subtrees else { return nil }
            let before = Dictionary(previousSubtrees.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            let after = Dictionary(subtrees.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            return Set(before.keys).union(after.keys).sorted { $0.lexicographicallyPrecedes($1) }.compactMap { name in
                let result = Self.subtreeChange(from: before[name], to: after[name])
                return result.map { SubtreeChange(name: name, result: $0) }
            }
        }

        private static func subtreeChange(from before: SubtreeSample?, to after: SubtreeSample?) -> SubtreeChange.Result? {
            guard let before else { return .unavailable(.absentBefore) }
            guard let after else { return .unavailable(.absentNow) }
            guard let previous = before.identity, let current = after.identity else {
                return .unavailable(.identityUnavailable)
            }
            guard previous == current else { return .unavailable(.replaced) }
            guard !before.hasHardLinks, !after.hasHardLinks else { return .unavailable(.hardLinks) }
            let logical = Bytes(previous: before.logical, current: after.logical)
            let allocated = Bytes(previous: before.allocated, current: after.allocated)
            if logical == .unchanged && allocated == .unchanged { return nil }
            return .change(logical: logical, allocated: allocated)
        }
    }

    private static let key = "PairFinder.diskUsageBaselines"
    private let defaults: UserDefaults
    @Published private var samples: [Sample]
    @Published public private(set) var revision = 0
    public var hasHistory: Bool { !samples.isEmpty }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        samples = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Sample].self, from: $0) } ?? []
    }

    public func observe(_ summary: DiskUsageSummary, remember: Bool, startedAt: Date, revision: Int,
                        at date: Date = Date()) -> Observation? {
        guard revision == self.revision, summary.status == .complete, summary.totals.gaps == 0,
              let root = summary.localRoot else { return nil }
        let previous = samples.first { $0.root.matches(root) }
        if let previous, previous.date >= startedAt {
            return remember ? .overlappingBaselineKept : nil
        }

        let current = Sample(root: root, date: date, logical: summary.totals.logicalBytes,
                             allocated: summary.totals.allocatedBytes, subtrees: summary.subtrees)
        if remember {
            var updated = samples.filter { !$0.root.matches(root) }
            updated.insert(current, at: 0)
            let retained = Array(updated.prefix(32))
            guard let encoded = try? JSONEncoder().encode(retained) else { return nil }
            defaults.set(encoded, forKey: Self.key)
            samples = retained
        }
        if let previous {
            return .change(Change(previousDate: previous.date,
                                  logical: Bytes(previous: previous.logical, current: current.logical),
                                  allocated: Bytes(previous: previous.allocated, current: current.allocated),
                                  subtrees: current.changes(from: previous)))
        }
        return remember ? .baselineSaved : nil
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
        samples = []
        revision += 1
    }
}
