import Darwin
import Foundation

public struct SMBShareAddress: Codable, Equatable {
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let address = Self(value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid SMB share address.")
        }
        self = address
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(url.absoluteString)
    }
}

public struct SavedSMBMount: Codable, Equatable {
    public let address: SMBShareAddress
    public let path: String
    public let fingerprint: Data?

    public var volume: MountedVolumePath { MountedVolumePath(path) }

    public init?(address: SMBShareAddress, path: String, fingerprint: Data?) {
        guard let comparable = MountedVolumePath.comparablePath(path), comparable.count > 1,
              !path.utf8.contains(0), fingerprint.map({ $0.count == 32 }) != false else { return nil }
        self.address = address
        self.path = path
        self.fingerprint = fingerprint
    }

    private enum CodingKeys: String, CodingKey { case address, path, fingerprint }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let address = try container.decode(SMBShareAddress.self, forKey: .address)
        let path = try container.decode(String.self, forKey: .path)
        let fingerprint = try container.decodeIfPresent(Data.self, forKey: .fingerprint)
        guard let mount = Self(address: address, path: path, fingerprint: fingerprint) else {
            throw DecodingError.dataCorruptedError(forKey: .path, in: container,
                                                   debugDescription: "Invalid saved SMB mount.")
        }
        self = mount
    }
}

public struct SMBPaneConnection {
    public let address: SMBShareAddress
    public let mount: MountedVolumePath

    public init(address: SMBShareAddress, mountPath: String) {
        self.address = address
        self.mount = MountedVolumePath(mountPath)
    }

    public func contains(_ path: Data) -> Bool {
        mount.contains(path)
    }

    public func matchesMount(at path: String) -> Bool {
        MountedVolumePath(path) == mount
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
