import XCTest

final class LibrarySetupTests: XCTestCase {
    @MainActor
    func testShortcutRequiresForegroundConfirmation() {
        let app = XCUIApplication()
        app.launchEnvironment["QUILLA_RENDER"] = "shortcut"
        app.launch()
        let prompt = app.alerts["Record this meeting?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 15))
        XCTAssertTrue(prompt.buttons["Start recording"].exists)
        prompt.buttons["Cancel"].tap()
        XCTAssertFalse(prompt.exists)
        XCTAssertFalse(app.buttons["Stop recording"].exists)
        app.terminate()
    }

    @MainActor
    func testReadSavedMeetingFromLibrary() {
        let app = XCUIApplication()
        app.launchEnvironment["QUILLA_RENDER"] = "library"
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Garden walk")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.staticTexts["Next steps"].waitForExistence(timeout: 10))
        app.terminate()
    }

    @MainActor
    func testDeniedMicrophoneOffersSettingsInsteadOfRetry() {
        let app = XCUIApplication()
        app.launchEnvironment["QUILLA_RENDER"] = "denied"
        app.launch()
        XCTAssertTrue(app.buttons["Open iPhone Settings"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Continue recording"].exists)
        XCTAssertFalse(app.buttons["Try again"].exists)
        app.terminate()
    }

    @MainActor
    func testLibrarySurvivesRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func save() {
            app.buttons["Save"].tap()
            let prompt = app.sheets["Save Password?"]
            if prompt.waitForExistence(timeout: 2) { prompt.buttons["Not Now"].tap() }
        }
        let setup = app.buttons["Set up Quilla"]
        XCTAssertTrue(setup.waitForExistence(timeout: 20))
        XCTAssertFalse(app.staticTexts["Couldn’t open Keychain. Check Settings."].exists)
        setup.tap()

        let server = app.textFields.firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        server.tap()
        server.typeText("https://library.example.test")
        let token = app.secureTextFields["Device token"]
        token.tap()
        token.typeText("synthetic")
        save()
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
        setup.tap()
        let key = app.secureTextFields["xAI API key"]
        XCTAssertTrue(key.waitForExistence(timeout: 10))
        key.tap()
        key.typeText("xai-synthetic")
        save()
        let record = app.buttons["Record meeting"]
        XCTAssertTrue(record.waitForExistence(timeout: 10))

        app.terminate()
        app.launch()
        XCTAssertTrue(record.waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        XCTAssertEqual(server.value as? String, "https://library.example.test")
        let replace = app.secureTextFields["Replacement xAI API key"]
        XCTAssertTrue(replace.exists)
        XCTAssertEqual(replace.value as? String, replace.placeholderValue)
        replace.tap()
        replace.typeText("xai-replacement")
        save()
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        app.buttons["Remove xAI key"].tap()
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
        setup.tap()
        XCTAssertTrue(key.waitForExistence(timeout: 10))
        XCTAssertEqual(server.value as? String, "https://library.example.test")
        key.tap()
        key.typeText("xai-synthetic")
        save()
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        app.buttons["Disconnect library"].tap()
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        XCTAssertTrue(server.waitForExistence(timeout: 10))
        XCTAssertEqual(server.value as? String, server.placeholderValue)
        app.buttons["Remove xAI key"].tap()
        XCTAssertTrue(setup.waitForExistence(timeout: 10))
    }
}
