import Foundation

public struct PaneNavigation {
    private var paths: [Data]
    private var index = 0

    public init(path: String) { paths = [Data(path.utf8)] }
    public var rawPath: Data { paths[index] }
    public var path: String { String(data: rawPath, encoding: .utf8) ?? "[non-UTF-8 path: \(rawPath.map { String(format: "%02x", $0) }.joined())]" }
    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index + 1 < paths.count }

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
}
