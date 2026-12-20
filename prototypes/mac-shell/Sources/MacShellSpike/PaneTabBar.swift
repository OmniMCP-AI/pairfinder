import SwiftUI
import PaneNavigation

struct PaneTabBar: View {
    let tabs: PaneTabs
    let select: (UUID) -> Void
    let close: (UUID) -> Void
    let add: () -> Void
    let reopen: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(tabs.tabs) { tab in
                            tabButton(tab).id(tab.id)
                        }
                    }
                }
                .onAppear { scroll.scrollTo(tabs.activeTabID) }
                .onChange(of: tabs.activeTabID) { scroll.scrollTo($0) }
            }
            Button(action: add) { Label("New Tab", systemImage: "plus") }
                .help("New tab at this location")
            Button(action: reopen) { Label("Reopen Closed Tab", systemImage: "arrow.uturn.backward") }
                .help("Reopen the last tab closed in this pane")
                .disabled(!tabs.canReopenClosedTab)
        }
        .labelStyle(.iconOnly)
        .controlSize(.small)
    }

    private func tabButton(_ tab: PaneTabs.Tab) -> some View {
        let path = tab.navigation.path
        let title = String(data: tab.navigation.rawPath, encoding: .utf8)?
            .split(separator: "/").last.map(String.init) ?? path
        let selected = tab.id == tabs.activeTabID
        return HStack(spacing: 4) {
            Button { select(tab.id) } label: {
                Text(title).lineLimit(1).truncationMode(.middle)
                    .padding(.vertical, 3)
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(path)
            .help(path)
            if tabs.tabs.count > 1 {
                Button { close(tab.id) } label: { Label("Close Tab", systemImage: "xmark") }
                    .help("Close \(title)")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .frame(maxWidth: 150)
        .background(selected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 4))
    }
}
