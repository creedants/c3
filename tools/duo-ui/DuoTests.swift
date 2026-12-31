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
        device.orientation = .landscapeLeft
        let app = XCUIApplication()
        // No synthetic division. Exercise the SDK's reserved region directly.
        app.launchArguments = ["-C3Preview", "fullscreen", "-preferLaptopKeyboard", "NO"]
        app.launch()
        let apps = app.buttons["Apps"]
        XCTAssertTrue(apps.waitForExistence(timeout: 10))
        hinge.angle = .pi / 2
        func eventually(_ matches: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(6)
            repeat {
                if matches() { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            } while Date() < deadline
            return false
        }
        XCTAssertTrue(eventually {
            let frame = app.frame
            let y = apps.frame.minY
            return frame.height > frame.width && y > frame.midY - 50 && y < frame.midY + 100
        })
        hinge.angle = .pi
        device.orientation = .portrait
        XCTAssertTrue(eventually { let win = app.windows.firstMatch.frame; return win.width > win.height })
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
        XCTAssertTrue(app.buttons["Bring active window to Duo"].exists)
        XCTAssertFalse(app.buttons["Desktop only"].exists)
        XCTAssertFalse(app.buttons["Hide toolbar"].exists)
        app.buttons["Keyboard & pointer"].tap()
        XCTAssertTrue(app.switches["Swipe typing"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["iPhone keyboard"].exists)
        app.buttons["Back"].tap()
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
