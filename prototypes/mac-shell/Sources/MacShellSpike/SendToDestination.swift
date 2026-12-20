import Foundation

enum SendToDestination: Codable, Hashable, Identifiable {
    struct SSH: Codable, Hashable {
        let alias: String
        let account: String
        let directory: String

        var login: String { "\(account)@\(alias)" }
    }

    struct Drive: Codable, Hashable {
        let remote: String
        let folder: String
        let folderID: String
    }

    case local(path: Data, name: String)
    case ssh(SSH)
    case drive(Drive)

    var id: Self { self }

    init(local url: URL) throws {
        let path = try DesktopFolderRequest.folderPath(url)
        let name = url.lastPathComponent
        self = .local(path: path, name: name.isEmpty ? "/" : name)
    }

    init(alias: String, account: String, directory: String) throws {
        guard Self.validSSHName(alias), Self.validSSHName(account),
              Self.validSSHDirectory(directory.utf8) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        self = .ssh(SSH(alias: alias, account: account, directory: directory))
    }

    var name: String {
        switch self {
        case .local(_, let name): return name
        case .ssh(let target): return "\(target.login) · \(target.directory)"
        case .drive(let target): return "Google Drive · \(target.remote):\(target.folder)"
        }
    }

    static func validSSHDirectory(_ bytes: some Collection<UInt8>) -> Bool {
        bytes.count <= 4096 && bytes.first == 47 && !bytes.contains(0)
    }

    static func validSSHName(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && bytes.count <= 255 && bytes.first != 45
            && bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }
}
