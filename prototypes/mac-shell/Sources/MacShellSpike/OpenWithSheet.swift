import AppKit
import SwiftUI

enum DesktopFileOpen {
    static func check(_ file: URL) throws {
        var file = file
        file.removeAllCachedResourceValues()
        let values: URLResourceValues
        do {
            values = try file.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
        } catch let failure as CocoaError where failure.code == .fileNoSuchFile || failure.code == .fileReadNoSuchFile {
            throw Unavailable.missing
        }
        guard values.isDirectory != true else { throw Unavailable.changed }
        guard values.isReadable != false else { throw Unavailable.denied }
    }

    enum Unavailable: LocalizedError {
        case changed, denied, missing

        var errorDescription: String? {
            switch self {
            case .changed: return "This item is now a folder. Refresh the pane before opening it."
            case .denied: return "This file is no longer readable. Refresh the pane to check its location."
            case .missing: return "This file is no longer at this path. Refresh the pane to find it."
            }
        }
    }
}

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
                    if error == nil { Text("macOS found no compatible application for this item.") }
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
                Button("Open") { opening = true }.keyboardShortcut(.defaultAction)
                    .disabled(selected == nil || opening)
            }
        }
        .padding(16)
        .frame(minWidth: 430, minHeight: 260)
        .task {
            let result = await Task.detached {
                Result {
                    try DesktopFileOpen.check(file)
                    return NSWorkspace.shared.urlsForApplications(toOpen: file)
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let candidates):
                applications = candidates
                selected = candidates.first
            case .failure(let failure):
                applications = []
                error = failure.localizedDescription
            }
        }
        .task(id: opening) {
            guard opening, let selected else { return }
            await open(with: selected)
        }
    }

    @MainActor
    private func open(with selected: URL) async {
        error = nil
        defer { opening = false }
        do {
            try await Task.detached { try DesktopFileOpen.check(file) }.value
            try Task.checkCancellation()
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: selected, configuration: .init())
            if !Task.isCancelled { dismiss() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
