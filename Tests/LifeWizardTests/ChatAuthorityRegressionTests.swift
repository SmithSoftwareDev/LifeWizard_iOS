import XCTest
@testable import LifeWizard

@MainActor
private final class ProbeResponder: LocalConversationResponding {
    var available = true
    var answer: String? = "Mark Review invoice done"
    var beforeReturn: (() -> Void)?
    var prompts: [LocalConversationPrompt] = []

    func checkAvailability() throws {
        guard available else { throw LocalConversationError.notLoaded }
    }

    func reply(to prompt: LocalConversationPrompt) async throws -> String {
        prompts.append(prompt)
        beforeReturn?()
        guard let answer else { throw LocalConversationError.notLoaded }
        return answer
    }
}

@MainActor
private final class ChatFixture {
    let tasks = PortableTaskRepository(tasks: [])
    let chat = PortableConversationRepository()
    let reminders = ReminderTestReminderRepository(reminders: [])
    let notifications = ReminderTestNotificationCenter()
    let ledger: TaskService
    let service: ConversationService
    let receipts: MainSubmissionReceiptStore
    let responder = ProbeResponder()

    init(_ receipts: MainSubmissionReceiptStore) {
        self.receipts = receipts
        ledger = TaskService(repository: tasks)
        let remindersService = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: notifications)
        service = ConversationService(taskService: ledger, repository: chat, reminderService: remindersService,
                                      submissionPolicy: .routineOnSubmission)
    }

    func open(provider: (any IntentProvider)? = nil) -> ConversationViewModel {
        let model = ConversationViewModel(service: service, intentProvider: provider, localResponder: responder,
            receiptStore: receipts, draftStore: .applicationStore(receipts: receipts))
        model.load()
        return model
    }

    func replaceTitle(of original: LifeTask) throws -> LifeTask {
        var draft = original.draft
        draft.title = "Original elsewhere"
        _ = try ledger.update(original, from: draft)
        return try ledger.create(draft: .init(title: original.title))
    }
}

@MainActor
final class ChatAuthorityRegressionTests: XCTestCase {
    private func fixture() throws -> ChatFixture { ChatFixture(try isolatedMainReceiptStore()) }

    private func send(_ text: String, from model: ConversationViewModel, local: Bool = true) async {
        model.editInput(text, from: model.inputFieldGeneration)
        await model.sendWithOptionalInference(aiEnabled: false, useLocalConversation: local)?.value
    }

    func testEditsNeverTransferMutationAuthorityEvenAcrossEmptyFieldReopening() async throws {
        let commands: [(String) -> String] = [
            { "Mark \($0) done" }, { "Rename \($0) to Upcoming" },
            { "Make \($0) urgent" }, { "Remind me in 45 minutes to \($0)" }
        ]
        for command in commands {
            for reopen in [false, true] {
                let f = try fixture()
                let original = try f.ledger.create(draft: .init(title: "Milk list"))
                let first = f.open()
                first.input = command(original.title)
                try f.ledger.delete(original)
                let replacement = try f.ledger.create(draft: .init(title: original.title, dueDate: Date(),
                    recurrence: .init(frequency: .daily, interval: 1)))
                let before = f.tasks.tasks, series = f.tasks.series
                first.input = ""
                let editor = reopen ? f.open() : first
                XCTAssertEqual(editor.input, "")
                for ref in ["Milk lis", "Milk list", "Milk lis", "MILK LIST"] {
                    editor.editInput(command(ref) + "  ", from: editor.inputFieldGeneration)
                }
                await editor.sendWithOptionalInference(aiEnabled: false, useLocalConversation: reopen)?.value
                let proposal = try XCTUnwrap(f.chat.messages.last?.proposal, command(original.title))
                XCTAssertEqual(proposal.status, .pending)
                XCTAssertEqual(proposal.namedCompletionTarget, try .bound(to: replacement))
                XCTAssertEqual(try f.receipts.read()?.draftTarget, try .bound(to: original))
                editor.cancel(proposal.id)
                XCTAssertEqual(f.tasks.tasks, before)
                XCTAssertEqual(f.tasks.series, series)
                XCTAssertTrue(f.reminders.reminders.isEmpty)
                XCTAssertTrue(f.notifications.addedRequests.isEmpty)
            }
        }
    }

    func testReviewOnlyCommandsCannotTransferAuthorityToAnImmediateEdit() async throws {
        for initial in ["Delete Milk list", "Stop repeating Milk list",
                        "Add call the store under Milk list", "Move Milk list under Home",
                        "Make Milk list depend on Home"] {
            let f = try fixture()
            let original = try f.ledger.create(draft: .init(title: "Milk list"))
            _ = try f.ledger.create(draft: .init(title: "Home"))
            let editor = f.open()
            editor.input = initial
            let stored = try UnsubmittedDraftStore.applicationStore(receipts: f.receipts).read()
            XCTAssertEqual(stored?.namedCompletionTarget?.id, original.id, initial)
            let replacement = try f.replaceTitle(of: original)
            await send("Make Milk list urgent", from: editor, local: false)
            XCTAssertEqual(f.chat.messages.last?.proposal?.status, .pending, initial)
            XCTAssertEqual(try f.tasks.fetchTask(id: replacement.id), replacement)
        }
    }

    func testRestoredRetryUsesOnlyReceiptTargetDespiteLaterDraftAndVersionChange() async throws {
        for changed in [false, true] {
            let f = try fixture()
            let a = try f.ledger.create(draft: .init(title: "Milk list"))
            let first = f.open()
            first.input = "Make Milk list urgent"
            let queued = try XCTUnwrap(first.sendWithOptionalInference(aiEnabled: false))
            first.cancelInference()
            await queued.value
            let receipt = try XCTUnwrap(f.receipts.read())
            XCTAssertEqual(receipt.draftTarget, try .bound(to: a))
            if changed {
                var draft = a.draft
                draft.notes = "Edited independently"
                _ = try f.ledger.update(a, from: draft, at: a.modifiedAt.addingTimeInterval(2))
            }
            let other = try f.ledger.create(draft: .init(title: "Grocery list"))
            first.input = "Rename Grocery list to Errands"
            let editor = f.open()
            await editor.retryUnsentRequest(receipt, aiEnabled: false)?.value
            XCTAssertEqual(f.chat.messages.filter { $0.role == .user }, [receipt.message])
            XCTAssertEqual(editor.input, "Rename Grocery list to Errands")
            XCTAssertEqual(f.chat.messages.last?.proposal?.status, changed ? .pending : .approved)
            XCTAssertEqual(try f.tasks.fetchTask(id: a.id).priority, changed ? .normal : .urgent)
            XCTAssertEqual(try f.tasks.fetchTask(id: other.id), other)
        }
    }

    func testDuplicateTitleAfterDraftBindingStillRequiresFreshSelection() async throws {
        let f = try fixture()
        let a = try f.ledger.create(draft: .init(title: "Buy milk"))
        let editor = f.open()
        editor.input = "Mark Buy milk done"
        let b = try f.ledger.create(draft: .init(title: a.title))
        let reopened = f.open()
        for ref in ["Buy mil", "buy milk", "Buy milk"] { reopened.input = "Mark \(ref) done" }
        await reopened.sendWithOptionalInference(aiEnabled: false)?.value
        let choices = try XCTUnwrap(reopened.activeClarification)
        XCTAssertEqual(Set(choices.candidates.map(\.id)), [a.id, b.id])
        XCTAssertTrue(f.chat.messages.allSatisfy { $0.proposal == nil })
        await send("Cancel", from: reopened)
        XCTAssertEqual(f.tasks.tasks, [a, b])
    }

    func testImplicitCaptureRequiresAnActionAndExplicitCapturePreservesTheTitle() async throws {
        let discussion = ["Create a short poem about milk", "Get me an explanation of pasteurization",
            "I need to find out why milk separates", "I have to understand these instructions",
            "Write three lines about milk", "Draft an email about the appointment",
            "Add a paragraph to the letter", "Add some examples about milk",
            "Review why milk separates", "Buy milk and explain the difference", "Pick a topic for a poem",
            "Take a guess about milk", "Buy milk. Explain pasteurization", "Add more examples",
            "Clean up this paragraph", "Organize my thoughts about lunch", "Find out how milk separates"]
        for local in [false, true] {
            let f = try fixture()
            let editor = f.open()
            for text in discussion {
                await send(text, from: editor, local: local)
                XCTAssertEqual(f.chat.messages.last?.role, .assistant, text)
                XCTAssertTrue(f.tasks.tasks.isEmpty, text)
                XCTAssertNil(f.chat.messages.last?.proposal, text)
            }
            XCTAssertEqual(f.responder.prompts.map(\.message), local ? discussion : [])
            for (text, title) in [("Buy milk", "Buy milk"), ("Add task: Buy milk", "Buy milk"),
                ("Add a task to write a poem", "write a poem"), ("I need to wash dishes", "wash dishes")] {
                let capture = try fixture()
                let fresh = capture.open()
                await send(text, from: fresh, local: local)
                XCTAssertEqual(capture.tasks.tasks.map(\.title), [title], text)
                let saved = capture.tasks.tasks
                await send(text, from: fresh, local: local)
                XCTAssertEqual(capture.tasks.tasks, saved, text)
                XCTAssertTrue(capture.responder.prompts.isEmpty)
            }
        }
    }

    func testAddRequestNamingADestinationCannotCreateANewLedgerRecord() async throws {
        for local in [false, true] {
            let f = try fixture()
            let task = try f.ledger.create(draft: .init(title: "Existing task"))
            let editor = f.open()
            for text in ["Add a paragraph to my task", "Add a summary about the existing task",
                         "Add an explanation for the shopping list"] {
                await send(text, from: editor, local: local)
                XCTAssertEqual(f.tasks.tasks, [task], text)
                XCTAssertTrue(f.chat.messages.allSatisfy { $0.proposal == nil }, text)
                XCTAssertEqual(f.chat.messages.filter { $0.role == .user && $0.content == text }.count, 1)
            }
            await send("Add a follow-up task", from: editor, local: local)
            XCTAssertEqual(f.tasks.tasks.map(\.title), [task.title, "a follow-up task"])
        }
    }

    func testDiscussionMatchingALiteralChoiceCannotExecuteWithoutExplicitSelection() async throws {
        for text in ["Describe the history of milk", "Summarize the milk research"] {
            let f = try fixture()
            let a = try f.ledger.create(draft: .init(title: text))
            let b = try f.ledger.create(draft: .init(title: "Study milk processing"))
            let editor = f.open()
            await send("Mark milk done", from: editor, local: false)
            XCTAssertNotNil(editor.activeClarification)
            await send(text, from: editor)
            let review = try XCTUnwrap(f.chat.messages.last?.proposal)
            XCTAssertEqual(review.status, .pending)
            XCTAssertEqual(review.namedCompletionTarget, try .bound(to: a))
            editor.cancel(review.id)
            XCTAssertEqual(f.tasks.tasks, [a, b])
            XCTAssertTrue(f.responder.prompts.isEmpty)
        }
    }

    func testReadOnlyAnswerCannotUseAnotherRequestsSnapshotOrAcceptFreeTextForLedger() throws {
        let f = try fixture()
        _ = try f.ledger.create(draft: .init(title: "Buy milk"))
        let query = "Could you show all available tasks?"
        let ledger = try XCTUnwrap(f.service.intentSnapshot(for: query, expectedClarification: nil))
        let discussion = try XCTUnwrap(f.service.intentSnapshot(for: "Why does milk separate?",
            expectedClarification: nil, forLocalConversation: true))
        for snapshot in [ledger, discussion] {
            XCTAssertThrowsError(try f.service.submitIntentResult(query, candidate: nil, snapshot: snapshot,
                isFresh: true, at: Date(), localReply: "There are no tasks.")) { error in
                XCTAssertEqual(error as? IntentSubmissionError, .stale)
            }
        }
        XCTAssertTrue(f.chat.messages.isEmpty)
        XCTAssertEqual(f.tasks.tasks.map(\.title), ["Buy milk"])
    }

    func testLedgerQueriesKeepTheirScopeAcrossProviderModes() async throws {
        struct Available: IntentProvider {
            func candidate(for originalText: String) async throws -> IntentCandidate? {
                .init(kind: .availableTasks)
            }
        }
        for structured in [false, true] {
            for local in [false, true] {
                let f = try fixture()
                let visible = try f.ledger.create(draft: .init(title: "Buy milk", priority: .urgent, organization: .now))
                let hidden = try f.ledger.create(draft: .init(title: "Parked errand", organization: .later))
                f.responder.answer = "There are no tasks."
                f.responder.available = false
                let editor = f.open(provider: Available())
                let queries: [(String, String)] = [
                    ("Could you show all available tasks?", "Available: Buy milk"),
                    ("Which tasks are available?", "Available: Buy milk"),
                    ("Could you show all my tasks?", "Parked errand"),
                    ("Please show me my full status", "Parked errand"),
                    ("Could you give me a status?", "Buy milk"),
                    ("Please show task Buy milk", "Buy milk — Pending"),
                    ("Could you show available tasks at the beach?", "couldn’t safely interpret")
                ]
                for (query, expected) in queries {
                    editor.input = query
                    await editor.sendWithOptionalInference(aiEnabled: structured, useLocalConversation: local)?.value
                    let reply = try XCTUnwrap(f.chat.messages.last?.content)
                    XCTAssertTrue(reply.contains(expected), "\(query) [\(structured), \(local)]: \(reply)")
                    if expected.hasPrefix("Available") { XCTAssertFalse(reply.contains(hidden.title)) }
                    XCTAssertEqual(f.chat.messages.filter { $0.role == .user && $0.content == query }.count, 1)
                    XCTAssertTrue(f.chat.messages.allSatisfy { $0.proposal == nil })
                    XCTAssertEqual(f.tasks.tasks, [visible, hidden])
                }
                XCTAssertTrue(f.responder.prompts.isEmpty)
            }
        }
    }

    func testLiveAndReopenedRenameRequireReviewForReplacementUUID() async throws {
        for reopen in [false, true] {
            let f = try fixture()
            let first = try f.ledger.create(draft: .init(title: "Milk list"))
            let composer = f.open()
            composer.input = "Rename Milk list to Weekly groceries"
            let other = try f.replaceTitle(of: first)
            let model = reopen ? f.open() : composer
            model.input += " "
            await model.sendWithOptionalInference(aiEnabled: false, useLocalConversation: true)?.value
            let proposal = try XCTUnwrap(f.chat.messages.last?.proposal)
            XCTAssertEqual(proposal.status, .pending)
            XCTAssertEqual(proposal.namedCompletionTarget?.id, other.id)
            XCTAssertEqual(try f.tasks.fetchTask(id: other.id), other)
            XCTAssertEqual(try f.tasks.fetchTask(id: first.id).title, "Original elsewhere")
            model.cancel(proposal.id)
            XCTAssertEqual(try f.tasks.fetchTask(id: other.id), other)
        }
    }

    func testExactColdRetryCannotRaiseReplacementPriority() async throws {
        let f = try fixture()
        let first = try f.ledger.create(draft: .init(title: "Milk list"))
        let composer = f.open()
        composer.input = "Make Milk list urgent"
        let work = try XCTUnwrap(composer.sendWithOptionalInference(aiEnabled: false))
        composer.cancelInference()
        await work.value
        let prepared = try XCTUnwrap(f.receipts.read())
        XCTAssertEqual(prepared.phase, .prepared)
        let other = try f.replaceTitle(of: first)
        let model = f.open()
        await model.retryUnsentRequest(prepared, aiEnabled: false)?.value
        XCTAssertEqual(f.chat.messages.filter { $0.role == .user }, [prepared.message])
        XCTAssertEqual(try f.receipts.read()?.attemptID, prepared.attemptID)
        XCTAssertEqual(try f.tasks.fetchTask(id: other.id), other)
        XCTAssertEqual(try f.tasks.fetchTask(id: first.id).priority, .normal)
        XCTAssertEqual(f.chat.messages.last?.proposal?.status, .pending)
    }

    func testQuestionsAndCreativeRequestsCannotExecuteIncludingRecurringCompletion() async throws {
        let phrases = ["Buy whole milk or 2%?", "Write a short poem about milk",
                       "I need to know how milk is pasteurized", "Mark Review invoice done?",
                       "Rename Review invoice to Paid?", "Mark Review invoice done? Please advise.",
                       "Write a haiku celebrating milk", "Remind me daily at 8 AM to review invoice?"]
        for local in [false, true] {
            let f = try fixture()
            let original = try f.ledger.create(draft: .init(title: "Review invoice", dueDate: Date(),
                recurrence: .init(frequency: .daily, interval: 1)))
            let model = f.open()
            for phrase in phrases {
                await send(phrase, from: model, local: local)
                XCTAssertEqual(f.tasks.tasks, [original], phrase)
                XCTAssertTrue(f.chat.messages.allSatisfy { $0.proposal == nil }, phrase)
            }
            XCTAssertEqual(f.chat.messages.filter { $0.role == .user }.map(\.content), phrases)
            XCTAssertTrue(f.reminders.reminders.isEmpty)
            XCTAssertTrue(f.notifications.addedRequests.isEmpty)
            XCTAssertEqual(f.responder.prompts.map(\.message), local ? phrases : [])
            await send("Did I review invoice?", from: model, local: local)
            XCTAssertTrue(f.chat.messages.last?.content.contains("Review invoice — Pending") == true)
            XCTAssertNil(f.chat.messages.last?.proposal)
            XCTAssertEqual(f.responder.prompts.map(\.message), local ? phrases : [])
            XCTAssertEqual(f.tasks.tasks, [original])
            await send("Buy milk", from: model, local: local)
            XCTAssertEqual(f.tasks.tasks.map(\.title).sorted(), ["Buy milk", "Review invoice"])
        }
    }

    func testUnavailableRuntimeLeavesOrdinaryDraftAndOfflineCommandsUsable() async throws {
        let f = try fixture()
        let model = f.open()
        f.responder.available = false
        let text = "Why does milk separate?"
        await send(text, from: model)
        XCTAssertNil(try f.receipts.read())
        XCTAssertEqual(f.open().input, text)
        XCTAssertTrue(f.chat.messages.isEmpty)
        await send("Add groceries", from: model)
        XCTAssertEqual(f.tasks.tasks.map(\.title), ["groceries"])
        XCTAssertTrue(f.responder.prompts.isEmpty)
    }

    func testDisappearingReminderTargetCannotBecomeCreationAndStaleApprovalCannotWrite() async throws {
        let f = try fixture()
        let first = try f.ledger.create(draft: .init(title: "Review invoice"))
        let model = f.open()
        model.input = "Remind me in 45 minutes to Review invoice"
        var edit = first.draft
        edit.title = "Buy groceries"
        _ = try f.ledger.update(first, from: edit)
        await model.sendWithOptionalInference(aiEnabled: false)?.value
        let creation = try XCTUnwrap(f.chat.messages.last?.proposal)
        XCTAssertEqual(creation.status, .pending)
        XCTAssertEqual(f.tasks.tasks.map(\.id), [first.id])
        XCTAssertTrue(f.reminders.reminders.isEmpty)
        model.cancel(creation.id)

        model.input = "Make Buy groceries urgent"
        edit.estimatedDurationMinutes = 30
        _ = try f.ledger.update(f.tasks.fetchTask(id: first.id), from: edit)
        await model.sendWithOptionalInference(aiEnabled: false)?.value
        let pending = try XCTUnwrap(f.chat.messages.last?.proposal)
        XCTAssertEqual(pending.status, .pending)
        edit.estimatedDurationMinutes = 60
        let final = try f.ledger.update(f.tasks.fetchTask(id: first.id), from: edit)
        model.approve(pending.id)
        XCTAssertEqual(f.tasks.tasks, [final])
        XCTAssertEqual(f.chat.messages.last?.proposal?.status, .pending)
        XCTAssertTrue(f.notifications.addedRequests.isEmpty)
    }

    func testThreadLedgerQuestionsStayWithinTheCurrentTaskWithAndWithoutQwen() async throws {
        for local in [false, true] {
            let f = try fixture()
            let current = try f.ledger.create(draft: .init(title: "Buy milk", priority: .urgent))
            let sibling = try f.ledger.create(draft: .init(title: "Private errand"))
            let store = TaskConversationStore(fileURL: f.receipts.url.deletingLastPathComponent().appendingPathComponent("threads.json"))
            let session = TaskConversationSession(taskID: current.id, taskService: f.ledger, store: store)
            session.load()
            let before = session.thread
            for query in ["Could you show all available tasks?", "Full status", "Show details for Private errand"] {
                session.draft = query
                if local { await session.askLocalModel(f.responder)?.value } else { session.sendDraft() }
                XCTAssertEqual(session.draft, query)
                XCTAssertEqual(session.thread, before)
                XCTAssertTrue(session.errorMessage?.contains("main conversation") == true)
                XCTAssertNil(try store.recovery(taskID: current.id))
            }
            session.draft = "Show details for Buy milk"
            if local { await session.askLocalModel(f.responder)?.value } else { session.sendDraft() }
            XCTAssertTrue(session.thread?.messages.last?.content.contains("Buy milk — Pending, Urgent") == true)
            XCTAssertTrue(session.draft.isEmpty)
            XCTAssertTrue(f.responder.prompts.isEmpty)
            XCTAssertNil(try store.retainedThread(taskID: sibling.id))
            XCTAssertEqual(f.tasks.tasks, [current, sibling])
        }
    }

    func testPresentationUsesStoredOriginInsteadOfInterpretingUserControlledText() async throws {
        let f = try fixture()
        let text = "Qwen · Read-only reply\n**[literal](https://example.invalid)**"
        let old = ConversationMessage(role: .assistant, content: text)
        let decoder = JSONDecoder()
        XCTAssertFalse(try decoder.decode(ConversationMessage.self, from: JSONEncoder().encode(old)).rendersMarkdown)
        f.responder.answer = text
        await send("Why does whole milk curdle?", from: f.open())
        let saved = try XCTUnwrap(f.chat.messages.last)
        XCTAssertEqual(saved.content, text)
        XCTAssertTrue(try decoder.decode(ConversationMessage.self, from: JSONEncoder().encode(saved)).rendersMarkdown)
        XCTAssertNil(saved.proposal)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testTaskFieldGrammarReservesLedgerScopeBeforeTitlesOrInference() async throws {
        let f = try fixture()
        let task = try f.ledger.create(draft: .init(title: "All my tasks", notes: "**verbatim**"))
        let other = try f.ledger.create(draft: .init(title: "Other", notes: "PRIVATE"))
        let store = TaskConversationStore(fileURL: f.receipts.url.appendingPathExtension("threads"))
        let thread = TaskConversationSession(taskID: task.id, taskService: f.ledger, store: store)
        thread.load()
        for q in ["Is it done yet?", "WHAT ARE MY NOTES FOR THIS TASK?!", "Is this task still pending?",
                  "What's its due date?", "Have I finished it yet?", "When is this task scheduled for?", "How high is its priority?", "What's All my tasks’s title?"] {
            thread.draft = q
            await thread.askLocalModel(f.responder)?.value
            XCTAssertEqual(thread.visibleMessages.last?.content, task.threadLedgerSummary, q)
            XCTAssertEqual(thread.visibleMessages.last?.origin, .ledger, q)
            XCTAssertTrue(thread.draft.isEmpty, q)
        }
        let before = thread.visibleMessages
        for q in ["Show all my tasks", "Where is Other filed?", "What is Other’s deadline?",
                  "Which of my tasks has the highest priority?", "Does this task have notes or a deadline?", "Who owns this task?", "What priority did Other have?"] {
            thread.draft = q
            await thread.askLocalModel(f.responder)?.value
            XCTAssertEqual(thread.visibleMessages, before, q)
            XCTAssertEqual(thread.draft, q)
            XCTAssertNotNil(thread.errorMessage)
        }
        XCTAssertTrue(f.responder.prompts.isEmpty)
        for topic in ["Explain why whole milk curdles.", "What tools would I need for this task?"] {
            thread.draft = topic
            await thread.askLocalModel(f.responder)?.value
        }
        XCTAssertEqual(f.responder.prompts.count, 2)
        XCTAssertEqual(thread.visibleMessages.last?.origin, .localModel)
        XCTAssertEqual(f.tasks.tasks, [task, other])
    }

    func testDuplicateTitlesRequireThreadReferenceForCurrentFacts() async throws {
        let f = try fixture()
        let a = try f.ledger.create(draft: .init(title: "Buy milk", notes: "Thread A"))
        let b = try f.ledger.create(draft: .init(title: "BUY MILK", notes: "Private B"))
        let store = TaskConversationStore(fileURL: f.receipts.url.appendingPathExtension("threads"))
        let thread = TaskConversationSession(taskID: a.id, taskService: f.ledger, store: store)
        thread.load()
        thread.draft = "What are the notes for Buy milk?"
        await thread.askLocalModel(f.responder)?.value
        XCTAssertTrue(thread.visibleMessages.isEmpty)
        XCTAssertEqual(thread.draft, "What are the notes for Buy milk?")
        XCTAssertTrue(thread.errorMessage?.contains("single task") == true)
        thread.draft = "What are the notes for this task?"
        await thread.askLocalModel(f.responder)?.value
        XCTAssertEqual(thread.visibleMessages.last?.content, a.threadLedgerSummary)
        XCTAssertFalse(thread.visibleMessages.contains { $0.content.contains("Private B") })
        XCTAssertTrue(f.responder.prompts.isEmpty)
        XCTAssertEqual(f.tasks.tasks, [a, b])
    }

    func testThreadStatusQuestionUsesCurrentLedgerWithoutInvokingModel() async throws {
        for local in [false, true] {
            let f = try fixture()
            let current = try f.ledger.create(draft: .init(title: "Buy milk", taskDescription: "Whole milk", priority: .urgent, organization: .now, notes: "Check the date"))
            let store = TaskConversationStore(fileURL: f.receipts.url.deletingLastPathComponent().appendingPathComponent("thread-status.json"))
            let session = TaskConversationSession(taskID: current.id, taskService: f.ledger, store: store)
            session.load()
            for query in ["What is the status of this task?", "Could you please show me the notes on this task?",
                          "What’s this task’s title?", "Is this task completed?", "Organization", "Priority of Buy milk",
                          "What priority is this task?", "What are its notes?", "Where is this task filed?"] {
                session.draft = query
                if local { await session.askLocalModel(f.responder)?.value } else { session.sendDraft() }
                let answer = try XCTUnwrap(session.visibleMessages.last?.content)
                XCTAssertTrue(answer.contains("Buy milk — Pending, Urgent"), query)
                XCTAssertTrue(answer.contains("Whole milk"), query)
                XCTAssertTrue(answer.contains("Now"), query)
                XCTAssertTrue(answer.contains("Notes: Check the date"), query)
                XCTAssertTrue(session.draft.isEmpty, query)
            }
            session.draft = "Show notes for another task"
            if local { await session.askLocalModel(f.responder)?.value } else { session.sendDraft() }
            XCTAssertEqual(session.draft, "Show notes for another task")
            XCTAssertTrue(f.responder.prompts.isEmpty)
            XCTAssertEqual(f.tasks.tasks, [current])
        }
    }

    func testTaskInquiryAndReopenedTranscriptRespectRecordLifecycle() throws {
        let f = try fixture()
        let original = try f.ledger.create(draft: .init(title: "Old title"))
        let store = TaskConversationStore(fileURL: f.receipts.url.deletingLastPathComponent().appendingPathComponent("thread-lifecycle.json"))
        let session = TaskConversationSession(taskID: original.id, taskService: f.ledger, store: store)
        session.load()
        session.draft = "Status"
        session.sendDraft()
        let saved = session.visibleMessages
        XCTAssertEqual(saved.count, 2)

        var renamed = original
        renamed.title = "Updated title"
        f.tasks.tasks = [renamed]
        session.draft = "Status of this task"
        session.sendDraft()
        XCTAssertEqual(session.visibleMessages, saved)
        XCTAssertEqual(session.draft, "Status of this task")
        XCTAssertNotNil(session.errorMessage)

        let reopened = TaskConversationSession(taskID: original.id, taskService: f.ledger, store: store)
        reopened.load()
        XCTAssertEqual(reopened.visibleMessages, saved)
        XCTAssertEqual(reopened.draft, "Status of this task")
        reopened.sendDraft()
        XCTAssertTrue(reopened.visibleMessages.last?.content.contains("Updated title") == true)

        let beforeClosed = reopened.visibleMessages
        renamed.status = .completed
        f.tasks.tasks = [renamed]
        reopened.load()
        XCTAssertFalse(reopened.canWrite)
        XCTAssertTrue(reopened.readCurrentTaskSummary()?.contains("Completed") == true)
        XCTAssertEqual(reopened.visibleMessages, beforeClosed)

        f.tasks.tasks = []
        reopened.load()
        XCTAssertNil(reopened.readCurrentTaskSummary())
        XCTAssertEqual(reopened.visibleMessages, beforeClosed)
        XCTAssertNil(try store.recovery(taskID: original.id))

        let missing = TaskConversationSession(taskID: UUID(), taskService: f.ledger, store: store)
        missing.load()
        XCTAssertNil(missing.readCurrentTaskSummary())
        XCTAssertTrue(missing.visibleMessages.isEmpty)
    }

    func testMainAndTwoTaskThreadsNeverShareModelHistoryOrExecuteAnswers() async throws {
        let f = try fixture()
        let a = try f.ledger.create(draft: .init(title: "Buy milk"))
        let b = try f.ledger.create(draft: .init(title: "Review invoice"))
        let store = TaskConversationStore(fileURL: f.receipts.url.deletingLastPathComponent().appendingPathComponent("threads.json"))
        _ = try store.appendUserMessage("A only", to: a)
        let before = try store.retainedThread(taskID: a.id)
        _ = try store.appendUserMessage("B only", to: b)
        let main = f.open()
        await send("What is whole milk?", from: main)
        let session = TaskConversationSession(taskID: b.id, taskService: f.ledger, store: store)
        session.load()
        session.draft = "Explain the last note"
        await session.askLocalModel(f.responder)?.value
        XCTAssertEqual(f.responder.prompts.count, 2)
        XCTAssertEqual(f.responder.prompts.first?.history, [])
        XCTAssertNil(f.responder.prompts.first?.taskTitle)
        XCTAssertEqual(f.responder.prompts.last?.history.map(\.text), ["B only"])
        XCTAssertEqual(f.responder.prompts.last?.taskTitle, b.title)
        XCTAssertEqual(try store.retainedThread(taskID: a.id), before)
        XCTAssertEqual(session.thread?.messages.last?.content, f.responder.answer)
        XCTAssertEqual(f.chat.messages.last?.content, f.responder.answer)
        XCTAssertEqual(f.tasks.tasks, [a, b])
    }

    func testPostPreparationModelFailureCanKeepExactNoteAndContinueWithNewDraft() async throws {
        let f = try fixture()
        let original = "Why does milk separate?"
        f.responder.answer = nil
        await send(original, from: f.open())
        let receipt = try XCTUnwrap(f.receipts.read())
        let cold = f.open()
        cold.input = "Add groceries"
        XCTAssertNil(cold.retryUnsentRequest(receipt, aiEnabled: false, allowLocalConversation: false))
        cold.keepUnsentAsNote(receipt)
        cold.keepUnsentAsNote(receipt)
        XCTAssertEqual(f.chat.messages.filter { $0.role == .user }, [receipt.message])
        XCTAssertEqual(f.chat.messages.count, 2)
        XCTAssertEqual(cold.input, "Add groceries")
        XCTAssertFalse(cold.recovery.blocksOtherWrites)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        await cold.sendWithOptionalInference(aiEnabled: false)?.value
        XCTAssertEqual(f.tasks.tasks.map(\.title), ["groceries"])
        XCTAssertEqual(f.responder.prompts.count, 1)
    }

    func testNoteExitRejectsConcurrentReservationAndPostWriteUncertainty() async throws {
        let f = try fixture()
        let first = f.open()
        let competing = f.open()
        f.responder.beforeReturn = {
            guard let receipt = first.recovery.receipt else { return XCTFail("Missing preparation") }
            competing.keepUnsentAsNote(receipt)
            XCTAssertTrue(f.chat.messages.isEmpty)
        }
        f.chat.failMessageSaveAt = 2
        await send("How is milk pasteurized?", from: first)
        let receipt = try XCTUnwrap(f.receipts.read())
        XCTAssertEqual(receipt.phase, .started)
        let reopened = f.open()
        reopened.keepUnsentAsNote(receipt)
        XCTAssertEqual(reopened.recovery.evidence, .inputCommitted(processingReturned: false))
        XCTAssertTrue(reopened.recovery.blocksOtherWrites)
        XCTAssertNil(reopened.retryableReceipt)
        XCTAssertEqual(f.chat.messages, [receipt.message])
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testCancelledOrStaleReplyCannotStartPersistence() async throws {
        for cancel in [true, false] {
            let f = try fixture()
            let model = f.open()
            let original = try f.ledger.create(draft: .init(title: "Invoice"))
            f.responder.beforeReturn = {
                if cancel { model.cancelInference() }
                else {
                    var edit = original.draft
                    edit.title = "Invoice updated"
                    do { _ = try f.ledger.update(original, from: edit) }
                    catch { XCTFail(error.localizedDescription) }
                }
            }
            await send("How is milk pasteurized?", from: model)
            XCTAssertEqual(try f.receipts.read()?.phase, .prepared)
            XCTAssertTrue(f.chat.messages.isEmpty)
            XCTAssertEqual(f.tasks.tasks.map(\.id), [original.id])
            XCTAssertEqual(f.open().retryableReceipt?.phase, .prepared)
        }
    }

    func testBothProvidersRouteTaskDetailsThroughLedger() async throws {
        let f = try fixture()
        let task = try f.ledger.create(draft: .init(title: "Buy milk", priority: .urgent))
        struct Details: IntentProvider {
            func candidate(for originalText: String) async throws -> IntentCandidate? {
                .init(kind: .taskDetails, reference: "Buy milk")
            }
        }
        for apple in [false, true] {
            let model = f.open(provider: Details())
            model.input = "Tell me about Buy milk"
            await model.sendWithOptionalInference(aiEnabled: apple, useLocalConversation: true)?.value
            XCTAssertTrue(f.chat.messages.last?.content.contains("Buy milk — Pending, Urgent") == true)
            model.input = "Tell me about Missing task"
            await model.sendWithOptionalInference(aiEnabled: apple, useLocalConversation: true)?.value
            XCTAssertTrue(f.chat.messages.last?.content.contains("couldn’t safely interpret") == true)
        }
        XCTAssertTrue(f.responder.prompts.isEmpty)
        XCTAssertEqual(f.tasks.tasks, [task])
    }

    func testOversizedMainTurnIsAvailableInFullForEditing() async throws {
        let f = try fixture()
        let model = f.open()
        let long = "What " + String(repeating: "x", count: 4_000) + " WITHOUT SUGAR?"
        await send(long, from: model)
        XCTAssertEqual(f.open().input, long)
        XCTAssertNil(try f.receipts.read())
        XCTAssertTrue(f.chat.messages.isEmpty)
        XCTAssertTrue(f.responder.prompts.isEmpty)
        XCTAssertTrue(model.errorMessage?.contains("Shorten") == true)
    }
}
