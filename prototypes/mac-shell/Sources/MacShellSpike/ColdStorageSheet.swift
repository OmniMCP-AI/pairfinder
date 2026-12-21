import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct ColdStorageRequest: Identifiable {
    let id = UUID()
    let source: Data
    let names: [Data]
    var reviewedFile: Data? = nil

    var selectionArguments: [Data] { names + (reviewedFile.map { [$0] } ?? []) }
}

private struct ArchiveEntry: Decodable, Identifiable {
    let path: String
    let kind: String
    let size: UInt64?
    var id: String { path }
}

private struct ArchivePreview: Decodable {
    let source: String
    let destination: String
    let entries: [ArchiveEntry]
    let approval: String
}

private struct ArchiveReceipt: Decodable {
    let package: String
    let retirement: String?
    let retirementOriginal: String?

    enum CodingKeys: String, CodingKey {
        case package, retirement
        case retirementOriginal = "retirement_original"
    }
}

private struct ArchiveRetirement: Decodable {
    let id: String
}

private struct ArchiveMatch: Decodable, Identifiable {
    struct Key: Hashable {
        let version: String
        let path: String
    }

    let version: String
    let path: String
    let kind: String
    let package: String
    let source: String
    let createdAt: TimeInterval
    let retirementAvailable: Bool?

    var id: Key { Key(version: version, path: path) }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    enum CodingKeys: String, CodingKey {
        case version = "id"
        case createdAt = "created_at"
        case retirementAvailable = "retirement_available"
        case path, kind, package, source
    }
}

private struct ArchiveSearch: Decodable {
    let matches: [ArchiveMatch]
    let errors: [String]
}

private struct ArchiveRestore: Decodable {
    let status: String
    let path: String
}

private struct ArchiveOperationStatus: Decodable {
    let status: String?
}

struct ColdStorageSheet: View {
    let request: ColdStorageRequest
    @Binding var recoveryFolder: Data?
    var didWrite: () -> Void

    private enum Mode: String, CaseIterable, Identifiable {
        case create = "Create Archive"
        case browse = "Search Catalog"
        var id: Self { self }
    }

    private struct RestoreTarget {
        let match: ArchiveMatch
        let folder: Data
    }

    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var window: NSWindow?
    @State private var choosingFolder = false
    @State private var mode = Mode.create
    @State private var destination: Data?
    @State private var preview: ArchivePreview?
    @State private var receipt: ArchiveReceipt?
    @State private var retirementReview: ArchiveReceipt?
    @State private var retired: [String: (id: String, folder: Data)] = [:]
    @State private var query = ""
    @State private var matches: ArchiveSearch?
    @State private var selected: ArchiveMatch.Key?
    @State private var restoreTarget: RestoreTarget?
    @State private var progress: String?
    @State private var notice: String?
    @State private var error: String?
    @State private var isWriting = false
    @State private var cancelInput: Pipe?
    @State private var cancellationRequested = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cold Storage").font(.headline)
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(progress != nil || retirementReview != nil)
            if let retirementReview {
                retirementView(retirementReview)
                Spacer()
            } else if mode == .create {
                createView
            } else {
                catalogView
            }

            if let progress { ProgressView(progress) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let notice { Text(notice).textSelection(.enabled) }
            HStack {
                Spacer()
                if cancelInput != nil {
                    Button("Cancel Transfer", action: cancelTransfer)
                        .disabled(cancellationRequested)
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isWriting)
            }
        }
        .padding(16)
        .frame(minWidth: 660, minHeight: 460)
        .background(WindowReader { window = $0 })
        .disabled(choosingFolder)
        .interactiveDismissDisabled(isWriting || choosingFolder)
        .onAppear {
            if request.names.isEmpty { mode = .browse }
        }
        .onChange(of: mode) { newMode in
            notice = nil
            error = nil
            restoreTarget = nil
            if newMode == .browse { search() }
        }
        .onDisappear {
            if !isWriting { worker.cancel() }
        }
    }

    private var createView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if request.names.isEmpty {
                Text("Select one or more files or folders in a pane, then reopen Cold Storage to archive them.")
                Spacer()
            } else {
                Text("\(request.names.count) selected in \(display(request.source))")
                    .lineLimit(2).textSelection(.enabled)
                if request.reviewedFile != nil, let path = request.names.first {
                    Text(display(path)).lineLimit(2).textSelection(.enabled)
                }
                Button("Choose Archive Folder…") {
                    let directory = destination.map(FolderPanel.directory) ?? URL(fileURLWithPath: "/Volumes", isDirectory: true)
                    chooseFolder("Choose an archive folder, ideally on a separate disk", directory: directory) { path in
                        guard mode == .create, retirementReview == nil else { return }
                        destination = path
                        review(path)
                    }
                }
                .disabled(progress != nil)
                if let destination {
                    Text("Archive folder  \(preview?.destination ?? display(destination))")
                        .lineLimit(2).textSelection(.enabled)
                }
                if let preview {
                    Text("\(preview.entries.count) included entries. Originals stay in place.")
                    List(preview.entries) { entry in
                        Label(entry.path, systemImage: entry.kind == "directory" ? "folder" : "doc")
                            .textSelection(.enabled)
                    }
                    Button("Create Verified Archive") { create(preview) }
                        .disabled(progress != nil)
                } else if let receipt {
                    Text("Verified archive saved at \(receipt.package).")
                        .textSelection(.enabled)
                    if let result = retired[receipt.package] {
                        Text("Original moved to \(display(result.folder)). Recovery ID \(result.id).")
                            .textSelection(.enabled)
                    } else {
                        Text("Originals remain in place.")
                        if receipt.retirement != nil {
                            Button("Review Original Retirement…") { retirementReview = receipt }
                                .disabled(progress != nil)
                        }
                    }
                    Spacer()
                } else {
                    Spacer()
                }
            }
        }
    }

    private func retirementView(_ receipt: ArchiveReceipt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Archive  \(receipt.package)").textSelection(.enabled)
            if let original = receipt.retirementOriginal, let approval = receipt.retirement {
                Text("Original to move  \(original)").textSelection(.enabled)
                if let recoveryFolder {
                    Text("Recovery folder  \(display(recoveryFolder))").textSelection(.enabled)
                }
                Text("PairFinder rechecks the archive and original before moving. Recovery keeps the original on this volume so you can restore it.")
                HStack {
                    Button("Choose Recovery Folder…") {
                        let directory = recoveryFolder.map(FolderPanel.directory)
                            ?? URL(fileURLWithPath: original).deletingLastPathComponent()
                        chooseFolder("Choose a private Recovery folder on the original’s volume",
                                     directory: directory, canCreate: false) { path in
                            guard retirementReview?.retirement == approval else { return }
                            recoveryFolder = path
                        }
                    }
                    Button("Cancel Review") {
                        retirementReview = nil
                        error = nil
                        notice = nil
                    }
                    Button("Move Original to Recovery") {
                        if let recoveryFolder { retire(approval, package: receipt.package, to: recoveryFolder) }
                    }
                    .disabled(recoveryFolder == nil)
                }
                .disabled(progress != nil)
            }
        }
    }

    private var catalogView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search archived paths", text: $query).onSubmit(search)
                    .disabled(progress != nil)
                Button("Search", action: search).disabled(progress != nil)
            }
            Text("Search works while the archive disk is disconnected. Reconnect it to restore.")
                .foregroundStyle(.secondary)
            List(selection: $selected) {
                ForEach(matches?.matches ?? []) { match in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(match.path, systemImage: match.kind == "directory" ? "folder" : "doc")
                        Text("\(Date(timeIntervalSince1970: match.createdAt).formatted()) · \(match.source)")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(match.package).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(match.id)
                }
            }
            .onChange(of: selected) { _ in restoreTarget = nil }
            .disabled(progress != nil)
            if let matches, matches.matches.isEmpty, progress == nil {
                Text("No archived paths match.").foregroundStyle(.secondary)
            }
            if let errors = matches?.errors, !errors.isEmpty {
                Text(errors.joined(separator: "\n")).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                Button("Choose Restore Folder…") {
                    guard let match = selectedMatch else { return }
                    let directory = FolderPanel.directory(restoreTarget?.folder ?? request.source)
                    chooseFolder("Choose where to restore \(match.name)", directory: directory) { folder in
                        guard mode == .browse, retirementReview == nil, selectedMatch?.id == match.id else { return }
                        restore(RestoreTarget(match: match, folder: folder), policy: "skip")
                    }
                }
                .disabled(selected == nil || progress != nil)
                if let restoreTarget {
                    Button("Keep Both") { restore(restoreTarget, policy: "keep-both") }
                        .disabled(progress != nil)
                }
                if let match = selectedMatch, match.retirementAvailable == true,
                   retired[match.package] == nil {
                    Button("Review Original Retirement…") { reviewRetirement(match) }
                        .disabled(progress != nil)
                }
            }
        }
    }

    private var selectedMatch: ArchiveMatch? {
        matches?.matches.first { $0.id == selected }
    }

    private func display(_ path: Data) -> String {
        String(decoding: path, as: UTF8.self)
    }

    private func chooseFolder(_ message: String, directory: URL, canCreate: Bool = true,
                              completion: @escaping (Data) -> Void) {
        guard let window, window.attachedSheet == nil, !choosingFolder, progress == nil else { return }
        choosingFolder = true
        FolderPanel.choose(in: window, message: message, directory: directory, canCreate: canCreate) { url in
            choosingFolder = false
            guard let url, let path = FinderTransfer.path(for: url) else { return }
            completion(path)
        }
    }

    private func catalogURL() throws -> URL {
        let manager = FileManager.default
        guard let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return support.appendingPathComponent("PairFinder/ArchiveCatalog", isDirectory: true)
    }

    private func prepareCatalog(_ catalog: URL, destination: Data) throws {
        // Creating local metadata must leave the selected tree intact even on
        // the first use, when the catalog folder has yet to be created.
        let selectedItems = request.names.map {
            URL(fileURLWithPath: display(request.source)).appendingPathComponent(display($0))
        }
        let path = catalog.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        for folder in selectedItems + [URL(fileURLWithPath: display(destination))] {
            let item = folder.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
            if path == item || path.hasPrefix(item + "/") || item.hasPrefix(path + "/") {
                throw NSError(domain: "PairFinder", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Choose a selection and archive folder outside the local archive catalog."
                ])
            }
        }
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func submit<T: Decodable>(_ arguments: [Data], progress label: String, writing: Bool = false,
                                      cancellable: Bool = false,
                                      cancellationNotice: String = "Transfer cancelled before publication.",
                                      completion: @escaping (T) -> Void) {
        progress = label
        error = nil
        notice = nil
        isWriting = writing
        let input = cancellable ? Pipe() : nil
        cancelInput = input
        cancellationRequested = false
        let command = cancellable ? [Data("--cancel-stdin".utf8)] + arguments : arguments
        let executable = AdapterLocator.executable("pairfinder-archive", override: "PAIRFINDER_ARCHIVE")
        worker.submit(executable: executable, arguments: command, input: input) { result in
            try? input?.fileHandleForWriting.close()
            cancelInput = nil
            cancellationRequested = false
            progress = nil
            isWriting = false
            do {
                let data = try result.get()
                let decoder = JSONDecoder()
                if cancellable, try decoder.decode(ArchiveOperationStatus.self, from: data).status == "cancelled" {
                    notice = cancellationNotice
                } else {
                    completion(try decoder.decode(T.self, from: data))
                }
            }
            catch { self.error = error.localizedDescription }
        }
    }

    private func cancelTransfer() {
        guard let cancelInput, !cancellationRequested else { return }
        // The worker reports whether the request arrived before publication.
        try? cancelInput.fileHandleForWriting.write(contentsOf: Data([1]))
        cancellationRequested = true
        progress = "Stopping transfer. An unresponsive volume can delay cancellation…"
    }

    private func review(_ folder: Data) {
        preview = nil
        receipt = nil
        do {
            let catalog = try catalogURL()
            try prepareCatalog(catalog, destination: folder)
            let action = request.reviewedFile == nil ? "preview" : "preview-file"
            submit([Data(action.utf8), request.source, folder, Data(catalog.path.utf8)] + request.selectionArguments,
                   progress: "Preparing preview…") { (report: ArchivePreview) in
                preview = report
            }
        } catch { self.error = error.localizedDescription }
    }

    private func create(_ approved: ArchivePreview) {
        guard let destination else { return }
        do {
            let catalog = try catalogURL()
            preview = nil
            let action = request.reviewedFile == nil ? "create" : "create-file"
            submit([Data(action.utf8), request.source, destination, Data(catalog.path.utf8),
                    Data(approved.approval.utf8)] + request.selectionArguments,
                   progress: "Copying and verifying archive…", writing: true, cancellable: true) { (receipt: ArchiveReceipt) in
                self.receipt = receipt
                didWrite()
            }
        } catch { self.error = error.localizedDescription }
    }

    private func reviewRetirement(_ match: ArchiveMatch) {
        do {
            let catalog = try catalogURL()
            restoreTarget = nil
            submit([Data("review-retirement".utf8), Data(catalog.path.utf8),
                    Data(match.version.utf8), Data(match.path.utf8)],
                   progress: "Opening retirement review…") { (receipt: ArchiveReceipt) in
                retirementReview = receipt
            }
        } catch { self.error = error.localizedDescription }
    }

    private func retire(_ approval: String, package: String, to recovery: Data) {
        do {
            let journal = try FileOperations.journalURL()
            let storage = journal.deletingLastPathComponent().appendingPathComponent("PairFinder", isDirectory: true)
            submit([Data("retire".utf8), recovery, Data(approval.utf8),
                    Data(journal.path.utf8), Data(storage.path.utf8)],
                   progress: "Rechecking the archive and original…", writing: true, cancellable: true,
                   cancellationNotice: "Retirement cancelled. The original is still in place.") { (result: ArchiveRetirement) in
                retired[package] = (result.id, recovery)
                retirementReview = nil
                if mode == .browse {
                    notice = "Original moved to \(display(recovery)). Recovery ID \(result.id)."
                }
                didWrite()
            }
        } catch { self.error = error.localizedDescription }
    }

    private func search() {
        selected = nil
        restoreTarget = nil
        matches = nil
        notice = nil
        error = nil
        do {
            let catalog = try catalogURL()
            guard FileManager.default.fileExists(atPath: catalog.path) else {
                matches = ArchiveSearch(matches: [], errors: [])
                return
            }
            submit([Data("search".utf8), Data(catalog.path.utf8), Data(query.utf8)],
                   progress: "Searching the local catalog…") { (report: ArchiveSearch) in
                matches = report
            }
        } catch { self.error = error.localizedDescription }
    }

    private func restore(_ target: RestoreTarget, policy: String) {
        restoreTarget = nil
        do {
            let catalog = try catalogURL()
            submit([Data("restore".utf8), Data(catalog.path.utf8), Data(target.match.version.utf8),
                    Data(target.match.path.utf8), target.folder, Data(target.match.name.utf8), Data(policy.utf8)],
                   progress: "Verifying and restoring…", writing: true, cancellable: true) { (receipt: ArchiveRestore) in
                if receipt.status == "conflict" {
                    notice = "An item already exists at \(receipt.path). Keep Both or choose another folder."
                    restoreTarget = target
                } else {
                    notice = "Restored to \(receipt.path)."
                    didWrite()
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}
