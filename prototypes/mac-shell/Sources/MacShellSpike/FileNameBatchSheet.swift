import SwiftUI

struct FileNameBatch: Identifiable {
    struct Row: Identifiable {
        let id = UUID()
        let file: FinderTransfer.File?
        var editedName: String?

        init(file: FinderTransfer.File? = nil) {
            self.file = file
        }

        var name: Data { editedName.map { Data($0.utf8) } ?? file?.name ?? Data() }
        var hasChange: Bool { name != file?.name }
    }

    let id = UUID()
    let kind: FileAction.Kind
    let destination: Data
    var rows: [Row]

    init(kind: FileAction.Kind, destination: Data, files: [FinderTransfer.File] = []) {
        self.kind = kind
        self.destination = destination
        rows = kind == .rename ? files.map { Row(file: $0) } : [Row(), Row()]
    }

    var title: String {
        switch kind {
        case .rename: "Rename Files"
        case .createFolder: "New Folders"
        default: "New Files"
        }
    }

    var validationError: String? {
        guard rows.allSatisfy({ FileAction.isValidName($0.name) }) else {
            return "Enter one file or folder name per row. Names cannot contain a slash or be “.” or “..”."
        }
        let names = rows.filter(\.hasChange).map(\.name)
        guard !names.isEmpty else { return "Edit at least one name." }
        let normalized = names.map { name in
            String(data: name, encoding: .utf8).map { Data($0.precomposedStringWithCanonicalMapping.utf8) } ?? name
        }
        guard Set(normalized).count == names.count else { return "Enter a different destination name for each change." }
        return nil
    }

    var actions: [FileAction] {
        guard validationError == nil else { return [] }
        return rows.filter(\.hasChange).map {
            FileAction(kind: kind, source: $0.file?.path, destinationFolder: destination, initialName: $0.name)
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
            ? "Undo each regular-file rename in Manual Change History."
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
