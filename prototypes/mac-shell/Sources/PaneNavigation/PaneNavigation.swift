public struct PaneNavigation {
    private var paths: [String]
    private var index = 0

    public init(path: String) { paths = [path] }
    public var path: String { paths[index] }
    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index + 1 < paths.count }

    public mutating func open(_ path: String) {
        guard path != self.path else { return }
        paths.removeSubrange((index + 1)..<paths.count)
        paths.append(path)
        index += 1
    }

    public mutating func back() { if canGoBack { index -= 1 } }
    public mutating func forward() { if canGoForward { index += 1 } }
}
