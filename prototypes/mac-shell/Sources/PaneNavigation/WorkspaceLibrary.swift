import Foundation
import Darwin

public struct NamedWorkspace: Codable, Identifiable {
    public let name: String
    public let leftTabs: PaneTabs
    public let rightTabs: PaneTabs
    public let focus: PreviewPaneFocus.Pane

    private enum CodingKeys: String, CodingKey { case name, leftTabs = "left", rightTabs = "right", focus }

    public var left: PaneNavigation { leftTabs.navigation }
    public var right: PaneNavigation { rightTabs.navigation }
    public var id: String { name }
}

@MainActor
public struct WorkspaceLibrary {
    private let file: URL

    public init(file: URL) { self.file = file }

    public func list() throws -> [NamedWorkspace] {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return try JSONDecoder().decode([NamedWorkspace].self, from: data)
    }

    public func save(name: String, left: PaneNavigation, right: PaneNavigation, focus: PreviewPaneFocus.Pane) throws {
        try save(name: name, leftTabs: PaneTabs(navigation: left), rightTabs: PaneTabs(navigation: right), focus: focus)
    }

    public func save(name: String, leftTabs: PaneTabs, rightTabs: PaneTabs, focus: PreviewPaneFocus.Pane) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw NameError.empty }
        let workspace = try NamedWorkspace(name: name, leftTabs: leftTabs.anchoringRelativePaths(),
                                           rightTabs: rightTabs.anchoringRelativePaths(), focus: focus)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        let lock = file.appendingPathExtension("lock")
        let descriptor = open(lock.path, O_WRONLY | O_CREAT | O_EXLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }

        var workspaces = try list()
        guard !workspaces.contains(where: { $0.name == name }) else { throw NameError.duplicate }
        workspaces.append(workspace)
        let data = try JSONEncoder().encode(workspaces)
        try data.write(to: file, options: .atomic)
    }

    private enum NameError: LocalizedError {
        case empty, duplicate

        var errorDescription: String? {
            switch self {
            case .empty: return "Enter a workspace name."
            case .duplicate: return "A workspace already uses this name."
            }
        }
    }
}
