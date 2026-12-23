import AppKit
import CoreServices

@main
struct DesktopFolderChecks {
    @MainActor
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("desktop-folders-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let left = root.appendingPathComponent("Left #1 雪 & 50%", isDirectory: true)
        let right = root.appendingPathComponent("Right Folder", isDirectory: true)
        let regular = root.appendingPathComponent("notes.txt")
        let package = root.appendingPathComponent("Utility.app", isDirectory: true)
        for folder in [left, right, package] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try Data("unchanged".utf8).write(to: regular)

        let one = try DesktopFolderRequest(urls: [left])
        try require(one.left == Data(left.path.utf8) && one.right == nil)
        let pair = try DesktopFolderRequest(urls: [right, left])
        try require(pair.left == Data(right.path.utf8) && pair.right == Data(left.path.utf8))
        try require(pair == JSONDecoder().decode(DesktopFolderRequest.self, from: JSONEncoder().encode(pair)))

        let nulpadded = URL(string: left.absoluteString + "%00suffix")!
        let parameters = URL(string: left.absoluteString + "?name=folder")!
        let missing = root.appendingPathComponent("Missing", isDirectory: true)
        let unsupportedFileURLs = [
            URL(string: left.absoluteString + "#copy")!,
            URL(string: "file://user@localhost/tmp")!
        ]
        for rejected in [[], [regular], [package], [missing], [left, right, left],
                         [URL(string: "file://remote.example/Volumes/Share")!],
                         [URL(string: "https://example.test/folder")!], [nulpadded], [parameters]] {
            try require((try? DesktopFolderRequest(urls: rejected)) == nil)
        }
        for link in unsupportedFileURLs {
            try require((try? DesktopFolderRequest(urls: [link])) == nil)
        }
        try await checkOpen([left], expects: [left])
        try await checkOpen([right, left], expects: [right, left])
        try checkColdFolderValidation(folder: one, rejectedURL: missing)
        try await checkLinks(left: left, right: right, unavailable: [regular, package, missing])
        try await checkInitialBrowser(first: missing, next: left, extra: right)
        try await checkCompetingColdOpens(unavailable: missing, left: left, right: right)
        try await checkLaunchEvent(left: left, right: right)
        try await checkFolderService(left: left, right: right)
        try require(manager.contentsOfDirectory(atPath: left.path).isEmpty)
        try require(manager.contentsOfDirectory(atPath: right.path).isEmpty)
        try require(Data(contentsOf: regular) == Data("unchanged".utf8))
        let reviewed = try DesktopFileOpen.check(regular)
        let edited = Data("edited in place".utf8)
        do {
            let handle = try FileHandle(forUpdating: regular)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: edited)
        }
        try DesktopFileOpen.check(regular, matching: reviewed)
        let renamed = root.appendingPathComponent("renamed.txt")
        try manager.moveItem(at: regular, to: renamed)
        try require((try? DesktopFileOpen.check(regular, matching: reviewed)) == nil)
        try Data("replacement".utf8).write(to: regular)
        try DesktopFileOpen.check(regular)
        try require((try? DesktopFileOpen.check(regular, matching: reviewed)) == nil)
        try require(Data(contentsOf: renamed) == edited)
        try manager.removeItem(at: regular)
        try manager.createSymbolicLink(at: regular, withDestinationURL: renamed)
        let linked = try DesktopFileOpen.check(regular)
        try DesktopFileOpen.check(regular, matching: linked)
        try manager.removeItem(at: regular)
        let other = root.appendingPathComponent("other.txt")
        try Data("other destination".utf8).write(to: other)
        try manager.createSymbolicLink(at: regular, withDestinationURL: other)
        try require((try? DesktopFileOpen.check(regular, matching: linked)) == nil)
        try manager.removeItem(at: regular)
        try manager.createDirectory(at: regular, withIntermediateDirectories: false)
        try require((try? DesktopFileOpen.check(regular)) == nil)
        print("Desktop folder, comparison, deep link, Finder Service, and stale file checks passed")
    }

    @MainActor
    private static func checkLaunchEvent(left: URL, right: URL) async throws {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(fileURL: left), at: 1)
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenDocuments,
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(list, forKeyword: AEKeyword(keyDirectObject))

        for requested in [left, right] {
            let delegate = DesktopFolderOpen()
            var opened: [(DesktopFolderRequest, Bool)] = []
            var failures = 0
            let connect: (DesktopFolderRequest, Bool) -> Void = { opened.append(($0, $1)) }
            try require(delegate.connect(initialAppleEvent: event, connect) == nil)
            try require(delegate.connect(initialAppleEvent: event, connect) == nil)
            try require(opened.isEmpty)

            delegate.open([requested], fromLaunchServices: true) { _ in failures += 1 }
            let deadline = ContinuousClock.now + .seconds(2)
            while opened.isEmpty, failures == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try require(failures == 0 && opened.count == 1)
            try require(opened.first?.0.left == Data(requested.path.utf8) && opened.first?.1 == true)
        }
    }

    private static func checkColdFolderValidation(folder: DesktopFolderRequest, rejectedURL: URL) throws {
        let claimed = ColdFolderValidation()
        try require(claimed.claimFolder() == nil)
        claimed.finish(.success(folder))
        try require(claimed.claimFolder() == folder)
        try require(claimed.claimFolder() == nil && claimed.takeResult() == nil)

        let delivered = ColdFolderValidation()
        try require(delivered.claimFolder() == nil)
        delivered.finish(.success(folder))
        try require(try delivered.takeResult()?.get() == folder)
        try require(delivered.claimFolder() == nil)

        let rejected = ColdFolderValidation()
        rejected.finish(Result { try DesktopFolderRequest(urls: [rejectedURL]) })
        try require(rejected.claimFolder() == nil)
        guard case .failure = rejected.takeResult() else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        try require(rejected.takeResult() == nil)
    }

    @MainActor
    private static func checkInitialBrowser(first unavailable: URL, next folder: URL, extra: URL) async throws {
        let delegate = DesktopFolderOpen()
        var rejected = false
        delegate.open([unavailable], fromLaunchServices: true) { _ in rejected = true }
        let rejectionDeadline = ContinuousClock.now + .seconds(2)
        while !rejected, ContinuousClock.now < rejectionDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(rejected)
        var opened: [(Data, Bool)] = []
        var failure: Error?
        delegate.open([folder]) { failure = $0 }
        delegate.connect { request, initial in opened.append((request.left, initial)) }
        let openingDeadline = ContinuousClock.now + .seconds(2)
        while opened.isEmpty, failure == nil, ContinuousClock.now < openingDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(failure == nil && opened.count == 1)
        try require(opened.first?.0 == Data(folder.path.utf8) && opened.first?.1 == true)

        delegate.open([extra]) { failure = $0 }
        let extraDeadline = ContinuousClock.now + .seconds(2)
        while opened.count < 2, failure == nil, ContinuousClock.now < extraDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(failure == nil && opened.count == 2)
        try require(opened.last?.0 == Data(extra.path.utf8) && opened.last?.1 == false)
    }

    @MainActor
    private static func checkCompetingColdOpens(unavailable: URL, left: URL, right: URL) async throws {
        let delegate = DesktopFolderOpen()
        var rejections = 0
        var opened: [(DesktopFolderRequest, Bool)] = []
        delegate.open([unavailable], fromLaunchServices: true) { _ in rejections += 1 }
        delegate.open([left], fromLaunchServices: true) { _ in rejections += 1 }
        delegate.open([right], fromLaunchServices: true) { _ in rejections += 1 }
        let launchFolder = delegate.connect { opened.append(($0, $1)) }
        try require(launchFolder == nil)

        let deadline = ContinuousClock.now + .seconds(2)
        while opened.count + rejections < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try require(rejections == 1 && opened.count == 2)
        try require(Set(opened.map { $0.0.left }) == Set([Data(left.path.utf8), Data(right.path.utf8)]))
        try require(opened.first?.1 == true && opened.last?.1 == false)
    }

    @MainActor
    private static func checkLinks(left: URL, right: URL, unavailable: [URL]) async throws {
        let pathCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-._~"))
        let leftPath = left.path.addingPercentEncoding(withAllowedCharacters: pathCharacters)!
        let rightPath = right.path.addingPercentEncoding(withAllowedCharacters: pathCharacters)!
        let open = "pairfinder://open?folder=\(leftPath)"
        let compare = "pairfinder://compare?right=\(rightPath)&left=\(leftPath)"
        try await checkOpen([URL(string: open)!], expects: [left])
        try await checkOpen([URL(string: compare)!], expects: [left, right])

        let refusedLinks = [
            "https://open?folder=\(leftPath)",
            "pairfinder:open?folder=\(leftPath)",
            "pairfinder://user@open?folder=\(leftPath)",
            "pairfinder://open:42?folder=\(leftPath)",
            "pairfinder://open/?folder=\(leftPath)",
            "pairfinder://open?f%6Flder=\(leftPath)",
            "pairfinder://open",
            "pairfinder://open?folder=",
            "pairfinder://open?folder=relative/path",
            "pairfinder://open?folder=file%3A%2F%2Fremote.example\(leftPath)",
            "pairfinder://open?folder=%2F%2Fremote.example\(leftPath)",
            "pairfinder://open?folder=\(leftPath)%00suffix",
            "pairfinder://open?folder=\(leftPath)%FF",
            "\(open)#",
            "\(open)&folder=\(rightPath)",
            "\(open)&delete=true",
            "pairfinder://compare?left=\(leftPath)",
            "pairfinder://compare?left=\(leftPath)&left=\(rightPath)",
            "\(compare)&target=backup",
            "pairfinder://delete?folder=\(leftPath)",
            "pairfinder://send-to?folder=\(leftPath)&target=backup",
            "pairfinder://terminal?folder=\(leftPath)"
        ]
        for link in refusedLinks {
            try await checkOpen([URL(string: link)!], expects: nil)
        }
        for item in unavailable {
            let path = item.path.addingPercentEncoding(withAllowedCharacters: pathCharacters)!
            try await checkOpen([URL(string: "pairfinder://open?folder=\(path)")!], expects: nil)
            try await checkOpen([URL(string: "pairfinder://compare?left=\(leftPath)&right=\(path)")!], expects: nil)
        }
        try await checkOpen([URL(string: open)!, right], expects: nil)
        try await checkOpen([URL(string: open)!, URL(string: compare)!], expects: nil)
    }

    @MainActor
    private static func checkOpen(_ urls: [URL], expects folders: [URL]?) async throws {
        let delegate = DesktopFolderOpen()
        var opened: DesktopFolderRequest?
        var error: Error?
        delegate.connect { request, _ in opened = request }
        delegate.open(urls) { error = $0 }

        let deadline = ContinuousClock.now + .seconds(2)
        while opened == nil, error == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        if let folders {
            try require(error == nil)
            try require(opened?.left == Data(folders[0].path.utf8))
            try require(opened?.right == folders.dropFirst().first.map { Data($0.path.utf8) })
        } else {
            try require(opened == nil && error != nil)
        }
    }

    @MainActor
    private static func checkFolderService(left: URL, right: URL) async throws {
        let provider = DesktopFolderOpen()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        var opened: [DesktopFolderRequest] = []
        provider.connect { request, _ in opened.append(request) }
        var error: NSString?

        for urls in [[left], [right, left]] {
            pasteboard.clearContents()
            try require(pasteboard.writeObjects(urls.map { $0 as NSURL }))
            provider.openFolders(pasteboard, userData: nil, error: &error)
            try require(error == nil)

            let deadline = ContinuousClock.now + .seconds(2)
            while opened.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try require(opened.count == 1)
            let request = opened.removeFirst()
            try require(request.left == Data(urls[0].path.utf8))
            try require(request.right == urls.dropFirst().first.map { Data($0.path.utf8) })
        }

        let invalidSelections: [[NSPasteboardWriting]] = [
            [], [left as NSURL, right as NSURL, left as NSURL], [left as NSURL, "text" as NSString]
        ]
        for items in invalidSelections {
            pasteboard.clearContents()
            if !items.isEmpty { try require(pasteboard.writeObjects(items)) }
            error = nil
            provider.openFolders(pasteboard, userData: nil, error: &error)
            try require(error != nil)
        }
    }

    private static func require(_ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
    }
}
