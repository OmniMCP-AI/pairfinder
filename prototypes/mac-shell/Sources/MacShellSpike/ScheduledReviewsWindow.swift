import AppKit
import PaneNavigation
import SwiftUI

@MainActor
final class ScheduledReviewsModel: ObservableObject {
    private(set) var review: ScheduledFolderReview
    @Published private(set) var authorizing = false
    @Published private(set) var error: String?

    private static let storageKey = "PairFinder.scheduledFolderReview"
    private let defaults = UserDefaults.standard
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
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.inspect() }
        }
        let notifications = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                let unmounted = event.name == NSWorkspace.didUnmountNotification
                    ? (event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.standardizedFileURL.path : nil
                Task { @MainActor in
                    if let unmounted { self?.volumeUnmounted(unmounted) }
                    self?.inspect()
                }
            })
        }
        inspect()
    }

    deinit {
        timer?.invalidate()
        inspection?.cancel()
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
    }

    func revoke() {
        change { $0.revoke(at: Date()) }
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
        inspect()
    }

    private func volumeUnmounted(_ path: String) {
        var next = review
        next.volumeUnmounted(at: path, time: Date())
        if next.history != review.history {
            inspection?.cancel()
            save(next)
        }
    }

    private func inspect() {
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
            if self.inspectAgain { self.inspect() }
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
            if model.review.isStopped { Text("All scheduled reviews stopped").foregroundStyle(.secondary) }
            if let error = model.error { Text(error).foregroundStyle(.red) }

            HStack {
                if model.review.folder == nil {
                    Button("Choose Folder…", action: model.chooseFolder).disabled(model.authorizing)
                } else {
                    Button(model.review.isPaused ? "Resume" : "Pause", action: model.togglePause)
                    Button("Revoke Access", role: .destructive, action: model.revoke)
                }
                Spacer()
                Button(model.review.isStopped ? "Allow Scheduled Reviews" : "Stop All Scheduled Reviews", action: model.toggleStop)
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
        .frame(minWidth: 540, minHeight: 370)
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
