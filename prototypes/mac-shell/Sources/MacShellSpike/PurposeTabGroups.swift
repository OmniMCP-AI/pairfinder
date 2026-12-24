import SwiftUI
import PaneNavigation

struct PurposeTabGroups: View {
    @Binding var tabs: PaneTabs
    @Environment(\.dismiss) private var dismiss
    @AppStorage("PairFinder.dismissedTabPurposes") private var dismissedPurposes = Data()
    @State private var worker = ListingWorker()
    @State private var savedPurposes: [String: String] = [:]
    @State private var loading = true
    @State private var lookupFailed = false

    var body: some View {
        let suggestions = tabs.purposeSuggestions(savedPurposes: savedPurposes, excluding: ignoredPurposes)
        VStack(alignment: .leading, spacing: 12) {
            Text("Group Tabs by Saved Purpose").font(.headline)
            if loading {
                ProgressView("Checking Folder Memory…")
            } else {
                if suggestions.isEmpty {
                    Text("No matching saved purposes among eligible tabs.")
                        .foregroundStyle(.secondary)
                } else {
                    List(suggestions) { suggestion in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(suggestion.purpose).lineLimit(3).textSelection(.enabled)
                            ForEach(tabs.tabs.filter { suggestion.tabIDs.contains($0.id) }) { tab in
                                Text(tab.navigation.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(tab.navigation.path)
                            }
                            HStack {
                                Button("Group \(suggestion.tabIDs.count) Tabs") {
                                    tabs.acceptPurposeSuggestion(suggestion.id, savedPurposes: savedPurposes, excluding: ignoredPurposes)
                                }
                                Button("Dismiss Suggestion") { dismissSuggestion(suggestion.id) }
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 150, idealHeight: 220)
                }
                if lookupFailed {
                    Text("Some saved purposes could not be checked.").foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 450)
        .onAppear(perform: load)
        .onDisappear(perform: worker.cancel)
    }

    private var ignoredPurposes: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: dismissedPurposes)) ?? []
    }

    private func dismissSuggestion(_ id: String) {
        tabs.dismissPurposeSuggestion(id)
        if let saved = try? JSONEncoder().encode(ignoredPurposes.union([id])) {
            dismissedPurposes = saved
        }
    }

    private func load() {
        let storage: URL
        do { storage = try purposeStorageDirectory() }
        catch {
            lookupFailed = true
            loading = false
            return
        }
        guard FileManager.default.fileExists(atPath: storage.path) else {
            loading = false
            return
        }
        let executable = AdapterLocator.executable("pairfinder-purpose", override: "PAIRFINDER_PURPOSE")
        load(tabs.purposeCandidatePaths.sorted()[...], executable: executable, arguments: [Data(storage.path.utf8), Data("get".utf8)])
    }

    private func load(_ paths: ArraySlice<String>, executable: String, arguments: [Data]) {
        guard let path = paths.first else {
            loading = false
            return
        }
        worker.submit(executable: executable, arguments: arguments + [Data(path.utf8)]) { result in
            do {
                let record = try JSONDecoder().decode(SavedPurpose?.self, from: result.get())
                savedPurposes[path] = record?.purpose
            } catch {
                lookupFailed = true
            }
            load(paths.dropFirst(), executable: executable, arguments: arguments)
        }
    }

    private struct SavedPurpose: Decodable {
        let purpose: String
    }
}
