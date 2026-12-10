import XCTest

/// Simulator check (scheme PinguWatchChecks, `-only-testing:PinguiOSUITests/BoardGestureUITests`), against the mock with
/// MOCK_BOARDS=1 on port 7494, whose board page pans on pointer drags and shows its offset as "pan <x>". A drag across
/// an open board pans the page and leaves the board on screen; after a board has been open, the back swipe still pops a
/// document and a chat. Screenshots and element trees go to /tmp/pingu-verify/board-uitest.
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

    func testBackSwipePopsAChatWithNoBoard() throws {
        let app = launch("4:tap=thr_drafts_a")
        let chatBar = app.navigationBars["Drafts test thread"]
        XCTAssertTrue(chatBar.waitForExistence(timeout: 20), "the chat never opened")
        sleep(3)
        swipeRight(app.windows.firstMatch)
        sleep(2)
        save("control-chat-after", app)
        print("BOARD-CONTROL chat with no board, after the swipe: chat bar exists=\(chatBar.exists)")
        XCTAssertFalse(chatBar.exists, "the back swipe didn't pop the chat (no board)")
    }

    func testBackSwipeStillPopsADocumentAfterABoard() throws {
        let app = launch("4:sidebar=artifacts;6:artifact=acme-board;18:back;21:artifact=northwind-plan")
        XCTAssertTrue(panReadout(app).waitForExistence(timeout: 30), "the board page never showed")
        let editor = app.webViews.firstMatch
        let list = app.staticTexts["Acme launch board"].firstMatch
        let documentShown = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: panReadout(app))
        wait(for: [documentShown], timeout: 20)
        XCTAssertTrue(editor.waitForExistence(timeout: 15), "the document never opened")
        sleep(3)
        save("doc-before", app)
        XCTAssertFalse(list.isHittable, "the list is showing, not the document")
        swipeRight(app.windows.firstMatch)
        sleep(2)
        save("doc-after", app)
        print("BOARD-DOC after the drag: list hittable=\(list.exists && list.isHittable)")
        XCTAssertTrue(list.waitForExistence(timeout: 5) && list.isHittable, "the back swipe didn't pop the document")
    }

    func testBackSwipeStillPopsAChatAfterABoard() throws {
        let app = launch("4:sidebar=artifacts;6:artifact=acme-board;18:back;21:tap=thr_drafts_a")
        XCTAssertTrue(panReadout(app).waitForExistence(timeout: 30), "the board page never showed")
        let chatBar = app.navigationBars["Drafts test thread"]
        XCTAssertTrue(chatBar.waitForExistence(timeout: 20), "the chat never opened")
        sleep(3)
        save("chat-before", app)
        swipeRight(app.windows.firstMatch)
        sleep(2)
        save("chat-after", app)
        print("BOARD-CHAT after the drag: chat bar exists=\(chatBar.exists)")
        XCTAssertFalse(chatBar.exists, "the back swipe didn't pop the chat")
    }

    func testEdgeSwipePopsAChatWithNoBoard() throws {
        try edgeSwipeOnChat("4:tap=thr_drafts_a", label: "no board")
    }

    func testEdgeSwipeStillPopsAChatAfterABoard() throws {
        let app = try edgeSwipeOnChat("4:sidebar=artifacts;6:artifact=acme-board;18:back;21:tap=thr_drafts_a", label: "after a board")
        _ = app
    }

    @discardableResult
    private func edgeSwipeOnChat(_ script: String, label: String) throws -> XCUIApplication {
        let app = launch(script)
        let chatBar = app.navigationBars["Drafts test thread"]
        XCTAssertTrue(chatBar.waitForExistence(timeout: 30), "the chat never opened")
        sleep(3)
        let window = app.windows.firstMatch
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 2, dy: 0))
        start.press(forDuration: 0.01, thenDragTo: start.withOffset(CGVector(dx: 260, dy: 0)),
                    withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0)
        sleep(2)
        save("edge-chat-\(label.replacingOccurrences(of: " ", with: "-"))", app)
        print("BOARD-EDGE chat \(label), after an edge swipe: chat bar exists=\(chatBar.exists)")
        XCTAssertFalse(chatBar.exists, "the edge swipe didn't pop the chat (\(label))")
        return app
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
