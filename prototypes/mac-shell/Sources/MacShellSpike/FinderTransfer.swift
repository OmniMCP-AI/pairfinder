import AppKit

enum FinderTransfer {
    struct File: Sendable {
        let path: Data
        let name: Data
        var moveIdentity: FileIdentity?
    }

    struct FileIdentity: Equatable, Sendable {
        let kind: mode_t
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int
    }

    enum Input: Sendable {
        case folder(Data)
        case files([File])
    }

    enum DropMode: Equatable, Sendable {
        case openSingleFolder, copy, move

        func operation(offered: NSDragOperation) -> NSDragOperation {
            guard self == .move else { return .copy }
            return offered.contains(.move) ? .move : .generic
        }
    }

    enum Rejection: LocalizedError {
        case invalidURL, unsupportedItem, unavailableMove

        var errorDescription: String? {
            switch self {
            case .invalidURL: "Transfer requires local file URLs."
            case .unsupportedItem: "Each item must be an accessible regular file or folder."
            case .unavailableMove: "A move or rename requires an accessible file, folder, or symbolic link."
            }
        }
    }

    static func write(_ urls: [URL], to pasteboard: NSPasteboard) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy({ path(for: $0) != nil }) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(urls.map { $0 as NSURL })
    }

    static func read(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return urls as? [URL] ?? []
    }

    static func readDrop(from pasteboard: NSPasteboard) -> [URL] {
        guard let items = pasteboard.pasteboardItems, items.allSatisfy({ $0.types.contains(.fileURL) }) else { return [] }
        let urls = read(from: pasteboard)
        return urls.count == items.count ? urls : []
    }

    static func dropMode(modifiers: NSEvent.ModifierFlags, operations: NSDragOperation,
                         sourceIsPane: Bool) -> DropMode? {
        let command = modifiers.contains(.command)
        let option = modifiers.contains(.option)
        if command {
            let offersMove = !operations.intersection([.move, .generic]).isEmpty
            return !option && sourceIsPane && offersMove ? .move : nil
        }
        guard operations.contains(.copy) else { return nil }
        return option ? .copy : .openSingleFolder
    }

    static func prepare(_ urls: [URL], openFolder: Bool, forMove: Bool = false) throws -> Input {
        guard !urls.isEmpty else { throw Rejection.invalidURL }
        var files: [File] = []
        var seen = Set<Data>()
        for url in urls {
            guard let path = path(for: url) else { throw Rejection.invalidURL }
            guard seen.insert(path).inserted else { continue }
            let info = try fileInfo(at: path)
            switch info.st_mode & S_IFMT {
            case S_IFDIR where openFolder && urls.count == 1:
                return .folder(path)
            case S_IFREG, S_IFDIR:
                guard let separator = path.lastIndex(of: 47), separator != path.index(before: path.endIndex)
                else { throw Rejection.unsupportedItem }
                files.append(File(path: path, name: Data(path[path.index(after: separator)...]),
                                  moveIdentity: forMove ? identity(of: info) : nil))
            default:
                throw Rejection.unsupportedItem
            }
        }
        return .files(files)
    }

    static func reviewMove(_ files: [File]) throws -> [File] {
        try files.map { file in
            guard let identity = movableIdentity(at: file.path, includingSymbolicLinks: true) else {
                throw Rejection.unavailableMove
            }
            return File(path: file.path, name: file.name, moveIdentity: identity)
        }
    }

    static func movableIdentity(at path: Data, includingSymbolicLinks: Bool = false) -> FileIdentity? {
        guard let info = try? fileInfo(at: path) else { return nil }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR || (includingSymbolicLinks && kind == S_IFLNK) else {
            return nil
        }
        return identity(of: info)
    }

    private static func identity(of info: stat) -> FileIdentity {
        FileIdentity(kind: info.st_mode & S_IFMT, device: info.st_dev, inode: info.st_ino,
                     birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec)
    }

    static func usesCaseInsensitiveNames(at path: Data) -> Bool {
        pathconf(path.map(CChar.init(bitPattern:)) + [0], _PC_CASE_SENSITIVE) == 0
    }

    private static func fileInfo(at path: Data) throws -> stat {
        let bytes = path.map(CChar.init(bitPattern:)) + [0]
        var info = stat()
        guard lstat(bytes, &info) == 0 else { throw Rejection.unsupportedItem }
        return info
    }

    static func path(for url: URL) -> Data? {
        guard url.isFileURL, url.host.map({ $0.isEmpty || $0.lowercased() == "localhost" }) ?? true,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              !url.absoluteString.contains("%00") else { return nil }
        return url.withUnsafeFileSystemRepresentation { bytes in
            guard let bytes, bytes.pointee == 47 else { return nil }
            var path = Data(bytes: bytes, count: strlen(bytes))
            while path.count > 1, path.last == 47 { path.removeLast() }
            return path
        }
    }
}
