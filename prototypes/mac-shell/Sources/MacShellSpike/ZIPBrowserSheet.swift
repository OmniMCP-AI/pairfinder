import AppKit
import Foundation
import PaneNavigation
import SwiftUI

private struct ZIPListing: Decodable {
    let revision: String
    let entries: [ZIPMember]
}

private struct ZIPMember: Decodable, Identifiable {
    let id: Int
    let name: String
    let kind: String
    let size: UInt64
    let modified: String?
    let previewUnavailable: String?
    let exportUnavailable: String?

    var symbol: String {
        switch kind {
        case "folder": "folder"
        case "link": "link"
        default: "doc"
        }
    }
}

private struct ZIPExportDestination {
    let folder: Data
    let folderID: String

    func path(named name: String) -> Data {
        var path = folder
        if path.last != 47 { path.append(47) }
        path.append(contentsOf: name.utf8)
        return path
    }
}

private struct ZIPExportResult: Decodable {
    let pathBytes: [UInt8]
}

struct ZIPBrowserSheet: View {
    let path: Data
    let name: String
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var exportWorker = ListingWorker()
    @State private var listing: ZIPListing?
    @State private var selectedID: Int?
    @State private var loading = true
    @State private var previewing = false
    @State private var preview: String?
    @State private var error: String?
    @State private var window: NSWindow?
    @State private var choosingFolder = false
    @State private var exporting = false
    @State private var destination: ZIPExportDestination?
    @State private var exportName = ""
    @State private var exportedPath: String?

    private var selected: ZIPMember? { listing?.entries.first { $0.id == selectedID } }
    private var exportBusy: Bool { choosingFolder || exporting }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(name, systemImage: "doc.zipper").font(.headline)
            if loading {
                ProgressView("Reading ZIP contents…")
            } else if let listing, listing.entries.isEmpty {
                Text("This ZIP is empty.").foregroundStyle(.secondary)
            } else if let listing {
                Table(listing.entries, selection: $selectedID) {
                    TableColumn("Member path") { entry in
                        Label(entry.name, systemImage: entry.symbol)
                            .lineLimit(1)
                            .help(entry.name)
                    }
                    TableColumn("Size") { entry in
                        Text(entry.kind == "folder" ? "—" : "\(entry.size.formatted()) B")
                    }.width(min: 75, ideal: 100)
                    TableColumn("Modified") { entry in
                        Text(entry.modified ?? "—").monospacedDigit()
                    }.width(min: 150, ideal: 165)
                }
                .frame(minHeight: 180)
                .disabled(exportBusy)
            }
            if previewing {
                ProgressView("Reading selected member…")
            } else if let preview {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: preview.isEmpty ? "Empty text file." : preview)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 100, idealHeight: 170)
                .background(.quaternary)
            }
            if let destination, let selected {
                exportReview(destination, member: selected)
            }
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if let exportedPath {
                Text("Exported to \(exportedPath). Undo in Manual Change History.")
                    .textSelection(.enabled)
            } else {
                if let reason = selected?.previewUnavailable {
                    Text(reason).foregroundStyle(.secondary)
                }
                if let reason = selected?.exportUnavailable, reason != selected?.previewUnavailable {
                    Text(reason).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Preview Text") { loadPreview() }
                    .disabled(selected == nil || selected?.previewUnavailable != nil || previewing || exportBusy)
                if destination == nil {
                    Button("Export Member…") { chooseExportFolder() }
                        .disabled(selected == nil || selected?.exportUnavailable != nil || exportBusy)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(exportBusy)
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 360)
        .background(WindowReader { window = $0 })
        .onAppear { loadListing() }
        .onChange(of: selectedID) { _ in
            worker.cancel()
            preview = nil
            previewing = false
            error = nil
            destination = nil
            exportedPath = nil
        }
        .onDisappear { worker.cancel() }
        .interactiveDismissDisabled(exportBusy)
    }

    private func exportReview(_ destination: ZIPExportDestination, member: ZIPMember) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Member", value: member.name)
            LabeledContent("Destination folder") {
                Text(FileAction.display(destination.folder)).textSelection(.enabled)
            }
            TextField("Filename", text: $exportName)
                .disabled(exportBusy)
            HStack {
                Button("Choose Folder…") { chooseExportFolder() }.disabled(exportBusy)
                Button("Cancel Export") {
                    self.destination = nil
                    error = nil
                }.disabled(exportBusy)
                Spacer()
                if exporting { ProgressView().controlSize(.small) }
                Button("Export Member") { exportMember(to: destination, member: member) }
                    .disabled(exportBusy || !FileAction.isValidName(Data(exportName.utf8)))
            }
        }
    }

    private func chooseExportFolder() {
        guard let window, window.attachedSheet == nil, !exportBusy,
              let selected, selected.exportUnavailable == nil else { return }
        choosingFolder = true
        let directory = destination.map { FolderPanel.directory($0.folder) }
            ?? FolderPanel.directory(path).deletingLastPathComponent()
        FolderPanel.choose(in: window, message: "Choose ZIP Member Destination", directory: directory) { url in
            choosingFolder = false
            guard let url, selectedID == selected.id else { return }
            guard let folder = FinderTransfer.path(for: url.resolvingSymlinksInPath()),
                  let identity = FinderTransfer.movableIdentity(at: folder), identity.kind == S_IFDIR else {
                error = "The destination folder is unavailable. Choose it again."
                return
            }
            if destination == nil { exportName = selected.name.split(separator: "/").last.map(String.init) ?? "" }
            destination = ZIPExportDestination(folder: folder,
                folderID: "\(UInt64(bitPattern: Int64(identity.device))):\(identity.inode)")
            error = nil
            exportedPath = nil
        }
    }

    private func exportMember(to destination: ZIPExportDestination, member: ZIPMember) {
        guard let listing, !exportBusy, selectedID == member.id, member.exportUnavailable == nil,
              FileAction.isValidName(Data(exportName.utf8)) else { return }
        do {
            let journal = try FileOperations.journalURL()
            try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let journalPath = FinderTransfer.path(for: journal) else { throw CocoaError(.fileNoSuchFile) }
            worker.cancel()
            previewing = false
            exporting = true
            error = nil
            exportedPath = nil
            submit("export", options: [Data(listing.revision.utf8), Data(String(member.id).utf8),
                destination.path(named: exportName), Data(destination.folderID.utf8), journalPath],
                on: exportWorker) { (result: Result<ZIPExportResult, Error>) in
                exporting = false
                onFileChange()
                switch result {
                case .success(let exported):
                    exportedPath = FileAction.display(Data(exported.pathBytes))
                    self.destination = nil
                case .failure(let failure): error = failure.localizedDescription
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadListing() {
        submit("list") { (result: Result<ZIPListing, Error>) in
            loading = false
            switch result {
            case .success(let listing): self.listing = listing
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func loadPreview() {
        guard let listing, let selected else { return }
        preview = nil
        error = nil
        previewing = true
        submit("preview", options: [Data(listing.revision.utf8), Data(String(selected.id).utf8)]) { (result: Result<String, Error>) in
            previewing = false
            switch result {
            case .success(let text): preview = text
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func submit<Value: Decodable>(
        _ command: String, options: [Data] = [], on worker: ListingWorker? = nil,
        completion: @escaping (Result<Value, Error>) -> Void
    ) {
        let executable = AdapterLocator.executable("pairfinder-zip", override: "PAIRFINDER_ZIP")
        (worker ?? self.worker).submit(executable: executable, arguments: [Data(command.utf8), path] + options) { result in
            completion(Result {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                return try decoder.decode(Value.self, from: result.get())
            })
        }
    }
}
