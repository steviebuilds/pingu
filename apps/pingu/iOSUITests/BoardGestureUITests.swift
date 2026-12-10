import XCTest

/// Simulator check (scheme PinguWatchChecks, `-only-testing:PinguiOSUITests/BoardGestureUITests`), against the mock with
/// MOCK_BOARDS=1 on port 7494, whose board page pans on pointer drags and shows its offset as "pan <x>". A drag and a
/// fast swipe across an open board pan the page and leave the board on screen. Whether the back swipe pops again after
/// a board isn't checked here: synthesised swipes don't reliably start iOS 26's pop gestures in the simulator, even on
/// screens no board has touched. Screenshots and element trees go to /tmp/pingu-verify/board-uitest.
final class BoardGestureUITests: XCTestCase {
    private let out = URL(fileURLWithPath: "/tmp/pingu-verify/board-uitest")

    override func setUp() {
        continueAfterFailure = false
    }

    func testDragOnBoardPansThePageAndStays() throws {
        let app = launch("4:sidebar=artifacts;6:artifact=acme-board")
        let pan = panReadout(app)
        XCTAssertTrue(pan.waitForExistence(timeout: 30), "the board page never showed")
        sleep(1)
        XCTAssertEqual(pan.label, "pan 0")
        save("board-before", app)
        dragRight(app.webViews.firstMatch)
        sleep(2)
        save("board-after", app)
        print("BOARD-PAN after a 200 pt drag from the middle: \(pan.exists ? pan.label : "board gone")")
        XCTAssertTrue(app.webViews.firstMatch.exists && pan.exists, "the drag popped the board screen")
        XCTAssertTrue(app.buttons["Reload"].exists, "the board's toolbar is gone")
        let moved = Int(pan.label.dropFirst(4)) ?? 0
        XCTAssertGreaterThan(moved, 120, "the page didn't get the drag: \(pan.label)")
        swipeRight(app.webViews.firstMatch)
        sleep(2)
        save("board-after-swipe", app)
        print("BOARD-PAN after a fast swipe: \(pan.exists ? pan.label : "board gone")")
        XCTAssertTrue(app.webViews.firstMatch.exists && pan.exists, "a fast swipe popped the board screen")
    }

    private func launch(_ script: String) -> XCUIApplication {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = XCUIApplication()
        app.launchArguments += ["-serverURL", "http://127.0.0.1:7494", "-PinguDebugLog", "YES", "-PinguDebugScript", script]
        app.launch()
        return app
    }

    private func panReadout(_ app: XCUIApplication) -> XCUIElement {
        app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'pan '")).firstMatch
    }

    private func dragRight(_ element: XCUIElement, by points: CGFloat = 200) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: points, dy: 0)))
    }

    private func swipeRight(_ element: XCUIElement, by points: CGFloat = 200) {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.01, thenDragTo: start.withOffset(CGVector(dx: points, dy: 0)),
                    withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0)
    }

    private func save(_ name: String, _ app: XCUIApplication) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: out.appendingPathComponent("ui-\(name).png"))
        try? app.debugDescription.write(to: out.appendingPathComponent("ui-\(name).txt"), atomically: true, encoding: .utf8)
    }
}
