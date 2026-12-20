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

    public var localIdentity: (device: UInt64, inode: UInt64)? {
        localRoot.map { ($0.device, $0.inode) }
    }
}

fileprivate struct LocalRoot: Codable, Equatable {
    let device: UInt64
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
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

        public init(previousDate: Date, logical: Bytes, allocated: Bytes) {
            self.previousDate = previousDate
            self.logical = logical
            self.allocated = allocated
        }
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
        let previous = samples.first { $0.root == root }
        if let previous, previous.date >= startedAt {
            return remember ? .overlappingBaselineKept : nil
        }

        let current = Sample(root: root, date: date, logical: summary.totals.logicalBytes,
                             allocated: summary.totals.allocatedBytes)
        if remember {
            var updated = samples.filter { $0.root != root }
            updated.insert(current, at: 0)
            let retained = Array(updated.prefix(32))
            guard let encoded = try? JSONEncoder().encode(retained) else { return nil }
            defaults.set(encoded, forKey: Self.key)
            samples = retained
        }
        if let previous {
            return .change(Change(previousDate: previous.date,
                                  logical: Bytes(previous: previous.logical, current: current.logical),
                                  allocated: Bytes(previous: previous.allocated, current: current.allocated)))
        }
        return remember ? .baselineSaved : nil
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
        samples = []
        revision += 1
    }
}
