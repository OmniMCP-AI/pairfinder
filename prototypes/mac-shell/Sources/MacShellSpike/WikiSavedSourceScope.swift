import Darwin
import Foundation

struct WikiRefreshTarget: Equatable {
    let vault: URL
    let note: URL

    var scopeArguments: [Data] {
        resolvedVaultArguments(command: "refresh-scope")
    }

    func resolvedVaultArguments(command: String) -> [Data] {
        arguments(command: command) + [Data("--resolved-vault".utf8)]
    }

    func arguments(command: String) -> [Data] {
        [Data(command.utf8), wikiFilePath(vault), Data(note.lastPathComponent.utf8)]
    }
}

struct WikiSavedSourceScope {
    let target: WikiRefreshTarget
    let report: String
    private let fingerprint: String

    init?(target: WikiRefreshTarget, data: Data) {
        let label = "Source scope: "
        guard let report = String(data: data, encoding: .utf8),
              report.hasPrefix("Recorded source paths\n- "),
              let lastLine = report.split(separator: "\n").last,
              lastLine.hasPrefix(label) else { return nil }
        let fingerprint = lastLine.dropFirst(label.count)
        guard fingerprint.utf8.count == 64, fingerprint.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { return nil }
        self.target = target
        self.report = report
        self.fingerprint = String(fingerprint)
    }

    func previewArguments(topic: String) -> [Data] {
        target.resolvedVaultArguments(command: "refresh-saved") + [Data(fingerprint.utf8), Data(topic.utf8)]
    }
}

func resolvedWikiVault(_ url: URL) -> URL? {
    url.withUnsafeFileSystemRepresentation { bytes in
        guard let bytes, let path = realpath(bytes, nil) else { return nil }
        defer { free(path) }
        return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
    }
}

func wikiFilePath(_ url: URL) -> Data {
    url.withUnsafeFileSystemRepresentation { bytes in
        guard let bytes else { return Data(url.path.utf8) }
        return Data(bytes: bytes, count: strlen(bytes))
    }
}
