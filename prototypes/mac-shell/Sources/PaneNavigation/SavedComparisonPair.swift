import Foundation

public enum CopyDirection: String, Codable, CaseIterable, Sendable {
    case leftToRight = "left_to_right"
    case rightToLeft = "right_to_left"

    public var label: String { self == .leftToRight ? "Left to right" : "Right to left" }
}

public struct SavedComparisonPair: Identifiable, Codable, Equatable, Sendable {
    public static let storageKey = "savedComparisonPairs"

    public let id: UUID
    public let left: Data
    public let right: Data
    public let direction: CopyDirection
    public let recursive: Bool
    public let verifyContents: Bool
    public let tolerance: String
    public let exclusions: String
    public let scope: Data?

    public init(id: UUID, left: Data, right: Data, direction: CopyDirection, recursive: Bool,
                verifyContents: Bool, tolerance: String, exclusions: String, scope: Data?) {
        self.id = id
        self.left = left
        self.right = right
        self.direction = direction
        self.recursive = recursive
        self.verifyContents = verifyContents
        self.tolerance = tolerance
        self.exclusions = exclusions
        self.scope = scope
    }

    public var recheckArguments: [Data]? {
        guard let scope, let locations = try? JSONDecoder().decode(Scope.self, from: scope),
              Data(locations.left.path) == left, Data(locations.right.path) == right,
              locations.direction == direction,
              let seconds = UInt64(tolerance) else { return nil }
        return [Data("--recheck-pair".utf8), scope]
            + Self.comparisonOptions(seconds: seconds, recursive: recursive,
                                     verifyContents: verifyContents, exclusions: exclusions)
    }

    public static func comparisonOptions(seconds: UInt64, recursive: Bool,
                                         verifyContents: Bool, exclusions: String) -> [Data] {
        var arguments = [Data("--tolerance-seconds".utf8), Data(String(seconds).utf8)]
        if recursive { arguments.append(Data("--recursive".utf8)) }
        if verifyContents { arguments.append(Data("--verify-contents".utf8)) }
        for path in exclusions.split(separator: "\n") {
            arguments += [Data("--exclude".utf8), Data(path.utf8)]
        }
        return arguments
    }

    public static func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8 path: \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    private struct Scope: Decodable {
        struct Location: Decodable {
            let path: [UInt8]
        }
        let left: Location
        let right: Location
        let direction: CopyDirection
    }
}
