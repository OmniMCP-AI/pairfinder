import Darwin
import Foundation

public struct SMBShareAddress {
    public let url: URL
    public let host: String

    public init?(_ input: String) {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalidHostCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "/\\@;?#%"))
        guard var components = URLComponents(string: address),
              components.scheme?.lowercased() == "smb",
              let host = components.host, !host.isEmpty,
              host.rangeOfCharacter(from: invalidHostCharacters) == nil,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        if let port = components.port, !(1...65_535).contains(port) { return nil }

        // Accept a direct share, including a trailing slash and percent-encoded names.
        var path = components.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/"),
              let share = path.dropFirst().removingPercentEncoding,
              !share.isEmpty, share != ".", share != "..",
              share.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\"))) == nil
        else { return nil }

        components.scheme = "smb"
        components.percentEncodedPath = path
        guard let url = components.url else { return nil }
        self.url = url
        self.host = host
    }
}

public struct SMBPaneConnection {
    public let address: SMBShareAddress
    private let mountRoot: Data

    public init(address: SMBShareAddress, mountPath: String) {
        self.address = address
        self.mountRoot = Self.mountPathBytes(mountPath)
    }

    public func contains(_ path: Data) -> Bool {
        path == mountRoot || path.starts(with: mountRoot + Data([47]))
    }

    public func matchesMount(at path: String) -> Bool {
        Self.mountPathBytes(path) == mountRoot
    }

    private static func mountPathBytes(_ path: String) -> Data {
        var bytes = Data(path.utf8)
        while bytes.count > 1 && bytes.last == 47 { bytes.removeLast() }
        return bytes
    }
}

public enum SMBMountOutcome: Equatable {
    case mounted(String)
    case cancelled
    case permissionDenied
    case unreachable
    case browseVolumes
    case failed(Int32)

    public init(status: Int32, paths: [String]) {
        switch status {
        case 0:
            if paths.count == 1, let path = paths.first, path.hasPrefix("/"), path != "/" {
                self = .mounted(path)
            } else {
                self = .browseVolumes
            }
        case -128, ECANCELED: self = .cancelled
        case EACCES, EPERM, EAUTH, -5999: self = .permissionDenied
        case ECONNREFUSED, ECONNRESET, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ETIMEDOUT:
            self = .unreachable
        case EEXIST, EBUSY: self = .browseVolumes
        default: self = .failed(status)
        }
    }
}
