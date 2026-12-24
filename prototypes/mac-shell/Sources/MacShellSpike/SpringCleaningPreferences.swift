import Darwin
import Foundation

enum DraftGrouping: String, Codable, CaseIterable {
    case customer, together

    var label: String {
        switch self {
        case .customer: return "Drafts under each customer"
        case .together: return "Drafts grouped together"
        }
    }

    var draftsWithCustomers: Bool { self == .customer }
}

// A confirmed grouping is only a default for an already requested review.
struct SpringCleaningPreferences {
    struct Preference: Identifiable, Equatable {
        let folder: Data
        let grouping: DraftGrouping

        var id: Data { folder }
        var path: String { String(decoding: folder, as: UTF8.self) }
    }

    private struct GroupingReview: Codable {
        let grouping: DraftGrouping
        let visit: UUID
        let repeated: Bool
    }

    private struct Folder: Codable {
        var confirmed: DraftGrouping?
        var correction: GroupingReview?
        var rememberedReview: GroupingReview?
        var dismissed: Set<DraftGrouping> = []
        var dismissedWorkflows: Set<DraftGrouping>?

        var isEmpty: Bool {
            confirmed == nil && correction == nil && rememberedReview == nil && dismissed.isEmpty && dismissedWorkflows?.isEmpty != false
        }
    }

    private struct State: Codable {
        var offersEnabled = true
        var workflowOffersEnabled: Bool?
        var folders: [Data: Folder] = [:]

        mutating func clearUnusedReviews() {
            guard workflowOffersEnabled != true else { return }
            folders = folders.compactMapValues { folder in
                var folder = folder
                if !offersEnabled { folder.correction = nil }
                folder.rememberedReview = nil
                return folder.isEmpty ? nil : folder
            }
        }
    }

    private static let key = "PairFinder.springCleaningPreferences"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private var state: State {
        get {
            guard let data = defaults.data(forKey: Self.key) else { return State() }
            return (try? JSONDecoder().decode(State.self, from: data)) ?? State()
        }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.key)
            }
        }
    }

    var offersEnabled: Bool {
        get { state.offersEnabled }
        nonmutating set {
            var updated = state
            updated.offersEnabled = newValue
            updated.clearUnusedReviews()
            state = updated
        }
    }

    var workflowOffersEnabled: Bool {
        get { state.workflowOffersEnabled == true }
        nonmutating set {
            var updated = state
            updated.workflowOffersEnabled = newValue
            updated.clearUnusedReviews()
            state = updated
        }
    }

    static func canonicalScope(for root: Data) -> Data? {
        guard root.first == 47, !root.contains(0) else { return nil }
        let path = root.map { CChar(bitPattern: $0) } + [0]
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let folder = Data(bytes: resolved, count: strlen(resolved))
        return String(data: folder, encoding: .utf8) == nil ? nil : folder
    }

    var saved: [Preference] {
        state.folders.compactMap { path, folder in
            folder.confirmed.map { Preference(folder: path, grouping: $0) }
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func preference(for folder: Data) -> Preference? {
        preference(for: folder, in: state)
    }

    private func preference(for folder: Data, in current: State) -> Preference? {
        var path = folder
        while let separator = path.lastIndex(of: 47) {
            if let grouping = current.folders[path]?.confirmed {
                return Preference(folder: path, grouping: grouping)
            }
            guard path.count > 1 else { break }
            path = Data(path.prefix(max(1, separator)))
        }
        return nil
    }

    func observe(_ grouping: DraftGrouping, in path: Data, visit: UUID, isCorrection: Bool = true) {
        var current = state
        var folder = current.folders[path] ?? Folder()
        let rememberedGrouping = preference(for: path, in: current)?.grouping
        let offerGrouping = current.offersEnabled && !folder.dismissed.contains(grouping)
        let offerWorkflow = current.workflowOffersEnabled == true && folder.dismissedWorkflows?.contains(grouping) != true
        if grouping == (rememberedGrouping ?? .together) {
            let reverted = isCorrection && folder.correction?.visit == visit
            let usesRememberedGrouping = offerWorkflow && rememberedGrouping == grouping
                && folder.rememberedReview?.visit != visit
            guard reverted || usesRememberedGrouping else { return }
            if reverted { folder.correction = nil }
            if usesRememberedGrouping {
                folder.rememberedReview = GroupingReview(
                    grouping: grouping, visit: visit, repeated: folder.rememberedReview?.grouping == grouping
                )
            }
        } else {
            guard isCorrection, offerGrouping || offerWorkflow else { return }
            if folder.correction?.visit == visit, folder.correction?.grouping == grouping { return }
            folder.correction = GroupingReview(grouping: grouping, visit: visit, repeated: folder.correction?.grouping == grouping)
        }
        current.folders[path] = folder.isEmpty ? nil : folder
        state = current
    }

    func suggestion(in path: Data, visit: UUID) -> DraftGrouping? {
        let current = state
        guard current.offersEnabled, let folder = current.folders[path], let correction = folder.correction,
              correction.visit == visit, correction.repeated, !folder.dismissed.contains(correction.grouping),
              (preference(for: path, in: current)?.grouping ?? .together) != correction.grouping else { return nil }
        return correction.grouping
    }

    func workflowSuggestion(in path: Data, visit: UUID) -> DraftGrouping? {
        let current = state
        guard current.workflowOffersEnabled == true, let folder = current.folders[path] else { return nil }
        if let correction = folder.correction, correction.visit == visit, correction.repeated,
           folder.dismissedWorkflows?.contains(correction.grouping) != true {
            return correction.grouping
        }
        guard let review = folder.rememberedReview, review.visit == visit, review.repeated,
              preference(for: path, in: current)?.grouping == review.grouping,
              folder.dismissedWorkflows?.contains(review.grouping) != true else { return nil }
        return review.grouping
    }

    func dismissWorkflowSuggestion(_ grouping: DraftGrouping, in path: Data, visit: UUID) {
        guard workflowSuggestion(in: path, visit: visit) == grouping else { return }
        var current = state
        var folder = current.folders[path] ?? Folder()
        folder.dismissedWorkflows = (folder.dismissedWorkflows ?? []).union([grouping])
        current.folders[path] = folder
        state = current
    }

    func remember(_ grouping: DraftGrouping, in path: Data, visit: UUID) {
        guard suggestion(in: path, visit: visit) == grouping else { return }
        var current = state
        var folder = current.folders[path] ?? Folder()
        folder.confirmed = grouping
        folder.rememberedReview = nil
        if current.workflowOffersEnabled != true { folder.correction = nil }
        current.folders[path] = folder
        state = current
    }

    func decline(_ grouping: DraftGrouping, in path: Data, visit: UUID) {
        guard suggestion(in: path, visit: visit) == grouping else { return }
        var current = state
        var folder = current.folders[path] ?? Folder()
        folder.dismissed.insert(grouping)
        if current.workflowOffersEnabled != true { folder.correction = nil }
        current.folders[path] = folder
        state = current
    }

    func edit(_ grouping: DraftGrouping, at path: Data) {
        var current = state
        guard var folder = current.folders[path], folder.confirmed != nil else { return }
        folder.confirmed = grouping
        folder.correction = nil
        folder.rememberedReview = nil
        current.folders[path] = folder
        state = current
    }

    func forget(at path: Data) {
        var current = state
        guard var folder = current.folders[path], folder.confirmed != nil else { return }
        folder.confirmed = nil
        folder.correction = nil
        folder.rememberedReview = nil
        current.folders[path] = folder.isEmpty ? nil : folder
        state = current
    }

    func resetSuggestions() {
        var current = state
        current.folders = current.folders.compactMapValues { folder in
            folder.confirmed.map { Folder(confirmed: $0) }
        }
        state = current
    }
}
