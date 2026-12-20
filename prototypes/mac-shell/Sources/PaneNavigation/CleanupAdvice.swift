import Foundation
import UniformTypeIdentifiers

public struct CleanupAdvice {
    public enum Kind: String {
        case keep = "Keep", review = "Review", archive = "Consider external archive"
    }

    public enum Choice: String, Codable { case keep, dismiss, replaceable }

    public enum Role {
        case ordinary, photograph, replaceableDownload, preservedOriginal, draft

        public init(filename: String, inDownloads: Bool) {
            let ext = (filename as NSString).pathExtension.lowercased()
            if UTType(filenameExtension: ext)?.conforms(to: .image) == true {
                self = .photograph
            } else if inDownloads && ["dmg", "pkg"].contains(ext) {
                self = .replaceableDownload
            } else {
                self = .ordinary
            }
        }
    }

    public struct Item: Identifiable {
        public let path: [String]
        public let bytes: UInt64
        public let role: Role
        public let choice: Choice?
        public var id: Data { CleanupAdvice.pathID(path) }

        public init(path: [String], bytes: UInt64, role: Role, choice: Choice?) {
            self.path = path
            self.bytes = bytes
            self.role = role
            self.choice = choice
        }
    }

    public struct Group: Decodable {
        public let fileBytes: UInt64
        public let paths: [String]

        public init(fileBytes: UInt64, paths: [String]) {
            self.fileBytes = fileBytes
            self.paths = paths
        }
    }

    public struct Recommendation: Identifiable {
        public let item: Item
        public let kind: Kind
        public let reason: String
        public let candidateBytes: UInt64
        public var id: Data { item.id }
    }

    public let recommendations: [Recommendation]
    public var candidateBytes: UInt64 { candidateBytes(for: Set(recommendations.map(\.id))) }

    public static func pathID(_ components: [String]) -> Data {
        Data(components.joined(separator: "/").utf8)
    }

    public func candidateBytes(for selection: Set<Data>) -> UInt64 {
        recommendations.filter { selection.contains($0.id) }.reduce(0) { total, advice in
            let result = total.addingReportingOverflow(advice.candidateBytes)
            return result.overflow ? .max : result.partialValue
        }
    }

    public init(items: [Item], groups: [Group]) {
        let byPath = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var retained = Set<Data>()
        var duplicates = Set<Data>()
        for group in groups {
            let members = group.paths.compactMap { path -> Item? in
                let item = byPath[Data(path.utf8)]
                return item?.bytes == group.fileBytes && item?.choice != .dismiss ? item : nil
            }
            guard members.count >= 2 else { continue }
            let keeper = members.first { $0.choice == .keep || $0.role == .preservedOriginal }
                ?? members.first { $0.choice != .replaceable }
                ?? members[0]
            retained.insert(keeper.id)
            duplicates.formUnion(members.map(\.id).filter { $0 != keeper.id })
        }

        recommendations = items.compactMap { item -> Recommendation? in
            if item.choice == .dismiss { return nil }
            let verdict: (Kind, String)
            if item.choice == .keep {
                verdict = (.keep, "You chose to keep this path.")
            } else if item.role == .preservedOriginal {
                verdict = (.keep, "Spring Cleaning identified this as a record or original to preserve.")
            } else if retained.contains(item.id) {
                verdict = (.keep, "Retain a copy from this byte-for-byte matching group. Check which location and metadata matter.")
            } else if duplicates.contains(item.id) {
                let evidence = item.choice == .replaceable ? "You marked this file as replaceable. " : ""
                verdict = (.review, evidence + "The scan verified a byte-for-byte match. Check which copy you need, including its location and metadata.")
            } else if item.choice == .replaceable {
                verdict = (.archive, "You marked this file as replaceable. Check that the available copy includes the version you need.")
            } else {
                switch item.role {
                case .photograph:
                    verdict = (.keep, "This may be an original photo. No duplicate in the review was verified for this path.")
                case .replaceableDownload:
                    verdict = (.archive, "This looks like an installer in Downloads. Confirm you can obtain it again or have an external copy.")
                case .draft:
                    verdict = (.archive, "Spring Cleaning identified a draft by name. Confirm it has no unique edits and is backed up.")
                case .ordinary, .preservedOriginal:
                    verdict = (.review, "The scan could not establish whether this file is replaceable. Check its contents and purpose.")
                }
            }
            let contributes = verdict.0 != .keep && (verdict.0 == .archive || duplicates.contains(item.id))
            return Recommendation(item: item, kind: verdict.0, reason: verdict.1,
                                  candidateBytes: contributes ? item.bytes : 0)
        }
    }
}

public struct CleanupSpaceComparison: Equatable {
    public struct Reading: Equatable {
        public let volume: String
        public let capacity: UInt64
        public let free: UInt64

        public init(volume: String, capacity: UInt64, free: UInt64) {
            self.volume = volume
            self.capacity = capacity
            self.free = free
        }
    }

    public enum Change: Equatable {
        case more(UInt64), less(UInt64), unchanged
    }

    public let estimate: UInt64
    public let before: Reading
    public let after: Reading
    public let measured: Change
    public let retainedInRecovery: Bool

    public init?(estimate: UInt64, before: Reading, after: Reading, sameVolumeRecovery: Bool) {
        guard before.volume == after.volume, before.capacity == after.capacity,
              before.capacity > 0, before.free <= before.capacity, after.free <= after.capacity else { return nil }
        self.estimate = estimate
        self.before = before
        self.after = after
        retainedInRecovery = sameVolumeRecovery
        if after.free > before.free { measured = .more(after.free - before.free) }
        else if before.free > after.free { measured = .less(before.free - after.free) }
        else { measured = .unchanged }
    }
}
