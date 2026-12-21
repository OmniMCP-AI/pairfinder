import Foundation
import XCTest
@testable import PaneNavigation

final class TagCollectionTests: XCTestCase {
    func testSavedCollectionRefreshesOriginalsAcrossSelectedFolders() throws {
        let root = try fixture()
        let north = try folder("North", in: root)
        let south = try folder("South", in: root)
        let nested = try folder("Nested", in: south)
        let first = try file("Report One.txt", in: north, color: .red)
        let second = try file("report two.txt", in: nested, color: .red)
        let otherColor = try file("Report green.txt", in: south, color: .green)
        _ = try FinderTags.edit(.add(.red), name: "Other", on: otherColor)
        let otherName = try file("Draft.txt", in: north, color: .red)
        let outside = try folder("Outside", in: root)
        _ = try file("Report private.txt", in: outside, color: .red)
        let link = north.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertThrowsError(try TagCollectionSource.approve(link))

        let fileURL = root.appendingPathComponent("settings/collections.json")
        let library = TagCollectionLibrary(file: fileURL)
        try library.save(name: "Red reports", tag: "review", color: .red, filenameContains: "REPORT",
                         sources: [TagCollectionSource.approve(north), TagCollectionSource.approve(south)])

        let saved = try XCTUnwrap(TagCollectionLibrary(file: fileURL).list().first)
        XCTAssertEqual(saved.name, "Red reports")
        let initial = try TagCollections.scan(saved.id, in: library)
        XCTAssertEqual(initial.map(\.state), [.complete, .complete])
        XCTAssertEqual(Set(initial.flatMap(\.files).map(\.lastPathComponent)), ["Report One.txt", "report two.txt"])

        _ = try FinderTags.edit(.recolor(.blue), name: "Review", on: first)
        let updated = try TagCollections.scan(saved.id, in: library)
        XCTAssertEqual(updated.map(\.state), [.complete, .complete])
        XCTAssertTrue(updated[0].files.isEmpty)
        XCTAssertEqual(updated[1].files.map(\.lastPathComponent), ["report two.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try Data(contentsOf: second), Data("original".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: north.path)),
                       [first.lastPathComponent, otherName.lastPathComponent, "Link"])
    }

    func testRevokedAndUnavailableFoldersPreserveRulesWithoutResults() throws {
        let root = try fixture()
        let first = try folder("First", in: root)
        let parent = try folder("Parent", in: root)
        let second = try folder("Second", in: parent)
        _ = try file("First report.txt", in: first, color: .red)
        _ = try file("Second report.txt", in: second, color: .green)
        let library = TagCollectionLibrary(file: root.appendingPathComponent("collections.json"))
        let rule = try library.save(name: "Reports", tag: "Review", color: nil, filenameContains: "report",
                                    sources: [TagCollectionSource.approve(first), TagCollectionSource.approve(second)])
        XCTAssertEqual(try TagCollections.scan(rule.id, in: library).flatMap(\.files).count, 2)
        XCTAssertTrue(rule.sources.allSatisfy { $0.isAvailable() })

        try library.revokeAccess(in: rule.id, to: rule.sources[0].path)
        let moved = root.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: moved)
        let refreshed = try TagCollections.scan(rule.id, in: library)
        XCTAssertEqual(refreshed.map(\.state), [.revoked, .unavailable])
        XCTAssertTrue(refreshed.flatMap(\.files).isEmpty)
        XCTAssertEqual(try library.list().first?.sources.map { $0.isAvailable() }, [false, false])

        try FileManager.default.removeItem(at: parent)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let replacement = try folder("Second", in: parent)
        _ = try file("Replacement report.txt", in: replacement, color: .red)
        let afterReplacement = try TagCollections.scan(rule.id, in: library)
        XCTAssertEqual(afterReplacement[1].state, .unavailable)
        XCTAssertTrue(afterReplacement[1].files.isEmpty)
        XCTAssertFalse(rule.sources[1].isAvailable())

        try library.revokeAccess(in: rule.id)
        let afterClear = try XCTUnwrap(library.list().first)
        XCTAssertEqual(afterClear.id, rule.id)
        XCTAssertEqual(afterClear.name, "Reports")
        XCTAssertEqual(afterClear.tag, "Review")
        XCTAssertEqual(afterClear.filenameContains, "report")
        XCTAssertEqual(afterClear.sources.map(\.path), rule.sources.map(\.path))
        XCTAssertEqual(try TagCollections.scan(rule.id, in: library).map(\.state), [.revoked, .revoked])

        XCTAssertThrowsError(try library.restoreAccess(in: rule.id, to: TagCollectionSource.approve(parent)))
        try library.restoreAccess(in: rule.id, to: TagCollectionSource.approve(replacement))
        let restored = try TagCollections.scan(rule.id, in: library)
        XCTAssertEqual(restored.map(\.state), [.revoked, .complete])
        XCTAssertEqual(restored.flatMap(\.files).map(\.lastPathComponent), ["Replacement report.txt"])
    }

    func testEntryLimitReportsPartialInsteadOfAnEmptyCompleteScan() throws {
        let root = try fixture()
        let source = try folder("Selected", in: root)
        _ = try file("one.txt", in: source, color: .green)
        _ = try file("two.txt", in: source, color: .green)
        let library = TagCollectionLibrary(file: root.appendingPathComponent("collections.json"))
        let rule = try library.save(name: "Red", tag: "Review", color: .red, filenameContains: "",
                                    sources: [TagCollectionSource.approve(source)])
        let result = try XCTUnwrap(TagCollections.scan(rule.id, in: library, entriesPerLocation: 1).first)
        XCTAssertEqual(result.state, .partial)
        XCTAssertTrue(result.files.isEmpty)
    }

    func testRevokedNestedSourceIsExcludedFromItsApprovedParent() throws {
        let root = try fixture()
        let parent = try folder("Selected", in: root)
        let nested = try folder("Restricted", in: parent)
        let sibling = try folder("Restricted archive", in: parent)
        let retained = try file("Visible report.txt", in: sibling, color: .red)
        let revoked = try file("Private report.txt", in: nested, color: .red)
        let savedFile = root.appendingPathComponent("collections.json")
        let library = TagCollectionLibrary(file: savedFile)
        let rule = try library.save(name: "Red reports", tag: "Review", color: .red, filenameContains: "report",
                                    sources: [TagCollectionSource.approve(parent), TagCollectionSource.approve(nested)])
        XCTAssertEqual(Set(try TagCollections.scan(rule.id, in: library).flatMap(\.files).map(\.lastPathComponent)),
                       [retained.lastPathComponent, revoked.lastPathComponent])

        try library.revokeAccess(in: rule.id, to: rule.sources[1].path)
        let reopened = TagCollectionLibrary(file: savedFile)
        let refreshed = try TagCollections.scan(rule.id, in: reopened)
        XCTAssertEqual(refreshed.map(\.state), [.complete, .revoked])
        XCTAssertEqual(refreshed.flatMap(\.files).map(\.lastPathComponent), [retained.lastPathComponent])
        XCTAssertEqual(try reopened.list().first?.sources.map(\.path), rule.sources.map(\.path))

        try reopened.restoreAccess(in: rule.id, to: TagCollectionSource.approve(nested))
        XCTAssertEqual(Set(try TagCollections.scan(rule.id, in: reopened).flatMap(\.files).map(\.lastPathComponent)),
                       [retained.lastPathComponent, revoked.lastPathComponent])

        try reopened.revokeAccess(in: rule.id, to: rule.sources[0].path)
        let parentRevoked = try TagCollections.scan(rule.id, in: reopened)
        XCTAssertEqual(parentRevoked.map(\.state), [.revoked, .revoked])
        XCTAssertTrue(parentRevoked.flatMap(\.files).isEmpty)
    }

    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pairfinder-tag-collection-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func folder(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func file(_ name: String, in parent: URL, color: FinderTagColor) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try Data("original".utf8).write(to: url)
        _ = try FinderTags.edit(.add(color), name: "Review", on: url)
        return url
    }
}
