import AppKit
import PaneNavigation
import SwiftUI

@MainActor
final class ScheduledReviewsModel: ObservableObject {
    private(set) var review: ScheduledFolderReview
    @Published private(set) var pairReview = ScheduledPairReview()
    @Published private(set) var wikiReview = ScheduledWikiReview()
    @Published private(set) var authorizing = false
    @Published private(set) var error: String?
    @Published private(set) var pairError: String?

    private static let storageKey = "PairFinder.scheduledFolderReview"
    private static let pairKey = "PairFinder.scheduledComparisonPair"
    private let defaults = UserDefaults.standard
    private let pairWorker = ListingWorker()
    private let wikiWorker = ListingWorker()
    private var defaultsObserver: NSObjectProtocol?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var inspection: Task<Void, Never>?
    private var inspectAgain = false

    init() {
        if let data = defaults.data(forKey: Self.storageKey) {
            review = (try? JSONDecoder().decode(ScheduledFolderReview.self, from: data)) ?? ScheduledFolderReview()
        } else {
            review = ScheduledFolderReview()
        }
        if let data = defaults.data(forKey: Self.pairKey),
           let pair = try? JSONDecoder().decode(SavedComparisonPair.self, from: data) {
            do { try pairReview.authorize(pair, at: Date()) }
            catch { defaults.removeObject(forKey: Self.pairKey) }
        }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.inspectPair() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.inspect() }
        }
        let notifications = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                let path = Self.volumePath(in: event)
                let unmounted = event.name == NSWorkspace.didUnmountNotification
                Task { @MainActor in
                    if let path { self?.volumeChanged(path, unmounted: unmounted) }
                    else { self?.inspect() }
                }
            })
        }
        inspect()
    }

    nonisolated static func volumePath(in event: Notification) -> String? {
        // Match the mount-table spelling, which can include /private/tmp.
        (event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
    }

    deinit {
        timer?.invalidate()
        inspection?.cancel()
        pairWorker.cancel()
        wikiWorker.cancel()
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    func chooseFolder() {
        guard review.folder == nil, !authorizing else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Authorize Review"
        panel.message = "PairFinder will check this folder’s top-level file metadata hourly, when new files appear and when the folder comes back online."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        authorize(folder)
    }

    func togglePause() {
        change { review in
            if review.isPaused { review.resume(at: Date()) }
            else { review.pause() }
        }
    }

    func toggleStop() {
        change { review in
            if review.isStopped { review.enable(at: Date()) }
            else { review.stop() }
        }
        if review.isStopped {
            pairWorker.cancel()
            pairReview.cancel()
            wikiWorker.cancel()
            wikiReview.cancel()
        } else {
            pairReview.resume(at: Date())
            inspectPair()
            if !wikiReview.isPaused { wikiReview.resume(at: Date()) }
            inspectWiki()
        }
    }

    func revoke() {
        change { $0.revoke(at: Date()) }
    }

    func authorizePair(_ pair: SavedComparisonPair) {
        guard savedPairs.contains(pair) else {
            pairError = "The saved pair changed. Select it again to schedule a recheck."
            return
        }
        do {
            let data = try JSONEncoder().encode(pair)
            var next = pairReview
            try next.authorize(pair, at: Date())
            pairWorker.cancel()
            defaults.set(data, forKey: Self.pairKey)
            pairReview = next
            pairError = nil
            inspectPair()
        } catch {
            pairError = error.localizedDescription
        }
    }

    func revokePair() {
        pairWorker.cancel()
        defaults.removeObject(forKey: Self.pairKey)
        pairReview.revoke()
        pairError = nil
    }

    func authorizeWiki(_ scope: WikiSavedSourceScope, topic: String) {
        guard wikiReview.scope == nil else { return }
        wikiReview.authorize(scope, topic: topic, at: Date())
        inspectWiki()
    }

    func toggleWikiPause() {
        if wikiReview.isPaused {
            wikiReview.resume(at: Date())
            inspectWiki()
        } else {
            wikiWorker.cancel()
            wikiReview.pause()
        }
    }

    func revokeWiki() {
        wikiWorker.cancel()
        wikiReview.revoke()
    }

    private func inspectWiki() {
        var next = wikiReview
        guard let request = next.start(at: Date(), isStopped: review.isStopped) else { return }
        wikiReview = next
        wikiWorker.submit(executable: AdapterLocator.executable("pairfinder-wiki"),
                          arguments: request.arguments, inheritEnvironment: false) { [weak self] result in
            guard let self else { return }
            self.wikiReview.finish(request, result: result, at: Date(), isStopped: self.review.isStopped)
        }
    }

    private var savedPairs: [SavedComparisonPair] {
        guard let data = defaults.data(forKey: SavedComparisonPair.storageKey) else { return [] }
        return (try? JSONDecoder().decode([SavedComparisonPair].self, from: data)) ?? []
    }

    func recheckPairNow() {
        inspectPair(immediately: true)
    }

    private func inspectPair(immediately: Bool = false) {
        guard pairReview.pair != nil else { return }
        var next = pairReview
        let request = next.start(at: Date(), savedPairs: savedPairs, isStopped: review.isStopped,
                                 immediately: immediately)
        if next.pair == nil {
            pairWorker.cancel()
            defaults.removeObject(forKey: Self.pairKey)
            pairReview = next
        }
        guard let request else { return }
        pairReview = next
        let executable = AdapterLocator.executable("pairfinder-compare")
        pairWorker.submit(executable: executable, arguments: request.arguments, inheritEnvironment: false) { [weak self] result in
            guard let self else { return }
            self.pairReview.finish(request, result: result, at: Date(),
                                   savedPairs: self.savedPairs, isStopped: self.review.isStopped)
            if self.pairReview.pair == nil { self.defaults.removeObject(forKey: Self.pairKey) }
        }
    }

    private func authorize(_ folder: URL) {
        authorizing = true
        error = nil
        let prior = review
        let now = Date()
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                var next = prior
                try next.authorize(folder, at: now)
                return next
            }.result
            guard let self else { return }
            self.authorizing = false
            switch result {
            case .success(var next):
                if self.review.isStopped { next.stop() }
                else { next.enable(at: Date()) }
                self.save(next)
                self.inspect()
            case .failure(let error): self.error = error.localizedDescription
            }
        }
    }

    private func change(_ edit: (inout ScheduledFolderReview) -> Void) {
        var next = review
        edit(&next)
        inspection?.cancel()
        save(next)
        inspectFolder()
    }

    private func volumeChanged(_ path: String, unmounted: Bool) {
        let now = Date()
        var next = review
        let affectsFolder: Bool
        if unmounted {
            if !review.isStopped, pairReview.volumeUnmounted(path, at: now) { pairWorker.cancel() }
            affectsFolder = next.volumeUnmounted(at: path, time: now)
        } else {
            pairReview.volumeMounted(path, at: now)
            affectsFolder = next.volumeMounted(at: path)
        }
        inspectPair()
        guard affectsFolder else { return }
        inspection?.cancel()
        if next.history != review.history {
            save(next)
        } else {
            review = next
        }
        inspectFolder()
    }

    private func inspect() {
        inspectFolder()
        inspectPair()
        inspectWiki()
    }

    private func inspectFolder() {
        guard review.isActive else { return }
        guard inspection == nil else {
            inspectAgain = true
            return
        }
        inspectAgain = false
        let prior = review
        let now = Date()
        inspection = Task { [weak self] in
            let worker = Task.detached(priority: .utility) {
                var next = prior
                try next.inspect(at: now)
                return next
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self else { return }
            self.inspection = nil
            if !Task.isCancelled, case .success(let next) = result {
                if next.history != prior.history || next.nextRun != prior.nextRun {
                    self.save(next)
                } else {
                    self.review = next
                }
            }
            if self.inspectAgain { self.inspectFolder() }
        }
    }

    private func save(_ next: ScheduledFolderReview) {
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.storageKey) }
        objectWillChange.send()
        review = next
    }
}

struct ScheduledReviewCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: ScheduledReviewsModel

    var body: some Commands {
        CommandMenu("Scheduled Reviews") {
            Button("Manage Schedule…") { openWindow(id: "scheduled-reviews") }
            Button(model.review.isStopped ? "Allow Scheduled Reviews" : "Stop All Scheduled Reviews", action: model.toggleStop)
        }
    }
}

struct ScheduledReviewsWindow: View {
    @ObservedObject var model: ScheduledReviewsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TabView {
                folderReview.tabItem { Text("Folder Review") }
                ScheduledPairReviewView(model: model).tabItem { Text("Saved Pair") }
                wikiReview.tabItem { Text("Wiki Topic") }
            }
            HStack {
                if model.review.isStopped {
                    Text("All scheduled reviews stopped").foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.review.isStopped ? "Allow Scheduled Reviews" : "Stop All Scheduled Reviews", action: model.toggleStop)
            }
        }
        .padding()
        .frame(minWidth: 610, minHeight: 430)
    }

    private var wikiReview: some View {
        let review = model.wikiReview
        return VStack(alignment: .leading, spacing: 12) {
            if let scope = review.scope {
                LabeledContent("Topic", value: review.topic)
                LabeledContent("Starting note", value: scope.target.note.path).textSelection(.enabled)
                HStack {
                    if review.isPaused {
                        Text("Schedule paused").foregroundStyle(.secondary)
                    } else if review.isChecking {
                        ProgressView("Checking saved sources…").controlSize(.small)
                    } else if !model.review.isStopped, let next = review.nextRun {
                        LabeledContent("Next check", value: next.formatted(date: .abbreviated, time: .shortened))
                    }
                    Spacer()
                    Button(review.isPaused ? "Resume" : "Pause", action: model.toggleWikiPause)
                    Button("Revoke Schedule", role: .destructive, action: model.revokeWiki)
                }
                if let checked = review.checkedAt {
                    LabeledContent("Last checked", value: checked.formatted(date: .abbreviated, time: .shortened))
                }
                if let error = review.error {
                    Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
                }
                if let preview = review.preview {
                    ScrollView {
                        Text(verbatim: preview)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                Text("Review saved paths in Wiki Topic to schedule an hourly check.").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding()
    }

    private var folderReview: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Scheduled Folder Review").font(.title2)
            Text("While PairFinder is open, one selected local folder can be reviewed hourly, when new files appear, and when the folder comes back online. Reviews count top-level files and folders without reading file contents or changing files.")
                .foregroundStyle(.secondary)

            if let folder = model.review.folder {
                Text(folder).textSelection(.enabled)
                if let nextRun = model.review.nextRun {
                    LabeledContent("Next scheduled review", value: nextRun.formatted(date: .abbreviated, time: .shortened))
                }
                if model.review.isPaused { Text("Schedule paused").foregroundStyle(.secondary) }
            }
            if let error = model.error { Text(error).foregroundStyle(.red) }

            HStack {
                if model.review.folder == nil {
                    Button("Choose Folder…", action: model.chooseFolder).disabled(model.authorizing)
                } else {
                    Button(model.review.isPaused ? "Resume" : "Pause", action: model.togglePause)
                    Button("Revoke Access", role: .destructive, action: model.revoke)
                }
                Spacer()
            }

            Text("Review History").font(.headline)
            if model.review.history.isEmpty {
                Text("No reviews yet.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List(model.review.history) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summary(entry.outcome))
                        Text("\(entry.timestamp.formatted(date: .abbreviated, time: .standard)) · \(trigger(entry.trigger))")
                            .foregroundStyle(.secondary)
                        Text(entry.folder).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.bordered)
            }
        }
        .padding()
    }

    private func summary(_ outcome: ScheduledFolderReview.Outcome) -> String {
        switch outcome {
        case let .reviewed(files, folders, added, partial):
            var summary = "\(files) \(files == 1 ? "file" : "files"), \(folders) \(folders == 1 ? "folder" : "folders")"
            if let added, added > 0 { summary += " · \(added) new" }
            if partial { summary += " · Incomplete review" }
            return summary
        case .offline: return "Folder offline or unavailable"
        case .expired: return "Folder access expired. Choose the folder again to authorize it."
        case .revoked: return "Folder access revoked"
        }
    }

    private func trigger(_ trigger: ScheduledFolderReview.Trigger) -> String {
        switch trigger {
        case .scheduled: return "Scheduled review"
        case .newFiles: return "New files detected"
        case .volumeArrival: return "Folder came online"
        case .folderUnavailable: return "Access check"
        case .accessRevoked: return "Revoked by you"
        }
    }
}
