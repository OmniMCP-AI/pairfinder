import AppKit
import UniformTypeIdentifiers

enum FinderTransfer {
    struct File: Sendable {
        let path: Data
        let name: Data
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

    enum Rejection: LocalizedError {
        case invalidURL, unsupportedItem

        var errorDescription: String? {
            switch self {
            case .invalidURL: "Transfer requires local file URLs."
            case .unsupportedItem: "Each item must be an accessible regular file or folder."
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

    static func dragProvider(for url: URL) -> NSItemProvider {
        NSItemProvider(object: url as NSURL)
    }

    static func readDrop(_ providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
        let group = DispatchGroup()
        let delivery = DispatchQueue(label: "pairfinder.drop")
        var urls = [URL?](repeating: nil, count: providers.count)
        for (index, provider) in providers.enumerated() {
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let url = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap { URL(string: $0) }
                delivery.async {
                    urls[index] = url
                    group.leave()
                }
            }
        }
        group.notify(queue: delivery) {
            let received = urls.compactMap { $0 }
            DispatchQueue.main.async {
                completion(received.count == providers.count ? received : [])
            }
        }
    }

    static func prepare(_ urls: [URL], openFolder: Bool) throws -> Input {
        guard !urls.isEmpty else { throw Rejection.invalidURL }
        var files: [File] = []
        var seen = Set<Data>()
        for url in urls {
            guard let path = path(for: url) else { throw Rejection.invalidURL }
            guard seen.insert(path).inserted else { continue }
            switch try fileInfo(at: path).st_mode & S_IFMT {
            case S_IFDIR where openFolder && urls.count == 1:
                return .folder(path)
            case S_IFREG, S_IFDIR:
                guard let separator = path.lastIndex(of: 47), separator != path.index(before: path.endIndex)
                else { throw Rejection.unsupportedItem }
                files.append(File(path: path, name: Data(path[path.index(after: separator)...])))
            default:
                throw Rejection.unsupportedItem
            }
        }
        return .files(files)
    }

    static func movableIdentity(at path: Data) -> FileIdentity? {
        guard let info = try? fileInfo(at: path) else { return nil }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return nil }
        return FileIdentity(kind: kind, device: info.st_dev, inode: info.st_ino,
                            birthSeconds: info.st_birthtimespec.tv_sec,
                            birthNanoseconds: info.st_birthtimespec.tv_nsec)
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
