import AppKit
import Darwin
import SwiftUI

enum DesktopFileOpen {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int
    }

    @discardableResult
    static func check(_ file: URL, matching reviewed: Identity? = nil) throws -> Identity {
        var file = file
        file.removeAllCachedResourceValues()
        var info = stat()
        try file.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw Unavailable.missing }
            guard stat(path, &info) == 0 else {
                switch errno {
                case ENOENT, ENOTDIR, ESTALE: throw Unavailable.missing
                case EACCES, EPERM: throw Unavailable.denied
                default: throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        let kind = info.st_mode & S_IFMT
        guard kind != S_IFDIR else { throw Unavailable.folder }
        guard kind == S_IFREG else { throw Unavailable.unsupported }
        let identity = Identity(device: info.st_dev, inode: info.st_ino,
                                birthSeconds: info.st_birthtimespec.tv_sec,
                                birthNanoseconds: info.st_birthtimespec.tv_nsec)
        if let reviewed, identity != reviewed { throw Unavailable.replaced }
        guard try file.resourceValues(forKeys: [.isReadableKey]).isReadable != false else {
            throw Unavailable.denied
        }
        return identity
    }

    enum Unavailable: LocalizedError {
        case folder, unsupported, replaced, denied, missing

        var errorDescription: String? {
            switch self {
            case .folder: return "This item is now a folder. Refresh the pane before opening it."
            case .unsupported: return "Opening in a macOS app requires a regular file. Refresh the pane if the item has changed."
            case .replaced: return "A different file is now at this path. Close Open With and select the file again."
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
    @State private var reviewed: DesktopFileOpen.Identity?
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
                    .disabled(selected == nil || reviewed == nil || opening)
            }
        }
        .padding(16)
        .frame(minWidth: 430, minHeight: 260)
        .task {
            let result = await Task.detached {
                Result {
                    let identity = try DesktopFileOpen.check(file)
                    let candidates = NSWorkspace.shared.urlsForApplications(toOpen: file)
                    try DesktopFileOpen.check(file, matching: identity)
                    return (identity, candidates)
                }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let (identity, candidates)):
                reviewed = identity
                applications = candidates
                selected = candidates.first
            case .failure(let failure):
                reviewed = nil
                applications = []
                selected = nil
                error = failure.localizedDescription
            }
        }
        .task(id: opening) {
            guard opening, let selected, let reviewed else { return }
            await open(with: selected, reviewed: reviewed)
        }
    }

    @MainActor
    private func open(with selected: URL, reviewed: DesktopFileOpen.Identity) async {
        error = nil
        defer { opening = false }
        do {
            _ = try await Task.detached { try DesktopFileOpen.check(file, matching: reviewed) }.value
            try Task.checkCancellation()
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: selected, configuration: .init())
            if !Task.isCancelled { dismiss() }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
