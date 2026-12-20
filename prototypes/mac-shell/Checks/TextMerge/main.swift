import Foundation

let files = FileManager.default
let root = files.temporaryDirectory.appendingPathComponent("text-merge-check-\(UUID().uuidString)", isDirectory: true)
try files.createDirectory(at: root, withIntermediateDirectories: false)
defer { try? files.removeItem(at: root) }

let fixtures = [
    ("base.txt", "header\noriginal\nstable\nbase again\n"),
    ("left.txt", "header\nleft\nstable\nleft again\n"),
    ("right.txt", "header\nright\nstable\nright again\n"),
]
let inputs = try fixtures.map { name, text in
    let url = root.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    return url
}
let helper = Process()
let stdout = Pipe()
helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
helper.arguments = ["--three-way"] + inputs.map(\.path)
helper.standardOutput = stdout
try helper.run()
let response = stdout.fileHandleForReading.readDataToEndOfFile()
helper.waitUntilExit()
precondition(helper.terminationStatus == 0)
let report = try JSONDecoder().decode(TextMergeReport.self, from: response)
precondition(report.status == .compared)
var draft = TextMergeDraft(chunks: report.chunks!, inputs: inputs)
let conflicts = draft.chunks.indices.filter { draft.chunks[$0].conflict }
precondition(conflicts.count == 2)

let newFile = root.appendingPathComponent("merged.txt")
draft.resolve(conflicts[0], with: draft.chunks[conflicts[0]].left)
do {
    _ = try draft.save(to: newFile)
    preconditionFailure("Saving must require every conflict to be resolved")
} catch TextMergeDraft.SaveError.unresolved {}
precondition(!files.fileExists(atPath: newFile.path))
draft.resolve(conflicts[1], with: "custom resolution\n")
let expected = "header\nleft\nstable\ncustom resolution\n"
precondition(draft.preview == expected)

let cancelled = try draft.save(to: nil)
precondition(!cancelled && !files.fileExists(atPath: newFile.path))
let taken = root.appendingPathComponent("taken.txt")
let unrelated = Data("keep this existing file\n".utf8)
try unrelated.write(to: taken)
let dangling = root.appendingPathComponent("dangling.txt")
try files.createSymbolicLink(at: dangling, withDestinationURL: newFile)
for collision in [taken, dangling] + inputs {
    do {
        _ = try draft.save(to: collision)
        preconditionFailure("Saving must refuse every occupied destination")
    } catch TextMergeDraft.SaveError.exists {}
}
let stillUnrelated = try Data(contentsOf: taken)
precondition(stillUnrelated == unrelated)
precondition(!files.fileExists(atPath: newFile.path))
let linkTarget = try files.destinationOfSymbolicLink(atPath: dangling.path)
precondition(linkTarget == newFile.path)

let saved = try draft.save(to: newFile)
let savedContents = try Data(contentsOf: newFile)
precondition(saved && savedContents == Data(expected.utf8))
for (url, (_, text)) in zip(inputs, fixtures) {
    let contents = try Data(contentsOf: url)
    precondition(contents == Data(text.utf8))
}
let entries = try files.contentsOfDirectory(atPath: root.path)
precondition(entries.count == fixtures.count + 3, "Merge staging must be removed after success and failure")

let shared = root.appendingPathComponent("acl-inheritance", isDirectory: true)
try files.createDirectory(at: shared, withIntermediateDirectories: false)
let chmod = Process()
chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
chmod.arguments = ["+a", "everyone allow list,search,read,readattr,file_inherit,directory_inherit", shared.path]
try chmod.run()
chmod.waitUntilExit()
precondition(chmod.terminationStatus == 0)
do {
    _ = try draft.save(to: shared.appendingPathComponent("unsafe.txt"))
    preconditionFailure("Saving must refuse a staging directory with inherited access")
} catch TextMergeDraft.SaveError.privateStaging {}
let sharedEntries = try files.contentsOfDirectory(atPath: shared.path)
precondition(sharedEntries.isEmpty)
