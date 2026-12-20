import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct DriveEntry: Decodable, Identifiable {
    let id: String
    let name: String
    let directory: Bool
    let size: UInt64?
    let sha256: String?
    let text: Bool

    var canDownload: Bool { sha256 != nil && (size ?? .max) <= 512 * 1024 * 1024 }
}

struct CloudReply: Decodable {
    let accounts: [String]?
    let entries: [DriveEntry]?
    let remote: String?
    let folder: String?
    let location: String?
    let preview: String?
    let truncated: Bool?
    let downloaded: String?
    let destinationID: String?
    let copyName: String?
    let sourceIdentity: String?
    let size: UInt64?
    let maxUpload: UInt64?
    let uploaded: String?
    let error: String?
}

@MainActor
final class CloudBrowser: ObservableObject {
    @Published private(set) var accounts: [String] = []
    @Published private(set) var listing: CloudReply?
    @Published private(set) var preview: CloudReply?
    @Published private(set) var activity: String?
    @Published private(set) var message: String?
    private var request: (token: UUID, process: Process)?
    private var cancellationMessage: String?

    deinit {
        if let process = request?.process, process.isRunning { process.terminate() }
    }

    func reset() {
        cancel()
        listing = nil
        preview = nil
        message = nil
    }

    func clearPreview() { preview = nil }

    func cancel() {
        let process = request?.process
        request = nil
        activity = nil
        cancellationMessage = nil
        if let process, process.isRunning { process.terminate() }
    }

    func stopRelay() {
        guard let process = request?.process else { return }
        cancellationMessage = "Upload cancelled. Check Google Drive for the reviewed copy name before retrying."
        activity = "Stopping upload…"
        if process.isRunning { process.terminate() }
    }

    func saveDestination(remote: String, folder: String, save: @escaping (SendToDestination) -> Void) {
        run(["relay-destination", remote, folder], activity: "Checking Google Drive folder…") { reply in
            if let id = reply.destinationID {
                save(.drive(.init(remote: remote, folder: folder, folderID: id)))
            }
        }
    }

    func discover(relay: Bool) {
        reset()
        accounts = []
        run([relay ? "relay-accounts" : "accounts"], activity: "Finding configured Google Drive remotes…") { [weak self] reply in
            self?.accounts = reply.accounts ?? []
            if reply.accounts?.isEmpty == true {
                self?.message = "Configure a Google Drive remote in rclone, then reload accounts."
            }
        }
    }

    func browse(remote: String, folder: String, relay: Bool) {
        reset()
        run([relay ? "relay-list" : "list", remote, folder], activity: "Loading Google Drive folder…") { [weak self] reply in
            if reply.remote == remote && reply.folder == folder { self?.listing = reply }
        }
    }

    func openPreview(_ entry: DriveEntry) {
        guard let args = arguments(for: entry) else { return }
        preview = nil
        run(["preview"] + args, activity: "Reading text preview…") { [weak self] reply in
            self?.preview = reply
        }
    }

    func download(_ entry: DriveEntry, to folder: URL, protected: [String], onPublished: @escaping () -> Void) {
        guard let args = arguments(for: entry) else { return }
        run(["download"] + args + [folder.path] + protected, activity: "Downloading and verifying \(entry.name)…") { [weak self] reply in
            guard let path = reply.downloaded else { return }
            self?.message = "Verified and downloaded to \(path)."
            onPublished()
        }
    }

    func destinationUnavailable() {
        message = "PairFinder couldn’t verify its protected local folders."
    }

    private func arguments(for entry: DriveEntry) -> [String]? {
        guard let listing, let remote = listing.remote, let folder = listing.folder,
              let hash = entry.sha256, listing.entries?.contains(where: { $0.id == entry.id }) == true
        else { return nil }
        return [remote, folder, entry.name, entry.id, hash]
    }

    func run(_ arguments: [String], activity: String,
             interrupted: String = "The Google Drive request was interrupted. Try again.",
             receive: @escaping (CloudReply) -> Void) {
        cancel()
        let token = UUID()
        let process = Process()
        let output = Pipe()
        let executable = AdapterLocator.executable("pairfinder-cloud", override: "PAIRFINDER_CLOUD")
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        message = nil
        do {
            try process.run()
        } catch {
            message = "Can’t start the Google Drive adapter. Build the PairFinder adapters and try again."
            return
        }
        request = (token, process)
        self.activity = activity
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = Self.readReply(from: output.fileHandleForReading)
            if data == nil && process.isRunning { process.terminate() }
            process.waitUntilExit()
            let reply = data.flatMap { try? JSONDecoder().decode(CloudReply.self, from: $0) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.request?.token == token else { return }
                self.request = nil
                self.activity = nil
                if let cancellation = self.cancellationMessage {
                    self.cancellationMessage = nil
                    self.message = cancellation
                    return
                }
                guard let reply, process.terminationStatus == 0 else {
                    self.message = interrupted
                    return
                }
                if let error = reply.error {
                    self.listing = nil
                    self.preview = nil
                    self.message = error
                } else {
                    receive(reply)
                }
            }
        }
    }

    private nonisolated static func readReply(from handle: FileHandle) -> Data? {
        defer { try? handle.close() }
        // Allow room for the adapter’s normalized JSON around up to 2 MiB of metadata.
        let maxReplyBytes = 4 * 1024 * 1024
        var reply = Data()
        do {
            while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                guard chunk.count <= maxReplyBytes - reply.count else { return nil }
                reply.append(chunk)
            }
            return reply
        } catch {
            return nil
        }
    }
}

struct CloudBrowserSheet: View {
    let localFolder: Data
    let recoveryFolder: Data?
    var onSaveDestination: ((SendToDestination) -> Void)? = nil
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = CloudBrowser()
    @State private var remote = ""
    @State private var prefix = ""
    @State private var selection: DriveEntry.ID?
    @State private var pending: DownloadReview?

    private struct DownloadReview {
        let entry: DriveEntry
        let source: String
        let folder: URL
    }

    private var selected: DriveEntry? {
        browser.listing?.entries?.first(where: { $0.id == selection })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(onSaveDestination == nil ? "Google Drive" : "Choose a Google Drive Destination").font(.headline)
            HStack {
                Picker("rclone remote", selection: Binding(get: { remote }, set: { account in
                    remote = account
                    prefix = ""
                    clearSelection()
                    browser.reset()
                })) {
                    Text("Choose a remote").tag("")
                    ForEach(browser.accounts, id: \.self) { Text($0).tag($0) }
                }
                Button("Reload Accounts") {
                    remote = ""
                    prefix = ""
                    clearSelection()
                    browser.discover(relay: onSaveDestination != nil)
                }
            }
            HStack {
                TextField("Folder path (optional)", text: Binding(get: { prefix }, set: { folder in
                    prefix = folder
                    clearSelection()
                    browser.reset()
                }))
                    .onSubmit(browsePrefix)
                Button("Browse", action: browsePrefix).disabled(remote.isEmpty)
            }
            if onSaveDestination != nil {
                Text("Choose a subfolder in a configured rclone remote with upload access.")
                    .foregroundStyle(.secondary)
            }
            if let listing = browser.listing, let folder = listing.folder {
                HStack {
                    Text("\(remote):\(folder)").lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Up") { browse(folder.split(separator: "/").dropLast().joined(separator: "/")) }
                        .disabled(folder == prefix)
                    Button("Refresh") { browse(folder) }
                }
                if let location = locationLabel(listing.location) {
                    Text(location).foregroundStyle(.secondary)
                }
                List(selection: $selection) {
                    ForEach(listing.entries ?? []) { entry in
                        Label(entry.name, systemImage: entry.directory ? "folder" : "doc").tag(entry.id)
                    }
                }
                .overlay {
                    if listing.entries?.isEmpty == true { Text("This folder is empty.").foregroundStyle(.secondary) }
                }
                .frame(minHeight: 160)
                .disabled(browser.activity != nil)
                .onChange(of: selection) { _ in
                    pending = nil
                    browser.clearPreview()
                }
                HStack {
                    Button("Open Folder") {
                        guard let selected else { return }
                        browse(folder.isEmpty ? selected.name : "\(folder)/\(selected.name)")
                    }
                    .disabled(selected?.directory != true)
                    if let onSaveDestination {
                        Button("Save This Folder") {
                            browser.saveDestination(remote: remote, folder: folder) { destination in
                                onSaveDestination(destination)
                                dismiss()
                            }
                        }
                        .disabled(folder.isEmpty || browser.activity != nil)
                    } else {
                        Button("Preview Text") {
                            if let selected { browser.openPreview(selected) }
                        }
                        .disabled(selected?.text != true || selected?.sha256 == nil || browser.activity != nil)
                        Button("Download…") {
                            if let selected { chooseDestination(for: selected, folder: folder) }
                        }
                        .disabled(selected?.canDownload != true || browser.activity != nil)
                    }
                }
            }
            if let preview = browser.preview, let text = preview.preview {
                Text(preview.truncated == true ? "Preview · First 32 KiB" : "Preview").font(.subheadline)
                ScrollView {
                    Text(verbatim: text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
            }
            if let pending {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Review Download").font(.headline)
                    Text(verbatim: pending.source).textSelection(.enabled)
                    Text(verbatim: pending.folder.appendingPathComponent(pending.entry.name).path).textSelection(.enabled)
                    HStack {
                        Button("Back") { self.pending = nil }
                        Button("Download") { confirm(pending) }.disabled(browser.activity != nil)
                    }
                }
            }
            if let message = browser.message { Text(message).textSelection(.enabled) }
            HStack {
                if let activity = browser.activity {
                    ProgressView().controlSize(.small)
                    Text(activity)
                    Button("Cancel Request") { browser.cancel() }
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 560, idealWidth: 620)
        .onAppear { browser.discover(relay: onSaveDestination != nil) }
        .onDisappear { browser.cancel() }
    }

    private func clearSelection() {
        selection = nil
        pending = nil
    }

    private func locationLabel(_ location: String?) -> String? {
        switch location {
        case "my_drive": return "My Drive"
        case "shared_drive": return "Shared Drive"
        case "shared_drive_folder": return "Configured folder in a Shared Drive"
        case "configured_folder": return "Configured Drive folder"
        case "shared_with_me": return "Shared with Me"
        default: return nil
        }
    }

    private func browsePrefix() {
        guard !remote.isEmpty else { return }
        browse(prefix)
    }

    private func browse(_ folder: String) {
        clearSelection()
        browser.browse(remote: remote, folder: folder, relay: onSaveDestination != nil)
    }

    private func chooseDestination(for entry: DriveEntry, folder: String) {
        let panel = NSOpenPanel()
        panel.title = "Choose a local download folder"
        panel.prompt = "Review Download"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        if let path = String(data: localFolder, encoding: .utf8) {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        let source = folder.isEmpty ? entry.name : "\(folder)/\(entry.name)"
        pending = DownloadReview(entry: entry, source: "\(remote):\(source)", folder: directory)
    }

    private func confirm(_ review: DownloadReview) {
        pending = nil
        guard selection == review.entry.id, let journal = try? FileOperations.journalURL() else {
            browser.destinationUnavailable()
            return
        }
        var protected = [journal.path, journal.deletingLastPathComponent().appendingPathComponent("PairFinder").path]
        if let recoveryFolder {
            guard let path = String(data: recoveryFolder, encoding: .utf8) else {
                browser.destinationUnavailable()
                return
            }
            protected.append(path)
        }
        browser.download(review.entry, to: review.folder, protected: protected, onPublished: onFileChange)
    }
}
