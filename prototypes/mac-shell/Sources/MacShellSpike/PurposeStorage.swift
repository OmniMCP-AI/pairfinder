import Foundation
import Darwin

func purposeStorageDirectory() throws -> URL {
    let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
    return base.appendingPathComponent("PairFinder", isDirectory: true)
}

func preparePurposeStorage(folder: URL, storage: URL, create: Bool = true) throws -> URL {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw NSError(domain: "Purpose", code: 1, userInfo: [NSLocalizedDescriptionKey: "The selected folder is unavailable."])
    }
    let root = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
    var existing = storage.standardizedFileURL
    var missing: [String] = []
    while !manager.fileExists(atPath: existing.path) {
        var info = stat()
        if lstat(existing.path, &info) == 0 {
            throw NSError(domain: "Purpose", code: 2, userInfo: [NSLocalizedDescriptionKey: "The storage path contains an unavailable link."])
        }
        guard errno == ENOENT, existing.path != "/" else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        missing.append(existing.lastPathComponent)
        existing.deleteLastPathComponent()
    }
    var resolved = existing.resolvingSymlinksInPath()
    for component in missing.reversed() { resolved.appendPathComponent(component, isDirectory: true) }
    let destination = resolved.standardizedFileURL.pathComponents
    guard !destination.starts(with: root) else {
        throw NSError(domain: "Purpose", code: 3, userInfo: [NSLocalizedDescriptionKey: "Purpose storage must be outside the selected folder."])
    }
    if create {
        try manager.createDirectory(at: resolved, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    return resolved
}
