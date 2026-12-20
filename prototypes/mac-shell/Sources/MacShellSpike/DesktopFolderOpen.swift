import AppKit
import Foundation

struct DesktopFolderRequest: Codable, Hashable, Sendable {
    let id: UUID
    let left: Data
    let right: Data?

    init(urls: [URL]) throws {
        guard (1...2).contains(urls.count) else { throw Rejected.selection }
        let folders = try urls.map(Self.folderPath)
        id = UUID()
        left = folders[0]
        right = folders.count == 2 ? folders[1] : nil
    }

    private static func folderPath(_ url: URL) throws -> Data {
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              !url.path.utf8.contains(0), !url.absoluteString.contains("%00"),
              let path = url.withUnsafeFileSystemRepresentation({ $0.map { Data(bytes: $0, count: strlen($0)) } }),
              path.first == 47 else { throw Rejected.folder }
        guard let properties = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
              properties.isDirectory == true, properties.isPackage != true else { throw Rejected.folder }
        return path
    }

    private enum Rejected: LocalizedError {
        case selection, folder

        var errorDescription: String? {
            switch self {
            case .selection: return "Choose one folder to browse or two folders to compare."
            case .folder: return "Choose available folders. PairFinder received an unsupported or unavailable location."
            }
        }
    }
}

@MainActor
final class DesktopFolderOpen: NSObject, NSApplicationDelegate {
    private var pending: [DesktopFolderRequest] = []
    private var show: ((DesktopFolderRequest) -> Void)?

    func application(_ application: NSApplication, open urls: [URL]) {
        Task {
            let checked = await Task.detached(priority: .userInitiated) {
                Result { try DesktopFolderRequest(urls: urls) }
            }.value
            switch checked {
            case .success(let request):
                if let show { show(request) }
                else { pending.append(request) }
            case .failure(let error):
                application.presentError(error)
            }
        }
    }

    func connect(_ show: @escaping (DesktopFolderRequest) -> Void) {
        self.show = show
        let requests = pending
        pending.removeAll()
        // A desktop request can arrive before the first SwiftUI scene appears.
        for request in requests { show(request) }
    }
}
