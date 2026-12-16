import XCTest

final class LaunchTests: XCTestCase {
    @MainActor
    func testOpeningTheWindowPreservesTheRegistrationChoice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments.append("--skip-tour")
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["composer.request"].waitForExistence(timeout: 8))
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows["Settings"]
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        window.buttons["Advanced"].click()
        XCTAssertTrue(window.buttons["Login Items…"].waitForExistence(timeout:3))
        let off = window.buttons["Enable helper"]
        let on = window.buttons["Disable"]
        // Both states are legitimate. A missing embedded service is a packaging failure.
        XCTAssertTrue(off.exists || on.exists)
        let wasOff = off.exists
        app.terminate()
        app.launchArguments.append("--skip-tour")
        app.launch()
        XCTAssertTrue(app.textFields["composer.request"].waitForExistence(timeout: 8))
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        window.buttons["Advanced"].click()
        XCTAssertTrue((wasOff ? off : on).waitForExistence(timeout: 3))
    }
}

extension LaunchTests {
    @MainActor
    func testSyntheticKeychainItemSurvivesAppRestart() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["DESKTOP_ASSISTANT_TEST_UUID"] = UUID().uuidString
        app.launchArguments = ["--write-synthetic"]
        app.launchArguments.append("--skip-tour")
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["Probe saved"].waitForExistence(timeout: 12))
        app.terminate()
        app.launchArguments = []
        app.launchArguments.append("--skip-tour")
        app.launch()
        XCTAssertTrue(app.staticTexts["Probe restored and removed"].waitForExistence(timeout: 12))
    }
}

extension LaunchTests {
    @MainActor private func reviewPermission(_ id: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments.append("--skip-tour")
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.textFields["composer.request"].waitForExistence(timeout: 8))
        app.typeKey(",", modifierFlags: .command)
        let permissions = app.buttons["permissions.open"]
        XCTAssertTrue(permissions.waitForExistence(timeout: 8))
        permissions.click()
        let window = app.windows["Permissions"]
        let back = window.buttons["Back"]
        if back.exists { back.click() }
        let review = window.buttons["review." + id]
        XCTAssertTrue(review.waitForExistence(timeout: 4))
        review.click()
        XCTAssertTrue(window.buttons["Open System Settings"].waitForExistence(timeout: 4))
        back.click()
        XCTAssertTrue(review.waitForExistence(timeout: 4))
        window.buttons["Done"].click()
    }

    @MainActor func testMicrophoneReview() { reviewPermission("microphone") }
    @MainActor func testScreenReview() { reviewPermission("screen") }
    @MainActor func testAccessibilityReview() { reviewPermission("accessibility") }
    @MainActor func testPostingReview() { reviewPermission("posting") }
    @MainActor func testMonitoringReview() { reviewPermission("monitoring") }
}
