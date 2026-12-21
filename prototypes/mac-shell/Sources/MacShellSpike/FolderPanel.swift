import AppKit

@MainActor
enum FolderPanel {
    static func choose(in window: NSWindow, message: String, directory: URL?, canCreate: Bool = true,
                       completion: @escaping (URL?) -> Void) {
        let panel = NSOpenPanel()
        panel.message = message
        panel.prompt = "Choose Folder"
        panel.directoryURL = directory
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = canCreate
        panel.resolvesAliases = false
        panel.beginSheetModal(for: window) { [weak window] response in
            completion(response == .OK && window?.isVisible == true ? panel.url : nil)
        }
    }

    static func directory(_ path: Data) -> URL {
        let bytes = path.map(CChar.init(bitPattern:)) + [0]
        return bytes.withUnsafeBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: true, relativeTo: nil)
        }
    }
}
