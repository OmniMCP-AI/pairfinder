import AppKit

@main
struct DesktopFolderChecks {
    @MainActor
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("desktop-folders-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let left = root.appendingPathComponent("Left #1 雪", isDirectory: true)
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
        let commandLinks = [
            URL(string: "pairfinder://send-to?folder=/tmp&target=backup")!,
            URL(string: "pairfinder://terminal?folder=/tmp")!,
            URL(string: left.absoluteString + "#copy")!,
            URL(string: "file://user@localhost/tmp")!
        ]
        for rejected in [[], [regular], [package], [missing], [left, right, left],
                         [URL(string: "file://remote.example/Volumes/Share")!],
                         [URL(string: "https://example.test/folder")!], [nulpadded], [parameters]] {
            try require((try? DesktopFolderRequest(urls: rejected)) == nil)
        }
        for link in commandLinks {
            try require((try? DesktopFolderRequest(urls: [link])) == nil)
        }
        try await checkFolderService(left: left, right: right)
        try require(manager.contentsOfDirectory(atPath: left.path).isEmpty)
        try require(manager.contentsOfDirectory(atPath: right.path).isEmpty)
        try require(Data(contentsOf: regular) == Data("unchanged".utf8))
        try DesktopFileOpen.check(regular)
        let renamed = root.appendingPathComponent("renamed.txt")
        try manager.moveItem(at: regular, to: renamed)
        try require((try? DesktopFileOpen.check(regular)) == nil)
        try require(Data(contentsOf: renamed) == Data("unchanged".utf8))
        try manager.createDirectory(at: regular, withIntermediateDirectories: false)
        try require((try? DesktopFileOpen.check(regular)) == nil)
        print("Desktop folder, comparison, Finder Service, and stale file checks passed")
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
