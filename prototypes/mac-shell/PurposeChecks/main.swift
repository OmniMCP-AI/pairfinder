import Foundation

let manager = FileManager.default
let fixture = manager.temporaryDirectory.appendingPathComponent("pairfinder-purpose-check-\(UUID().uuidString)")
try manager.createDirectory(at: fixture, withIntermediateDirectories: false)
defer { try? manager.removeItem(at: fixture) }
let managed = fixture.appendingPathComponent("managed")
try manager.createDirectory(at: managed, withIntermediateDirectories: false)
let inside = managed.appendingPathComponent("Library/PairFinder")
do {
    _ = try preparePurposeStorage(folder: managed, storage: inside)
    fatalError("storage within the selected tree was accepted")
} catch { }
precondition(!manager.fileExists(atPath: managed.appendingPathComponent("Library").path), "rejection created a directory inside the selected tree")
let alias = fixture.appendingPathComponent("alias")
try manager.createSymbolicLink(at: alias, withDestinationURL: managed)
do {
    _ = try preparePurposeStorage(folder: managed, storage: alias.appendingPathComponent("Library/PairFinder"))
    fatalError("storage through an alias into the selected tree was accepted")
} catch { }
precondition(!manager.fileExists(atPath: managed.appendingPathComponent("Library").path))
let outside = fixture.appendingPathComponent("managed-other/PairFinder")
let created = try preparePurposeStorage(folder: managed, storage: outside)
precondition(manager.fileExists(atPath: created.path), "safe external storage was not created")
print("Purpose storage checks passed")
