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

    private struct Correction: Codable {
        let grouping: DraftGrouping
        let visit: UUID
        let repeated: Bool
    }

    private struct Folder: Codable {
        var confirmed: DraftGrouping?
        var correction: Correction?
        var dismissed: Set<DraftGrouping> = []
    }

    private struct State: Codable {
        var offersEnabled = true
        var folders: [Data: Folder] = [:]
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
            if !newValue {
                updated.folders = updated.folders.compactMapValues { folder in
                    var folder = folder
                    folder.correction = nil
                    return folder.confirmed != nil || !folder.dismissed.isEmpty ? folder : nil
                }
            }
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

    func observe(_ grouping: DraftGrouping, in path: Data, visit: UUID) {
        var current = state
        var folder = current.folders[path] ?? Folder()
        let currentGrouping = preference(for: path, in: current)?.grouping ?? .together
        guard current.offersEnabled else { return }
        if grouping == currentGrouping {
            guard folder.correction?.visit == visit else { return }
            folder.correction = nil
            current.folders[path] = folder.confirmed == nil && folder.dismissed.isEmpty ? nil : folder
            state = current
            return
        }
        guard !folder.dismissed.contains(grouping), folder.correction?.visit != visit else { return }
        folder.correction = Correction(grouping: grouping, visit: visit, repeated: folder.correction?.grouping == grouping)
        current.folders[path] = folder
        state = current
    }

    func suggestion(in path: Data, visit: UUID) -> DraftGrouping? {
        let current = state
        guard current.offersEnabled, let correction = current.folders[path]?.correction,
              correction.visit == visit, correction.repeated,
              (preference(for: path, in: current)?.grouping ?? .together) != correction.grouping else { return nil }
        return correction.grouping
    }

    func remember(_ grouping: DraftGrouping, in path: Data, visit: UUID) {
        guard suggestion(in: path, visit: visit) == grouping else { return }
        var current = state
        var folder = current.folders[path] ?? Folder()
        folder.confirmed = grouping
        folder.correction = nil
        current.folders[path] = folder
        state = current
    }

    func decline(_ grouping: DraftGrouping, in path: Data, visit: UUID) {
        guard suggestion(in: path, visit: visit) == grouping else { return }
        var current = state
        var folder = current.folders[path] ?? Folder()
        folder.dismissed.insert(grouping)
        folder.correction = nil
        current.folders[path] = folder
        state = current
    }

    func edit(_ grouping: DraftGrouping, at path: Data) {
        var current = state
        guard var folder = current.folders[path], folder.confirmed != nil else { return }
        folder.confirmed = grouping
        folder.correction = nil
        current.folders[path] = folder
        state = current
    }

    func forget(at path: Data) {
        var current = state
        guard var folder = current.folders[path], folder.confirmed != nil else { return }
        folder.confirmed = nil
        folder.correction = nil
        current.folders[path] = folder.dismissed.isEmpty ? nil : folder
        state = current
    }
}
