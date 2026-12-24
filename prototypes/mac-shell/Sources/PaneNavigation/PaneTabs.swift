import Foundation
import CryptoKit

public struct PaneTabs: Codable {
    public struct Tab: Codable, Identifiable {
        public let id: UUID
        public fileprivate(set) var navigation: PaneNavigation
        public fileprivate(set) var groupID: UUID?
        fileprivate var filenameFilter: String?
        fileprivate var pinned: Bool?
        fileprivate var manuallyGrouped: Bool?

        public var isPinned: Bool { pinned == true }
    }

    public enum GroupColor: String, CaseIterable, Codable {
        case blue, green, orange, purple, red, gray
    }

    public struct Group: Codable, Identifiable {
        public let id: UUID
        public fileprivate(set) var name: String
        public fileprivate(set) var color: GroupColor
        public fileprivate(set) var isCollapsed = false
    }

    public struct LocationSuggestion: Identifiable {
        public let location: String
        public let tabIDs: Set<UUID>

        public var id: String { location }
        public var name: String { (location as NSString).lastPathComponent }
    }

    public struct PurposeSuggestion: Identifiable {
        public let id: String
        public let purpose: String
        public let tabIDs: Set<UUID>

        public var name: String {
            let firstLine = purpose.prefix { !$0.isNewline }
            return String(firstLine.prefix(80))
        }
    }

    private struct ClosedTabs {
        let tabs: [(index: Int, tab: Tab)]
        let group: Group?
        let selected: UUID
    }

    public private(set) var tabs: [Tab]
    public private(set) var groups: [Group] = []
    private var dismissedLocations: Set<String> = []
    private var dismissedPurposes: Set<String> = []
    private var savedSMBMounts: [SavedSMBMount]?
    private var activeIndex = 0
    private var recentlyClosed: [ClosedTabs] = []

    public init(navigation: PaneNavigation) {
        tabs = [Tab(id: UUID(), navigation: navigation)]
    }

    // Workspace snapshots save open tabs. Recently closed tabs belong to the current session.
    private enum CodingKeys: String, CodingKey {
        case tabs, activeIndex, groups, dismissedLocations, dismissedPurposes, savedSMBMounts
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if !container.contains(.tabs) && !container.contains(.activeIndex) {
            self.init(navigation: try PaneNavigation(from: decoder))
            return
        }
        let tabs = try container.decode([Tab].self, forKey: .tabs)
        let activeIndex = try container.decode(Int.self, forKey: .activeIndex)
        guard tabs.indices.contains(activeIndex) else {
            throw DecodingError.dataCorruptedError(forKey: .activeIndex, in: container,
                                                   debugDescription: "The active tab is missing.")
        }
        guard Set(tabs.map(\.id)).count == tabs.count else {
            throw DecodingError.dataCorruptedError(forKey: .tabs, in: container,
                                                   debugDescription: "The saved tabs contain duplicate identifiers.")
        }
        self.init(tabs: tabs, activeIndex: activeIndex)
        groups = try container.decodeIfPresent([Group].self, forKey: .groups) ?? []
        dismissedLocations = try container.decodeIfPresent(Set<String>.self, forKey: .dismissedLocations) ?? []
        dismissedPurposes = try container.decodeIfPresent(Set<String>.self, forKey: .dismissedPurposes) ?? []
        savedSMBMounts = try container.decodeIfPresent([SavedSMBMount].self, forKey: .savedSMBMounts)
        let groupIDs = Set(groups.map(\.id))
        guard groupIDs.count == groups.count, groupIDs == Set(tabs.compactMap(\.groupID)) else {
            throw DecodingError.dataCorruptedError(forKey: .groups, in: container,
                                                   debugDescription: "The saved tab groups do not match their members.")
        }
        let volumes = rememberedSMBMounts.map(\.volume)
        guard Set(volumes).count == volumes.count else {
            throw DecodingError.dataCorruptedError(forKey: .savedSMBMounts, in: container,
                                                   debugDescription: "The saved SMB mounts contain duplicate paths.")
        }
    }

    private init(tabs: [Tab], activeIndex: Int) {
        self.tabs = tabs
        self.activeIndex = activeIndex
    }

    public var activeTabID: UUID { tabs[activeIndex].id }
    public var rememberedSMBMounts: [SavedSMBMount] { savedSMBMounts ?? [] }

    public mutating func rememberSMBMount(_ mount: SavedSMBMount) {
        forgetSMBMount(at: mount.volume)
        savedSMBMounts = rememberedSMBMounts + [mount]
    }

    public mutating func forgetSMBMount(at volume: MountedVolumePath) {
        savedSMBMounts?.removeAll { $0.volume == volume }
        if savedSMBMounts?.isEmpty == true { savedSMBMounts = nil }
    }

    public var canReopenClosedTab: Bool { !recentlyClosed.isEmpty }
    public var visibleTabs: [Tab] {
        let collapsed = Set(groups.filter(\.isCollapsed).map(\.id))
        return tabs.filter { tab in tab.isPinned || tab.groupID.map { !collapsed.contains($0) } != false }
    }

    public var navigation: PaneNavigation {
        get { tabs[activeIndex].navigation }
        set { tabs[activeIndex].navigation = newValue }
    }

    public var filenameFilter: String {
        get { tabs[activeIndex].filenameFilter ?? "" }
        set { tabs[activeIndex].filenameFilter = newValue.isEmpty ? nil : newValue }
    }

    public mutating func newTab() {
        tabs.append(Tab(id: UUID(), navigation: PaneNavigation(rawPath: navigation.rawPath)))
        activeIndex = tabs.count - 1
    }

    public mutating func select(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        activeIndex = index
        if !tabs[index].isPinned, let group = groups.firstIndex(where: { $0.id == tabs[index].groupID }) {
            groups[group].isCollapsed = false
        }
    }

    public func matching(_ query: String) -> [Tab] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return tabs }
        let namedGroups = Set(groups.filter { $0.name.localizedStandardContains(text) }.map(\.id))
        return tabs.filter { tab in
            tab.navigation.path.localizedStandardContains(text) || tab.groupID.map(namedGroups.contains) == true
        }
    }

    public mutating func togglePinned(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].pinned = tabs[index].isPinned ? nil : true
    }

    public func locationSuggestions(excluding ignoredLocations: Set<String> = []) -> [LocationSuggestion] {
        let dismissed = dismissedLocations.union(ignoredLocations)
        var candidates: [String: [(path: String, id: UUID)]] = [:]
        for (path, id) in suggestionCandidates {
            let location = URL(fileURLWithPath: path, isDirectory: true).deletingLastPathComponent().path
            guard !location.isEmpty, location != path, !dismissed.contains(location) else { continue }
            candidates[location, default: []].append((path, id))
        }
        return candidates.keys.sorted().compactMap { location in
            guard let entries = candidates[location], Set(entries.map(\.path)).count > 1 else { return nil }
            return LocationSuggestion(location: location, tabIDs: Set(entries.map(\.id)))
        }
    }

    public mutating func acceptLocationSuggestion(_ location: String) {
        guard let match = locationSuggestions().first(where: { $0.location == location }) else { return }
        createGroup(name: match.name, color: .blue, tabIDs: match.tabIDs)
    }

    public mutating func dismissLocationSuggestion(_ location: String) {
        dismissedLocations.insert(location)
    }

    public var purposeCandidatePaths: Set<String> { Set(suggestionCandidates.map(\.path)) }

    private var suggestionCandidates: [(path: String, id: UUID)] {
        tabs.compactMap { tab in
            guard tab.groupID == nil, !tab.isPinned, tab.manuallyGrouped != true,
                  let path = String(data: tab.navigation.rawPath, encoding: .utf8), path.hasPrefix("/") else { return nil }
            return (path, tab.id)
        }
    }

    public func purposeSuggestions(savedPurposes: [String: String], excluding ignored: Set<String> = []) -> [PurposeSuggestion] {
        let dismissed = dismissedPurposes.union(ignored)
        var candidates: [String: [(path: String, id: UUID)]] = [:]
        for (path, id) in suggestionCandidates {
            guard let purpose = savedPurposes[path]?.trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCanonicalMapping, !purpose.isEmpty else { continue }
            candidates[purpose, default: []].append((path, id))
        }
        return candidates.keys.sorted().compactMap { purpose in
            guard let entries = candidates[purpose], Set(entries.map(\.path)).count > 1 else { return nil }
            // Keep the restart preference small without copying purpose notes into it.
            let id = Data(SHA256.hash(data: Data(purpose.utf8))).base64EncodedString()
            guard !dismissed.contains(id) else { return nil }
            return PurposeSuggestion(id: id, purpose: purpose, tabIDs: Set(entries.map(\.id)))
        }
    }

    public mutating func acceptPurposeSuggestion(_ id: String, savedPurposes: [String: String], excluding ignored: Set<String> = []) {
        guard let match = purposeSuggestions(savedPurposes: savedPurposes, excluding: ignored).first(where: { $0.id == id }) else { return }
        createGroup(name: match.name, color: .blue, tabIDs: match.tabIDs)
    }

    public mutating func dismissPurposeSuggestion(_ id: String) {
        dismissedPurposes.insert(id)
    }

    @discardableResult
    public mutating func createGroup(name: String, color: GroupColor, tabIDs: Set<UUID>) -> UUID? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, tabs.contains(where: { tabIDs.contains($0.id) }) else { return nil }
        let group = Group(id: UUID(), name: name, color: color)
        groups.append(group)
        for index in tabs.indices where tabIDs.contains(tabs[index].id) {
            tabs[index].groupID = group.id
            tabs[index].manuallyGrouped = true
        }
        removeEmptyGroups()
        return group.id
    }

    public mutating func editGroup(_ id: UUID, name: String, color: GroupColor) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].name = name
        groups[index].color = color
    }

    public mutating func move(_ tab: UUID, to group: UUID?) {
        guard group == nil || groups.contains(where: { $0.id == group }),
              let index = tabs.firstIndex(where: { $0.id == tab }), tabs[index].groupID != group else { return }
        tabs[index].groupID = group
        tabs[index].manuallyGrouped = true
        removeEmptyGroups()
    }

    public mutating func ungroup(_ id: UUID) {
        for index in tabs.indices where tabs[index].groupID == id {
            tabs[index].groupID = nil
            tabs[index].manuallyGrouped = true
        }
        removeEmptyGroups()
    }

    public mutating func toggleCollapsed(_ id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].isCollapsed.toggle()
    }

    public func canCloseGroup(_ id: UUID) -> Bool {
        let members = tabs.filter { $0.groupID == id }
        return !members.isEmpty && members.count < tabs.count && !members.contains(where: \.isPinned)
    }

    public mutating func closeGroup(_ id: UUID) {
        guard canCloseGroup(id) else { return }
        recordClosure(at: tabs.indices.filter { tabs[$0].groupID == id })
    }

    public mutating func close(_ id: UUID) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }),
              !tabs[index].isPinned else { return }
        recordClosure(at: [index])
    }

    // Callers supply indices in ascending order.
    private mutating func recordClosure(at indices: [Int]) {
        guard let first = indices.first else { return }
        let active = activeTabID
        let closed = indices.map { (index: $0, tab: tabs[$0]) }
        let group = groups.first { $0.id == tabs[first].groupID }
        let selected = indices.contains(activeIndex) ? active : tabs[first].id
        for index in indices.reversed() { tabs.remove(at: index) }
        removeEmptyGroups()
        let removedGroup = group.flatMap { previous in groups.contains { $0.id == previous.id } ? nil : previous }
        recentlyClosed.append(ClosedTabs(tabs: closed, group: removedGroup, selected: selected))
        if recentlyClosed.count > 10 { recentlyClosed.removeFirst() }
        let removedBeforeActive = indices.filter { $0 < activeIndex }.count
        activeIndex = tabs.firstIndex { $0.id == active } ?? min(activeIndex - removedBeforeActive, tabs.count - 1)
    }

    public mutating func reopenClosedTab() {
        guard let closed = recentlyClosed.popLast() else { return }
        if let group = closed.group { groups.append(group) }
        let groupIDs = Set(groups.map(\.id))
        for entry in closed.tabs {
            var tab = entry.tab
            if let group = tab.groupID, !groupIDs.contains(group) { tab.groupID = nil }
            tabs.insert(tab, at: min(entry.index, tabs.count))
        }
        select(closed.selected)
    }

    private mutating func removeEmptyGroups() {
        let used = Set(tabs.compactMap(\.groupID))
        groups.removeAll { !used.contains($0.id) }
    }

    public func anchoringRelativePaths() throws -> PaneTabs {
        var anchored = self
        for index in tabs.indices {
            anchored.tabs[index].navigation = try tabs[index].navigation.anchoringRelativePaths()
        }
        for mount in anchored.rememberedSMBMounts
            where !anchored.tabs.contains(where: { $0.navigation.containsLocation(on: mount.volume) }) {
            anchored.forgetSMBMount(at: mount.volume)
        }
        return anchored
    }
}
