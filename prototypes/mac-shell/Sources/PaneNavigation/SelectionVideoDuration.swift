import Foundation

public enum SelectionVideoDuration {
    public static let limit = 20

    public struct Sample: Hashable, Sendable {
        public let name: String
        public let file: URL?

        public init(name: String, file: URL?) {
            self.name = name
            self.file = file
        }
    }

    public enum Result: Equatable, Sendable {
        case duration(Double)
        case unsupported
        case unavailable(String)
    }

    public struct Entry: Sendable {
        public let name: String
        public let result: Result

        public var duration: Double? {
            if case .duration(let seconds) = result { return seconds }
            return nil
        }
    }

    public struct Report: Sendable {
        public let tool: LocalVideoInspector.Selection
        public let entries: [Entry]

        public var total: Double? {
            let durations = entries.compactMap(\.duration)
            return durations.isEmpty ? nil : durations.reduce(0, +)
        }
        public var measuredCount: Int { entries.compactMap(\.duration).count }
        public var unsupportedCount: Int { entries.filter { $0.result == .unsupported }.count }
        public var unavailableCount: Int { entries.count - measuredCount - unsupportedCount }
    }

    public static func inspect(
        _ samples: [Sample], preferred: LocalVideoInspector.Tool?, unixOnly: Bool, offlineOnly: Bool = true,
        with inspector: LocalVideoInspector = LocalVideoInspector()
    ) throws -> Report {
        try Task.checkCancellation()
        let selection = inspector.resolve(preferred: preferred, unixOnly: unixOnly, offlineOnly: offlineOnly)
        let entries = try samples.prefix(limit).map { sample -> Entry in
            try Task.checkCancellation()
            guard let file = sample.file, LocalVideoInspector.supports(file: file) else {
                return Entry(name: sample.name, result: .unsupported)
            }
            guard let command = selection.command else {
                return Entry(name: sample.name, result: .unavailable(selection.explanation))
            }
            do {
                return Entry(name: sample.name, result: .duration(try inspector.inspect(file, using: command).duration))
            } catch is CancellationError {
                throw CancellationError()
            } catch LocalVideoInspector.Failure.invalidInput {
                return Entry(name: sample.name, result: .unsupported)
            } catch {
                return Entry(name: sample.name, result: .unavailable(error.localizedDescription))
            }
        }
        try Task.checkCancellation()
        return Report(tool: selection, entries: entries)
    }
}
