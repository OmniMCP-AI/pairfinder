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

    static func folderPath(_ url: URL) throws -> Data {
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              !url.path.utf8.contains(0), !url.absoluteString.contains("%00"),
              let path = url.withUnsafeFileSystemRepresentation({ $0.map { Data(bytes: $0, count: strlen($0)) } }),
              path.first == 47 else { throw Rejected.folder }
        guard let properties = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
              properties.isDirectory == true, properties.isPackage != true else { throw Rejected.folder }
        return path
    }

    fileprivate enum Rejected: LocalizedError {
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
    private var pending: [(DesktopFolderRequest, Bool)] = []
    private var show: ((DesktopFolderRequest, Bool) -> Void)?
    private var launchFinished = false
    private var launchFolderReserved = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchFinished = true
        NSApp.servicesProvider = self
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        open(urls) { application.presentError($0) }
    }

    @objc(openFolders:userData:error:)
    func openFolders(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        guard let items = pasteboard.pasteboardItems, (1...2).contains(items.count),
              items.allSatisfy({ $0.types.contains(.fileURL) }),
              let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == items.count else {
            error?.pointee = DesktopFolderRequest.Rejected.selection.localizedDescription as NSString
            return
        }
        open(urls) { NSApp.presentError($0) }
    }

    private func open(_ urls: [URL], presentError: @escaping (Error) -> Void) {
        let opensInInitialBrowser = urls.count == 1 && !launchFolderReserved && (!launchFinished || show == nil)
        if opensInInitialBrowser { launchFolderReserved = true }
        Task {
            let checked = await Task.detached(priority: .userInitiated) {
                Result { try DesktopFolderRequest(urls: urls) }
            }.value
            switch checked {
            case .success(let request):
                if let show { show(request, opensInInitialBrowser) }
                else { pending.append((request, opensInInitialBrowser)) }
            case .failure(let error):
                presentError(error)
            }
        }
    }

    func connect(_ show: @escaping (DesktopFolderRequest, Bool) -> Void) {
        self.show = show
        let requests = pending
        pending.removeAll()
        // A desktop request can arrive before the first SwiftUI scene appears.
        for (request, opensInInitialBrowser) in requests { show(request, opensInInitialBrowser) }
    }
}
