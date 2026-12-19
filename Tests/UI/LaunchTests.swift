import XCTest

final class LaunchTests: XCTestCase {
    // The vertical SwiftUI TextField can appear as a text area on macOS.
    // Use the app's explicit identifiers instead of a platform-specific role.
    @MainActor private func launchComposer(_ app: XCUIApplication) {
        app.launchArguments = ["--skip-tour"]
        app.launch()
        let requests = app.descendants(matching: .any).matching(identifier: "composer.request")
        XCTAssertTrue(requests.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(app.buttons["composer.menu"].exists)
        XCTAssertTrue(app.buttons["mic"].exists)
    }

    @MainActor private func openSettings(_ app: XCUIApplication) -> XCUIElement {
        app.buttons["composer.menu"].click()
        let settings = app.buttons["composer.option.Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 4))
        settings.click()
        let windows = app.windows.containing(.button, identifier: "settings.General")
        XCTAssertTrue(windows.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(windows.count, 1)
        return windows.firstMatch
    }

    @MainActor private func helperEnabled(_ app: XCUIApplication) -> Bool {
        let window = openSettings(app)
        window.buttons["settings.General"].click()
        let helper = window.buttons["Keyboard shortcuts and background helper"]
        if helper.exists && helper.isHittable {
            helper.click()
        } else {
            // The disclosure can be below the fold on a small display.
            // Search expands matching disclosures automatically.
            let search = window.textFields["Search settings"]
            XCTAssertTrue(search.waitForExistence(timeout: 4))
            search.click()
            search.typeText("login items")
        }
        XCTAssertTrue(window.buttons["Login Items…"].waitForExistence(timeout: 4))
        let off = window.buttons["Enable helper"].exists
        let on = window.buttons["Disable"].exists
        // The signed UI target embeds the service. Never toggle registration.
        XCTAssertNotEqual(off, on)
        return on
    }

    @MainActor
    func testOpeningTheWindowPreservesTheRegistrationChoice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        launchComposer(app)
        let enabled = helperEnabled(app)
        app.terminate()
        launchComposer(app)
        let afterRestart = helperEnabled(app)
        XCTAssertEqual(afterRestart, enabled)
    }

    @MainActor
    func testComposerOptionsDismissAndSettingsReusesItsWindow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        launchComposer(app)
        app.buttons["composer.menu"].click()
        let close = app.buttons["Close options"]
        XCTAssertTrue(close.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["composer.option.Screen access…"].exists)
        close.click()
        XCTAssertTrue(close.waitForNonExistence(timeout: 4))
        let settings = openSettings(app)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.buttons["permissions.open"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.windows.containing(.button, identifier: "settings.General").count, 1)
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
        defer { app.terminate() }
        launchComposer(app)
        let settings = openSettings(app)
        settings.buttons["permissions.open"].click()
        let window = app.windows.containing(.button, identifier: "Check again").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 8))
        let back = window.buttons["Back"]
        if back.exists { back.click() }
        let review = window.buttons["review." + id]
        XCTAssertTrue(review.waitForExistence(timeout: 4))
        review.click()
        XCTAssertTrue(window.staticTexts["guide.instructions"].waitForExistence(timeout: 4))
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
