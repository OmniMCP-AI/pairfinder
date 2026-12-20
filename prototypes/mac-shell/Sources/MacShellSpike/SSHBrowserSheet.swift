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
    private struct Reply: Decodable {
        let listing: SSHListing?
        let error: String?
    }

    @Published private(set) var host: String?
    @Published private(set) var listing: SSHListing?
    @Published private(set) var loading = false
    @Published private(set) var disconnecting = false
    @Published private(set) var error: String?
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
        output.removeAll()
        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { [weak self] in self?.receive(data) }
        }
    }

    func open(_ path: [UInt8]) {
        guard !loading, let input else { return }
        loading = true
        error = nil
        do {
            var data = try JSONEncoder().encode(path)
            data.append(10)
            try input.write(contentsOf: data)
        } catch {
            disconnect()
            self.error = "The SSH connection closed."
        }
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
            if !disconnecting, error == nil { error = "The SSH connection closed." }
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
        guard !disconnecting else { return }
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
                error = reply.error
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
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = SSHBrowserModel()
    @State private var alias = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SSH Browser").font(.headline)
            if let host = browser.host {
                Label(host, systemImage: "network")
                    .accessibilityLabel("SSH host \(host)")
                if browser.disconnecting {
                    ProgressView("Disconnecting…")
                } else if browser.loading {
                    ProgressView(browser.listing == nil ? "Connecting to \(host)…" : "Reading directory…")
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
                .disabled(browser.loading)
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
                            .disabled(browser.loading)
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
                    Button(browser.loading ? "Cancel" : "Disconnect", action: browser.disconnect)
                        .disabled(browser.disconnecting)
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 540, minHeight: 400)
        .onDisappear(perform: browser.disconnect)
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
