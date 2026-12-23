import AppKit
import CoreServices
import Foundation

// Used only by the disposable hosted launch probe.
@MainActor
enum FolderLaunchTrace {
    private static let output = ProcessInfo.processInfo.environment["PAIRFINDER_FOLDER_LAUNCH_TRACE"]
        .flatMap(FileHandle.init(forWritingAtPath:))

    static func record(_ point: String) {
        guard let output else { return }
        let appleEvent = NSAppleEventManager.shared().currentAppleEvent
        let kind = appleEvent.map { fourChars($0.eventClass) + "/" + fourChars($0.eventID) } ?? "-"
        let source = appleEvent?.attributeDescriptor(forKeyword: keyEventSourceAttr)?.int32Value
        let expectsActivation = appleEvent?.paramDescriptor(forKeyword: kAEApplicationActivationExpected)?.booleanValue
        let line = "\(DispatchTime.now().uptimeNanoseconds) \(point) AE=\(kind) source=\(String(describing: source)) expectsActivation=\(String(describing: expectsActivation)) active=\(NSApp.isActive)\n"
        try? output.write(contentsOf: Data(line.utf8))
    }

    private static func fourChars(_ code: UInt32) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }
}

struct DesktopFolderRequest: Codable, Hashable, Sendable {
    let id: UUID
    let left: Data
    let right: Data?

    init(urls: [URL], localVolumeOnly: Bool = false) throws {
        guard (1...2).contains(urls.count) else { throw Rejected.selection }
        let folders = try urls.map { try Self.folderPath($0, localVolumeOnly: localVolumeOnly) }
        id = UUID()
        left = folders[0]
        right = folders.count == 2 ? folders[1] : nil
    }

    static func folderPath(_ url: URL, localVolumeOnly: Bool = false) throws -> Data {
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host),
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              !url.path.utf8.contains(0), !url.absoluteString.contains("%00"),
              let path = url.withUnsafeFileSystemRepresentation({ $0.map { Data(bytes: $0, count: strlen($0)) } }),
              path.first == 47 else { throw Rejected.folder }
        guard let properties = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
              properties.isDirectory == true, properties.isPackage != true else { throw Rejected.folder }
        if localVolumeOnly {
            let properties = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isReadableKey])
            guard properties?.volumeIsLocal == true, properties?.isReadable == true else { throw Rejected.folder }
        }
        return path
    }

    fileprivate static func linkFolders(_ url: URL) throws -> [URL] {
        guard url.baseURL == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let action = components.host, url.absoluteString.hasPrefix("pairfinder://\(action)?"),
              components.fragment == nil, let items = components.percentEncodedQueryItems else {
            throw Rejected.link
        }

        let fields: [String]
        switch action {
        case "open": fields = ["folder"]
        case "compare": fields = ["left", "right"]
        default: throw Rejected.link
        }
        guard items.count == fields.count else { throw Rejected.link }
        return try fields.map { field in
            guard let encoded = items.first(where: { $0.name == field })?.value,
                  let path = encoded.removingPercentEncoding,
                  path.hasPrefix("/"), !path.hasPrefix("//"), !path.utf8.contains(0) else {
                throw Rejected.link
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    fileprivate enum Rejected: LocalizedError {
        case selection, folder, link

        var errorDescription: String? {
            switch self {
            case .selection: return "Choose one folder to browse or two folders to compare."
            case .folder: return "Choose available folders. PairFinder received an unsupported or unavailable location."
            case .link: return "PairFinder received an invalid folder link."
            }
        }
    }
}

// One worker publishes the checked request. Either connect or the queued callback takes it.
final class ColdFolderValidation: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<DesktopFolderRequest, Error>?

    func finish(_ result: Result<DesktopFolderRequest, Error>) {
        lock.withLock { self.result = result }
    }

    func claimFolder() -> DesktopFolderRequest? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        guard case .success(let request) = result else { return nil }
        result = nil
        return request
    }

    func takeResult() -> Result<DesktopFolderRequest, Error>? {
        lock.withLock {
            defer { result = nil }
            return result
        }
    }
}

@MainActor
final class DesktopFolderOpen: NSObject, NSApplicationDelegate {
    private enum InitialValidation {
        case noRequest
        case checking(ColdFolderValidation)
        case unavailable
    }

    private var pending: [(request: DesktopFolderRequest, opensInInitialBrowser: Bool)] = []
    private var show: ((DesktopFolderRequest, Bool) -> Void)?
    private var launchFinished = false
    private var launchFolderReserved = false
    private var initialValidation = InitialValidation.noRequest

    func applicationWillFinishLaunching(_ notification: Notification) {
        FolderLaunchTrace.record("willFinish")
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        FolderLaunchTrace.record("becameActive")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let isDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
        FolderLaunchTrace.record("didFinish defaultLaunch=\(String(describing: isDefault))")
        launchFinished = true
        NSApp.servicesProvider = self
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        FolderLaunchTrace.record("open count=\(urls.count) launchFinished=\(launchFinished) connected=\(show != nil)")
        open(urls, fromLaunchServices: true) { application.presentError($0) }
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

    func open(_ urls: [URL], fromLaunchServices: Bool = false, presentError: @escaping (Error) -> Void) {
        let isLink = urls.contains { $0.scheme == "pairfinder" }
        let folders: [URL]
        do {
            if isLink {
                guard urls.count == 1 else { throw DesktopFolderRequest.Rejected.link }
                folders = try DesktopFolderRequest.linkFolders(urls[0])
            } else {
                folders = urls
            }
        } catch {
            presentError(error)
            return
        }

        let arrivedBeforeBrowser = !launchFinished || show == nil
        let validate: @Sendable () -> Result<DesktopFolderRequest, Error> = {
            Result { try DesktopFolderRequest(urls: folders, localVolumeOnly: isLink) }
        }
        if show == nil {
            // Competing requests keep the existing callback order and reservation rules.
            if case .noRequest = initialValidation,
               fromLaunchServices, urls.count == 1, urls[0].isFileURL {
                let check = ColdFolderValidation()
                initialValidation = .checking(check)
                let work = Task.detached(priority: .userInitiated) { check.finish(validate()) }
                Task {
                    await work.value
                    if let checked = check.takeResult() {
                        deliver(checked, arrivedBeforeBrowser: arrivedBeforeBrowser, presentError: presentError)
                    }
                }
                return
            }
            initialValidation = .unavailable
        }
        Task {
            let checked = await Task.detached(priority: .userInitiated, operation: validate).value
            deliver(checked, arrivedBeforeBrowser: arrivedBeforeBrowser, presentError: presentError)
        }
    }

    private func deliver(
        _ checked: Result<DesktopFolderRequest, Error>,
        arrivedBeforeBrowser: Bool,
        presentError: (Error) -> Void
    ) {
        switch checked {
        case .success(let request): showFolder(request, arrivedBeforeBrowser: arrivedBeforeBrowser)
        case .failure(let error): presentError(error)
        }
    }

    private func showFolder(_ request: DesktopFolderRequest, arrivedBeforeBrowser: Bool) {
        let opensInInitialBrowser = arrivedBeforeBrowser && request.right == nil && !launchFolderReserved
        FolderLaunchTrace.record("showFolder initial=\(opensInInitialBrowser) connected=\(show != nil)")
        if opensInInitialBrowser { launchFolderReserved = true }
        if let show { show(request, opensInInitialBrowser) }
        else { pending.append((request, opensInInitialBrowser)) }
    }

    @discardableResult
    func connect(_ show: @escaping (DesktopFolderRequest, Bool) -> Void) -> Data? {
        FolderLaunchTrace.record("connect pending=\(pending.count)")
        if case .checking(let check) = initialValidation, let request = check.claimFolder() {
            showFolder(request, arrivedBeforeBrowser: true)
        }
        initialValidation = .unavailable
        self.show = show
        let requests = pending
        pending.removeAll()
        // A desktop request can arrive before the first SwiftUI scene appears.
        for (request, opensInInitialBrowser) in requests { show(request, opensInInitialBrowser) }
        return requests.first { $0.opensInInitialBrowser }?.request.left
    }
}
