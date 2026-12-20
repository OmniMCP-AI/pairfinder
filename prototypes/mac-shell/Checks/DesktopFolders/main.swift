import Foundation

@main
struct DesktopFolderChecks {
    static func main() throws {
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
        print("Desktop folder, comparison, and stale file checks passed")
    }

    private static func require(_ condition: @autoclosure () throws -> Bool) throws {
        if try !condition() {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
    }
}
