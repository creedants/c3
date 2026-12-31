import XCTest

final class DuoTests: XCTestCase {
    func testWindowSelectionAndClose() {
        let app = XCUIApplication()
        app.launchArguments = ["-C3Preview", "fullscreen", "-DuoFixture"]
        app.launch()
        XCTAssertTrue(app.buttons["Apps"].waitForExistence(timeout: 10))
        app.buttons["Apps"].tap()
        let editor = app.buttons["Test Editor · 1"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        XCTAssertTrue(app.staticTexts["Selected"].waitForExistence(timeout: 5))
        let close = app.buttons["Close Test Editor · 1"]
        close.tap()
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(editor.exists)
        close.tap()
        app.alerts.buttons["Close window"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Test Finder · 1"].exists)
    }
}
