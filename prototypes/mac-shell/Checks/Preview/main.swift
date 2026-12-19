import Foundation
import PaneNavigation

let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-preview-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: directory) }
let file = directory.appendingPathComponent("hello.txt")
try Data("hello".utf8).write(to: file)
let details = try PreviewDetails.inspect(rawPath: Data(file.path.utf8))
precondition(details.name == "hello.txt" && details.size == 5 && !details.isDirectory)
do {
    _ = try PreviewDetails.inspect(rawPath: Data(directory.appendingPathComponent("missing").path.utf8))
    fatalError("Missing files must report an error")
} catch {}
print("Preview checks passed")
