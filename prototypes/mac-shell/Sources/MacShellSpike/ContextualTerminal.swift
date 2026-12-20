import AppKit

enum ContextualTerminal {
    @MainActor
    static func open(at path: Data, handoff: (URL) async throws -> Void = openInTerminal) async throws {
        let folder = try await Task.detached(priority: .userInitiated) {
            guard path.first == 47, !path.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
            let bytes = path.map(CChar.init(bitPattern:)) + [0]
            let url = bytes.withUnsafeBufferPointer { buffer in
                URL(fileURLWithFileSystemRepresentation: buffer.baseAddress!, isDirectory: true, relativeTo: nil)
            }
            _ = try DesktopFolderRequest.folderPath(url)
            return url
        }.value
        try await handoff(folder)
    }

    private static func openInTerminal(_ folder: URL) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw CocoaError(.fileNoSuchFile)
        }
        _ = try await NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: .init())
    }
}
