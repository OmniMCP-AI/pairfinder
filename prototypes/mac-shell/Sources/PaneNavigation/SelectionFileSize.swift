import Darwin
import Foundation

public enum SelectionFileSize {
    public struct Sample: Hashable, Sendable {
        public let name: String
        public let path: Data

        public init(name: String, path: Data) {
            self.name = name
            self.path = path
        }
    }

    public enum Result: Equatable, Sendable {
        case size(UInt64)
        case directory
        case unsupported
        case unavailable
    }

    public struct Entry: Sendable {
        public let name: String
        public let result: Result
    }

    public struct Report: Sendable {
        public let entries: [Entry]
        public let total: UInt64?
        public let measuredCount: Int
        public let directoryCount: Int
        public let unsupportedCount: Int
        public let unavailableCount: Int
    }

    public static func inspect(_ samples: [Sample]) throws -> Report {
        var total: UInt64? = 0
        var measured = 0, directories = 0, unsupported = 0, unavailable = 0
        let entries = try samples.map { sample in
            try Task.checkCancellation()
            let result = size(at: sample.path)
            switch result {
            case .size(let bytes):
                measured += 1
                total = total.flatMap { runningTotal in
                    let sum = runningTotal.addingReportingOverflow(bytes)
                    return sum.overflow ? nil : sum.partialValue
                }
            case .directory: directories += 1
            case .unsupported: unsupported += 1
            case .unavailable: unavailable += 1
            }
            return Entry(name: sample.name, result: result)
        }
        try Task.checkCancellation()
        return Report(entries: entries, total: measured > 0 ? total : nil, measuredCount: measured,
                      directoryCount: directories, unsupportedCount: unsupported, unavailableCount: unavailable)
    }

    private static func size(at path: Data) -> Result {
        guard path.first == 47, !path.contains(0) else { return .unavailable }
        let bytes = path.map(CChar.init(bitPattern:)) + [0]
        var info = stat()
        guard lstat(bytes, &info) == 0 else { return .unavailable }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return UInt64(exactly: info.st_size).map(Result.size) ?? .unavailable
        default: return .unsupported
        }
    }
}
