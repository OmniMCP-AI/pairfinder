import Foundation
import PaneNavigation
import XCTest

final class SelectionFileSizeTests: XCTestCase {
    func testMixedSelectionTotalsRegularFilesAndExplainsExclusions() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("PairFinderSelectionSize-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder")
        let document = root.appendingPathComponent("notes.txt")
        let empty = root.appendingPathComponent("empty")
        let link = root.appendingPathComponent("link")
        let missing = root.appendingPathComponent("gone")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(repeating: 0x61, count: 50).write(to: folder.appendingPathComponent("nested.txt"))
        try Data("hello".utf8).write(to: document)
        try Data().write(to: empty)
        try files.createSymbolicLink(at: link, withDestinationURL: document)

        let samples = [document, empty, folder, link, missing].map {
            SelectionFileSize.Sample(name: $0.lastPathComponent, path: Data($0.path.utf8))
        }
        let report = try SelectionFileSize.inspect(samples)
        XCTAssertEqual(report.total, 5)
        XCTAssertEqual(report.measuredCount, 2)
        XCTAssertEqual(report.directoryCount, 1)
        XCTAssertEqual(report.unsupportedCount, 1)
        XCTAssertEqual(report.unavailableCount, 1)
        XCTAssertEqual(report.entries.map(\.name), ["notes.txt", "empty", "folder", "link", "gone"])
        XCTAssertEqual(report.entries.map(\.result), [.size(5), .size(0), .directory, .unsupported, .unavailable])
        XCTAssertEqual(try SelectionFileSize.inspect([samples[1]]).total, 0)
        XCTAssertNil(try SelectionFileSize.inspect(Array(samples.suffix(3))).total)
    }
}
