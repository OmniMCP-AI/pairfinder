import SwiftUI

struct FileNameBatch: Identifiable {
    struct Row: Identifiable {
        let id = UUID()
        let file: FinderTransfer.File?
        let sourceIdentity: FinderTransfer.FileIdentity?
        var editedName: String?

        init(file: FinderTransfer.File? = nil) {
            self.file = file
            sourceIdentity = file.flatMap { FinderTransfer.movableIdentity(at: $0.path) }
        }

        var name: Data { editedName.map { Data($0.utf8) } ?? file?.name ?? Data() }
        var hasChange: Bool { name != file?.name }
    }

    let id = UUID()
    let kind: FileAction.Kind
    let destination: Data
    private let smbApprovals: [SMBFileOperationApproval]
    private let caseInsensitiveNames: Bool
    var rows: [Row]

    init(kind: FileAction.Kind, destination: Data, files: [FinderTransfer.File] = [],
         smbApprovals: [SMBFileOperationApproval] = []) {
        self.kind = kind
        self.destination = destination
        self.smbApprovals = smbApprovals
        caseInsensitiveNames = kind == .rename && FinderTransfer.usesCaseInsensitiveNames(at: destination)
        rows = kind == .rename ? files.map { Row(file: $0) } : [Row(), Row()]
    }

    var hasMovableSources: Bool { rows.allSatisfy { $0.sourceIdentity != nil } }

    var title: String {
        switch kind {
        case .rename: "Rename Items"
        case .createFolder: "New Folders"
        default: "New Files"
        }
    }

    var validationError: String? {
        guard rows.allSatisfy({ FileAction.isValidName($0.name) }) else {
            return "Enter one file or folder name per row. Names cannot contain a slash or be “.” or “..”."
        }
        let changedRows = rows.filter(\.hasChange)
        guard !changedRows.isEmpty else { return "Edit at least one name." }
        let names = changedRows.map { nameKey($0.name) }
        guard Set(names).count == names.count else { return "Enter a different destination name for each change." }
        if kind == .rename {
            let originals = Set(changedRows.compactMap { $0.file.map { nameKey($0.name) } })
            for (row, name) in zip(changedRows, names) {
                if originals.contains(name), row.file.map({ nameKey($0.name) }) != name {
                    return "A new name is also an original name in this batch. Rename those items in separate batches."
                }
            }
        }
        return nil
    }

    private func nameKey(_ name: Data) -> Data {
        guard let text = String(data: name, encoding: .utf8) else { return name }
        let folded = caseInsensitiveNames ? text.folding(options: .caseInsensitive, locale: nil) : text
        return Data(folded.precomposedStringWithCanonicalMapping.utf8)
    }

    var actions: [FileAction] {
        guard validationError == nil else { return [] }
        return rows.filter(\.hasChange).map {
            FileAction(kind: kind, source: $0.file?.path, destinationFolder: destination,
                       initialName: $0.name, sourceIdentity: $0.sourceIdentity, smbApprovals: smbApprovals)
        }
    }
}

struct FileNameBatchSheet: View {
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: FileNameBatch
    @State private var keepBoth = false
    @State private var recordUndo = true
    @State private var submitted: [FileAction] = []
    @StateObject private var batch = FileActionBatch()

    init(request: FileNameBatch, refresh: @escaping () -> Void) {
        _draft = State(initialValue: request)
        self.refresh = refresh
    }

    private var isRename: Bool { draft.kind == .rename }
    private var undoDetail: String {
        guard recordUndo else { return "PairFinder cannot undo these changes." }
        return isRename
            ? "Undo each file or folder rename in Manual Change History."
            : "Manual Change History can move each unchanged item to same-volume Recovery."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.title).font(.headline)
            Text("Destination folder").font(.caption)
            Text(FileAction.display(draft.destination)).textSelection(.enabled)
            List {
                if batch.phase == .ready {
                    ForEach($draft.rows) { $row in
                        HStack {
                            if let file = row.file {
                                Text(FileAction.display(file.name))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(width: 185, alignment: .leading)
                            }
                            TextField(isRename ? "New name" : "Name", text: Binding(
                                get: { row.editedName ?? row.file.map { FileAction.display($0.name) } ?? "" },
                                set: { row.editedName = $0 }
                            ))
                            if !isRename && draft.rows.count > 2 {
                                Button {
                                    let id = row.id
                                    draft.rows.removeAll { $0.id == id }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove name")
                            }
                        }
                    }
                } else {
                    ForEach(submitted.indices, id: \.self) { index in
                        let action = submitted[index]
                        let name = FileAction.display(action.initialName)
                        if index < batch.messages.count {
                            Text(batch.messages[index]).textSelection(.enabled)
                        } else {
                            let target = action.source.map { "\(FileAction.display($0)) → \(name)" } ?? name
                            Text(target).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(height: 200)
            if batch.phase == .ready {
                if !isRename {
                    Button("Add Name") { draft.rows.append(.init()) }
                }
                if let error = draft.validationError {
                    Text(error).foregroundStyle(.secondary)
                }
            }
            Picker("If a name is taken", selection: $keepBoth) {
                Text("Skip").tag(false)
                Text("Keep both").tag(true)
            }
            .disabled(batch.phase != .ready)
            Toggle("Record undo", isOn: $recordUndo).disabled(batch.phase != .ready)
            Text(undoDetail).foregroundStyle(.secondary)
            FileActionBatchProgress(batch: batch, total: submitted.count)
            HStack {
                Spacer()
                if batch.isRunning {
                    Button("Stop After Current", action: batch.stopAfterCurrent)
                        .keyboardShortcut(.cancelAction)
                        .disabled(batch.phase == .stopping)
                } else {
                    Button(batch.phase == .ready ? "Cancel" : "Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                if batch.phase == .ready {
                    Button(isRename ? "Rename" : "Create") {
                        submitted = draft.actions
                        batch.start(submitted, keepBoth: keepBoth, recordUndo: recordUndo, onFinished: refresh)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.validationError != nil)
                }
            }
        }
        .padding(16)
        .frame(width: 550)
        .interactiveDismissDisabled(batch.isRunning)
        .onDisappear(perform: batch.stopAfterCurrent)
    }
}
