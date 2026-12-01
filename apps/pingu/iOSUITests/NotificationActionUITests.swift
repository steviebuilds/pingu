import XCTest

/// Simulator check (scheme PinguWatchChecks): a question push shows its options as buttons, and tapping one answers it
/// while the app stays in the background. The check script pushes the payload (`xcrun simctl push`) once this test has
/// written /tmp/pingu-watch-uitest-ready, then reads the mock server's log for the answer call.
final class NotificationActionUITests: XCTestCase {
    func testOptionButtonAnswersInBackground() throws {
        let env = ProcessInfo.processInfo.environment
        let app = XCUIApplication()
        app.launchArguments += ["-serverURL", env["PINGU_MOCK_URL"] ?? "http://127.0.0.1:7473"]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 8) { allow.tap() }
        sleep(2)
        XCUIDevice.shared.press(.home)
        try Data().write(to: URL(fileURLWithPath: "/tmp/pingu-watch-uitest-ready"))

        let banner = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Q12'")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 120), "no question banner")
        banner.press(forDuration: 1.5)
        let button = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH '★ Yes, send it'")).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "no option button")
        try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/pingu-watch-notification.png"))
        XCTAssertTrue(springboard.buttons["No, hold it until Monday"].exists, "second option missing")
        XCTAssertTrue(springboard.buttons["Not now"].exists, "Not now missing")
        XCTAssertTrue(springboard.buttons["Close"].exists, "Close missing")
        XCTAssertGreaterThan(springboard.buttons["Close"].frame.minY, springboard.buttons["Not now"].frame.minY, "Close is not after Not now")
        button.tap()
        sleep(8)
        XCTAssertNotEqual(app.state, .runningForeground, "the answer opened the app")
    }
}
