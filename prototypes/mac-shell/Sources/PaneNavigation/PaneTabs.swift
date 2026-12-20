import Foundation

public struct PaneTabs: Codable {
    public struct Tab: Codable, Identifiable {
        public let id: UUID
        public fileprivate(set) var navigation: PaneNavigation
    }

    private struct ClosedTab {
        var tab: Tab
        let index: Int
    }

    public private(set) var tabs: [Tab]
    private var activeIndex = 0
    private var recentlyClosed: [ClosedTab] = []

    public init(navigation: PaneNavigation) {
        tabs = [Tab(id: UUID(), navigation: navigation)]
    }

    // Workspace snapshots save open tabs. Recently closed tabs belong to the current session.
    private enum CodingKeys: String, CodingKey { case tabs, activeIndex }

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
    }

    private init(tabs: [Tab], activeIndex: Int) {
        self.tabs = tabs
        self.activeIndex = activeIndex
    }

    public var activeTabID: UUID { tabs[activeIndex].id }
    public var canReopenClosedTab: Bool { !recentlyClosed.isEmpty }

    public var navigation: PaneNavigation {
        get { tabs[activeIndex].navigation }
        set { tabs[activeIndex].navigation = newValue }
    }

    public mutating func newTab() {
        tabs.append(Tab(id: UUID(), navigation: PaneNavigation(rawPath: navigation.rawPath)))
        activeIndex = tabs.count - 1
    }

    public mutating func select(_ id: UUID) {
        if let index = tabs.firstIndex(where: { $0.id == id }) { activeIndex = index }
    }

    public mutating func close(_ id: UUID) {
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        recentlyClosed.append(ClosedTab(tab: tabs.remove(at: index), index: index))
        if recentlyClosed.count > 10 { recentlyClosed.removeFirst() }
        if index < activeIndex {
            activeIndex -= 1
        } else if activeIndex == tabs.count {
            activeIndex = tabs.count - 1
        }
    }

    public mutating func reopenClosedTab() {
        guard let closed = recentlyClosed.popLast() else { return }
        activeIndex = min(closed.index, tabs.count)
        tabs.insert(closed.tab, at: activeIndex)
    }

    func anchoringRelativePaths() throws -> PaneTabs {
        let anchored = try tabs.map { tab in
            Tab(id: tab.id, navigation: try tab.navigation.anchoringRelativePaths())
        }
        return PaneTabs(tabs: anchored, activeIndex: activeIndex)
    }
}
