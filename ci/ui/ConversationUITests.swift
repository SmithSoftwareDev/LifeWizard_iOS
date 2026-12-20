import XCTest

@MainActor
final class ConversationUITests: XCTestCase {
    private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-LWThreadObservation"]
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

    // Temporary observation of synthetic controls only. Never log element data.
    private func observe(_ name: String, _ flag: Bool) {
        let event = "LW_THREAD_\(name)_\(flag ? 1 : 0)_END"
        print(event)
        XCTContext.runActivity(named: event) { _ in }
    }

    private func inspectThread(_ app: XCUIApplication, stage: String) {
        let expected = "This task has no recorded completion time."
        let elements = app.descendants(matching: .any)
        let match = elements.matching(NSPredicate(format: "label == %@ OR value == %@", expected, expected))
        let reply = match.firstMatch
        observe(stage + "_exact", reply.exists)
        if reply.exists {
            observe(stage + "_unique", match.count == 1)
            observe(stage + "_label", reply.label == expected)
            observe(stage + "_value", (reply.value as? String) == expected)
            observe(stage + "_static", reply.elementType == .staticText)
            observe(stage + "_textView", reply.elementType == .textView)
            observe(stage + "_other", reply.elementType == .other)
            observe(stage + "_button", reply.elementType == .button)
            observe(stage + "_hittable", reply.isHittable)
            observe(stage + "_onscreen", app.frame.intersects(reply.frame))
        }
        observe(stage + "_contains", elements.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", expected, expected)).firstMatch.exists)
        observe(stage + "_echo", elements.matching(NSPredicate(
            format: "label == %@ OR value == %@", "When did I finish it?", "When did I finish it?")).firstMatch.exists)
        observe(stage + "_empty", app.staticTexts["No messages yet"].exists)
        observe(stage + "_latest", app.buttons["Latest message"].exists)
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
        let taskInput = app.descendants(matching: .any).matching(identifier: "task.thread.composer").firstMatch
        observe("firstIsTask", input.identifier == "task.thread.composer")
        observe("isMain", input.label == "Task request")
        observe("hit", input.isHittable)
        observe("enabled", input.isEnabled)
        observe("view", input.elementType == .textView)
        observe("identified", taskInput.exists)
        observe("emptyTask", taskInput.exists && taskInput.value as? String == "Message about this task")
        input.tap()
        input.typeText("When did I finish it?")
        let exact = (input.value as? String) == "When did I finish it?"
        observe("composer", input.placeholderValue == "Message about this task" || input.label == "Message about this task")
        observe("typed", exact)
        let sendButtons = app.buttons.matching(NSPredicate(format: "label == %@", "Send"))
        observe("send", sendButtons.count == 1 && sendButtons.firstMatch.isEnabled)
        observe("sendEnabled", app.buttons["Send"].firstMatch.exists && app.buttons["Send"].firstMatch.isEnabled)
        observe("taskExact", taskInput.exists && taskInput.value as? String == "When did I finish it?")
        observe("stillFirst", input.identifier == "task.thread.composer")
        observe("notEmpty", (input.value as? String)?.isEmpty == false)
        observe("prefix", (input.value as? String)?.hasPrefix("When did I finish") == true)
        observe("sameWidth", (input.value as? String)?.utf8.count == "When did I finish it?".utf8.count)
        observe("suffix", (input.value as? String)?.hasSuffix("finish it?") == true)
        observe("trimmed", (input.value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == "When did I finish it?")
        observe("keyboard", app.buttons["Dismiss keyboard"].exists)
        observe("beforeError", app.buttons["Retry draft save"].exists)
        observe("beforeAlert", app.alerts.firstMatch.exists)
        tap(app, "Send")
        let answer = app.staticTexts["This task has no recorded completion time."]
        let found = answer.waitForExistence(timeout: 10)
        observe("original", found)
        observe("alert", app.alerts.firstMatch.exists)
        observe("recovery", app.buttons["Reload / Check Again"].exists)
        observe("draftError", app.buttons["Retry draft save"].exists)
        observe("sendDisabled", app.buttons["Send"].firstMatch.exists && !app.buttons["Send"].firstMatch.isEnabled)
        inspectThread(app, stage: "after")
        if !found && !app.alerts.firstMatch.exists && app.buttons["Dismiss keyboard"].firstMatch.exists {
            app.buttons["Dismiss keyboard"].firstMatch.tap()
            inspectThread(app, stage: "dismissed")
        }
        XCTAssertTrue(found)
        XCTAssertTrue(exact)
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
