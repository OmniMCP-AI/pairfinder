import AppKit
import SwiftUI

struct SendToDestinationsSheet: View {
    @Binding var destinations: [SendToDestination]
    @Environment(\.dismiss) private var dismiss
    @State private var alias = ""
    @State private var account = ""
    @State private var directory = ""
    @State private var error: String?
    @State private var chooseDriveFolder = false

    private var remoteDestination: SendToDestination? {
        try? SendToDestination(alias: alias.trimmingCharacters(in: .whitespacesAndNewlines),
                               account: account.trimmingCharacters(in: .whitespacesAndNewlines),
                               directory: directory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send To Destinations").font(.headline)
            if destinations.isEmpty {
                Text("Add a folder to show it in the Send To menu.").foregroundStyle(.secondary)
            } else {
                List(destinations) { destination in
                    HStack {
                        Text(destination.menuTitle).textSelection(.enabled)
                        Spacer()
                        Button("Remove") { destinations.removeAll { $0 == destination } }
                            .accessibilityLabel("Remove \(destination.name)")
                    }
                }
                .frame(height: 140)
            }
            HStack {
                Button("Add Local Folder…", action: chooseLocalFolder)
                Button("Add Google Drive Folder…") { chooseDriveFolder = true }
            }
            Divider()
            TextField("OpenSSH host alias", text: $alias)
            TextField("Remote account", text: $account)
            TextField("Absolute remote folder", text: $directory, prompt: Text("/path/to/folder"))
            Button("Add SSH Folder") {
                guard let remoteDestination else { return }
                add(remoteDestination)
                alias = ""
                account = ""
                directory = ""
            }
            .disabled(remoteDestination == nil)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 500)
        .sheet(isPresented: $chooseDriveFolder) {
            CloudBrowserSheet(localFolder: Data(), recoveryFolder: nil, onSaveDestination: add) {}
        }
    }

    private func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Send To Folder"
        panel.prompt = "Add Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { add(try SendToDestination(local: url)) }
            catch { self.error = error.localizedDescription }
        }
    }

    private func add(_ destination: SendToDestination) {
        error = nil
        guard !destinations.contains(destination) else {
            error = "This folder is already saved."
            return
        }
        destinations.append(destination)
    }
}

extension SendToDestination {
    var menuTitle: String {
        switch self {
        case .local(let path, _): return FileAction.display(path)
        case .ssh, .drive: return name
        }
    }
}
