import Darwin
import Foundation

public enum FinderTagColor: Int, CaseIterable, Codable, Sendable {
    case none = 0, gray, green, purple, blue, yellow, red, orange
}

public struct FinderTag: Equatable, Sendable {
    public let name: String
    public let color: FinderTagColor?

    public init(name: String, color: FinderTagColor?) {
        self.name = name
        self.color = color
    }
}

public enum FinderTags {
    public enum Edit: Sendable {
        case add(FinderTagColor)
        case remove
        case recolor(FinderTagColor)
    }

    public struct Inspection: Sendable {
        public let tags: [FinderTag]
        fileprivate let file: URL
        fileprivate let identity: Identity
    }

    public struct Change: Sendable {
        public let file: URL
        fileprivate let identity: Identity
        fileprivate let name: String
        fileprivate let index: Int
        fileprivate let before: String?
        fileprivate let after: String?
    }

    fileprivate struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private static let attribute = "com.apple.metadata:_kMDItemUserTags"
    private static let edits = NSLock()

    public static func read(from file: URL) throws -> [FinderTag] {
        try withFile(file) { fd, _ in
            try read(fromDescriptor: fd)
        }
    }

    public static func inspect(_ file: URL) throws -> Inspection {
        try inspect(file, matching: nil)
    }

    public static func refresh(_ inspection: Inspection) throws -> Inspection {
        try inspect(inspection.file, matching: inspection.identity)
    }

    private static func inspect(_ file: URL, matching identity: Identity?) throws -> Inspection {
        try withFile(file, matching: identity) { fd, identity in
            Inspection(tags: try read(fromDescriptor: fd), file: file, identity: identity)
        }
    }

    static func read(fromDescriptor fd: Int32) throws -> [FinderTag] {
        try records(readAttribute(fd)).map(tag(from:))
    }

    /// Returns only the change to the requested tag, for merge-aware undo.
    public static func edit(_ operation: Edit, name: String, on file: URL) throws -> Change? {
        try edit(operation, name: name, on: file, matching: nil)
    }

    public static func edit(_ operation: Edit, name: String, on inspection: Inspection) throws -> Change? {
        try edit(operation, name: name, on: inspection.file, matching: inspection.identity)
    }

    private static func edit(_ operation: Edit, name: String, on file: URL, matching expected: Identity?) throws -> Change? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.rangeOfCharacter(from: .newlines) == nil,
              !name.utf8.contains(0) else { throw Failure.invalidName }
        return try edits.withLock {
            try withFile(file, matching: expected) { fd, identity in
                let original = try readAttribute(fd)
                var values = try records(original)
                let index = try index(of: name, in: values)
                let before = index.map { values[$0] }
                let after: String?
                switch operation {
                case .add(let color):
                    guard before == nil else { return nil }
                    after = "\(name)\n\(color.rawValue)"
                case .remove:
                    guard before != nil else { return nil }
                    after = nil
                case .recolor(let color):
                    guard let before else { return nil }
                    let tag = tag(from: before)
                    guard tag.color != color else { return nil }
                    after = "\(tag.name)\n\(color.rawValue)"
                }
                let position = index ?? values.endIndex
                replace(index, with: after, at: position, in: &values)
                try write(values, replacing: original, to: fd)
                return Change(file: file, identity: identity, name: name, index: position, before: before, after: after)
            }
        }
    }

    /// Restores the edited tag against current metadata. Returns false if already restored.
    @discardableResult
    public static func undo(_ change: Change) throws -> Bool {
        try edits.withLock {
            try withFile(change.file, matching: change.identity) { fd, _ in
                let original = try readAttribute(fd)
                var values = try records(original)
                let index = try index(of: change.name, in: values)
                let current = index.map { values[$0] }
                if current == change.before { return false }
                guard current == change.after else { throw Failure.tagChanged }
                replace(index, with: change.before, at: change.index, in: &values)
                try write(values, replacing: original, to: fd)
                return true
            }
        }
    }

    private static func withFile<T>(_ file: URL, matching expected: Identity? = nil,
                                    _ action: (Int32, Identity) throws -> T) throws -> T {
        guard file.isFileURL, [nil, "", "localhost"].contains(file.host) else {
            throw Failure.unsupportedItem
        }
        let fd = file.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw Failure.system(errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.system(errno) }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { throw Failure.unsupportedItem }
        let identity = Identity(info)
        if let expected, expected != identity { throw Failure.itemReplaced }
        return try action(fd, identity)
    }

    private static func readAttribute(_ fd: Int32) throws -> Data? {
        let size = fgetxattr(fd, attribute, nil, 0, 0, 0)
        if size < 0 {
            let code = errno
            if code == ENOATTR { return nil }
            throw Failure.system(code)
        }
        guard size <= 1_048_576 else { throw Failure.invalidMetadata }
        var data = Data(count: max(1, size))
        let count = data.withUnsafeMutableBytes { buffer in
            fgetxattr(fd, attribute, buffer.baseAddress, buffer.count, 0, 0)
        }
        if count < 0 {
            let code = errno
            if code == ENOATTR || code == ERANGE { throw Failure.metadataChanged }
            throw Failure.system(code)
        }
        data.count = count
        return data
    }

    private static func records(_ data: Data?) throws -> [String] {
        guard let data else { return [] }
        guard let records = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        else { throw Failure.invalidMetadata }
        return records
    }

    private static func tag(from value: String) -> FinderTag {
        guard let separator = value.lastIndex(of: "\n") else { return FinderTag(name: value, color: FinderTagColor.none) }
        let suffix = value[value.index(after: separator)...]
        guard let color = Int(suffix) else { return FinderTag(name: value, color: nil) }
        return FinderTag(name: String(value[..<separator]), color: FinderTagColor(rawValue: color))
    }

    private static func index(of name: String, in values: [String]) throws -> Int? {
        var found: Int?
        for index in values.indices where tag(from: values[index]).name.caseInsensitiveCompare(name) == .orderedSame {
            guard found == nil else { throw Failure.duplicateTag }
            found = index
        }
        return found
    }

    private static func replace(_ index: Int?, with value: String?, at position: Int, in values: inout [String]) {
        if let index { values.remove(at: index) }
        if let value { values.insert(value, at: min(index ?? position, values.endIndex)) }
    }

    private static func write(_ values: [String], replacing original: Data?, to fd: Int32) throws {
        let encoded = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        guard encoded.count <= 1_048_576 else { throw Failure.invalidMetadata }
        // macOS has no compare-and-swap for existing xattrs. Recheck just before writing.
        guard try readAttribute(fd) == original else { throw Failure.metadataChanged }
        let status: Int32
        if values.isEmpty {
            status = fremovexattr(fd, attribute, 0)
        } else {
            status = encoded.withUnsafeBytes { buffer in
                fsetxattr(fd, attribute, buffer.baseAddress, buffer.count, 0, original == nil ? XATTR_CREATE : XATTR_REPLACE)
            }
        }
        guard status == 0 else {
            let code = errno
            if code == EEXIST || code == ENOATTR { throw Failure.metadataChanged }
            throw Failure.system(code)
        }
    }

    private enum Failure: LocalizedError {
        case invalidName, invalidMetadata, duplicateTag, unsupportedItem, itemReplaced
        case metadataChanged, tagChanged
        case system(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidName: return "Enter a nonempty tag name on one line."
            case .invalidMetadata: return "Finder tag data is unreadable or too large."
            case .duplicateTag: return "More than one Finder tag matches this name."
            case .unsupportedItem: return "Finder tag editing supports regular files and folders."
            case .itemReplaced: return "A different item now occupies this path."
            case .metadataChanged: return "Finder tags changed during the operation. Refresh and try again."
            case .tagChanged: return "This tag was edited again. The later change was kept."
            case .system(let code):
                switch code {
                case ENOTSUP, EOPNOTSUPP: return "This volume does not support Finder tag metadata."
                case EACCES, EPERM: return "Permission to access Finder tag metadata was denied."
                case EROFS: return "This volume is read-only."
                case ELOOP: return "Finder tag editing does not follow symbolic links."
                case ENOENT, ESTALE: return "This item is no longer available."
                default: return "Finder tag metadata is unavailable. \(String(cString: strerror(code)))"
                }
            }
        }
    }
}
