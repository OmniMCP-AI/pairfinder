import SwiftUI

@MainActor
struct BrowserSettingsView: View {
    @ObservedObject var preferences: BrowserPreferences
    @State private var request = ""
    @State private var preview: BrowserPreferences.MenuChange?
    @State private var noChange = false

    var body: some View {
        Form {
            Section("Browser") {
                Picker("Experience", selection: $preferences.experience) {
                    ForEach(BrowserExperience.allCases, id: \.self) { level in
                        Text(level.rawValue).tag(level)
                    }
                }
                Text("Air gives rows the most space. Max fits the most rows.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Keyboard familiarity", selection: $preferences.keyboard) {
                    ForEach(BrowserKeyboard.allCases, id: \.self) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                if preferences.keyboard == .finder {
                    Text("Use Command-[ to go back and Command-] to go forward.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("File Context Menu") {
                LabeledContent("Share…", value: preferences.showsShare ? "Shown" : "Hidden")
                HStack {
                    TextField("Request a menu change", text: $request,
                              prompt: Text("Hide Share from the file menu"))
                        .labelsHidden()
                        .onSubmit(previewMenuChange)
                        .onChange(of: request) { _ in clearPreview() }
                    Button("Preview", action: previewMenuChange)
                        .disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let preview {
                    Text(preview.showsShare ? "Show Share… in the file menu." : "Hide Share… from the file menu.")
                    HStack {
                        Button("Cancel", action: clearPreview)
                        Button("Apply") {
                            preferences.apply(preview)
                            clearPreview()
                        }
                    }
                } else if noChange {
                    Text("No menu change to preview. Try “Hide Share” or “Show Share.”")
                        .foregroundStyle(.secondary)
                }
                Button("Undo Last Menu Change") {
                    preferences.undoMenuChange()
                    clearPreview()
                }
                .disabled(!preferences.canUndoMenuChange)
            }
        }
        .formStyle(.grouped)
        .frame(width: 490)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func previewMenuChange() {
        preview = preferences.previewMenuChange(request)
        noChange = preview == nil
    }

    private func clearPreview() {
        preview = nil
        noChange = false
    }
}
