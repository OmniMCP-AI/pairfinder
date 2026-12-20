import Darwin
import Foundation
import PaneNavigation

private let finderTags = "com.apple.metadata:_kMDItemUserTags"
private let unrelated = "org.pairfinder.fixture"

private func put(_ data: Data, in attribute: String, on file: URL) {
    let status = data.withUnsafeBytes { buffer in
        setxattr(file.path, attribute, buffer.baseAddress, buffer.count, 0, 0)
    }
    precondition(status == 0)
}

private func storedTags(on file: URL) throws -> [String] {
    let size = getxattr(file.path, finderTags, nil, 0, 0, 0)
    precondition(size > 0)
    var data = Data(count: size)
    let read = data.withUnsafeMutableBytes { buffer in
        getxattr(file.path, finderTags, buffer.baseAddress, buffer.count, 0, 0)
    }
    precondition(read == size)
    return try PropertyListSerialization.propertyList(from: data, format: nil) as! [String]
}

private func seedTags(_ values: [String], on file: URL) throws {
    put(try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0),
        in: finderTags, on: file)
}

@main
struct FinderTagChecks {
    static func main() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("pairfinder-tags-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try! manager.removeItem(at: root) }
        let file = root.appendingPathComponent("tag #é.txt")
        try Data("hello".utf8).write(to: file)
        try seedTags(["Review\n4", "Future format\n9", "Idea"], on: file)
        put(Data([0x2a]), in: unrelated, on: file)

        let inspection = try FinderTags.inspect(file)
        let tags = inspection.tags
        precondition(tags.first == FinderTag(name: "Review", color: .blue))
        precondition(tags.last == FinderTag(name: "Idea", color: FinderTagColor.none))
        let addition = try FinderTags.edit(.add(.red), name: "Priority", on: inspection)!
        let updated = try storedTags(on: file)
        precondition(updated == ["Review\n4", "Future format\n9", "Idea", "Priority\n6"])
        var value: UInt8 = 0
        precondition(getxattr(file.path, unrelated, &value, 1, 0, 0) == 1 && value == 0x2a)
        let nativeNames = try file.resourceValues(forKeys: [.tagNamesKey]).tagNames
        precondition(nativeNames?.contains("Priority") == true)
        try seedTags(["Review\n4", "Future format\n9", "Idea", "Priority\n6", "Added in Finder\n2"], on: file)
        let refreshed = try FinderTags.refresh(inspection).tags
        precondition(refreshed.last == FinderTag(name: "Added in Finder", color: .green))
        try FinderTags.undo(addition)
        let afterUndo = try storedTags(on: file)
        precondition(afterUndo == ["Review\n4", "Future format\n9", "Idea", "Added in Finder\n2"])

        let duplicate = try FinderTags.edit(.add(.red), name: "review", on: file)
        precondition(duplicate == nil)

        let removal = try FinderTags.edit(.remove, name: "review", on: file)!
        let afterRemoval = try storedTags(on: file)
        precondition(afterRemoval == ["Future format\n9", "Idea", "Added in Finder\n2"])
        try seedTags(afterRemoval + ["Later"], on: file)
        try FinderTags.undo(removal)
        let afterUndoRemoval = try storedTags(on: file)
        precondition(afterUndoRemoval == ["Review\n4", "Future format\n9", "Idea", "Added in Finder\n2", "Later"])

        let recolor = try FinderTags.edit(.recolor(.orange), name: "Review", on: file)!
        let afterColor = try storedTags(on: file)
        precondition(afterColor.first == "Review\n7")
        try seedTags(["Review\n3"] + afterColor.dropFirst(), on: file)
        expectError("later change") { try FinderTags.undo(recolor) }
        let afterConflictingUndo = try storedTags(on: file)
        precondition(afterConflictingUndo.first == "Review\n3")

        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let folderAddition = try FinderTags.edit(.add(.none), name: "Planning", on: folder)!
        let folderTags = try FinderTags.read(from: folder)
        precondition(folderTags == [FinderTag(name: "Planning", color: FinderTagColor.none)])
        try FinderTags.undo(folderAddition)
        let clearedFolderTags = try FinderTags.read(from: folder)
        precondition(clearedFolderTags.isEmpty)
        let repeatedUndo = try FinderTags.undo(folderAddition)
        precondition(!repeatedUndo)

        let replacement = root.appendingPathComponent("replacement.txt")
        try Data().write(to: replacement)
        let previous = try FinderTags.edit(.add(.yellow), name: "Original", on: replacement)!
        let replacementInspection = try FinderTags.inspect(replacement)
        try manager.moveItem(at: replacement, to: root.appendingPathComponent("original.txt"))
        try Data().write(to: replacement)
        expectError("different item") { try FinderTags.edit(.add(.red), name: "Review", on: replacementInspection) }
        expectError("different item") { try FinderTags.refresh(replacementInspection) }
        expectError("different item") { try FinderTags.undo(previous) }
        let newTags = try FinderTags.read(from: replacement)
        precondition(newTags.isEmpty)

        expectError("no longer available") {
            try FinderTags.read(from: root.appendingPathComponent("missing"))
        }
        let symbolic = root.appendingPathComponent("link.txt")
        try manager.createSymbolicLink(at: symbolic, withDestinationURL: file)
        expectError("symbolic links") { try FinderTags.edit(.remove, name: "Review", on: symbolic) }

        put(Data([0x2a]), in: finderTags, on: replacement)
        expectError("unreadable") { try FinderTags.edit(.add(.none), name: "Review", on: replacement) }
        var malformed: UInt8 = 0
        precondition(getxattr(replacement.path, finderTags, &malformed, 1, 0, 0) == 1 && malformed == 0x2a)

        let locked = root.appendingPathComponent("locked.txt")
        try Data().write(to: locked)
        precondition(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { precondition(chflags(locked.path, 0) == 0) }
        expectError("denied") { try FinderTags.edit(.add(.none), name: "Review", on: locked) }
        let lockedTags = try FinderTags.read(from: locked)
        precondition(lockedTags.isEmpty)

        let nativeFile = root.appendingPathComponent("native-tag-edit.txt")
        try Data().write(to: nativeFile)
        try seedTags(["Local\n4"], on: nativeFile)
        let nativeInspection = try FinderTags.inspect(nativeFile)
        let nativeRemoval = try FinderTags.edit(.remove, name: "Local", on: nativeInspection)!
        try (nativeFile as NSURL).setResourceValue(["Added externally"], forKey: .tagNamesKey)
        let nativeRefresh = try FinderTags.refresh(nativeInspection)
        precondition(nativeRefresh.tags == [FinderTag(name: "Added externally", color: FinderTagColor.none)])
        try FinderTags.undo(nativeRemoval)
        let nativeRestored = try FinderTags.refresh(nativeInspection).tags
        precondition(nativeRestored == [FinderTag(name: "Local", color: .blue),
                                         FinderTag(name: "Added externally", color: FinderTagColor.none)])
        print("Finder tag fixtures passed")
    }
}

private func expectError<T>(_ message: String, _ operation: () throws -> T) {
    do {
        _ = try operation()
        preconditionFailure("Expected an error mentioning \(message)")
    } catch {
        precondition(error.localizedDescription.contains(message), error.localizedDescription)
    }
}
