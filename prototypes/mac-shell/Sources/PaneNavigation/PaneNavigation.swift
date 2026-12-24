import Foundation
import Darwin

public struct PaneNavigation: Codable {
    private var paths: [Data]
    private var index = 0

    public init(path: String) { self.init(rawPath: Data(path.utf8)) }

    public init(rawPath: Data) { paths = [rawPath] }

    private enum CodingKeys: String, CodingKey { case paths, index }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paths = try container.decode([Data].self, forKey: .paths)
        index = try container.decode(Int.self, forKey: .index)
        guard paths.indices.contains(index) else {
            throw DecodingError.dataCorruptedError(forKey: .index, in: container,
                                                   debugDescription: "The current location is outside the navigation history.")
        }
    }

    public var rawPath: Data { paths[index] }
    public var path: String { String(data: rawPath, encoding: .utf8) ?? "[non-UTF-8 path: \(rawPath.map { String(format: "%02x", $0) }.joined())]" }
    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index + 1 < paths.count }

    func containsLocation(on volume: MountedVolumePath) -> Bool {
        paths.contains { volume.contains($0) }
    }

    public mutating func open(_ path: String) {
        open(rawPath: Data(path.utf8))
    }

    public mutating func open(rawPath: Data) {
        guard rawPath != self.rawPath else { return }
        paths.removeSubrange((index + 1)..<paths.count)
        paths.append(rawPath)
        index += 1
    }

    public mutating func back() { if canGoBack { index -= 1 } }
    public mutating func forward() { if canGoForward { index += 1 } }

    func anchoringRelativePaths() throws -> PaneNavigation {
        guard paths.contains(where: Self.isRelative) else { return self }
        guard let directory = getcwd(nil, 0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(directory) }
        var prefix = Data(bytes: directory, count: strlen(directory))
        if prefix.last != 47 { prefix.append(47) }
        var anchored = self
        for position in paths.indices where Self.isRelative(paths[position]) {
            anchored.paths[position] = prefix + paths[position]
        }
        return anchored
    }

    private static func isRelative(_ path: Data) -> Bool { !path.isEmpty && path.first != 47 }
}
