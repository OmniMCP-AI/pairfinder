import AppKit
import PaneNavigation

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

        try await checkReviewedCopy(in: root)
        if CommandLine.arguments.contains("--check-copy-review") { return }
        try await checkCopyProgress(in: root)
        try await checkCopyCancellation(in: root, sources: [file, second])
        if CommandLine.arguments.contains("--check-copy-cancel") { return }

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

        pasteboard.clearContents()
        precondition(pasteboard.writeObjects([file as NSURL, second as NSURL]))
        let urls = FinderTransfer.readDrop(from: pasteboard)
        precondition(urls.map(\.lastPathComponent) == [file, second].map(\.lastPathComponent))
        pasteboard.clearContents()
        precondition(pasteboard.writeObjects([file as NSURL, "text" as NSString]))
        precondition(FinderTransfer.readDrop(from: pasteboard).isEmpty)

        precondition(FinderTransfer.dropMode(modifiers: [], operations: .copy, sourceIsPane: false) == .openSingleFolder)
        precondition(FinderTransfer.dropMode(modifiers: .option, operations: .copy, sourceIsPane: false) == .copy)
        precondition(FinderTransfer.dropMode(modifiers: .command, operations: .move, sourceIsPane: true) == .move)
        precondition(FinderTransfer.dropMode(modifiers: .command, operations: .generic, sourceIsPane: true) == .move)
        precondition(FinderTransfer.DropMode.move.operation(offered: .generic) == .generic)
        precondition(FinderTransfer.dropMode(modifiers: .command, operations: .move, sourceIsPane: false) == nil)
        precondition(FinderTransfer.dropMode(modifiers: .command, operations: .generic, sourceIsPane: false) == nil)
        precondition(FinderTransfer.dropMode(modifiers: [.option, .command], operations: [.copy, .move], sourceIsPane: true) == nil)

        pasteboard.clearContents()
        precondition(pasteboard.writeObjects([destination as NSURL]))
        let folderDrop = FinderTransfer.readDrop(from: pasteboard)
        guard case .folder(let opened) = try FinderTransfer.prepare(folderDrop, openFolder: true) else {
            preconditionFailure("A single folder drop should navigate")
        }
        precondition(opened == path(destination))
        let symlink = root.appendingPathComponent("link.txt")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: file)
        for invalid in [[symlink], [remote], [file, root.appendingPathComponent("missing")]] {
            precondition((try? FinderTransfer.prepare(invalid, openFolder: true)) == nil)
        }
        guard case .files(let folders) = try FinderTransfer.prepare(folderDrop, openFolder: false) else {
            preconditionFailure("Pasting a folder should request a copy")
        }
        precondition(folders.map(\.path) == [opened])
        guard case .files(let mixed) = try FinderTransfer.prepare([file, destination], openFolder: true) else {
            preconditionFailure("Dropping files and folders together should request a copy")
        }
        precondition(mixed.map(\.path) == [path(file), opened])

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
        try await checkBatch(in: root, files: folders + files)
        try await checkCreateBatch(in: root)
        try await checkRenameBatch(in: root)
        try await checkMenuMove(in: root)
        try await checkDropMove(in: root, source: file, bytes: sourceData)
        print("Finder transfer fixtures passed")
    }

    @MainActor
    private static func checkCopyProgress(in root: URL) async throws {
        let source = root.appendingPathComponent("progress-source")
        let destination = root.appendingPathComponent("progress-copy")
        let contents = Data(repeating: 42, count: 8 * 1024 * 1024)
        try contents.write(to: source)
        let name = Data(destination.lastPathComponent.utf8)
        let action = FileAction(kind: .copy, source: path(source), destinationFolder: path(root), initialName: name)
        let worker = ListingWorker()
        var staged: [UInt64] = []
        let journal = root.appendingPathComponent("Progress Journal", isDirectory: true)
        let result: FileActionResult = try await withCheckedThrowingContinuation { continuation in
            action.submit(name: name, keepBoth: false, recordUndo: true, journal: journal, on: worker,
                          onProgress: { progress in
                precondition(progress.totalBytes == UInt64(contents.count))
                staged.append(progress.bytesCopied)
            }) { continuation.resume(with: $0) }
        }
        precondition(staged.first == 0 && staged.last == UInt64(contents.count))
        precondition(staged.contains { (1..<UInt64(contents.count)).contains($0) })
        precondition(result.status == "copied")
        let installed = try Data(contentsOf: destination)
        precondition(installed == contents)
        print("Regular file copy reports staged bytes followed by its outcome")
    }

    @MainActor
    private static func checkMenuMove(in root: URL) async throws {
        let manager = FileManager.default
        let receiving = root.appendingPathComponent("Menu Move Destination", isDirectory: true)
        let file = root.appendingPathComponent("Menu file.txt")
        let alias = root.appendingPathComponent("Menu link.txt")
        let displaced = root.appendingPathComponent("Original Menu file.txt")
        let folder = root.appendingPathComponent("Menu folder", isDirectory: true)
        let nestedName = "inside.txt"
        try manager.createDirectory(at: receiving, withIntermediateDirectories: false)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("original".utf8).write(to: file)
        try Data("nested".utf8).write(to: folder.appendingPathComponent(nestedName))
        try manager.createSymbolicLink(at: alias, withDestinationURL: displaced)
        let selection = [file, folder, alias].map {
            FinderTransfer.File(path: path($0), name: Data($0.lastPathComponent.utf8))
        }
        let reviewed = try FinderTransfer.reviewMove(selection)
        try manager.moveItem(at: file, to: displaced)
        try Data("different item".utf8).write(to: file)

        let journal = root.appendingPathComponent("Menu Move Journal", isDirectory: true)
        let batch = FileActionBatch(journal: journal)
        await withCheckedContinuation { continuation in
            batch.start(FileTransfer(files: reviewed, destination: path(receiving), kind: .move).actions,
                        keepBoth: false, recordUndo: true) { continuation.resume() }
        }
        precondition(batch.messages.count == 3)
        precondition(batch.messages[0].contains("was replaced"))
        precondition(batch.messages.dropFirst().allSatisfy { $0.hasPrefix("Moved ") })
        let current = try Data(contentsOf: file)
        let original = try Data(contentsOf: displaced)
        precondition(current == Data("different item".utf8) && original == Data("original".utf8))
        precondition(!manager.fileExists(atPath: receiving.appendingPathComponent(file.lastPathComponent).path))
        let nested = receiving.appendingPathComponent(folder.lastPathComponent).appendingPathComponent(nestedName)
        let nestedContents = try Data(contentsOf: nested)
        precondition(nestedContents == Data("nested".utf8) && !manager.fileExists(atPath: folder.path))
        let target = try manager.destinationOfSymbolicLink(atPath: receiving.appendingPathComponent(alias.lastPathComponent).path)
        precondition(target == displaced.path && !manager.fileExists(atPath: alias.path))
        let history = try JSONDecoder().decode([ManualChange].self, from: await operation(["history"], journal: journal))
        precondition(history.count == 1 && history[0].status == "ready" && history[0].batch?.step == 1)
    }

    @MainActor
    private static func checkDropMove(in root: URL, source: URL, bytes: Data) async throws {
        let manager = FileManager.default
        let receiving = root.appendingPathComponent("Move Destinations", isDirectory: true)
        try manager.createDirectory(at: receiving, withIntermediateDirectories: false)
        let worker = ListingWorker()
        let journal = root.appendingPathComponent("Drop Journal", isDirectory: true)
        let requested = path(receiving)
        let destination = receiving.appendingPathComponent(source.lastPathComponent)
        guard case .files(let selected) = try FinderTransfer.prepare([source], openFolder: false, forMove: true),
              let item = selected.first, item.moveIdentity != nil,
              let move = FileTransfer(files: selected, destination: requested, kind: .move).actions.first else {
            preconditionFailure("A move drop should capture the original's identity")
        }
        precondition(move.sourceIdentity == item.moveIdentity)
        precondition(!manager.fileExists(atPath: destination.path))
        let beforeApproval = try Data(contentsOf: source)
        precondition(beforeApproval == bytes)
        let moved: FileActionResult = try await withCheckedThrowingContinuation { continuation in
            move.submit(name: item.name, keepBoth: false, recordUndo: true, journal: journal, on: worker) {
                continuation.resume(with: $0)
            }
        }
        precondition(moved.status == "moved" && !manager.fileExists(atPath: source.path))
        let afterApproval = try Data(contentsOf: destination)
        precondition(afterApproval == bytes)
        let history = try JSONDecoder().decode([ManualChange].self, from: await operation(["history"], journal: journal))
        precondition(history.count == 1 && history[0].status == "ready")
        _ = try await operation(["undo", history[0].id], journal: journal)
        let restored = try Data(contentsOf: source)
        precondition(restored == bytes && !manager.fileExists(atPath: destination.path))

        let aside = root.appendingPathComponent("original from drop.txt")
        try manager.moveItem(at: source, to: aside)
        try Data("replacement".utf8).write(to: source)
        do {
            let _: FileActionResult = try await withCheckedThrowingContinuation { continuation in
                move.submit(name: item.name, keepBoth: false, on: worker) { continuation.resume(with: $0) }
            }
            preconditionFailure("The move review must reject a changed source")
        } catch {
            precondition(error.localizedDescription.contains("missing or was replaced"))
        }
        let replacement = try Data(contentsOf: source)
        precondition(replacement == Data("replacement".utf8) && !manager.fileExists(atPath: destination.path))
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

    private static func copy(_ file: FinderTransfer.File, to destination: Data, keepBoth: Bool,
                             worker: ListingWorker) async throws -> FileActionResult {
        try await withCheckedThrowingContinuation { continuation in
            FileAction(kind: .copy, source: file.path, destinationFolder: destination, initialName: file.name)
                .submit(name: file.name, keepBoth: keepBoth, on: worker) { continuation.resume(with: $0) }
        }
    }

    @MainActor
    private static func checkReviewedCopy(in root: URL) async throws {
        let manager = FileManager.default
        let fixture = root.appendingPathComponent("Reviewed Copy", isDirectory: true)
        let receiving = fixture.appendingPathComponent("output", isDirectory: true)
        let source = fixture.appendingPathComponent("source #é")
        let journal = fixture.appendingPathComponent("history", isDirectory: true)
        let name = Data("reviewed copy".utf8)
        let worker = ListingWorker()
        try manager.createDirectory(at: receiving, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: source)

        func review() async throws -> FileAction {
            try await withCheckedThrowingContinuation { completion in
                FileAction.reviewCopy(source: path(source), destinationFolder: path(receiving),
                                      initialName: name, sourceHost: nil, journal: journal,
                                      on: worker) { completion.resume(with: $0) }
            }
        }

        func confirm(_ action: FileAction, recordUndo: Bool) async throws -> FileActionResult {
            try await withCheckedThrowingContinuation { completion in
                action.submit(name: name, keepBoth: true, recordUndo: recordUndo, journal: journal,
                              on: worker) { completion.resume(with: $0) }
            }
        }

        let staleSource = try await review()
        try manager.moveItem(at: source, to: fixture.appendingPathComponent("old source"))
        try Data("replacement".utf8).write(to: source)
        do {
            _ = try await confirm(staleSource, recordUndo: true)
            preconditionFailure("The original review authorized a different source")
        } catch {
            precondition(error.localizedDescription.contains("source file was replaced"), "\(error)")
        }

        let staleFolder = try await review()
        let oldReceiving = fixture.appendingPathComponent("old output", isDirectory: true)
        try manager.moveItem(at: receiving, to: oldReceiving)
        try manager.createDirectory(at: receiving, withIntermediateDirectories: false)
        do {
            _ = try await confirm(staleFolder, recordUndo: false)
            preconditionFailure("The original review authorized a different destination folder")
        } catch {
            precondition(error.localizedDescription.contains("destination folder was replaced"), "\(error)")
        }
        for directory in [receiving, oldReceiving] {
            let children = try manager.contentsOfDirectory(atPath: directory.path)
            precondition(children.isEmpty)
        }

        let current = try await review()
        let edited = Data("edited before confirmation".utf8)
        try edited.write(to: source)
        let result = try await confirm(current, recordUndo: true)
        let copied = try Data(contentsOf: receiving.appendingPathComponent("reviewed copy"))
        precondition(result.status == "copied" && copied == edited)
    }

    @MainActor
    private static func checkCopyCancellation(in root: URL, sources: [URL]) async throws {
        let manager = FileManager.default
        let receiving = root.appendingPathComponent("Cancelled Copy", isDirectory: true)
        try manager.createDirectory(at: receiving, withIntermediateDirectories: false)
        let journal = root.appendingPathComponent("Cancelled Copy Journal", isDirectory: true)
        guard case .files(let files) = try FinderTransfer.prepare(sources, openFolder: false) else {
            preconditionFailure("Expected to review a file batch")
        }
        let existing = receiving.appendingPathComponent(sources[0].lastPathComponent)
        let original = Data("keep existing".utf8)
        try original.write(to: existing)

        let batch = FileActionBatch(journal: journal)
        await withCheckedContinuation { continuation in
            batch.start(FileTransfer(files: files, destination: path(receiving)).actions,
                        keepBoth: true, recordUndo: true) { continuation.resume() }
            batch.stopAfterCurrent()
            batch.cancelBatch()
        }
        precondition(batch.phase == .finished)
        precondition(batch.messages == ["Cancelled \(FileAction.display(files[0].path))"])
        let names = try manager.contentsOfDirectory(atPath: receiving.path)
        let preserved = try Data(contentsOf: existing)
        precondition(names == [existing.lastPathComponent] && preserved == original)
        let history = try JSONDecoder().decode([ManualChange].self, from: await operation(["history"], journal: journal))
        precondition(history.isEmpty)
    }

    @MainActor
    private static func checkBatch(in root: URL, files: [FinderTransfer.File]) async throws {
        let manager = FileManager.default
        let cancelledDestination = root.appendingPathComponent("Stopped", isDirectory: true)
        try manager.createDirectory(at: cancelledDestination, withIntermediateDirectories: false)
        let stopped = FileActionBatch()
        await withCheckedContinuation { continuation in
            stopped.start(FileTransfer(files: files, destination: path(cancelledDestination)).actions, keepBoth: false,
                          recordUndo: false) { continuation.resume() }
            stopped.stopAfterCurrent()
        }
        precondition(stopped.phase == .finished && stopped.messages.count == 1)
        precondition(stopped.messages[0].hasPrefix("Copied "))
        let names = try manager.contentsOfDirectory(atPath: cancelledDestination.path)
        precondition(names == [String(decoding: files[0].name, as: UTF8.self)])
        let nestedFolder = cancelledDestination.appendingPathComponent(names[0], isDirectory: true)
        precondition(try! manager.contentsOfDirectory(atPath: nestedFolder.path).count == 3)

        let finishedDestination = root.appendingPathComponent("Finished", isDirectory: true)
        try manager.createDirectory(at: finishedDestination, withIntermediateDirectories: false)
        let missing = FinderTransfer.File(path: path(root.appendingPathComponent("missing")), name: Data("missing".utf8))
        let completed = FileActionBatch()
        await withCheckedContinuation { continuation in
            completed.start(FileTransfer(files: [missing] + files, destination: path(finishedDestination)).actions, keepBoth: false,
                            recordUndo: false) { continuation.resume() }
        }
        precondition(completed.phase == .finished && completed.messages.count == files.count + 1)
        precondition(completed.messages[0].contains("missing:"))
        precondition(completed.messages.dropFirst().allSatisfy { $0.hasPrefix("Copied ") })
    }

    @MainActor
    private static func checkCreateBatch(in root: URL) async throws {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("Batch Creation", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let existing = folder.appendingPathComponent("has a name.txt")
        try Data("original".utf8).write(to: existing)

        var draft = FileNameBatch(kind: .create, destination: path(folder))
        draft.rows[0].editedName = existing.lastPathComponent
        draft.rows[1].editedName = "../escape"
        precondition(draft.actions.isEmpty)
        draft.rows[1].editedName = existing.lastPathComponent
        precondition(draft.actions.isEmpty)
        draft.rows[1].editedName = " second %.txt "
        precondition(draft.validationError == nil && draft.actions.count == 2)

        let batch = FileActionBatch()
        await withCheckedContinuation { continuation in
            batch.start(draft.actions, keepBoth: false, recordUndo: false) { continuation.resume() }
        }
        precondition(batch.messages.count == 2 && batch.messages[0].hasPrefix("Skipped "))
        precondition(batch.messages[1].hasPrefix("Created "))
        let preserved = try Data(contentsOf: existing)
        let created = try Data(contentsOf: folder.appendingPathComponent(" second %.txt "))
        precondition(preserved == Data("original".utf8) && created.isEmpty)

        var folders = FileNameBatch(kind: .createFolder, destination: path(folder))
        folders.rows[0].editedName = "empty"
        folders.rows[1].editedName = "unprocessed"
        let journal = root.appendingPathComponent("Stopped Batch Journal", isDirectory: true)
        let stopped = FileActionBatch(journal: journal)
        await withCheckedContinuation { continuation in
            stopped.start(folders.actions, keepBoth: true, recordUndo: true) { continuation.resume() }
            stopped.stopAfterCurrent()
        }
        precondition(stopped.phase == .finished && stopped.messages.count == 1)
        let contents = try manager.contentsOfDirectory(atPath: folder.appendingPathComponent("empty").path)
        precondition(contents.isEmpty && !manager.fileExists(atPath: folder.appendingPathComponent("unprocessed").path))
        let history = try JSONDecoder().decode([ManualChange].self, from: await operation(["history"], journal: journal))
        precondition(history.count == 1 && history.first?.batch?.step == 0 && history.first?.status == "ready")
    }

    @MainActor
    private static func checkRenameBatch(in root: URL) async throws {
        let manager = FileManager.default
        let folder = root.appendingPathComponent("Batch Rename", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        let journal = root.appendingPathComponent("Test Journal", isDirectory: true)
        let missing = folder.appendingPathComponent("gone.txt")
        let replaced = folder.appendingPathComponent("replaced.txt")
        let source = folder.appendingPathComponent("source #%é.txt")
        let existing = folder.appendingPathComponent("draft.txt")
        let untouched = folder.appendingPathComponent("keep.txt")
        let renamed = folder.appendingPathComponent("draft (2).txt")
        let originalFolder = folder.appendingPathComponent("Source Folder", isDirectory: true)
        let renamedFolder = folder.appendingPathComponent("Renamed Folder", isDirectory: true)
        try Data("will disappear".utf8).write(to: missing)
        try Data("will move away".utf8).write(to: replaced)
        try Data("source contents".utf8).write(to: source)
        try Data("existing contents".utf8).write(to: existing)
        try Data("untouched contents".utf8).write(to: untouched)
        try manager.createDirectory(at: originalFolder, withIntermediateDirectories: false)
        try Data("folder contents".utf8).write(to: originalFolder.appendingPathComponent("inside.txt"))
        let files = [missing, replaced, source, untouched, originalFolder].map { file in
            let bytes = path(file)
            let separator = bytes.lastIndex(of: 47)!
            return FinderTransfer.File(path: bytes, name: Data(bytes.suffix(from: separator + 1)))
        }
        var draft = FileNameBatch(kind: .rename, destination: path(folder), files: files)
        precondition(draft.hasMovableSources && draft.actions.isEmpty)
        draft.rows[0].editedName = replaced.lastPathComponent
        draft.rows[1].editedName = missing.lastPathComponent
        precondition(draft.actions.isEmpty)
        draft.rows[1].editedName = "must not move.txt"
        if FinderTransfer.usesCaseInsensitiveNames(at: path(folder)) {
            draft.rows[0].editedName = replaced.lastPathComponent.uppercased()
            precondition(draft.actions.isEmpty)
        }
        draft.rows[0].editedName = "unavailable.txt"
        draft.rows[2].editedName = "draft.txt"
        draft.rows[4].editedName = renamedFolder.lastPathComponent
        precondition(draft.validationError == nil && draft.actions.count == 4)
        try manager.removeItem(at: missing)
        try manager.moveItem(at: replaced, to: folder.appendingPathComponent("moved aside.txt"))
        try Data("new path occupant".utf8).write(to: replaced)
        let batch = FileActionBatch(journal: journal)
        await withCheckedContinuation { continuation in
            batch.start(draft.actions, keepBoth: true, recordUndo: true) { continuation.resume() }
        }
        precondition(batch.phase == .finished && batch.messages.count == 4)
        precondition(batch.messages[0].contains("gone.txt") && batch.messages[1].contains("was replaced"))
        precondition(batch.messages[2].hasPrefix("Renamed "))
        precondition(batch.messages[3].hasPrefix("Renamed "))
        let replacement = try Data(contentsOf: replaced)
        precondition(replacement == Data("new path occupant".utf8))
        precondition(!manager.fileExists(atPath: folder.appendingPathComponent("must not move.txt").path))
        let renamedContents = try Data(contentsOf: renamed)
        let existingContents = try Data(contentsOf: existing)
        let untouchedContents = try Data(contentsOf: untouched)
        let renamedFolderContents = try Data(contentsOf: renamedFolder.appendingPathComponent("inside.txt"))
        precondition(renamedContents == Data("source contents".utf8) && !manager.fileExists(atPath: source.path))
        precondition(renamedFolderContents == Data("folder contents".utf8) && !manager.fileExists(atPath: originalFolder.path))
        precondition(existingContents == Data("existing contents".utf8) && untouchedContents == Data("untouched contents".utf8))

        let historyData = try await operation(["history"], journal: journal)
        let history = try JSONDecoder().decode([ManualChange].self, from: historyData)
        let groups = ManualChangeGroup.group(Array(history.reversed()))
        precondition(groups.count == 1)
        let completed = groups[0].undoable
        precondition(completed.compactMap { $0.batch?.step } == [3, 2])
        precondition(completed[0].source?.hasSuffix(originalFolder.lastPathComponent) == true)
        precondition(completed[1].source?.hasSuffix(source.lastPathComponent) == true)
        _ = try await operation(["undo", completed[0].id], journal: journal)
        let restoredFolder = try Data(contentsOf: originalFolder.appendingPathComponent("inside.txt"))
        precondition(restoredFolder == renamedFolderContents && !manager.fileExists(atPath: renamedFolder.path))

        let undo = ["undo", completed[1].id]
        try Data("new original".utf8).write(to: source)
        let blockedUndo = try? await operation(undo, journal: journal)
        let blockedSource = try Data(contentsOf: source)
        let blockedDestination = try Data(contentsOf: renamed)
        precondition(blockedUndo == nil && blockedSource == Data("new original".utf8) && blockedDestination == renamedContents)
        try manager.removeItem(at: source)
        let undoneData = try await operation(undo, journal: journal)
        let undone = try JSONDecoder().decode(FileActionResult.self, from: undoneData)
        let restored = try Data(contentsOf: source)
        precondition(undone.status == "undone" && restored == renamedContents && !manager.fileExists(atPath: renamed.path))
        let updatedHistory = try await operation(["history"], journal: journal)
        let updated = try JSONDecoder().decode([ManualChange].self, from: updatedHistory)
        let updatedGroup = ManualChangeGroup.group(updated)
        precondition(updatedGroup.count == 1 && updatedGroup[0].undoable.isEmpty)
        precondition(updatedGroup[0].items.allSatisfy { $0.status == "undone" })

        let rawName = Data([0x66, 0xff])
        let rawPath = path(folder) + Data([47]) + rawName
        let rawFile = FinderTransfer.File(path: rawPath, name: rawName)
        let rawRow = FileNameBatch.Row(file: rawFile)
        precondition(rawRow.name == rawName && !rawRow.hasChange)
        let rawResult = try JSONDecoder().decode(FileActionResult.self, from: JSONSerialization.data(withJSONObject: [
            "status": "moved", "path": "lossy", "pathBytes": Array(rawPath)
        ]))
        precondition(rawResult.displayPath == FileAction.display(rawPath))
    }

    private static func operation(_ arguments: [String], journal: URL) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try FileOperations.submit(worker: ListingWorker(), arguments: arguments.map { Data($0.utf8) },
                                          journal: journal) { continuation.resume(with: $0) }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
