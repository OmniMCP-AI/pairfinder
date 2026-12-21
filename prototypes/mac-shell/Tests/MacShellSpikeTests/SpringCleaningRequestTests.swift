import XCTest
@testable import MacShellSpike

final class SpringCleaningRequestTests: XCTestCase {
    func testOrganizeReviewsExactlyTheChosenFolder() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Client handoff \(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }

        let request = try SpringCleaningRequest(selectedFolder: folder)

        XCTAssertEqual(request.reviewArguments(
            folderApproved: false, draftsWithCustomers: nil, exclusions: "", purposeStorage: nil
        ), [Data(folder.path.utf8)])
    }

    func testOrganizeRejectsSelectionsThatAreNotAvailableFolders() throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("pairfinder-organize-\(UUID().uuidString)")
        try files.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: fixture) }
        let document = fixture.appendingPathComponent("Client handoff.txt")
        try Data().write(to: document)
        let link = fixture.appendingPathComponent("Linked folder")
        try files.createSymbolicLink(at: link, withDestinationURL: fixture)

        XCTAssertThrowsError(try SpringCleaningRequest(selectedFolder: document))
        XCTAssertThrowsError(try SpringCleaningRequest(selectedFolder: link))
        XCTAssertThrowsError(try SpringCleaningRequest(selectedFolder: fixture.appendingPathComponent("Missing")))
    }
}
