import XCTest

final class DuoTests: XCTestCase {
    @available(iOS 27.1, *)
    @MainActor func testPhysicalHingeAndRotation() throws {
        let device = XCUIDevice.shared
        guard let hinge = device.hinge else { throw XCTSkip("Requires Duo simulator") }
        let original = hinge.angle
        let orientation = device.orientation
        defer {
            hinge.angle = original
            device.orientation = orientation
        }
        hinge.angle = .pi
        device.orientation = .portrait
        let app = XCUIApplication()
        // No synthetic division. Exercise the SDK's reserved region directly.
        app.launchArguments = ["-C3Preview", "fullscreen", "-preferLaptopKeyboard", "NO"]
        app.launch()
        let apps = app.buttons["Apps"]
        XCTAssertTrue(apps.waitForExistence(timeout: 10))
        hinge.angle = .pi / 2
        let middle = app.frame.midY
        let folded = NSPredicate(format: "frame.origin.y > %f AND frame.origin.y < %f", middle - 50, middle + 100)
        let reached = expectation(for: folded, evaluatedWith: apps)
        wait(for: [reached], timeout: 6)
        hinge.angle = .pi
        device.orientation = .landscapeLeft
        let rotated = expectation(for: NSPredicate(format: "frame.size.width > frame.size.height"), evaluatedWith: app)
        wait(for: [rotated], timeout: 6)
        XCTAssertTrue(apps.isHittable)
    }

    @MainActor func testToolbarAndMenu() {
        let app = XCUIApplication()
        app.launchArguments = ["-C3Preview", "fullscreen", "-DuoFixture"]
        app.launch()
        XCTAssertTrue(app.buttons["Apps"].waitForExistence(timeout: 10))
        for (name, text) in [("Trackpad", "Tap to click · Hold to drag"),
                             ("Shortcuts", "General shortcuts"), ("Agents", "No recent alerts")] {
            app.buttons[name].tap()
            XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 3), name)
        }
        app.buttons["Keyboard"].tap()
        XCTAssertTrue(app.buttons["Enter"].waitForExistence(timeout: 3))
        app.buttons["Remote options"].tap()
        XCTAssertTrue(app.buttons["Windows & displays"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Desktop only"].exists)
        XCTAssertFalse(app.buttons["Hide toolbar"].exists)
        app.buttons["Keyboard & pointer"].tap()
        XCTAssertTrue(app.switches["Swipe typing"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["iPhone keyboard"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Customize toolbar"].tap()
        XCTAssertTrue(app.staticTexts["Size"].waitForExistence(timeout: 3))
    }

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
