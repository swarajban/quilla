import XCTest

final class LibrarySetupTests: XCTestCase {
    @MainActor
    func testLibrarySurvivesRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let setup = app.buttons["Set up Quilla"]
        XCTAssertTrue(setup.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Couldn’t open Keychain. Check Settings."].exists)
        setup.tap()

        let server = app.textFields.firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        server.tap()
        server.typeText("https://library.example.test")
        let token = app.secureTextFields.firstMatch
        token.tap()
        token.typeText("synthetic")
        app.buttons["Save"].tap()
        let record = app.buttons["Record meeting"]
        XCTAssertTrue(record.waitForExistence(timeout: 10))

        app.terminate()
        app.launch()
        XCTAssertTrue(record.waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        XCTAssertEqual(server.value as? String, "https://library.example.test")
        app.buttons["Disconnect library"].tap()
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
    }
}
