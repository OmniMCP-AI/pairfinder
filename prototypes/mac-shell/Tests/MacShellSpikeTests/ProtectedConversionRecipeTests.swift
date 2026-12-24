import XCTest
@testable import MacShellSpike

final class ProtectedConversionRecipeTests: XCTestCase {
    func testPropertyListPreviewUsesJSONOutputAndTakesNoSetting() {
        let recipe = ProtectedConversionRecipe.plistToJSON

        XCTAssertEqual(recipe.previewCommand, "preview-plist-json")
        XCTAssertEqual(recipe.outputExtension, "json")
        XCTAssertNil(recipe.setting)
    }
}
