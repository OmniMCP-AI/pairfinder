import SwiftUI
import PaneNavigation

struct WorkspaceSheet: View {
    let left: PaneNavigation
    let right: PaneNavigation
    let focus: PreviewPaneFocus.Pane
    let open: (NamedWorkspace) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var workspaces: [NamedWorkspace] = []
    @State private var selection: String?
    @State private var name = ""
    @State private var error: String?

    private var selectedWorkspace: NamedWorkspace? { workspaces.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Workspaces").font(.title2)
            if workspaces.isEmpty && error == nil {
                Text("No saved workspaces.").foregroundStyle(.secondary)
            }
            if !workspaces.isEmpty {
                List(workspaces, selection: $selection) { workspace in
                    Text(workspace.name).tag(workspace.id)
                }
                .frame(height: 140)
                .accessibilityLabel("Saved workspaces")
            }
            HStack {
                TextField("Workspace name", text: $name).onSubmit(save)
                Button("Save Current", action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Open") {
                    guard let workspace = selectedWorkspace else { return }
                    open(workspace)
                    dismiss()
                }
                .disabled(selectedWorkspace == nil)
            }
        }
        .frame(width: 360)
        .padding(16)
        .onAppear(perform: load)
    }

    private func library() throws -> WorkspaceLibrary {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        let folder = support.appendingPathComponent("PairFinder/Workspaces", isDirectory: true)
        return WorkspaceLibrary(file: folder.appendingPathComponent("workspaces.json"))
    }

    private func load() {
        do {
            workspaces = try library().list()
            error = nil
        } catch let failure {
            error = "Couldn’t read workspaces. \(failure.localizedDescription)"
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try library().save(name: trimmed, left: left, right: right, focus: focus)
            name = ""
            load()
            selection = trimmed
        } catch let failure {
            error = "Couldn’t save the workspace. \(failure.localizedDescription)"
        }
    }
}
