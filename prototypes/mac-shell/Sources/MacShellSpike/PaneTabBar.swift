import SwiftUI
import PaneNavigation

struct PaneTabBar: View {
    @Binding var tabs: PaneTabs
    let focusPane: () -> Void

    @AppStorage("PairFinder.dismissedTabLocations") private var dismissedLocations = Data()
    @State private var findingTab = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var groupEditor: GroupEdit?
    @State private var findingPurposeGroups = false

    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    let members = Dictionary(grouping: tabs.tabs, by: \.groupID)
                    let visible = Set(tabs.visibleTabs.map(\.id))
                    HStack(spacing: 4) {
                        ForEach(tabs.tabs) { tab in
                            if let group = tabs.groups.first(where: { $0.id == tab.groupID }) {
                                if let groupTabs = members[group.id], groupTabs.first?.id == tab.id {
                                    groupStrip(group, members: groupTabs, visible: visible)
                                }
                            } else {
                                tabButton(tab).id(tab.id)
                            }
                        }
                    }
                }
                .onAppear { scroll.scrollTo(activeAnchor) }
                .onChange(of: activeAnchor) { scroll.scrollTo($0) }
            }
            Button {
                tabs.newTab()
                focusPane()
            } label: { Label("New Tab", systemImage: "plus").labelStyle(.iconOnly) }
                .help("New tab at this location")
            Button {
                tabs.reopenClosedTab()
                focusPane()
            } label: { Label("Reopen Closed Tab or Group", systemImage: "arrow.uturn.backward").labelStyle(.iconOnly) }
                .help("Reopen the last closed tab or group in this pane")
                .disabled(!tabs.canReopenClosedTab)
            Button {
                query = ""
                findingTab = true
            } label: { Label("Find Tab", systemImage: "magnifyingglass").labelStyle(.iconOnly) }
                .help("Find an open tab in this pane")
                .popover(isPresented: $findingTab) { searchPopover }
            groupingMenu
        }
        .controlSize(.small)
        .sheet(item: $groupEditor) { edit in
            GroupEditor(edit: edit) { name, color in
                if let group = edit.group {
                    tabs.editGroup(group.id, name: name, color: color)
                } else if let tab = edit.tab {
                    tabs.createGroup(name: name, color: color, tabIDs: [tab])
                }
            }
        }
        .sheet(isPresented: $findingPurposeGroups) { PurposeTabGroups(tabs: $tabs) }
    }

    private var activeAnchor: UUID {
        let id = tabs.activeTabID
        if !tabs.visibleTabs.contains(where: { $0.id == id }),
           let group = tabs.tabs.first(where: { $0.id == id })?.groupID { return group }
        return id
    }

    private func choose(_ id: UUID) {
        tabs.select(id)
        focusPane()
    }

    private var groupingMenu: some View {
        let suggestions = tabs.locationSuggestions(excluding: ignoredLocations)
        return Menu {
            Button("New Group from Active Tab…") { groupEditor = GroupEdit(tab: tabs.activeTabID) }
            Button("Find Groups by Saved Purpose…") { findingPurposeGroups = true }
                .disabled(tabs.purposeCandidatePaths.count < 2)
            if !suggestions.isEmpty {
                Section("Group by Location") {
                    ForEach(suggestions) { suggestion in
                        Menu(suggestion.location) {
                            Button("Group \(suggestion.tabIDs.count) Tabs") { tabs.acceptLocationSuggestion(suggestion.location) }
                            Button("Dismiss Suggestion") {
                                tabs.dismissLocationSuggestion(suggestion.location)
                                if let saved = try? JSONEncoder().encode(ignoredLocations.union([suggestion.location])) {
                                    dismissedLocations = saved
                                }
                            }
                        }
                    }
                }
            }
        } label: { Label("Tab Groups", systemImage: "square.stack").labelStyle(.iconOnly) }
            .help("Create groups or find related tabs by location or saved purpose")
    }

    private var ignoredLocations: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: dismissedLocations)) ?? []
    }

    private func groupStrip(_ group: PaneTabs.Group, members: [PaneTabs.Tab], visible: Set<UUID>) -> some View {
        let hasActiveTab = members.contains { $0.id == tabs.activeTabID }
        return HStack(spacing: 4) {
            Button { tabs.toggleCollapsed(group.id) } label: {
                Label(group.name, systemImage: group.isCollapsed ? "chevron.right" : "chevron.down")
                    .lineLimit(1)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.plain)
            .help("\(group.isCollapsed ? "Expand" : "Collapse") \(group.name) (\(members.count) tabs)")
            .accessibilityAddTraits(group.isCollapsed && hasActiveTab ? .isSelected : [])
            .contextMenu {
                Button("Edit Group…") { groupEditor = GroupEdit(group: group) }
                Button("Ungroup Tabs") { tabs.ungroup(group.id) }
                Button("Close Group") { tabs.closeGroup(group.id); focusPane() }
                    .disabled(!tabs.canCloseGroup(group.id))
            }
            .id(group.id)
            ForEach(members.filter { visible.contains($0.id) }) { tab in
                tabButton(tab).id(tab.id)
            }
        }
        .padding(.horizontal, 3)
        .background(group.color.swatch.opacity(group.isCollapsed && hasActiveTab ? 0.33 : 0.16),
                    in: RoundedRectangle(cornerRadius: 5))
    }

    private func tabButton(_ tab: PaneTabs.Tab) -> some View {
        let path = tab.navigation.path
        let title = String(data: tab.navigation.rawPath, encoding: .utf8)?
            .split(separator: "/").last.map(String.init) ?? path
        let selected = tab.id == tabs.activeTabID
        return HStack(spacing: 4) {
            Button { choose(tab.id) } label: {
                HStack(spacing: 3) {
                    if tab.isPinned { Image(systemName: "pin.fill").imageScale(.small) }
                    Text(title).lineLimit(1).truncationMode(.middle)
                }
                .padding(.vertical, 3)
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(tab.isPinned ? "Pinned tab, \(path)" : path)
            .help(path)
            if tabs.tabs.count > 1 && !tab.isPinned {
                Button { tabs.close(tab.id); focusPane() } label: {
                    Label("Close Tab", systemImage: "xmark").labelStyle(.iconOnly)
                }
                .help("Close \(title)")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .frame(maxWidth: 150)
        .background(selected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 4))
        .contextMenu {
            Button(tab.isPinned ? "Unpin Tab" : "Pin Tab") { tabs.togglePinned(tab.id) }
            Menu("Move to Group") {
                Button("New Group…") { groupEditor = GroupEdit(tab: tab.id) }
                ForEach(tabs.groups.filter { $0.id != tab.groupID }) { group in
                    Button(group.name) { tabs.move(tab.id, to: group.id) }
                }
            }
            if tab.groupID != nil {
                Button("Remove from Group") { tabs.move(tab.id, to: nil) }
            }
        }
    }

    private var searchPopover: some View {
        let matches = tabs.matching(query)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Find by location or group", text: $query)
                .focused($searchFocused)
                .onSubmit { if let first = matches.first { openSearchResult(first.id) } }
            if matches.isEmpty { Text("No matching tabs").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(matches) { tab in
                        Button { openSearchResult(tab.id) } label: {
                            VStack(alignment: .leading) {
                                Text(tab.navigation.path).lineLimit(1).truncationMode(.middle)
                                if let group = tabs.groups.first(where: { $0.id == tab.groupID }) {
                                    Text(group.name).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(4)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 320, height: 200)
        .onAppear { searchFocused = true }
    }

    private func openSearchResult(_ id: UUID) {
        findingTab = false
        choose(id)
    }
}

private struct GroupEdit: Identifiable {
    let id = UUID()
    var tab: UUID?
    var group: PaneTabs.Group?
}

private struct GroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var color: PaneTabs.GroupColor
    private let title: String
    let save: (String, PaneTabs.GroupColor) -> Void

    init(edit: GroupEdit, save: @escaping (String, PaneTabs.GroupColor) -> Void) {
        title = edit.group == nil ? "New Tab Group" : "Edit Tab Group"
        _name = State(initialValue: edit.group?.name ?? "")
        _color = State(initialValue: edit.group?.color ?? .blue)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField("Group name", text: $name)
            Picker("Color", selection: $color) {
                ForEach(PaneTabs.GroupColor.allCases, id: \.self) { color in
                    Label(color.rawValue.capitalized, systemImage: "circle.fill")
                        .foregroundStyle(color.swatch)
                        .tag(color)
                }
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") { save(name, color); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

private extension PaneTabs.GroupColor {
    var swatch: Color {
        switch self {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .red: return .red
        case .gray: return .gray
        }
    }
}
