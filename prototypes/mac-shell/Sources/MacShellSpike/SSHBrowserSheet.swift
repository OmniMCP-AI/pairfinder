import AppKit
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

private final class SSHBrowserModel: ObservableObject {
    struct DownloadRequest: Encodable {
        let directory: [UInt8]
        let name: [UInt8]
        let folder: [UInt8]
        let protected: [[UInt8]]
    }

    private struct ConfirmedDownload: Encodable {
        let download: DownloadRequest
    }

    private struct Reply: Decodable {
        let listing: SSHListing?
        let error: String?
        let transfer: String?
    }

    @Published private(set) var host: String?
    @Published private(set) var listing: SSHListing?
    @Published private(set) var loading = false
    @Published private(set) var disconnecting = false
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    @Published private(set) var downloadStage: String?
    var downloaded: (() -> Void)?
    private var input: FileHandle?
    private var process: Process?
    private var output = Data()

    deinit { try? input?.close() }

    func connect(alias: String) {
        guard process == nil else { return }
        let worker = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let writer = inputPipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            error = "Can’t prepare the SSH connection."
            return
        }
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_SFTP"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-sftp").path
        worker.executableURL = URL(fileURLWithPath: executable)
        worker.arguments = [alias]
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
        send(path)
    }

    func download(_ request: DownloadRequest) {
        guard !loading, let listing, listing.path == request.directory,
              listing.entries.contains(where: { $0.name == request.name && $0.kind == "file" }),
              input != nil else { return }
        downloadStage = "Checking the SSH file and local destination…"
        send(ConfirmedDownload(download: request))
    }

    private func send(_ request: some Encodable) {
        guard !loading, let input else { return }
        loading = true
        error = nil
        notice = nil
        do {
            var data = try JSONEncoder().encode(request)
            data.append(10)
            try input.write(contentsOf: data)
        } catch {
            let wasDownloading = downloadStage != nil
            downloadStage = nil
            disconnect()
            self.error = wasDownloading ? "The SSH download was interrupted." : "The SSH connection closed."
        }
    }

    func showDestinationError() {
        notice = nil
        error = "PairFinder couldn’t verify its protected local folders."
    }

    func disconnect() {
        guard let input else { return }
        disconnecting = true
        loading = false
        listing = nil
        self.input = nil
        try? input.close()
    }

    private func receive(_ bytes: Data) {
        if bytes.isEmpty {
            if downloadStage != nil {
                if disconnecting { notice = "Download canceled." }
                else if error == nil { error = "The SSH download was interrupted." }
            } else if !disconnecting, error == nil {
                error = "The SSH connection closed."
            }
            downloadStage = nil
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
        guard !disconnecting || downloadStage != nil else { return }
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
                if let listing = reply.listing { self.listing = listing }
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
                loading = false
            } catch {
                disconnect()
                self.error = "The SSH browser returned an unreadable listing."
                return
            }
        }
    }
}

struct SSHBrowserSheet: View {
    private struct DownloadSelection {
        let host: String
        let directory: [UInt8]
        let name: [UInt8]
        let folder: [UInt8]
    }

    let localFolder: Data
    let recoveryFolder: Data?
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = SSHBrowserModel()
    @State private var alias = ""
    @State private var pendingDownload: DownloadSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SSH Browser").font(.headline)
            if let host = browser.host {
                Label(host, systemImage: "network")
                    .accessibilityLabel("SSH host \(host)")
                if browser.disconnecting {
                    ProgressView(browser.downloadStage == nil ? "Disconnecting…" : "Canceling download…")
                } else if browser.loading {
                    ProgressView(browser.downloadStage ?? (browser.listing == nil ? "Connecting to \(host)…" : "Reading directory…"))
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
            if let selection = pendingDownload {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Download this file?").font(.headline)
                    Text("From \(selection.host) · OpenSSH account configured for this host")
                    Text(display(join(selection.directory, selection.name))).textSelection(.enabled)
                    Text("To this Mac")
                    Text(display(join(selection.folder, selection.name))).textSelection(.enabled)
                    Text("PairFinder skips the download if the destination already exists.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Back") { pendingDownload = nil }
                        Button("Download") { confirmDownload(selection) }
                    }
                }
            }
            if let listing = browser.listing {
                HStack {
                    Text(display(listing.path)).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Up") {
                        let slash = listing.path.lastIndex(of: 47) ?? 0
                        browser.open(Array(listing.path.prefix(max(1, slash))))
                    }
                        .disabled(listing.path == [47])
                    Button("Refresh") { browser.open(listing.path) }
                }
                .disabled(browser.loading || pendingDownload != nil)
                if listing.entries.isEmpty {
                    Text("This directory is empty.").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(listing.entries) { entry in
                        if entry.kind == "directory" {
                            Button {
                                browser.open(listing.path + (listing.path.last == 47 ? [] : [47]) + entry.name)
                            } label: {
                                Label(display(entry.name), systemImage: entry.icon).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .disabled(browser.loading || pendingDownload != nil)
                        } else if entry.kind == "file" {
                            HStack {
                                Label(display(entry.name), systemImage: entry.icon).lineLimit(1)
                                Spacer()
                                Button("Download…") { chooseDestination(directory: listing.path, name: entry.name) }
                                    .accessibilityLabel("Download \(display(entry.name))")
                            }
                            .disabled(browser.loading || pendingDownload != nil)
                        } else {
                            Label(display(entry.name), systemImage: entry.icon).lineLimit(1)
                        }
                    }
                }
            } else {
                Spacer()
            }
            HStack {
                Spacer()
                if browser.host != nil {
                    Button(browser.downloadStage != nil ? "Cancel Download" : (browser.loading ? "Cancel" : "Disconnect")) {
                        pendingDownload = nil
                        browser.disconnect()
                    }
                    .disabled(browser.disconnecting)
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 540, minHeight: 400)
        .onAppear { browser.downloaded = onFileChange }
        .onChange(of: browser.host) { _ in pendingDownload = nil }
        .onDisappear(perform: browser.disconnect)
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
        let path = localFolder.map { CChar(bitPattern: $0) } + [0]
        panel.directoryURL = path.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil) }
        }
        panel.begin { response in
            guard response == .OK, browser.host == host, browser.listing?.path == directory,
                  let folder = panel.url.flatMap(pathBytes) else { return }
            pendingDownload = DownloadSelection(host: host, directory: directory, name: name, folder: folder)
        }
    }

    private func confirmDownload(_ selection: DownloadSelection) {
        pendingDownload = nil
        guard browser.host == selection.host else { return }
        guard let journal = try? FileOperations.journalURL(),
              let journalPath = pathBytes(journal),
              let appPath = pathBytes(journal.deletingLastPathComponent().appendingPathComponent("PairFinder"))
        else {
            browser.showDestinationError()
            return
        }
        var protected = [journalPath, appPath]
        if let recoveryFolder { protected.append(Array(recoveryFolder)) }
        browser.download(.init(directory: selection.directory, name: selection.name,
                               folder: selection.folder, protected: protected))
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

    private func display(_ bytes: [UInt8]) -> String {
        if let name = String(bytes: bytes, encoding: .utf8),
           name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            return name
        }
        return "0x" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}
