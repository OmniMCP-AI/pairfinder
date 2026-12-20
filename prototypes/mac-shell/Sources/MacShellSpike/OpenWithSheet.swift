import AppKit
import SwiftUI

struct OpenWithSheet: View {
    let file: URL
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var applications: [URL]?
    @State private var selected: URL?
    @State private var opening = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open \(name) with").font(.headline).lineLimit(1)
            if let applications {
                if applications.isEmpty {
                    Text("macOS found no compatible application for this item.")
                    Spacer()
                } else {
                    List(applications, id: \.self, selection: $selected) { application in
                        VStack(alignment: .leading) {
                            Text(application.deletingPathExtension().lastPathComponent)
                            Text(application.deletingLastPathComponent().path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(application)
                    }
                    .disabled(opening)
                }
            } else {
                ProgressView("Finding compatible applications…")
                Spacer()
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Open", action: open).keyboardShortcut(.defaultAction)
                    .disabled(selected == nil || opening)
            }
        }
        .padding(16)
        .frame(minWidth: 430, minHeight: 260)
        .task {
            let candidates = await Task.detached {
                NSWorkspace.shared.urlsForApplications(toOpen: file)
            }.value
            guard !Task.isCancelled else { return }
            applications = candidates
            selected = candidates.first
        }
    }

    private func open() {
        guard let selected else { return }
        opening = true
        error = nil
        NSWorkspace.shared.open([file], withApplicationAt: selected, configuration: .init()) { _, failure in
            DispatchQueue.main.async {
                opening = false
                if let failure { error = failure.localizedDescription }
                else { dismiss() }
            }
        }
    }
}
