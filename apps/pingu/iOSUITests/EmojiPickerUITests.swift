import XCTest

/// Simulator check (scheme PinguWatchChecks, `-only-testing:PinguiOSUITests/EmojiPickerUITests`): long-press the reply
/// in the mock's thr_drafts_a (MOCK_REACTIONS=1 on port 7493), check the menu's quick row and All Emoji…, then search
/// the emoji keyboard for "penguin" and tap 🐧. Screenshots and element trees go to /tmp/pingu-verify/emoji-uitest.
final class EmojiPickerUITests: XCTestCase {
    private let out = URL(fileURLWithPath: "/tmp/pingu-verify/emoji-uitest")

    func testSearchedPickFromLongPressMenu() throws {
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let app = XCUIApplication()
        app.launchArguments += ["-serverURL", "http://127.0.0.1:7493", "-PinguDebugOpenThread", "thr_drafts_a",
                                "-PinguDebugColumn", "detail", "-PinguDebugLog", "YES"]
        app.launch()
        let reply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'server half is in review'")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 15), "no reply")
        reply.press(forDuration: 1.2)
        let allEmoji = app.buttons["All Emoji…"]
        let found = allEmoji.waitForExistence(timeout: 5)
        save("1-menu", app)
        XCTAssertTrue(found, "no All Emoji… in the menu")
        // The palette row lays out only what fits its width: six whole, 🙏 cut off and 👀 not there on an iPhone Duo.
        for emoji in ["👍", "❤️", "😂", "😮", "😬", "🔥"] {
            XCTAssertTrue(app.buttons[emoji].exists, "quick row lacks \(emoji)")
        }
        allEmoji.tap()
        // The emoji keyboard's search is a text field in its input assistant, not a search field.
        let search = app.textFields.matching(NSPredicate(format: "placeholderValue == 'Search Emoji'")).firstMatch
        let keyboard = search.waitForExistence(timeout: 6)
        sleep(2)
        save("2-keyboard", app)
        XCTAssertTrue(keyboard, "no emoji search field")
        search.tap()
        search.typeText("penguin")
        let penguin = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label ==[c] 'penguin' OR label == '🐧'")).firstMatch
        let result = penguin.waitForExistence(timeout: 5)
        save("3-search", app)
        XCTAssertTrue(result, "no penguin in the search results")
        penguin.tap()
        sleep(3)
        save("4-picked", app)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "the keyboard stayed up")
    }

    private func save(_ name: String, _ app: XCUIApplication) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: out.appendingPathComponent("ui-\(name).png"))
        try? app.debugDescription.write(to: out.appendingPathComponent("ui-\(name).txt"), atomically: true, encoding: .utf8)
    }
}
