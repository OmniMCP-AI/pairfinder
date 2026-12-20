import AppKit
import PaneNavigation
import UniformTypeIdentifiers

@main
struct FinderChecks {
    @MainActor
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("pairfinder-finder-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try! manager.removeItem(at: root) }
        let destination = root.appendingPathComponent("Copies", isDirectory: true)
        try manager.createDirectory(at: destination, withIntermediateDirectories: false)
        let file = root.appendingPathComponent("source #é.txt")
        let second = root.appendingPathComponent("another %.txt")
        let sourceData = Data("incoming source".utf8)
        let existingData = Data("untouched destination".utf8)
        try sourceData.write(to: file)
        try Data("second file".utf8).write(to: second)
        let conflict = destination.appendingPathComponent(file.lastPathComponent)
        try existingData.write(to: conflict)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        precondition(FinderTransfer.write([file, second, destination], to: pasteboard))
        precondition(pasteboard.pasteboardItems?.count == 3)
        precondition(pasteboard.pasteboardItems?.allSatisfy { $0.types.contains(.fileURL) } == true)
        precondition(!FinderTransfer.write([], to: pasteboard))
        let clipboard = FinderTransfer.read(from: pasteboard)
        precondition(clipboard.map(\.lastPathComponent) == [file, second, destination].map(\.lastPathComponent))
        checkServices(for: [file, second], pasteboard: pasteboard)

        let remote = URL(string: "file://remote-host/file.txt")!
        precondition(!FinderTransfer.write([remote], to: pasteboard))
        pasteboard.clearContents()
        pasteboard.setString(file.path, forType: .string)
        precondition(FinderTransfer.read(from: pasteboard).isEmpty)

        let provider = FinderTransfer.dragProvider(for: file)
        precondition(provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))
        let urls = await readDrop([provider, FinderTransfer.dragProvider(for: second)])
        precondition(urls.map(\.lastPathComponent) == [file, second].map(\.lastPathComponent))
        let malformedDrop = await readDrop([provider, NSItemProvider(object: "text" as NSString)])
        precondition(malformedDrop.isEmpty)

        let folderDrop = await readDrop([FinderTransfer.dragProvider(for: destination)])
        guard case .folder(let opened) = try FinderTransfer.prepare(folderDrop, openFolder: true) else {
            preconditionFailure("A single folder drop should navigate")
        }
        precondition(opened == path(destination))
        let symlink = root.appendingPathComponent("link.txt")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: file)
        for invalid in [[file, destination], [symlink], [remote], [file, root.appendingPathComponent("missing")]] {
            precondition((try? FinderTransfer.prepare(invalid, openFolder: true)) == nil)
        }
        precondition((try? FinderTransfer.prepare(folderDrop, openFolder: false)) == nil)

        guard case .files(let files) = try FinderTransfer.prepare(urls, openFolder: false) else {
            preconditionFailure("Regular file transfers should require approval")
        }
        precondition(files.count == 2 && files[0].path == path(file) && files[1].path == path(second))
        let unchanged = try manager.contentsOfDirectory(atPath: destination.path)
        precondition(unchanged == [conflict.lastPathComponent])

        let worker = ListingWorker()
        let skipped = try await copy(files[0], to: opened, keepBoth: false, worker: worker)
        precondition(skipped.status == "skipped")
        let afterSkip = try Data(contentsOf: conflict)
        precondition(afterSkip == existingData)
        let copied = try await copy(files[0], to: opened, keepBoth: true, worker: worker)
        precondition(copied.status == "copied" && copied.path != conflict.path)
        let preservedCopy = try Data(contentsOf: URL(fileURLWithPath: copied.path))
        let preservedSource = try Data(contentsOf: file)
        let preservedConflict = try Data(contentsOf: conflict)
        precondition(preservedCopy == sourceData && preservedSource == sourceData && preservedConflict == existingData)
        let others = try await copy(files[1], to: opened, keepBoth: false, worker: worker)
        precondition(others.status == "copied")
        let secondCopy = try Data(contentsOf: URL(fileURLWithPath: others.path))
        let secondSource = try Data(contentsOf: second)
        precondition(secondCopy == secondSource)
        try await checkBatch(in: root, files: files)
        print("Finder transfer fixtures passed")
    }

    @MainActor
    private static func checkServices(for files: [URL], pasteboard: NSPasteboard) {
        let view = NSView()
        let original = NSResponder()
        view.nextResponder = original
        let services = PaneServicesResponder()
        services.selection = { files }
        services.attach(to: view)
        precondition(view.nextResponder === services && services.nextResponder === original)
        precondition(services.validRequestor(forSendType: .fileURL, returnType: nil) as? NSResponder === services)
        precondition(services.validRequestor(forSendType: .fileURL, returnType: .string) == nil)
        precondition(services.validRequestor(forSendType: .string, returnType: nil) == nil)
        precondition(services.writeSelection(to: pasteboard, types: [.fileURL]))
        precondition(FinderTransfer.read(from: pasteboard).map(\.lastPathComponent) == files.map(\.lastPathComponent))
        precondition(services.writeSelection(to: pasteboard, types: [PaneServicesResponder.filenames]))
        precondition(pasteboard.propertyList(forType: PaneServicesResponder.filenames) as? [String] == files.map(\.path))
        services.selection = { [] }
        precondition(!services.writeSelection(to: pasteboard, types: [.fileURL]))
        services.detach()
        precondition(view.nextResponder === original)
    }

    private static func path(_ url: URL) -> Data {
        url.withUnsafeFileSystemRepresentation { bytes in
            Data(bytes: bytes!, count: strlen(bytes!))
        }
    }

    private static func readDrop(_ providers: [NSItemProvider]) async -> [URL] {
        await withCheckedContinuation { continuation in
            FinderTransfer.readDrop(providers) { continuation.resume(returning: $0) }
        }
    }

    private static func copy(_ file: FinderTransfer.File, to destination: Data, keepBoth: Bool,
                             worker: ListingWorker) async throws -> FileActionResult {
        try await withCheckedThrowingContinuation { continuation in
            FileAction(kind: .copy, source: file.path, destinationFolder: destination, initialName: file.name)
                .submit(name: file.name, keepBoth: keepBoth, on: worker) { continuation.resume(with: $0) }
        }
    }

    @MainActor
    private static func checkBatch(in root: URL, files: [FinderTransfer.File]) async throws {
        let manager = FileManager.default
        let cancelledDestination = root.appendingPathComponent("Stopped", isDirectory: true)
        try manager.createDirectory(at: cancelledDestination, withIntermediateDirectories: false)
        let stopped = FileTransferBatch()
        await withCheckedContinuation { continuation in
            stopped.start(FileTransfer(files: files, destination: path(cancelledDestination)), keepBoth: false,
                          recordUndo: false) { continuation.resume() }
            stopped.stopAfterCurrent()
        }
        precondition(stopped.phase == .finished && stopped.messages.count == 1)
        precondition(stopped.messages[0].hasPrefix("Copied "))
        let names = try manager.contentsOfDirectory(atPath: cancelledDestination.path)
        precondition(names == [String(decoding: files[0].name, as: UTF8.self)])

        let finishedDestination = root.appendingPathComponent("Finished", isDirectory: true)
        try manager.createDirectory(at: finishedDestination, withIntermediateDirectories: false)
        let missing = FinderTransfer.File(path: path(root.appendingPathComponent("missing")), name: Data("missing".utf8))
        let completed = FileTransferBatch()
        await withCheckedContinuation { continuation in
            completed.start(FileTransfer(files: [missing] + files, destination: path(finishedDestination)), keepBoth: false,
                            recordUndo: false) { continuation.resume() }
        }
        precondition(completed.phase == .finished && completed.messages.count == 3)
        precondition(completed.messages[0].contains("missing:"))
        precondition(completed.messages.dropFirst().allSatisfy { $0.hasPrefix("Copied ") })
    }
}
