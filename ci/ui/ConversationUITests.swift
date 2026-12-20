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

    private func stage(_ label: String) {
        let marker = "LW_SEGMENT_\(label)_\(Date().timeIntervalSince1970)_END"
        print(marker)
        XCTContext.runActivity(named: marker) { _ in }
    }

    func testDraftRelaunchSendAndTaskActions() {
        stage("launch")
        let app = launch()
        let field = editor(app)
        stage("mainFocus")
        field.tap()
        let title = "Buy milk"
        stage("enterTitle")
        field.typeText(title)
        let needle = NSPredicate(format: "value == %@", title)
        let typed = XCTNSPredicateExpectation(predicate: needle, object: field)
        wait(for: [typed], timeout: 5)
        stage("terminate")
        app.terminate()
        stage("relaunch")
        app.launch()
        let restored = editor(app)
        wait(for: [XCTNSPredicateExpectation(predicate: needle, object: restored)], timeout: 10)
        stage("refocus")
        restored.tap()
        stage("submit")
        tap(app, "Send request")
        let clear = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", title), object: restored)
        wait(for: [clear], timeout: 10)
        stage("beginList")
        tap(app, "All Tasks")
        let actions = app.buttons["Actions for " + title]
        // The row can exist while the Tasks sheet is still presenting.
        let ready = NSPredicate(format: "exists == YES AND isEnabled == YES AND isHittable == YES")
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: actions)], timeout: 10)
        XCTAssertTrue(actions.exists)
        let expectedTitle = NSPredicate(format: "label == %@", "Actions for " + title)
        XCTAssertEqual(app.buttons.matching(expectedTitle).count, 1)
        stage("menu")
        actions.tap()
        stage("openSheet")
        tap(app, "Open task conversation")
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10))
        // The main conversation editor remains in the accessibility tree behind the sheet.
        let input = app.descendants(matching: .any)["task.thread.composer"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertTrue(input.isEnabled && input.isHittable)
        stage("taskFocus")
        input.tap()
        let question = "When did I finish it?"
        stage("enterQuestion")
        input.typeText(question)
        XCTAssertEqual(input.value as? String, question)
        XCTAssertTrue(app.buttons["Send"].isEnabled)
        stage("sendAnswer")
        tap(app, "Send")
        stage("waitAnswer")
        let expected = "This task has no recorded completion time."
        let answer = app.staticTexts[expected]
        XCTAssertTrue(answer.waitForExistence(timeout: 10))
        XCTAssertEqual(answer.label, expected)
        XCTAssertTrue(app.frame.intersects(answer.frame))
        stage("details")
        tap(app, "Current task details")
        stage("finished")
        XCTAssertTrue(app.navigationBars["Current task"].waitForExistence(timeout: 10))
    }

    func testSettingsSubmissionDetailsAndReturn() {
        stage("settings")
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
