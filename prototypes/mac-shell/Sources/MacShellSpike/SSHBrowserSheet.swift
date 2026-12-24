import AppKit
import PaneNavigation
import Darwin
import Foundation
import SwiftUI

private struct SSHListing: Decodable {
    struct Entry: Decodable, Identifiable {
        let name: [UInt8]
        let kind: String
        var id: [UInt8] { name }
        var icon: String {
            switch kind {
            case "directory": return "folder"
            case "link": return "link"
            case "file": return "doc"
            default: return "questionmark.square"
            }
        }
    }

    let path: [UInt8]
    let entries: [Entry]
}

private struct SSHTransferProgress: Decodable {
    let copiedBytes: UInt64
    let totalBytes: UInt64

    private enum CodingKeys: String, CodingKey {
        case copiedBytes = "copied_bytes"
        case totalBytes = "total_bytes"
    }

    var summary: String {
        let copied = ByteCountFormatter.string(fromByteCount: Int64(clamping: copiedBytes), countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: Int64(clamping: totalBytes), countStyle: .file)
        return "\(copied) of \(total)"
    }
}

private final class SSHBrowserModel: ObservableObject {
    struct DownloadRequest: Encodable {
        let directory: [UInt8]
        let name: [UInt8]
        let folder: [UInt8]
        let protected: [[UInt8]]
        let progress = true
    }

    struct UploadPreview: Decodable {
        let source: [UInt8]
        let destination: [UInt8]
    }

    struct DownloadPreview: Decodable {
        let directory: [UInt8]
        let name: [UInt8]
        let destination: [UInt8]
    }

    private struct UploadRequest: Encodable {
        let directory: [UInt8]
        let source: [UInt8]
    }

    private struct PrepareUpload: Encodable {
        let prepareUpload: UploadRequest

        private enum CodingKeys: String, CodingKey {
            case prepareUpload = "prepare_upload"
        }
    }

    private struct UploadDecision: Encodable {
        let upload: Bool
        let progress = true
    }

    private struct PrepareDownload: Encodable {
        let reviewDownload: DownloadRequest

        private enum CodingKeys: String, CodingKey {
            case reviewDownload = "review_download"
        }
    }

    private struct DownloadDecision: Encodable {
        let confirmDownload: Bool

        private enum CodingKeys: String, CodingKey {
            case confirmDownload = "confirm_download"
        }
    }

    private struct UploadResult: Decodable {
        let transfer: String?
        let error: String?
        let stage: [UInt8]?
    }

    private struct Reply: Decodable {
        let listing: SSHListing?
        let error: String?
        let transfer: String?
        let uploadPreview: UploadPreview?
        let downloadPreview: DownloadPreview?
        let uploading: [UInt8]?
        let uploadResult: UploadResult?
        let transferProgress: SSHTransferProgress?

        private enum CodingKeys: String, CodingKey {
            case listing, error, transfer, uploading
            case uploadPreview = "upload_preview"
            case downloadPreview = "download_preview"
            case uploadResult = "upload_result"
            case transferProgress = "transfer_progress"
        }
    }

    @Published private(set) var host: String?
    @Published private(set) var listing: SSHListing?
    @Published private(set) var loading = false
    @Published private(set) var disconnecting = false
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    @Published private(set) var downloadStage: String?
    @Published private(set) var uploadStage: String?
    @Published private(set) var transferProgress: SSHTransferProgress?
    @Published private(set) var uploadPreview: UploadPreview?
    @Published private(set) var downloadPreview: DownloadPreview?
    @Published private(set) var completedUploads = 0
    var transferStage: String? { uploadStage ?? downloadStage }
    private var uploadStagePath: [UInt8]?
    private var initialDirectory: [UInt8]?
    var downloaded: (() -> Void)?
    private var input: FileHandle?
    private var process: Process?
    private var output = Data()

    deinit { try? input?.close() }

    func connect(alias: String, account: String? = nil, directory: [UInt8]? = nil) {
        guard process == nil else { return }
        let worker = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let writer = inputPipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            error = "Can’t prepare the SSH connection."
            return
        }
        let executable = AdapterLocator.executable("pairfinder-sftp", override: "PAIRFINDER_SFTP")
        worker.executableURL = URL(fileURLWithPath: executable)
        worker.arguments = [alias] + (account.map { [$0] } ?? [])
        worker.standardInput = inputPipe
        worker.standardOutput = outputPipe
        worker.standardError = FileHandle.nullDevice
        do { try worker.run() }
        catch {
            self.error = "Can’t start the SSH browser. Build the PairFinder adapters and try again."
            return
        }
        process = worker
        input = writer
        host = alias
        initialDirectory = directory
        loading = true
        error = nil
        notice = nil
        output.removeAll()
        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { [weak self] in self?.receive(data) }
        }
    }

    func open(_ path: [UInt8]) {
        downloadPreview = nil
        send(path)
    }

    func prepareDownload(_ request: DownloadRequest) {
        guard !loading, let listing, listing.path == request.directory,
              listing.entries.contains(where: { $0.name == request.name && $0.kind == "file" }),
              input != nil else { return }
        send(PrepareDownload(reviewDownload: request))
    }

    func backFromDownloadPreview() {
        guard !loading, downloadPreview != nil else { return }
        downloadPreview = nil
        send(DownloadDecision(confirmDownload: false))
    }

    func download() {
        guard !loading, downloadPreview != nil, input != nil else { return }
        downloadPreview = nil
        downloadStage = "Checking the SSH file and local destination…"
        send(DownloadDecision(confirmDownload: true))
    }

    func prepareUpload(directory: [UInt8], source: [UInt8]) {
        guard !loading, listing?.path == directory else { return }
        send(PrepareUpload(prepareUpload: .init(directory: directory, source: source)))
    }

    func backFromUploadPreview() {
        guard !loading, uploadPreview != nil else { return }
        uploadPreview = nil
        send(UploadDecision(upload: false))
    }

    func upload() {
        guard !loading, uploadPreview != nil, listing != nil, input != nil else { return }
        uploadPreview = nil
        uploadStage = "Checking the local file and SSH destination…"
        send(UploadDecision(upload: true))
    }

    private func send(_ request: some Encodable) {
        guard !loading, let input else { return }
        loading = true
        error = nil
        notice = nil
        transferProgress = nil
        do {
            var data = try JSONEncoder().encode(request)
            data.append(10)
            try input.write(contentsOf: data)
        } catch {
            let interruption: String
            if uploadStage != nil {
                interruption = "The SSH upload was interrupted."
            } else if downloadStage != nil {
                interruption = "The SSH download was interrupted."
            } else {
                interruption = "The SSH connection closed."
            }
            uploadStage = nil
            downloadStage = nil
            disconnect()
            self.error = interruption
        }
    }

    func showDestinationError() {
        notice = nil
        error = "PairFinder couldn’t verify its protected local folders."
    }

    func disconnect() {
        guard let input else { return }
        disconnecting = true
        initialDirectory = nil
        uploadPreview = nil
        downloadPreview = nil
        loading = false
        listing = nil
        self.input = nil
        try? input.close()
    }

    private func receive(_ bytes: Data) {
        if bytes.isEmpty {
            if uploadStage != nil {
                if let uploadStagePath {
                    let location = host ?? "the SSH host"
                    error = "The SSH connection closed before the upload outcome was confirmed. Check the destination and the possible staging folder on \(location).\n\(displaySSHPath(uploadStagePath))"
                } else if disconnecting {
                    notice = "Upload canceled."
                } else if error == nil {
                    error = "The SSH upload was interrupted."
                }
            } else if downloadStage != nil {
                if disconnecting { notice = "Download canceled." }
                else if error == nil { error = "The SSH download was interrupted." }
            } else if !disconnecting, error == nil {
                error = "The SSH connection closed."
            }
            downloadStage = nil
            uploadStage = nil
            uploadStagePath = nil
            transferProgress = nil
            initialDirectory = nil
            uploadPreview = nil
            downloadPreview = nil
            try? input?.close()
            input = nil
            process = nil
            host = nil
            loading = false
            disconnecting = false
            listing = nil
            output.removeAll()
            return
        }
        guard !disconnecting || transferStage != nil else { return }
        output.append(bytes)
        guard output.count <= 5 * 1024 * 1024 else {
            disconnect()
            error = "The SSH listing is too large to display."
            return
        }
        while let newline = output.firstIndex(of: 10) {
            defer { output.removeSubrange(...newline) }
            do {
                let reply = try JSONDecoder().decode(Reply.self, from: output.prefix(upTo: newline))
                if let listing = reply.listing {
                    let directory = initialDirectory
                    initialDirectory = nil
                    if let directory, directory != listing.path {
                        loading = false
                        open(directory)
                        continue
                    }
                    self.listing = listing
                }
                if let preview = reply.uploadPreview { uploadPreview = preview }
                if let preview = reply.downloadPreview { downloadPreview = preview }
                if let stage = reply.uploading {
                    uploadStage = "Uploading to the SSH directory…"
                    uploadStagePath = stage
                    continue
                }
                if let progress = reply.transferProgress {
                    if transferStage != nil, progress.copiedBytes <= progress.totalBytes {
                        transferProgress = progress
                    }
                    continue
                }
                if let result = reply.uploadResult {
                    receiveUpload(result)
                    continue
                }
                if reply.transfer == "downloading" {
                    downloadStage = "Downloading to the selected folder…"
                    continue
                }
                switch reply.transfer {
                case "downloaded":
                    notice = "Download complete."
                    downloaded?()
                case "skipped":
                    notice = "Skipped. An item already exists at the destination."
                default:
                    error = reply.error
                }
                downloadStage = nil
                uploadStage = nil
                transferProgress = nil
                loading = false
            } catch {
                disconnect()
                self.error = "The SSH browser returned an unreadable listing."
                return
            }
        }
    }

    private func receiveUpload(_ result: UploadResult) {
        switch result.transfer {
        case "uploaded":
            notice = "Upload complete."
            completedUploads += 1
        case "skipped":
            notice = "Skipped. An item already exists at the SSH destination."
            completedUploads += 1
        default:
            error = result.error
        }
        if let stage = result.stage {
            let leftover = "A private staging folder may remain on \(host ?? "the SSH host").\n\(displaySSHPath(stage))"
            error = [error, leftover].compactMap { $0 }.joined(separator: "\n")
        }
        uploadStage = nil
        uploadStagePath = nil
        transferProgress = nil
        loading = false
    }
}

struct SSHSendRequest: Identifiable {
    let id = UUID()
    let destination: SendToDestination.SSH
    let files: [FinderTransfer.File]
    let localFolder: Data
    let sourceApproval: SMBFileOperationApproval?

    init(destination: SendToDestination.SSH, files: [FinderTransfer.File], localFolder: Data,
         sourceApproval: SMBFileOperationApproval? = nil) {
        self.destination = destination
        self.files = files
        self.localFolder = localFolder
        self.sourceApproval = sourceApproval
    }
}

struct SSHBrowserSheet: View {
    let localFolder: Data
    let recoveryFolder: Data?
    let sendRequest: SSHSendRequest?
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = SSHBrowserModel()
    @State private var alias = ""
    @State private var nextFile = 0
    @State private var savedSourceError: String?
    @State private var terminalTarget: ContextualTerminal.Remote?
    @State private var terminalOpening = false
    @State private var terminalError: String?
    @State private var terminalNotice: String?

    init(localFolder: Data, recoveryFolder: Data?, sendRequest: SSHSendRequest? = nil, onFileChange: @escaping () -> Void) {
        self.localFolder = localFolder
        self.recoveryFolder = recoveryFolder
        self.sendRequest = sendRequest
        self.onFileChange = onFileChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(sendRequest == nil ? "SSH Browser" : "Send To SSH Folder").font(.headline)
            if let target = sendRequest?.destination {
                Text("This Mac → \(target.login)").font(.subheadline)
                Text(target.directory).textSelection(.enabled)
            }
            if let host = browser.host {
                if sendRequest == nil {
                    Label(host, systemImage: "network")
                        .accessibilityLabel("SSH host \(host)")
                }
                if browser.disconnecting {
                    ProgressView(browser.uploadStage != nil ? "Canceling upload…" :
                        (browser.downloadStage != nil ? "Canceling download…" : "Disconnecting…"))
                } else if browser.loading {
                    progressLabel(host: host)
                }
            } else if let destination = sendRequest?.destination {
                Button("Connect to \(destination.alias)") {
                    browser.connect(alias: destination.alias, account: destination.account,
                                    directory: Array(destination.directory.utf8))
                }
            } else {
                HStack {
                    TextField("OpenSSH host alias", text: $alias).onSubmit(connect)
                    Button("Connect", action: connect)
                        .disabled(alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text("Use an alias from your OpenSSH setup for a host you already trust.")
                    .foregroundStyle(.secondary)
            }
            if let error = browser.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let notice = browser.notice {
                Text(notice).foregroundStyle(.secondary)
            }
            if let savedSourceError {
                Text(savedSourceError).foregroundStyle(.red).textSelection(.enabled)
            }
            if let terminalError {
                Text(terminalError).foregroundStyle(.red).textSelection(.enabled)
            }
            if let terminalNotice {
                Text(terminalNotice).foregroundStyle(.secondary)
            }
            if let preview = browser.downloadPreview, let host = browser.host {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Download this file?").font(.headline)
                    Text("From \(host) · OpenSSH account configured for this host")
                    Text(displaySSHPath(join(preview.directory, preview.name))).textSelection(.enabled)
                    Text("To this Mac")
                    Text(displaySSHPath(preview.destination)).textSelection(.enabled)
                    Text("PairFinder skips the download if the destination already exists.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Back", action: browser.backFromDownloadPreview)
                        Button("Download", action: browser.download)
                    }
                }
            }
            if let preview = browser.uploadPreview, let host = browser.host {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Upload this file?").font(.headline)
                    Text("From this Mac")
                    Text(displaySSHPath(preview.source)).textSelection(.enabled)
                    Text("To \(sendRequest?.destination.login ?? "\(host) · OpenSSH account configured for this host")")
                    Text(displaySSHPath(preview.destination)).textSelection(.enabled)
                    Text("PairFinder skips the upload if the destination already exists.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Back", action: browser.backFromUploadPreview)
                        Button("Upload") {
                            if validateSavedSource() { browser.upload() }
                            else { browser.backFromUploadPreview() }
                        }
                    }
                }
            }
            if let request = sendRequest {
                savedTransfer(request)
                Spacer()
            } else if let listing = browser.listing {
                HStack {
                    Text(displaySSHPath(listing.path)).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Up") {
                        let slash = listing.path.lastIndex(of: 47) ?? 0
                        browser.open(Array(listing.path.prefix(max(1, slash))))
                    }
                        .disabled(listing.path == [47])
                    Button("Refresh") { browser.open(listing.path) }
                    Button("Upload…") { chooseSource(directory: listing.path) }
                }
                .disabled(browser.loading || browser.downloadPreview != nil || browser.uploadPreview != nil)
                if listing.entries.isEmpty {
                    Text("This directory is empty.").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(listing.entries) { entry in
                        if entry.kind == "directory" {
                            Button {
                                browser.open(listing.path + (listing.path.last == 47 ? [] : [47]) + entry.name)
                            } label: {
                                Label(displaySSHPath(entry.name), systemImage: entry.icon).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .disabled(browser.loading || browser.downloadPreview != nil || browser.uploadPreview != nil)
                        } else if entry.kind == "file" {
                            HStack {
                                Label(displaySSHPath(entry.name), systemImage: entry.icon).lineLimit(1)
                                Spacer()
                                Button("Download…") { chooseDestination(directory: listing.path, name: entry.name) }
                                    .accessibilityLabel("Download \(displaySSHPath(entry.name))")
                            }
                            .disabled(browser.loading || browser.downloadPreview != nil || browser.uploadPreview != nil)
                        } else {
                            Label(displaySSHPath(entry.name), systemImage: entry.icon).lineLimit(1)
                        }
                    }
                }
            } else {
                Spacer()
            }
            HStack {
                Spacer()
                if let host = browser.host, let listing = browser.listing {
                    Button("Open Remote Terminal…") { reviewTerminal(host: host, directory: listing.path) }
                        .disabled(terminalOpening || browser.loading || browser.disconnecting)
                }
                if browser.host != nil {
                    Button(disconnectTitle) {
                        browser.disconnect()
                    }
                    .disabled(browser.disconnecting)
                }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(browser.uploadStage != nil)
            }
        }
        .padding(16)
        .frame(minWidth: 540, minHeight: 400)
        .interactiveDismissDisabled(browser.uploadStage != nil)
        .onAppear { browser.downloaded = onFileChange }
        .onChange(of: browser.host) { _ in
            terminalTarget = nil
            terminalError = nil
            terminalNotice = nil
        }
        .onChange(of: browser.completedUploads) { _ in
            if sendRequest != nil { nextFile += 1 }
        }
        .onDisappear(perform: browser.disconnect)
        .alert("Open Remote Terminal?", isPresented: Binding(
            get: { terminalTarget != nil },
            set: { if !$0 { terminalTarget = nil } }
        ), presenting: terminalTarget) { target in
            Button("Open Terminal") { openTerminal(target) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("SSH session on \(target.login)\n\(target.directory)")
        }
    }

    @ViewBuilder
    private func progressLabel(host: String) -> some View {
        let label = browser.transferStage ?? (browser.listing == nil ? "Connecting to \(host)…" : "Reading directory…")
        if let progress = browser.transferProgress {
            if progress.copiedBytes == progress.totalBytes {
                ProgressView(browser.uploadStage != nil ? "Verifying upload…" : "Verifying download…")
            } else {
                ProgressView(value: Double(progress.copiedBytes), total: Double(progress.totalBytes)) {
                    Text(label)
                } currentValueLabel: {
                    Text(progress.summary)
                }
            }
        } else {
            ProgressView(label)
        }
    }

    private func reviewTerminal(host: String, directory: [UInt8]) {
        terminalOpening = true
        terminalError = nil
        terminalNotice = nil
        Task {
            defer { terminalOpening = false }
            do {
                let account: String
                if let saved = sendRequest?.destination { account = saved.account }
                else { account = try await ContextualTerminal.configuredAccount(for: host) }
                guard browser.host == host, browser.listing?.path == directory,
                      !browser.loading, !browser.disconnecting else { return }
                terminalTarget = try ContextualTerminal.Remote(alias: host, account: account, directory: Data(directory))
            } catch {
                terminalError = error.localizedDescription
            }
        }
    }

    private func openTerminal(_ target: ContextualTerminal.Remote) {
        guard browser.host == target.alias, browser.listing?.path == Array(target.directory.utf8),
              !browser.loading, !browser.disconnecting else {
            terminalError = "The SSH folder is unavailable. Reconnect and open it again."
            return
        }
        terminalOpening = true
        Task {
            defer { terminalOpening = false }
            do {
                try await ContextualTerminal.open(remote: target)
                terminalNotice = "Terminal started the SSH handoff. Check Terminal for the connection result."
            } catch {
                terminalError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func savedTransfer(_ request: SSHSendRequest) -> some View {
        if nextFile == request.files.count {
            Text("Reviewed all \(request.files.count) selected files.")
        } else if browser.uploadPreview == nil, browser.transferStage == nil {
            let source = request.files[nextFile].path
            Text("File \(nextFile + 1) of \(request.files.count)")
            Text(displaySSHPath(Array(source))).textSelection(.enabled)
            if let listing = browser.listing {
                HStack {
                    Button("Review Upload…") {
                        guard validateSavedSource() else { return }
                        browser.prepareUpload(directory: listing.path, source: Array(source))
                    }
                    .disabled(savedSourceError != nil)
                    Button("Skip File") { nextFile += 1 }
                }
                .disabled(browser.loading)
            }
        }
    }

    private func validateSavedSource() -> Bool {
        guard savedSourceError == nil else { return false }
        do {
            try sendRequest?.sourceApproval?.validate()
            return true
        } catch {
            savedSourceError = error.localizedDescription
            return false
        }
    }

    private var disconnectTitle: String {
        if browser.uploadStage != nil { return "Cancel Upload" }
        if browser.downloadStage != nil { return "Cancel Download" }
        return browser.loading ? "Cancel" : "Disconnect"
    }

    private func chooseSource(directory: [UInt8]) {
        guard let host = browser.host else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a local file to upload"
        panel.prompt = "Review Upload"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.directoryURL = localPaneURL
        panel.begin { response in
            guard response == .OK, browser.host == host, browser.listing?.path == directory,
                  let source = panel.url.flatMap(pathBytes) else { return }
            browser.prepareUpload(directory: directory, source: source)
        }
    }

    private func chooseDestination(directory: [UInt8], name: [UInt8]) {
        guard let host = browser.host else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a local download folder"
        panel.prompt = "Review Download"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.directoryURL = localPaneURL
        panel.begin { response in
            guard response == .OK, browser.host == host, browser.listing?.path == directory,
                  let folder = panel.url.flatMap(pathBytes) else { return }
            prepareDownload(directory: directory, name: name, folder: folder)
        }
    }

    private func prepareDownload(directory: [UInt8], name: [UInt8], folder: [UInt8]) {
        guard let journal = try? FileOperations.journalURL(),
              let journalPath = pathBytes(journal),
              let appPath = pathBytes(journal.deletingLastPathComponent().appendingPathComponent("PairFinder"))
        else {
            browser.showDestinationError()
            return
        }
        var protected = [journalPath, appPath]
        if let recoveryFolder { protected.append(Array(recoveryFolder)) }
        browser.prepareDownload(.init(directory: directory, name: name, folder: folder, protected: protected))
    }

    private var localPaneURL: URL? {
        let path = localFolder.map { CChar(bitPattern: $0) } + [0]
        return path.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil) }
        }
    }

    private func pathBytes(_ url: URL) -> [UInt8]? {
        url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { Array(Data(bytes: $0, count: strlen($0))) }
        }
    }

    private func join(_ directory: [UInt8], _ leaf: [UInt8]) -> [UInt8] {
        directory + (directory.last == 47 ? [] : [47]) + leaf
    }

    private func connect() {
        let host = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty { browser.connect(alias: host) }
    }
}

private func displaySSHPath(_ bytes: [UInt8]) -> String {
    if let name = String(bytes: bytes, encoding: .utf8),
       name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
        return name
    }
    return "0x" + bytes.map { String(format: "%02x", $0) }.joined()
}
