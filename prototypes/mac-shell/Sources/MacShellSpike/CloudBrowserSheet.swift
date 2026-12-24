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

struct DriveSelection: Hashable {
    let listingID: UUID
    let entryID: DriveEntry.ID
}

struct DriveListing {
    let id = UUID()
    let remote: String
    let folder: String
    let relay: Bool
    let location: String?
    let metadataOnly: Bool
    let folderID: String?
    let destinationID: String?
    let entries: [DriveEntry]

    var providerFolderID: String? { relay ? destinationID : folderID }

    func entry(for selection: DriveSelection?) -> DriveEntry? {
        guard let selection, selection.listingID == id else { return nil }
        return entries.first { $0.id == selection.entryID }
    }
}

struct DriveDownloadFolder: Sendable {
    let url: URL
    let identity: String

    init?(_ url: URL) {
        guard FinderTransfer.path(for: url) != nil,
              let path = FinderTransfer.path(for: url.resolvingSymlinksInPath()),
              let item = FinderTransfer.movableIdentity(at: path), item.kind == S_IFDIR else { return nil }
        self.url = url
        identity = "\(item.device):\(item.inode):\(item.birthSeconds):\(item.birthNanoseconds)"
    }
}

struct CloudReply: Decodable {
    let accounts: [String]?
    let entries: [DriveEntry]?
    let remote: String?
    let folder: String?
    let location: String?
    let metadataOnly: Bool?
    let preview: String?
    let previewUnavailable: Bool?
    let truncated: Bool?
    let downloaded: String?
    let folderID: String?
    let destinationID: String?
    let copyName: String?
    let sourceIdentity: String?
    let accountIdentity: String?
    let accountLabel: ReviewedDriveAccountLabel?
    let size: UInt64?
    let maxUpload: UInt64?
    let createOnly: Bool?
    let uploaded: String?
    let copyMatches: Int?
    let error: String?
}

struct ReviewedDriveAccountLabel: Decodable {
    let text: String?

    init(from decoder: Decoder) {
        guard let container = try? decoder.singleValueContainer(),
              let label = try? container.decode(String.self), label.utf8.count <= 254,
              label.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned, .surrogate, .privateUse:
                      return false
                  default:
                      return scalar != "\u{FFFD}"
                  }
              }) else {
            text = nil
            return
        }
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        text = trimmed.isEmpty ? nil : trimmed
    }
}

@MainActor
final class CloudBrowser: ObservableObject {
    @Published private(set) var accounts: [String] = []
    @Published private(set) var listing: DriveListing?
    @Published private(set) var preview: (selection: DriveSelection, reply: CloudReply)?
    @Published private(set) var activity: String?
    @Published private(set) var message: String?
    private var parents: [(folder: String, id: String?)] = []
    private var pendingFolder: FolderRequest?
    private var request: (token: UUID, process: Process)?
    private var cancellationMessage: String?

    private struct FolderRequest {
        let remote: String
        let folder: String
        let relay: Bool
        let expectedID: String?
    }

    private var recoverableFolder: FolderRequest? {
        guard activity == nil, listing == nil else { return nil }
        return pendingFolder
    }

    var recoveryLocation: String? { recoverableFolder.map { "\($0.remote):\($0.folder)" } }
    var canGoUp: Bool { !parents.isEmpty && (listing != nil || recoverableFolder != nil) }

    deinit {
        if let process = request?.process, process.isRunning { process.terminate() }
    }

    func reset() {
        cancel()
        parents.removeAll()
        pendingFolder = nil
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

    func saveDestination(_ source: DriveListing, save: @escaping (SendToDestination) -> Void) {
        guard listing?.id == source.id, let id = source.destinationID else { return }
        run(["relay-destination", source.remote, source.folder, id], activity: "Checking Google Drive folder…") { reply in
            if reply.destinationID == id {
                save(.drive(.init(remote: source.remote, folder: source.folder, folderID: id)))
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

    func browse(remote: String, folder: String, relay: Bool, expectedID: String? = nil) {
        parents.removeAll()
        loadFolder(.init(remote: remote, folder: folder, relay: relay, expectedID: expectedID))
    }

    func openFolder(_ selection: DriveSelection) {
        guard let listing, let entry = listing.entry(for: selection), entry.directory else { return }
        parents.append((listing.folder, listing.providerFolderID))
        let folder = listing.folder.isEmpty ? entry.name : "\(listing.folder)/\(entry.name)"
        loadFolder(.init(remote: listing.remote, folder: folder, relay: listing.relay, expectedID: entry.id))
    }

    func goUp(from source: DriveListing) {
        guard listing?.id == source.id else { return }
        loadParent(remote: source.remote, relay: source.relay)
    }

    func refresh(_ source: DriveListing) {
        guard listing?.id == source.id else { return }
        loadFolder(.init(remote: source.remote, folder: source.folder, relay: source.relay, expectedID: source.providerFolderID))
    }

    func retryFolder() {
        guard let folder = recoverableFolder else { return }
        loadFolder(folder)
    }

    func goUpFromFailedFolder() {
        guard let folder = recoverableFolder else { return }
        loadParent(remote: folder.remote, relay: folder.relay)
    }

    private func loadParent(remote: String, relay: Bool) {
        guard let parent = parents.popLast() else { return }
        loadFolder(.init(remote: remote, folder: parent.folder, relay: relay, expectedID: parent.id))
    }

    private func loadFolder(_ target: FolderRequest) {
        // Keep the locator through a failed or cancelled load without retaining a listing.
        pendingFolder = target
        listing = nil
        preview = nil
        var arguments = [target.relay ? "relay-list" : "list", target.remote, target.folder]
        if let expectedID = target.expectedID { arguments.append(expectedID) }
        run(arguments, activity: "Loading Google Drive folder…") { [weak self] reply in
            let folderID = target.relay ? nil : reply.folderID
            let destinationID = target.relay ? reply.destinationID : nil
            let identityMatches = target.relay ? target.expectedID == nil || destinationID == target.expectedID
                : folderID == target.expectedID
            guard identityMatches, reply.remote == target.remote, reply.folder == target.folder, let entries = reply.entries else {
                self?.message = "PairFinder couldn’t verify the selected Google Drive folder. Browse its parent and select it again."
                return
            }
            self?.pendingFolder = nil
            self?.listing = DriveListing(
                remote: target.remote, folder: target.folder, relay: target.relay, location: reply.location,
                metadataOnly: reply.metadataOnly == true,
                folderID: folderID, destinationID: destinationID, entries: entries
            )
        }
    }

    func openPreview(_ selection: DriveSelection) {
        guard let source = fileSource(for: selection) else { return }
        let arguments = ["preview"] + source.arguments + (source.folderID.map { [$0] } ?? [])
        preview = nil
        run(arguments, activity: "Reading text preview…") { [weak self] reply in
            self?.preview = (selection, reply)
        }
    }

    func download(_ selection: DriveSelection, to folder: DriveDownloadFolder, protected: [String], onPublished: @escaping () -> Void) {
        guard let source = fileSource(for: selection) else { return }
        let operation = source.folderID == nil ? "download-reviewed" : "download-reviewed-in-folder"
        let arguments = [operation] + source.arguments + [folder.url.path, folder.identity]
            + (source.folderID.map { [$0] } ?? []) + protected
        run(arguments, activity: "Downloading and verifying \(source.name)…") { [weak self] reply in
            guard let path = reply.downloaded else { return }
            self?.message = "Verified and downloaded to \(path)."
            onPublished()
        }
    }

    func downloadFolderUnavailable() {
        message = "PairFinder couldn’t verify the selected download folder. Choose it again."
    }

    func destinationUnavailable() {
        message = "PairFinder couldn’t verify its protected local folders."
    }

    private func fileSource(for selection: DriveSelection) -> (name: String, arguments: [String], folderID: String?)? {
        guard let listing, !listing.metadataOnly, let entry = listing.entry(for: selection), let hash = entry.sha256
        else { return nil }
        return (entry.name, [listing.remote, listing.folder, entry.name, entry.id, hash], listing.folderID)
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
                    if arguments.first != "preview" || reply.previewUnavailable != true {
                        self.listing = nil
                    }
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
    @State private var selection: DriveSelection?
    @State private var pending: DownloadReview?
    @State private var destinationCheck: UUID?

    private struct DownloadReview {
        let entry: DriveEntry
        let selection: DriveSelection
        let source: String
        let folder: DriveDownloadFolder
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
            if let listing = browser.listing {
                let folder = listing.folder
                let activeSelection = selection
                let selected = listing.entry(for: activeSelection)
                HStack {
                    Text("\(listing.remote):\(folder)").lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Up") {
                        clearSelection()
                        browser.goUp(from: listing)
                    }
                    .disabled(!browser.canGoUp)
                    Button("Refresh") {
                        clearSelection()
                        browser.refresh(listing)
                    }
                }
                if let location = locationLabel(listing.location) {
                    Text(location).foregroundStyle(.secondary)
                }
                if onSaveDestination == nil, listing.metadataOnly {
                    Text("This remote has metadata-only access. Configure and reconnect it in rclone with drive.readonly to preview or download files.")
                        .foregroundStyle(.secondary)
                }
                List(selection: $selection) {
                    ForEach(listing.entries) { entry in
                        Label(entry.name, systemImage: entry.directory ? "folder" : "doc")
                            .tag(DriveSelection(listingID: listing.id, entryID: entry.id))
                    }
                }
                .overlay {
                    if listing.entries.isEmpty { Text("This folder is empty.").foregroundStyle(.secondary) }
                }
                .frame(minHeight: 160)
                .disabled(browser.activity != nil)
                .onChange(of: selection) { _ in
                    pending = nil
                    destinationCheck = nil
                    browser.clearPreview()
                }
                HStack {
                    Button("Open Folder") {
                        guard let activeSelection else { return }
                        clearSelection()
                        browser.openFolder(activeSelection)
                    }
                    .disabled(selected?.directory != true)
                    if let onSaveDestination {
                        Button("Save This Folder") {
                            browser.saveDestination(listing) { destination in
                                onSaveDestination(destination)
                                dismiss()
                            }
                        }
                        .disabled(listing.destinationID == nil || browser.activity != nil)
                    } else {
                        Button("Preview Text") {
                            if let activeSelection { browser.openPreview(activeSelection) }
                        }
                        .disabled(listing.metadataOnly || selected?.text != true || selected?.sha256 == nil || browser.activity != nil)
                        Button("Download…") {
                            if let activeSelection { chooseDestination(for: activeSelection, in: listing) }
                        }
                        .disabled(listing.metadataOnly || selected?.canDownload != true || browser.activity != nil || destinationCheck != nil)
                    }
                }
            } else if let location = browser.recoveryLocation {
                HStack {
                    Text(verbatim: location).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Up") {
                        clearSelection()
                        browser.goUpFromFailedFolder()
                    }
                    .disabled(!browser.canGoUp)
                    Button("Retry") {
                        clearSelection()
                        browser.retryFolder()
                    }
                }
            }
            if let preview = browser.preview, preview.selection == selection, let text = preview.reply.preview {
                Text(preview.reply.truncated == true ? "Preview · First 32 KiB" : "Preview").font(.subheadline)
                ScrollView {
                    Text(verbatim: text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
            }
            if let pending, pending.selection == selection, pending.selection.listingID == browser.listing?.id {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Review Download").font(.headline)
                    Text(verbatim: pending.source).textSelection(.enabled)
                    Text(verbatim: pending.folder.url.appendingPathComponent(pending.entry.name).path).textSelection(.enabled)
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
                } else if destinationCheck != nil {
                    ProgressView().controlSize(.small)
                    Text("Checking the download folder…")
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(minWidth: 560, idealWidth: 620)
        .onAppear { browser.discover(relay: onSaveDestination != nil) }
        .onDisappear {
            clearSelection()
            browser.reset()
        }
    }

    private func clearSelection() {
        selection = nil
        pending = nil
        destinationCheck = nil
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
        clearSelection()
        browser.browse(remote: remote, folder: prefix, relay: onSaveDestination != nil)
    }

    private func chooseDestination(for selection: DriveSelection, in listing: DriveListing) {
        guard !listing.metadataOnly, let entry = listing.entry(for: selection),
              browser.listing?.id == listing.id else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a local download folder"
        panel.prompt = "Review Download"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        if let path = String(data: localFolder, encoding: .utf8) {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        guard panel.runModal() == .OK, let directory = panel.url,
              self.selection == selection, browser.listing?.id == listing.id else { return }
        pending = nil
        let request = UUID()
        destinationCheck = request
        let work = Task.detached(priority: .userInitiated) { DriveDownloadFolder(directory) }
        Task { @MainActor in
            let folder = await work.value
            guard destinationCheck == request else { return }
            destinationCheck = nil
            guard self.selection == selection, browser.listing?.id == listing.id else { return }
            guard let folder else {
                browser.downloadFolderUnavailable()
                return
            }
            let source = listing.folder.isEmpty ? entry.name : "\(listing.folder)/\(entry.name)"
            pending = DownloadReview(
                entry: entry, selection: selection, source: "\(listing.remote):\(source)", folder: folder
            )
        }
    }

    private func confirm(_ review: DownloadReview) {
        pending = nil
        guard selection == review.selection, browser.listing?.id == review.selection.listingID else { return }
        guard let journal = try? FileOperations.journalURL() else {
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
        browser.download(review.selection, to: review.folder, protected: protected, onPublished: onFileChange)
    }
}
