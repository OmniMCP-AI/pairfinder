import AppKit
import PaneNavigation
import SwiftUI

struct TagCollectionsView: View {
    @State private var collections: [TagCollectionRule] = []
    @State private var selection: UUID?
    @State private var name = ""
    @State private var tag = ""
    @State private var color: FinderTagColor?
    @State private var filename = ""
    @State private var draftSources: [TagCollectionSource] = []
    @State private var results: (id: UUID, locations: [TagCollections.Location])?
    @State private var scan: Task<Void, Never>?
    @State private var error: String?

    private var locations: [TagCollections.Location] {
        results?.id == selection ? results?.locations ?? [] : []
    }

    private var selected: TagCollectionRule? { collections.first { $0.id == selection } }

    var body: some View {
        HSplitView {
            VStack(alignment: .leading) {
                List(collections, selection: $selection) { collection in
                    Text(collection.name).tag(collection.id)
                }
                .accessibilityLabel("Saved tag collections")
                Button("New Collection…") {
                    selection = nil
                    error = nil
                }
            }
            .padding(12)
            .frame(minWidth: 160, idealWidth: 190, maxWidth: 230)

            VStack(alignment: .leading, spacing: 12) {
                if let selected { detail(selected) } else { editor }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }
            .padding(16)
            .frame(minWidth: 470, minHeight: 420, alignment: .topLeading)
        }
        .onAppear {
            do {
                collections = try library().list()
                if let selection, collections.contains(where: { $0.id == selection }) { refresh() }
                else { selection = collections.first?.id }
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: selection) { _ in refresh() }
        .onDisappear(perform: cancelScan)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Tag Collection").font(.headline)
            Form {
                TextField("Name", text: $name)
                TextField("Finder tag", text: $tag)
                Picker("Tag color", selection: $color) {
                    Text("Any Color").tag(nil as FinderTagColor?)
                    ForEach(FinderTagColor.allCases, id: \.self) { color in
                        Text(color.title).tag(Optional(color))
                    }
                }
                TextField("Filename contains (optional)", text: $filename)
            }
            Text("Locations").font(.headline)
            if draftSources.isEmpty {
                Text("Choose the folders to search, including their subfolders.").foregroundStyle(.secondary)
            } else {
                List(draftSources) { source in
                    HStack {
                        sourcePath(source)
                        Spacer()
                        Button("Remove") { draftSources.removeAll { $0.id == source.id } }.buttonStyle(.borderless)
                    }
                }
            }
            Spacer(minLength: 0)
            HStack {
                Button("Choose Folders…") { chooseFolders() }
                    .disabled(draftSources.count >= TagCollectionLibrary.sourceLimit)
                Spacer()
                Button("Save Collection", action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftSources.isEmpty)
            }
        }
    }

    private func detail(_ rule: TagCollectionRule) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(rule.name).font(.headline)
                Spacer()
                if scan != nil { ProgressView().controlSize(.small).accessibilityLabel("Checking folders") }
                Button("Refresh", action: refresh)
            }
            Text("Finder tag: \(rule.tag) · \(rule.color?.title ?? "Any Color")")
            if !rule.filenameContains.isEmpty { Text("Filename contains “\(rule.filenameContains)”") }
            List(rule.sources) { source in
                let location = locations.first { $0.path == source.path }
                HStack {
                    VStack(alignment: .leading) {
                        sourcePath(source)
                        Text(status(for: source, location: location)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if source.isGranted {
                        if location?.state == .unavailable {
                            Button("Allow Again…") { chooseFolders(restoring: source.path) }.buttonStyle(.borderless)
                        }
                        Button("Revoke Access") { revoke(source.path) }.buttonStyle(.borderless)
                    } else {
                        Button("Allow Access…") { chooseFolders(restoring: source.path) }.buttonStyle(.borderless)
                    }
                }
            }
            .frame(height: 135)
            .accessibilityLabel("Collection locations")

            let files = Set(locations.flatMap(\.files)).sorted { $0.path < $1.path }
            if !files.isEmpty {
                List(files, id: \.self) { file in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.lastPathComponent)
                        Text(file.path).font(.caption).foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }
                .accessibilityLabel("Matching files")
            } else {
                if locations.contains(where: { $0.state == .complete || $0.state == .partial }) {
                    Text("No matches in the folders checked.").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            HStack {
                Spacer()
                Button("Clear Collection Access") { revoke(nil) }
                    .disabled(!rule.sources.contains(where: \.isGranted))
            }
        }
    }

    private func sourcePath(_ source: TagCollectionSource) -> some View {
        Text(source.path).lineLimit(1).truncationMode(.middle).help(source.path).textSelection(.enabled)
    }

    private func status(for source: TagCollectionSource, location: TagCollections.Location?) -> String {
        guard source.isGranted else { return "Access revoked" }
        switch location?.state {
        case .complete: return location?.files.isEmpty == true ? "No matches" : "Matches: \(location?.files.count ?? 0)"
        case .partial: return "Partial results · Check limit, unreadable item, or access change"
        case .unavailable: return "Folder or volume unavailable"
        case .revoked: return "Access revoked"
        case nil: return scan == nil ? "Ready to check" : "Checking…"
        }
    }

    private func library() throws -> TagCollectionLibrary {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        let file = support.appendingPathComponent("PairFinder/Tag Collections/collections.json")
        return TagCollectionLibrary(file: file)
    }

    private func chooseFolders(restoring path: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = path == nil
        panel.prompt = "Allow Access"
        if let path { panel.message = "Choose the saved folder at \(path)." }
        guard panel.runModal() == .OK else { return }
        do {
            if let path, let selection, let folder = panel.url {
                let source = try TagCollectionSource.approve(folder)
                guard source.path == path else {
                    error = "Choose the original folder at \(path)."
                    return
                }
                let library = try library()
                try library.restoreAccess(in: selection, to: source)
                collections = try library.list()
                refresh()
            } else {
                var updated = draftSources
                for folder in panel.urls {
                    let source = try TagCollectionSource.approve(folder)
                    if !updated.contains(where: { $0.id == source.id }) { updated.append(source) }
                }
                guard updated.count <= TagCollectionLibrary.sourceLimit else {
                    error = "Choose up to \(TagCollectionLibrary.sourceLimit) folders for this collection."
                    return
                }
                draftSources = updated
                error = nil
            }
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        do {
            let library = try library()
            let rule = try library.save(name: name, tag: tag, color: color, filenameContains: filename, sources: draftSources)
            collections = try library.list()
            selection = rule.id
            name = ""
            tag = ""
            color = nil
            filename = ""
            draftSources = []
        } catch { self.error = error.localizedDescription }
    }

    private func revoke(_ path: String?) {
        guard let selection else { return }
        cancelScan()
        do {
            let library = try library()
            try library.revokeAccess(in: selection, to: path)
            collections = try library.list()
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        cancelScan()
        guard let selection else { return }
        error = nil
        do {
            let library = try library()
            collections = try library.list()
            guard collections.contains(where: { $0.id == selection }) else { return }
            scan = Task {
                let worker = Task.detached(priority: .utility) { try TagCollections.scan(selection, in: library) }
                let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                scan = nil
                do { results = (selection, try result.get()) }
                catch { self.error = error.localizedDescription }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func cancelScan() {
        scan?.cancel()
        scan = nil
        results = nil
    }
}
