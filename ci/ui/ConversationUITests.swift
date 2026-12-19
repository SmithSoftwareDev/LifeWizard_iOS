import XCTest

@MainActor
final class ConversationUITests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Conversation"].waitForExistence(timeout: 20))
        return app
    }

    private func editor(_ app: XCUIApplication) -> XCUIElement {
        let input = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)",
                                  "Task request", XCUIElement.ElementType.textField.rawValue,
                                  XCUIElement.ElementType.textView.rawValue)).firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        return input
    }

    private func tap(_ app: XCUIApplication, _ title: String) {
        let element = app.buttons[title].firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 10), title)
        XCTAssertTrue(element.isHittable, title)
        element.tap()
    }

    func testDraftRelaunchSendAndTaskActions() {
        let app = launch()
        let field = editor(app)
        field.tap()
        let title = "Buy milk"
        field.typeText(title)
        let needle = NSPredicate(format: "value == %@", title)
        let typed = XCTNSPredicateExpectation(predicate: needle, object: field)
        wait(for: [typed], timeout: 5)
        app.terminate()
        app.launch()
        let restored = editor(app)
        wait(for: [XCTNSPredicateExpectation(predicate: needle, object: restored)], timeout: 10)
        restored.tap()
        tap(app, "Send request")
        let clear = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", title), object: restored)
        wait(for: [clear], timeout: 10)
        tap(app, "All Tasks")
        let actions = app.buttons["Actions for " + title]
        XCTAssertTrue(actions.waitForExistence(timeout: 10))
        let expectedTitle = NSPredicate(format: "label == %@", "Actions for " + title)
        XCTAssertEqual(app.buttons.matching(expectedTitle).count, 1)
        actions.tap()
        tap(app, "Open task conversation")
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        let input = app.descendants(matching: .any)
            .matching(NSPredicate(format: "elementType == %d OR elementType == %d",
                                  XCUIElement.ElementType.textField.rawValue,
                                  XCUIElement.ElementType.textView.rawValue)).firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("When did I finish it?")
        tap(app, "Send")
        let answer = app.staticTexts["This task has no recorded completion time."]
        XCTAssertTrue(answer.waitForExistence(timeout: 10))
        tap(app, "Current task details")
        XCTAssertTrue(app.navigationBars["Current task"].waitForExistence(timeout: 10))
    }

    func testSettingsSubmissionDetailsAndReturn() {
        let app = launch()
        tap(app, "More")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let details = app.buttons["Submission Details"].firstMatch
        for _ in 0..<3 where !details.isHittable { app.swipeUp() }
        tap(app, "Submission Details")
        XCTAssertTrue(app.navigationBars["Submission Details"].waitForExistence(timeout: 10))
        app.navigationBars["Submission Details"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        tap(app, "Done")
        XCTAssertTrue(editor(app).exists)
    }
}
