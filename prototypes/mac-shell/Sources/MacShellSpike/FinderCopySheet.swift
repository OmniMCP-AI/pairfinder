import PaneNavigation
import SwiftUI

struct FinderCopy: Identifiable {
    let id = UUID()
    let files: [FinderTransfer.File]
    let destination: Data

    static func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8: \(path.map { String(format: "%02x", $0) }.joined())]"
    }
}

struct FinderCopySheet: View {
    let request: FinderCopy
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var keepBoth = false
    @State private var running = false
    @State private var messages: [String] = []
    @State private var worker = ListingWorker()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copy \(request.files.count) \(request.files.count == 1 ? "file" : "files")").font(.headline)
            Text("Destination folder").font(.caption)
            Text(FinderCopy.display(request.destination)).textSelection(.enabled)
            List {
                if messages.isEmpty {
                    ForEach(request.files.indices, id: \.self) { index in
                        Text(FinderCopy.display(request.files[index].path))
                    }
                } else {
                    ForEach(messages.indices, id: \.self) { index in
                        Text(messages[index]).textSelection(.enabled)
                    }
                }
            }
            .frame(height: 160)
            Picker("If a name is taken", selection: $keepBoth) {
                Text("Skip").tag(false)
                Text("Keep both").tag(true)
            }
            .disabled(running || !messages.isEmpty)
            Text("PairFinder cannot undo these copies yet.").foregroundStyle(.secondary)
            if running { ProgressView("Copying \(messages.count + 1) of \(request.files.count)…") }
            HStack {
                Spacer()
                Button(messages.isEmpty ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button("Copy") {
                    running = true
                    copy(at: 0, keepBoth: keepBoth)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(running || !messages.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 500)
        .interactiveDismissDisabled(running)
    }

    private func copy(at index: Int, keepBoth: Bool) {
        guard index < request.files.count else {
            running = false
            refresh()
            return
        }
        let file = request.files[index]
        let action = FileAction(kind: .copy, source: file.path,
                                destinationFolder: request.destination, initialName: file.name)
        action.submit(name: file.name, keepBoth: keepBoth, on: worker) { result in
            switch result {
            case .success(let response):
                messages.append("\(response.status.capitalized) \(response.path)")
            case .failure(let error):
                messages.append("\(FinderCopy.display(file.path)): \(error.localizedDescription)")
            }
            copy(at: index + 1, keepBoth: keepBoth)
        }
    }
}
