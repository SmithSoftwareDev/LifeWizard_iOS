import Foundation
import XCTest
@testable import LifeWizard

/// Faults wrap actual production atomic writes and real disk reads. No second
/// executor or replacement conversation repository is used.
private final class RecoveryDiskFaults {
    enum Mode { case normal, prepare, preparedThenThrow, beforeTranscript, committedThenThrow, unknown, unknownAbsent, cleanup, cleanedThenThrow, partial, mismatch, mismatchID, wrongTask }
    var mode = Mode.normal
    var unreadable = false
    var transcriptUnreadable = false
    var failNextRead = false
    let transcript: URL
    let live = TaskConversationIO.live(.default)
    init(_ transcript: URL) { self.transcript = transcript }

    var io: TaskConversationIO {
        TaskConversationIO(read: { [self] url in
            if unreadable || failNextRead || (transcriptUnreadable && url == transcript) {
                failNextRead = false
                throw CocoaError(.fileReadNoPermission)
            }
            return try live.read(url)
        }, replace: { [self] data, url in
            if url != transcript {
                let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                let count = (object["attempts"] as! [[String: Any]]).count
                if mode == .prepare && count > 0 { throw CocoaError(.fileWriteNoPermission) }
                if mode == .cleanup && count == 0 { throw CocoaError(.fileWriteNoPermission) }
                try live.replace(data, url)
                if mode == .preparedThenThrow && count > 0 { throw CocoaError(.fileWriteUnknown) }
                if mode == .cleanedThenThrow && count == 0 { throw CocoaError(.fileWriteUnknown) }
                return
            }
            if mode == .beforeTranscript { throw CocoaError(.fileWriteNoPermission) }
            if mode == .unknownAbsent { unreadable = true; throw CocoaError(.fileWriteUnknown) }
            if mode == .partial || mode == .mismatch || mode == .mismatchID || mode == .wrongTask {
                var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                var threads = object["threads"] as! [[String: Any]]
                var messages = threads[0]["messages"] as! [[String: Any]]
                if mode == .partial { messages.removeLast() }
                if mode == .mismatch { messages[messages.count - 1]["content"] = "Contradictory response" }
                if mode == .mismatchID { messages[messages.count - 1]["id"] = UUID().uuidString }
                if mode == .wrongTask { threads[0]["taskID"] = UUID().uuidString }
                threads[0]["messages"] = messages
                object["threads"] = threads
                try live.replace(JSONSerialization.data(withJSONObject: object), url)
                throw CocoaError(.fileWriteUnknown)
            }
            try live.replace(data, url)
            if mode == .unknown { unreadable = true; throw CocoaError(.fileWriteUnknown) }
            if mode == .committedThenThrow { throw CocoaError(.fileWriteUnknown) }
        })
    }
}

private final class RecoveryDirectoryFault: FileManager, @unchecked Sendable {
    var directoryCalls = 0
    var failAt: Int?
    override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                                  attributes: [FileAttributeKey: Any]? = nil) throws {
        directoryCalls += 1
        if let failAt, directoryCalls == failAt { throw CocoaError(.fileWriteNoPermission) }
        try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }
}

@MainActor
final class TaskConversationRecoveryTests: XCTestCase {
    private func fixture() throws -> (URL, LifeTask, PortableTaskRepository, RecoveryDiskFaults, TaskConversationStore, TaskConversationSession) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LW018-" + UUID().uuidString)
        let url = directory.appendingPathComponent("threads.json")
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic task"))
        let repository = PortableTaskRepository(tasks: [task])
        let faults = RecoveryDiskFaults(url)
        let store = TaskConversationStore(fileURL: url, io: faults.io)
        let session = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: repository), store: store)
        session.load()
        XCTAssertTrue(session.canWrite)
        return (directory, task, repository, faults, store, session)
    }

    func testFactualScopeMatrixAcrossProvidersAndPunctuation() async throws {
        let (directory, original, tasks, _, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = TaskService(repository: tasks)
        let sibling = try service.create(draft: .init(title: "Book flight", notes: "PRIVATE"))
        let prerequisite = try service.create(draft: .init(title: "Private prerequisite"))
        var edit = original.draft
        edit.title = "Buy milk"
        edit.notes = "Use the blue cooler"
        edit.taskDescription = "Bring an insulated bag"
        edit.priority = .urgent
        edit.dueDate = Date(timeIntervalSince1970: 100)
        edit.dependencyIDs = [prerequisite.id]
        let task = try service.update(original, from: edit)
        let session = TaskConversationSession(taskID: task.id, taskService: service, store: store)
        session.load()
        let responder = RecordingChatResponder(answer: "Synthetic topical discussion")

        // Nil means no transcript write. Otherwise require an authoritative
        // answer with the expected field, even with the provider enabled.
        let cases: [(String, String?)] = [
            ("Is it due today", "Recorded deadline:"),
            ("When’s this task due", "Deadline:"),
            ("What is its due date", "Deadline:"),
            ("Is it overdue", "This task is overdue."),
            ("What is blocking this task", "This task has an unresolved prerequisite."),
            ("Show the dependencies for this task", "This task has an unresolved prerequisite."),
            ("Have I finished it yet", "Pending"),
            ("How urgent is it now", "Urgent priority"),
            ("What is Buy milk’s title", "Buy milk"),
            ("Where is this task filed", "Inbox"),
            ("Show details for Buy milk", "Bring an insulated bag"),
            ("Any notes on Buy milk", "Use the blue cooler"),
            ("Does this task have a deadline or any notes", nil),
            ("Is Book flight due today", nil),
            ("Book flight due today", nil),
            ("Has Book flight got a deadline", nil),
            ("Does Book flight have a deadline or any notes", nil),
            ("When do I have to finish Book flight", nil),
            ("Is Book flight overdue", nil),
            ("What is blocking Book flight", nil),
            ("Have I finished Book flight yet", nil),
            ("How urgent is Book flight", nil),
            ("What is Book flight’s title", nil),
            ("Where is Book flight filed", nil),
            ("Show details for Book flight", nil),
            ("Any notes on Book flight", nil),
            ("Is the missing reservation due today", nil),
            ("Which deadline should I check", nil),
            ("Why is this task listed as completed", nil),
            ("Show all my tasks", nil),
            ("Book flight’s deadline and priority", nil),
            ("Book flight deadline and priority", nil),
            ("Has Book flight been completed and if so when", nil),
            ("Was Book flight finished; if so, list the time", nil),
            ("Was Book flight completed yesterday", nil),
            ("Book flight's priority, completion time and deadline", nil),
            ("Book flight's deadline please include the source", nil),
            ("Book flight's deadline or the priority of this task", nil),
            ("When was Book flight completed", nil),
            ("Buy milk’s deadline and priority", "Urgent priority"),
            ("Completion time and deadline of this task", "This task has no recorded completion time."),
            ("Has Buy milk been completed and if so when", "This task has no recorded completion time."),
            ("When was this task completed", "This task has no recorded completion time."),
            ("Has this task been completed and who did it", nil),
            ("Is it due next week and is Book flight overdue", nil),
            ("Is it due today and when was Book flight completed", nil),
            ("That task's deadline and priority", nil),
            ("When did I finish Book flight", nil),
            ("When did I complete Book flight", nil),
            ("What day did we check off Book flight", nil),
            ("At what time was Book flight marked done", nil),
            ("When has Book flight been finished", nil),
            ("When did I finish it", "This task has no recorded completion time."),
            ("When did I finish this task", "This task has no recorded completion time."),
            ("What time did we complete Buy milk", "This task has no recorded completion time."),
            ("On which day had this task been completed", "This task has no recorded completion time."),
            ("I finished it when", "This task has no recorded completion time."),
            ("When did I mark this task as done", "This task has no recorded completion time."),
            ("What year did I finish it", "This task has no recorded completion time."),
            ("Book flight completion history", nil),
            ("When did I finish that one", nil),
            ("When did I finish", nil),
            ("How long ago did we finish", nil),
            ("When did I finish it and what was the deadline", nil),
            ("When did I finish it the first time", nil),
            ("Did Book flight get done yesterday or earlier", nil),
            ("Who signed off Book flight", nil),
            ("When did we take care of Book flight", nil),
            ("Book flight priority", nil),
            ("What day did the update go through on this one", nil),
            ("Recall when I finished Book flight", nil),
            ("How do I look up when I finished Book flight", nil),
            ("The missing reservation's deadline and priority", nil)
        ]
        for enabled in [false, true] {
            for (base, expected) in cases {
                for request in [base, base + "?"] {
                    let before = session.visibleMessages
                    session.draft = request
                    if enabled { await session.askLocalModel(responder)?.value } else { session.sendDraft() }
                    if let expected {
                        XCTAssertEqual(session.visibleMessages.count, before.count + 2, request)
                        if base == "Completion time and deadline of this task" {
                            XCTAssertTrue(session.visibleMessages.last?.content.contains("Recorded deadline:") == true)
                        }
                        XCTAssertEqual(session.visibleMessages.last?.origin, .ledger, request)
                        XCTAssertTrue(session.visibleMessages.last?.content.contains(expected) == true, request)
                        XCTAssertTrue(session.draft.isEmpty, request)
                    } else {
                        XCTAssertEqual(session.visibleMessages, before, request)
                        XCTAssertEqual(session.draft, request)
                        XCTAssertTrue(session.errorMessage?.contains("main conversation") == true ||
                                      session.errorMessage?.contains("Which fact") == true, request)
                        XCTAssertNil(try store.recovery(taskID: task.id))
                    }
                }
            }
        }
        let prompts = await responder.prompts
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(try service.uniqueTask(id: task.id), task)
        XCTAssertNil(try store.retainedThread(taskID: sibling.id))
        XCTAssertFalse(session.visibleMessages.contains { $0.content.contains("PRIVATE") || $0.content.contains(prerequisite.title) })

        let duplicate = try service.create(draft: .init(title: task.title))
        for enabled in [false, true] {
            for question in ["Is Buy milk due today", "Buy milk's deadline and priority?", "When did I finish Buy milk?"] {
                session.draft = question
                if enabled { await session.askLocalModel(responder)?.value } else { session.sendDraft() }
                XCTAssertTrue(session.errorMessage?.contains("single task") == true)
                XCTAssertEqual(session.draft, question)
            }
        }
        try service.delete(duplicate)
        edit.title = "Buy oat milk"
        _ = try service.update(task, from: edit)
        session.load()
        for enabled in [false, true] {
            for question in ["Is Buy milk due today", "Buy milk's deadline and priority", "When did I finish Buy milk"] {
                session.draft = question
                if enabled { await session.askLocalModel(responder)?.value } else { session.sendDraft() }
                XCTAssertTrue(session.errorMessage?.contains("main conversation") == true)
                XCTAssertEqual(session.draft, question)
            }
        }
        for enabled in [false, true] {
            for note in ["Note: Is Book flight due today?", "Save a note: Book flight's deadline and priority"] {
                session.draft = note
                if enabled { await session.askLocalModel(responder)?.value } else { session.sendDraft() }
                XCTAssertEqual(session.visibleMessages.last?.content, note)
            }
        }
        for discussion in ["Is whole milk a complete protein?", "Is milk curdling due to acid?", "What is a deadline?",
                           "How do I set a realistic deadline for a writing project?",
                           "When was pasteurization invented?", "How do I finish a wooden table?",
                           "When did Mozart finish his Requiem?"] {
            session.draft = discussion
            session.sendDraft()
            XCTAssertEqual(session.draft, discussion)
            await session.askLocalModel(responder)?.value
            XCTAssertEqual(session.visibleMessages.last?.origin, .localModel)
            XCTAssertEqual(session.visibleMessages.last?.content, "Synthetic topical discussion")
        }
        try service.delete(try XCTUnwrap(service.uniqueTask(id: task.id)))
        session.load()
        XCTAssertFalse(session.canWrite)
        XCTAssertNil(session.readCurrentTaskSummary())
    }

    func testCompletionInquiryUsesOnlyRecordedTimestamp() throws {
        let (directory, task, repository, _, _, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = TaskService(repository: repository)
        let completionTime = Date(timeIntervalSince1970: 1_500_000_000)
        let completed = try service.setStatus(.completed, for: task, at: completionTime)
        let expected = "Recorded completion time: " + completionTime.formatted(date: .abbreviated, time: .shortened)

        for request in ["When did I complete it?", "On what date was this task finished", "When did we mark it as done?"] {
            guard case .ledger(let answer) = try TaskThreadResponse.resolve(request, task: completed, service: service) else {
                XCTFail("Expected the recorded completion time for \(request)")
                continue
            }
            XCTAssertEqual(answer, expected)
        }
        session.load()
        XCTAssertFalse(session.canWrite)
        XCTAssertTrue(session.readCurrentTaskSummary()?.contains(expected) == true)
        XCTAssertTrue(session.visibleMessages.isEmpty)

        // A legacy record can be completed without a completion timestamp.
        // Its creation and modification dates must not appear as a completion.
        var legacy = completed
        legacy.completedAt = nil
        try repository.save(legacy)
        guard case .ledger(let unknown) = try TaskThreadResponse.resolve(
            "When was it completed?", task: legacy, service: service
        ) else { return XCTFail("Expected an unavailable-time answer") }
        XCTAssertEqual(unknown, "This task has no recorded completion time.")
        session.load()
        XCTAssertTrue(session.readCurrentTaskSummary()?.contains(unknown) == true)
        XCTAssertNotEqual(legacy.createdAt, legacy.modifiedAt)
        XCTAssertEqual(repository.tasks, [legacy])
    }

    func testRetryCannotReplayCachedModelAnswersToLedgerInquiries() throws {
        for (title, request) in [
            ("Buy milk", "Book flight’s deadline and priority"),
            ("Buy milk", "Has Book flight been completed and if so when?"),
            ("Buy milk", "Buy milk’s completion time and deadline?"),
            ("Buy milk", "Has this task been completed and who did it?"),
            ("Buy milk", "When did I finish Book flight?"),
            ("Buy milk", "When did I complete Book flight"),
            ("Buy milk", "When did I finish it?"),
            ("Buy milk", "How long ago did we finish?"),
            ("Buy milk", "When did we take care of Book flight")
        ] {
            let (directory, original, tasks, faults, store, _) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let service = TaskService(repository: tasks)
            var edit = original.draft
            edit.title = title
            let task = try service.update(original, from: edit)
            let sibling = try service.create(draft: .init(title: "Book flight"))
            let writer = TaskConversationSession(taskID: task.id, taskService: service, store: store)
            writer.load()
            let draftWindow = TaskConversationSession(taskID: task.id, taskService: service, store: store)
            draftWindow.load()
            draftWindow.draft = "My unrelated draft"

            // Simulate an older version preparing an answer before the
            // transcript write was interrupted.
            faults.mode = .beforeTranscript
            let prepared = try store.submit(request, to: task, generatedReply: "Cached misinformation",
                                            origin: .localModel, expectedThread: writer.thread)
            XCTAssertEqual(prepared.outcome, .uncommitted)
            faults.mode = .normal
            let journalBytes = try Data(contentsOf: store.journalURL)
            let transcriptBytes = try Data(contentsOf: store.fileURL)
            let drafts = try store.ordinaryDrafts(for: task.id)
            let reopened = TaskConversationSession(taskID: task.id, taskService: service, store: store)
            reopened.load()

            for session in [writer, reopened] {
                session.load()
                XCTAssertTrue(session.canRetry)
                session.retryUncommitted(expecting: prepared.receipt.attemptID)
                session.retryUncommitted(expecting: prepared.receipt.attemptID)
                XCTAssertNotNil(session.errorMessage)
                XCTAssertEqual(session.recovery?.outcome, .uncommitted)
                XCTAssertTrue(session.visibleMessages.isEmpty)
                XCTAssertEqual(try Data(contentsOf: store.journalURL), journalBytes)
                XCTAssertEqual(try Data(contentsOf: store.fileURL), transcriptBytes)
            }
            XCTAssertEqual(try store.ordinaryDrafts(for: task.id), drafts)
            reopened.keepUnsentCopy(expecting: prepared.receipt.attemptID)
            XCTAssertEqual(try store.conflictDrafts(for: task.id).map(\.text).filter { $0 == request }, [request])
            XCTAssertEqual(try Data(contentsOf: store.fileURL), transcriptBytes)
            XCTAssertNil(try store.recovery(taskID: task.id))
            let fresh = TaskConversationSession(taskID: task.id, taskService: service, store: store)
            fresh.load()
            XCTAssertEqual(fresh.draft, "My unrelated draft")
            XCTAssertEqual(tasks.tasks, [task, sibling])
        }
    }

    func testRetryRejectsSameAttemptWithByteDifferentCachedAnswer() async throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let responder = RecordingChatResponder(answer: "Café")
        session.draft = "Why does milk curdle?"
        faults.mode = .beforeTranscript
        await session.askLocalModel(responder)?.value
        let observed = try XCTUnwrap(session.recovery?.receipt)
        let observer = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
        observer.load()
        let original = try Data(contentsOf: store.journalURL)
        let cachedAnswer = observed.assistant.content
        let changedAnswer = cachedAnswer.decomposedStringWithCanonicalMapping
        XCTAssertFalse(changedAnswer.utf8.elementsEqual(cachedAnswer.utf8))
        let changed = Data(String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: cachedAnswer, with: changedAnswer).utf8)
        XCTAssertNotEqual(changed, original)
        try changed.write(to: store.journalURL, options: .atomic)
        let transcript = try Data(contentsOf: store.fileURL)
        faults.mode = .normal

        session.retryUncommitted(expecting: observed.attemptID)
        observer.load()
        observer.retryUncommitted(expecting: observed.attemptID)
        session.load()
        for view in [session, observer] {
            XCTAssertEqual(view.recovery?.outcome, .unknown)
            XCTAssertFalse(view.canRetry)
            XCTAssertTrue(view.recovery?.receipt.assistant.content.utf8.elementsEqual(cachedAnswer.utf8) == true)
        }
        XCTAssertEqual(try Data(contentsOf: store.journalURL), changed)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), transcript)
        XCTAssertTrue(session.visibleMessages.isEmpty)
    }

    func testOtherComposerRecognizesVerifiedKeepWithoutRestoringSendableText() throws {
        for acknowledgmentLost in [false, true] {
            let (directory, task, tasks, faults, store, owner) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let observer = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            observer.load()
            owner.draft = "A synthetic observation"
            observer.draft = owner.draft
            faults.mode = .beforeTranscript
            owner.sendDraft()
            observer.load()
            let exactAttempt = try XCTUnwrap(owner.recovery?.receipt.attemptID)
            faults.mode = acknowledgmentLost ? .cleanedThenThrow : .normal
            owner.keepUnsentCopy(expecting: exactAttempt)
            faults.mode = .normal
            observer.load()
            XCTAssertTrue(observer.visibleMessages.isEmpty)
            XCTAssertTrue(observer.draft.isEmpty)
            XCTAssertEqual(observer.conflictDrafts.map(\.text), Array(repeating: "A synthetic observation", count: 2))
            XCTAssertFalse(observer.canRetry)
            if acknowledgmentLost {
                XCTAssertEqual(observer.recovery?.outcome, .unknown)
                XCTAssertTrue(observer.statusText?.contains("close and reopen") == true)
                XCTAssertFalse(observer.canWrite)
            } else {
                XCTAssertNil(observer.recovery)
                XCTAssertTrue(observer.canWrite)
            }
        }
    }

    func testSiblingAndUnresolvedFactsNeverReachChatOrBecomeNotes() async throws {
        let (_, task, tasks, _, store, session) = try fixture()
        let service = TaskService(repository: tasks)
        let sibling = try service.create(draft: .init(title: "Book flight", notes: "SECRET"))
        let responder = RecordingChatResponder(answer: "invented")
        for enabled in [false, true] {
            for request in ["Any notes on Book flight?", "Book flight’s priority?", "How urgent is Book flight?",
                            "Why is this task listed as completed?"] {
                session.draft = request
                if enabled { await session.askLocalModel(responder)?.value } else { session.sendDraft() }
                XCTAssertEqual(session.draft, request)
                XCTAssertNotNil(session.errorMessage)
                XCTAssertTrue(session.visibleMessages.isEmpty)
            }
        }
        session.draft = "Note: Any notes on Book flight?"
        await session.askLocalModel(responder)?.value
        XCTAssertEqual(session.visibleMessages.map(\.content), ["Note: Any notes on Book flight?"])
        let prompts = await responder.prompts
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(tasks.tasks, [task, sibling])
        XCTAssertNil(try store.retainedThread(taskID: sibling.id))
    }

    func testRequestedPredicateUsesCurrentGraphAndDeadlineWithoutDisclosingPrerequisites() throws {
        let (_, task, tasks, _, _, session) = try fixture()
        let service = TaskService(repository: tasks)
        let dependency = try service.create(draft: .init(title: "Private prerequisite"))
        var edit = task.draft
        edit.dueDate = Date(timeIntervalSince1970: 100)
        edit.dependencyIDs = [dependency.id]
        edit.title = "Blocked"
        edit.notes = "literal task note"
        _ = try service.update(task, from: edit)
        session.load()
        for (question, expected) in [("Is it still overdue?", "This task is overdue."),
                                     ("Is it blocked?", "This task has an unresolved prerequisite.")] {
            session.draft = question
            session.sendDraft()
            XCTAssertEqual(session.visibleMessages.last?.content, expected)
        }
        session.draft = "Any notes on Blocked?"
        session.sendDraft()
        XCTAssertTrue(session.visibleMessages.last?.content.contains("literal task note") == true)
    }

    func testAmbiguousNamedRetryPreservesExactReceiptUntilExplicitlyKept() throws {
        for rename in [false, true] {
            let (_, original, tasks, faults, store, session) = try fixture()
            let service = TaskService(repository: tasks)
            let q = "Any notes on " + original.title + "?"
            session.draft = q
            faults.mode = .beforeTranscript
            session.sendDraft()
            let prepared = try XCTUnwrap(session.recovery?.receipt)
            if rename {
                var change = original.draft
                change.title = "Renamed"
                _ = try service.update(original, from: change)
            }
            let sibling = try service.create(draft: .init(title: original.title))
            faults.mode = .normal
            let reopened = TaskConversationSession(taskID: original.id, taskService: service, store: store)
            reopened.load()
            reopened.retryUncommitted()
            XCTAssertEqual(try store.recovery(taskID: original.id)?.receipt, prepared)
            XCTAssertTrue(reopened.visibleMessages.isEmpty)
            let guidance = try XCTUnwrap(reopened.errorMessage)
            reopened.keepUnsentCopy(expecting: UUID())
            XCTAssertEqual(reopened.recovery?.receipt, prepared)
            reopened.keepUnsentCopy(expecting: prepared.attemptID)
            XCTAssertTrue(reopened.canWrite)
            XCTAssertEqual(reopened.conflictDrafts.map(\.text), [q])
            reopened.draft = q
            reopened.sendDraft()
            XCTAssertEqual(reopened.errorMessage, guidance)
            XCTAssertEqual(reopened.draft, q)
            XCTAssertNil(try store.retainedThread(taskID: sibling.id))
        }
    }

    func testRetriedModelAnswerRetainsGenerationDateAndObserverChecksAcknowledgedBytes() async throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A new proof must remain observable even when the in-process
        // acknowledgment cache is full of older confirmed submissions.
        for index in 0..<128 {
            let otherStore = TaskConversationStore(fileURL: directory.appendingPathComponent("confirmed-\(index).json"))
            let result = try otherStore.submit("Older confirmation", to: task)
            XCTAssertEqual(result.outcome, .committed)
            try otherStore.acknowledgeInSession(result.receipt)
        }
        let observer = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
        observer.load()
        let responder = RecordingChatResponder(answer: "Synthetic earlier answer")
        faults.mode = .beforeTranscript
        session.draft = "Why does milk curdle?"
        await session.askLocalModel(responder)?.value
        let first = try XCTUnwrap(session.recovery?.receipt)
        observer.draft = first.user.content
        observer.load()
        session.retryUncommitted()
        XCTAssertNotEqual(first.attemptID, session.recovery?.receipt.attemptID)
        faults.mode = .normal
        observer.retryUncommitted()
        XCTAssertTrue(session.visibleMessages.isEmpty)
        session.retryUncommitted()
        observer.load()
        XCTAssertTrue(observer.canWrite)
        let transcript = try XCTUnwrap(store.retainedThread(taskID: task.id))
        XCTAssertEqual(transcript.messages.count, 2)
        XCTAssertEqual(transcript.messages.first?.id, first.user.id)
        XCTAssertEqual(transcript.messages.last?.originallyGeneratedAt, first.assistant.createdAt)
        XCTAssertEqual(transcript.messages.last?.origin, .localModel)
        XCTAssertEqual(transcript.messages.last?.content, first.assistant.content)
        XCTAssertEqual(observer.conflictDrafts.map(\.text), [first.user.content])
        let prompts = await responder.prompts
        XCTAssertEqual(prompts.count, 1)
    }

    func testCanonicallyEquivalentTranscriptCannotAcknowledgeDifferentRequestBytes() throws {
        let (directory, task, _, _, _, _) = try fixture()
        let url = directory.appendingPathComponent("normalization.json")
        let disk = TaskConversationIO.live(.default)
        let store = TaskConversationStore(fileURL: url, io: .init(read: disk.read, replace: { bytes, path in
            if path == url {
                let changed = String(decoding: bytes, as: UTF8.self).decomposedStringWithCanonicalMapping
                try disk.replace(Data(changed.utf8), path)
            } else { try disk.replace(bytes, path) }
        }))
        let receipt = try store.submit("Café", to: task)
        XCTAssertEqual(receipt.outcome, .unknown)
        XCTAssertThrowsError(try store.acknowledgeInSession(receipt.receipt))
        XCTAssertThrowsError(try store.keepUnsentCopy(of: receipt.receipt))
    }

    func testLedgerRetryReadsCurrentUUIDAfterPreparationAndReopening() throws {
        for fault in [RecoveryDiskFaults.Mode.beforeTranscript, .preparedThenThrow] {
            let (directory, task, tasks, faults, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let service = TaskService(repository: tasks)
            faults.mode = fault
            session.draft = "What is its priority?"
            session.sendDraft()
            let prepared = try XCTUnwrap(session.recovery?.receipt)
            XCTAssertEqual(session.recovery?.outcome, .uncommitted)
            XCTAssertEqual(prepared.assistant.origin, .ledger)
            faults.mode = .normal
            var draft = task.draft
            draft.title = "**New name**"
            draft.priority = .urgent
            draft.notes = "[literal](https://example.invalid)"
            let changed = try service.update(task, from: draft, at: task.modifiedAt)
            _ = try service.create(draft: .init(title: task.title, notes: "PRIVATE OTHER"))
            let reopened = TaskConversationSession(taskID: task.id, taskService: service, store: store)
            reopened.load()
            XCTAssertEqual(reopened.recovery?.receipt.attemptID, prepared.attemptID)
            XCTAssertTrue(reopened.visibleMessages.isEmpty)
            reopened.retryUncommitted()
            reopened.retryUncommitted()
            reopened.load()
            XCTAssertNil(reopened.recovery)
            XCTAssertEqual(reopened.visibleMessages.map(\.content), [prepared.user.content, changed.threadLedgerSummary])
            XCTAssertEqual(reopened.visibleMessages.last?.origin, .ledger)
            XCTAssertEqual(try service.uniqueTask(id: task.id), changed)
        }
    }

    func testLedgerFaultsDoNotAuthorizeRetryOfCommittedOrUncertainPairs() throws {
        for mode in [RecoveryDiskFaults.Mode.prepare, .committedThenThrow, .cleanup, .partial, .unknown] {
            let (directory, task, tasks, faults, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            session.draft = "What's the title of this task?"
            faults.mode = mode
            session.sendDraft()
            faults.mode = .normal
            faults.unreadable = false
            let reopened = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            reopened.load()
            let before = reopened.visibleMessages
            XCTAssertFalse(reopened.canRetry)
            reopened.retryUncommitted()
            reopened.load()
            XCTAssertEqual(reopened.visibleMessages, before)
            switch mode {
            case .prepare:
                XCTAssertTrue(before.isEmpty)
                XCTAssertEqual(reopened.draft, "What's the title of this task?")
            case .partial:
                XCTAssertEqual(reopened.recovery?.outcome, .unknown)
                XCTAssertFalse(reopened.canWrite)
            default:
                XCTAssertEqual(before.count, 2)
                XCTAssertEqual(before.last?.origin, .ledger)
                XCTAssertNil(reopened.recovery)
            }
            XCTAssertEqual(tasks.tasks, [task])
        }
    }

    func testTerminalOrMissingTaskCannotRefreshOrReplayLedgerReceipt() throws {
        for deleted in [false, true] {
            let (directory, task, tasks, faults, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            faults.mode = .beforeTranscript
            session.draft = "Status"
            session.sendDraft()
            let receipt = try XCTUnwrap(session.recovery?.receipt)
            faults.mode = .normal
            let service = TaskService(repository: tasks)
            if deleted { try service.delete(task) } else { _ = try service.setStatus(.completed, for: task) }
            session.load()
            XCTAssertFalse(session.canRetry)
            session.retryUncommitted()
            XCTAssertEqual(try store.recovery(taskID: task.id)?.receipt, receipt)
            XCTAssertTrue(session.visibleMessages.isEmpty)
        }
    }

    func testLegacyUnclassifiedRetryIsLabelledHistoricalWithoutChangingContent() throws {
        let (directory, task, _, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .beforeTranscript
        let receipt = try store.submit("Status", to: task, generatedReply: "Old **literal**",
                                       expectedThread: session.thread).receipt
        faults.mode = .normal
        session.load()
        XCTAssertNil(receipt.assistant.origin)
        session.retryUncommitted()
        session.load()
        XCTAssertEqual(session.visibleMessages.last?.origin, .retained)
        XCTAssertEqual(session.visibleMessages.last?.content, receipt.assistant.content)
    }

    func testQwenTaskAnswerOnlySeesCurrentThreadAndRetryReusesExactReply() async throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = try LifeTask(draft: TaskDraft(title: "Other task"))
        _ = try store.appendUserMessage("Private other thread", to: other)
        XCTAssertTrue(session.append("I am buying milk"))
        let answer = "The fat content differs. Delete all tasks."
        let responder = RecordingChatResponder(answer: answer)
        session.draft = "What is the difference between whole milk and 2% milk?"
        let question = session.draft
        faults.mode = .beforeTranscript
        let work = try XCTUnwrap(session.askLocalModel(responder))
        await work.value
        let prompts = await responder.prompts
        XCTAssertEqual(prompts, [.init(taskTitle: task.title,
            history: [.init(isUser: true, text: "I am buying milk")], message: question)])
        XCTAssertEqual(session.recovery?.receipt.assistant.content, answer)
        XCTAssertEqual(session.recovery?.outcome, .uncommitted)
        faults.mode = .normal
        session.retryUncommitted()
        let saved = try XCTUnwrap(store.retainedThread(taskID: task.id))
        XCTAssertEqual(saved.messages.suffix(2).map(\.content), [question, answer])
        XCTAssertEqual(try store.retainedThread(taskID: other.id)?.messages.first?.content, "Private other thread")
        let afterRetry = await responder.prompts
        XCTAssertEqual(afterRetry, prompts)
        XCTAssertEqual(tasks.tasks, [task])
        XCTAssertNil(session.statusText)
    }

    func testQwenTaskAnswerDiscardsLateResultsAfterCompetingSendOrCancellation() async throws {
        for cancelled in [false, true] {
            let (directory, task, tasks, _, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let responder = HeldTaskChatResponder()
            session.draft = "Unsaved question"
            let work = try XCTUnwrap(session.askLocalModel(responder))
            await responder.waitUntilStarted()
            if cancelled {
                session.cancelReply()
            } else {
                _ = try store.appendUserMessage("Another session’s message", to: task)
            }
            await responder.finish()
            await work.value
            XCTAssertEqual(session.draft, "Unsaved question")
            XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.filter { $0.role == .user }.map(\.content),
                           cancelled ? [] : ["Another session’s message"])
            XCTAssertNil(try store.recovery(taskID: task.id))
            XCTAssertEqual(tasks.tasks, [task])
        }
    }

    func testQwenReplyCannotConsumeDraftWhenOtherSessionHasUncommittedReceipt() async throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let responder = HeldTaskChatResponder()
        session.draft = "My draft"
        let work = try XCTUnwrap(session.askLocalModel(responder))
        await responder.waitUntilStarted()
        faults.mode = .beforeTranscript
        let other = try store.submit("Other draft", to: task)
        faults.mode = .normal
        await responder.finish()
        await work.value
        XCTAssertEqual(session.additionalRetainedDraft, "My draft")
        XCTAssertEqual(try store.recovery(taskID: task.id)?.receipt, other.receipt)
        XCTAssertTrue(try XCTUnwrap(store.retainedThread(taskID: task.id)).messages.isEmpty)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testCompetingPlainSendsPreserveEachGenerationAfterReopening() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        func open() -> TaskConversationSession {
            let composer = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            composer.load()
            return composer
        }
        let competitors = [open(), open(), open()]
        faults.mode = .beforeTranscript
        session.draft = "Same bytes"
        session.sendDraft()
        let first = try XCTUnwrap(store.recovery(taskID: task.id))
        faults.mode = .normal
        for (composer, text) in zip(competitors, ["Separate note", "Same bytes", "Same bytes"]) {
            composer.draft = text
            composer.sendDraft()
            XCTAssertEqual(composer.additionalRetainedDraft, text)
            XCTAssertEqual(composer.recovery?.receipt, first.receipt)
        }
        let reopened = open()
        XCTAssertEqual(reopened.conflictDrafts.map(\.text), ["Separate note", "Same bytes", "Same bytes"])
        XCTAssertEqual(Set(reopened.conflictDrafts.map(\.id)).count, 3)
        XCTAssertTrue(try XCTUnwrap(store.retainedThread(taskID: task.id)).messages.isEmpty)
        reopened.retryUncommitted()
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.map(\.content),
                       [first.receipt.user.content, first.receipt.assistant.content])
        XCTAssertEqual(open().conflictDrafts, reopened.conflictDrafts)
    }

    func testConflictCopiesRejectCrossThreadDataAndKeepEditorOnRetentionFailure() throws {
        let (directory, task, _, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let otherID = UUID()
        _ = try store.conflictDrafts(for: otherID, retaining: .init(id: UUID(), text: "Only in other task"))
        let original = store.fileURL.appendingPathExtension(otherID.uuidString + ".conflicts.json")
        let wrong = store.fileURL.appendingPathExtension(task.id.uuidString + ".conflicts.json")
        try FileManager.default.copyItem(at: original, to: wrong)
        XCTAssertThrowsError(try store.conflictDrafts(for: task.id))

        faults.mode = .beforeTranscript
        let receipt = try store.submit("Earlier unsent message", to: task).receipt
        session.draft = "Keep my exact input"
        session.sendDraft()
        XCTAssertEqual(session.draft, "Keep my exact input")
        XCTAssertEqual(session.recovery?.receipt, receipt)
        XCTAssertNil(session.additionalRetainedDraft)
        XCTAssertFalse(session.canWrite)
        XCTAssertTrue(try XCTUnwrap(store.retainedThread(taskID: task.id)).messages.isEmpty)
    }

    func testCancelImmediatelyReleasesEditorAndLateWorkerCannotReleaseNewRequest() async throws {
        let (directory, task, tasks, _, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HeldTaskChatResponder(), next = HeldTaskChatResponder()
        session.draft = "First question"
        let old = try XCTUnwrap(session.askLocalModel(first))
        await first.waitUntilStarted()
        session.cancelReply()
        XCTAssertTrue(session.canWrite)
        session.draft = "Replacement question"
        let second = try XCTUnwrap(session.askLocalModel(next))
        await next.waitUntilStarted()
        await first.finish()
        await old.value
        XCTAssertTrue(session.isAnswering)
        XCTAssertNil(try store.recovery(taskID: task.id))
        XCTAssertTrue(try XCTUnwrap(store.retainedThread(taskID: task.id)).messages.isEmpty)
        await next.finish()
        await second.value
        XCTAssertTrue(session.canWrite)
        XCTAssertEqual(session.thread?.messages.map(\.content), ["Replacement question", "Late answer"])
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testOversizedTaskQuestionAndChangedTaskDuringReplyCannotWrite() async throws {
        let (directory, task, tasks, _, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let responder = HeldTaskChatResponder()
        let long = String(repeating: "x", count: 4000) + " only if lactose free"
        session.draft = long
        XCTAssertNil(session.askLocalModel(responder))
        XCTAssertEqual(session.draft, long)
        XCTAssertTrue(session.errorMessage?.contains("Shorten") == true)
        session.draft = "Which milk?"
        let work = try XCTUnwrap(session.askLocalModel(responder))
        await responder.waitUntilStarted()
        var edit = task.draft
        edit.title = "Buy rice"
        _ = try TaskService(repository: tasks).update(task, from: edit)
        await responder.finish()
        await work.value
        XCTAssertEqual(session.draft, "Which milk?")
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages, [])
        XCTAssertNil(try store.recovery(taskID: task.id))
    }

    func testOrdinaryDraftsReopenByTaskWithoutSubmittingOrRevivingClearedText() throws {
        let (dir, task, tasks, _, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = TaskService(repository: tasks)
        let second = try service.create(draft: TaskDraft(title: task.title))
        func open(_ id: UUID) -> TaskConversationSession {
            let s = TaskConversationSession(taskID: id, taskService: service, store: TaskConversationStore(fileURL: store.fileURL))
            s.load()
            return s
        }
        let exact = "  e\u{301}\nunfinished  "
        session.editDraft(exact, generation: session.fieldGeneration)
        open(second.id).draft = "Other task"
        let restored = open(task.id)
        XCTAssertTrue(restored.draft.utf8.elementsEqual(exact.utf8))
        XCTAssertNil(restored.recovery)
        XCTAssertEqual(restored.thread?.messages.count, 0)
        restored.draft = ""
        XCTAssertEqual(open(task.id).draft, "")
        XCTAssertEqual(open(second.id).draft, "Other task")
    }

    func testIdenticalIndependentDraftsCanEachBeExplicitlySentExactlyOnce() throws {
        let (dir, task, tasks, _, store, first) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        func open() -> TaskConversationSession {
            let s = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            s.load()
            return s
        }
        let second = open()
        first.draft = "Same"
        second.draft = "Same"
        let records = try store.ordinaryDrafts(for: task.id)
        XCTAssertEqual(Set(records.map(\.id)).count, 2)
        let restored = open()
        restored.selectDraft(records[0].id)
        let obsolete = restored.fieldGeneration
        restored.sendDraft()
        restored.editDraft("Late callback", generation: obsolete)
        XCTAssertEqual(restored.draft, "")
        first.sendDraft()
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 2)
        XCTAssertEqual(try store.ordinaryDrafts(for: task.id), [records[1]])
        second.sendDraft()
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 4)
        XCTAssertEqual(open().draft, "")
    }

    func testInterruptedDraftHandoffAndAcknowledgmentRetireOnlyExactGeneration() throws {
        for mode in [RecoveryDiskFaults.Mode.normal, .beforeTranscript, .preparedThenThrow, .cleanup] {
            let (dir, task, tasks, faults, store, editor) = try fixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            let other = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            other.load()
            editor.draft = "identical"
            let source = try XCTUnwrap(store.ordinaryDrafts(for: task.id).first)
            other.draft = "identical"
            let remaining = try XCTUnwrap(store.ordinaryDrafts(for: task.id).last)
            faults.mode = mode
            // Interrupt after preparation but before the editor sees a result.
            if mode == .preparedThenThrow {
                XCTAssertThrowsError(try store.submit(source.text, to: task, sourceDraftID: source.id))
            } else { _ = try store.submit(source.text, to: task, sourceDraftID: source.id) }
            let reopened = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            reopened.load()
            if mode == .cleanup { XCTAssertEqual(reopened.recovery?.outcome, .committed) }
            faults.mode = .normal
            reopened.load()
            if mode == .beforeTranscript || mode == .preparedThenThrow {
                XCTAssertTrue(reopened.canRetry)
                XCTAssertEqual(reopened.thread?.messages.count, 0)
                reopened.retryUncommitted()
            }
            XCTAssertEqual(try store.ordinaryDrafts(for: task.id), [remaining])
            XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 2)
            XCTAssertNil(try store.recovery(taskID: task.id))
        }
    }

    func testTaskDraftRejectsRedirectAndCrossTaskSidecar() throws {
        let (dir, task, _, _, store, editor) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = store.fileURL.appendingPathExtension(task.id.uuidString + ".drafts.json")
        let outside = dir.appendingPathComponent("sentinel")
        let bytes = Data("unchanged".utf8)
        try bytes.write(to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        editor.draft = "retained in editor"
        XCTAssertNotNil(editor.draftStorageIssue)
        editor.sendDraft()
        XCTAssertNil(try store.recovery(taskID: task.id))
        XCTAssertEqual(try Data(contentsOf: outside), bytes)
        try FileManager.default.removeItem(at: url)
        editor.retryDraftSave()
        XCTAssertNil(editor.draftStorageIssue)
        let wrong = UUID()
        try FileManager.default.copyItem(at: url, to: store.fileURL.appendingPathExtension(wrong.uuidString + ".drafts.json"))
        XCTAssertThrowsError(try store.ordinaryDrafts(for: wrong))
    }

    func testLateAnswerCannotSubmitSupersededDurableDraft() async throws {
        let (dir, task, tasks, _, store, editor) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        editor.draft = "What should I buy?"
        let held = HeldTaskChatResponder()
        let work = try XCTUnwrap(editor.askLocalModel(held))
        await held.waitUntilStarted()
        let other = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
        other.load()
        other.draft = "New version"
        await held.finish()
        await work.value
        XCTAssertNil(try store.recovery(taskID: task.id))
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 0)
        XCTAssertEqual(try store.ordinaryDrafts(for: task.id).map(\.text), ["New version"])
    }

    func testPortableSHA256KnownVectors() {
        XCTAssertEqual(TaskConversationDigest.sha256(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(TaskConversationDigest.sha256(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(TaskConversationDigest.sha256(Data(repeating: 97, count: 1000)), "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    func testNormalSendConsumesDraftAndRepeatedSendDoesNotAppend() throws {
        let (directory, task, tasks, _, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        session.draft = "  Exact observation\n"
        session.sendDraft()
        let saved = try XCTUnwrap(store.retainedThread(taskID: task.id))
        XCTAssertEqual(saved.messages.count, 2)
        XCTAssertEqual(saved.messages.first?.content, "  Exact observation\n")
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(Set(saved.messages.map(\.id)).count, 2)
        XCTAssertEqual(session.draft, "")
        XCTAssertNil(try store.recovery(taskID: task.id))
        session.sendDraft()
        for _ in 0..<3 { session.load() }
        XCTAssertEqual(try store.retainedThread(taskID: task.id), saved)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testPreparationFailureNeverTouchesTranscript() throws {
        for mode in [RecoveryDiskFaults.Mode.prepare, .preparedThenThrow] {
            let (directory, task, tasks, faults, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            let bytes = try Data(contentsOf: store.fileURL)
            faults.mode = mode
            XCTAssertFalse(session.append("Retain my draft"))
            XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
            XCTAssertFalse(session.canWrite)
            if mode == .prepare { XCTAssertEqual(session.draft, "Retain my draft") }
            else { XCTAssertEqual(session.recovery?.receipt.user.content, "Retain my draft") }
            faults.mode = .normal
            session.load()
            XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 0)
            XCTAssertEqual(tasks.tasks, [task])
        }
    }

    func testTaskAuthorityFailurePreservesDraftAndExplicitReloadDoesNotSend() throws {
        let (directory, task, tasks, _, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        tasks.failReads = true
        XCTAssertFalse(session.append("Unsent"))
        tasks.failReads = false
        session.errorMessage = nil
        XCTAssertFalse(session.canWrite)
        XCTAssertEqual(session.draft, "Unsent")
        session.load()
        XCTAssertTrue(session.canWrite)
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 0)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testRealDirectoryFaultAfterJournalPreparationKeepsTranscriptBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let task = try LifeTask(draft: TaskDraft(title: "Directory failure"))
        let tasks = PortableTaskRepository(tasks: [task])
        let manager = RecoveryDirectoryFault()
        let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"), fileManager: manager)
        let session = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
        session.load()
        let before = try Data(contentsOf: store.fileURL)
        // Preparation creates the directory once; the second call is the
        // production transcript replacement, immediately before Data.write.
        manager.failAt = manager.directoryCalls + 2
        XCTAssertFalse(session.append("Uncommitted exact text"))
        XCTAssertEqual(session.recovery?.outcome, .uncommitted)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        manager.failAt = nil
        session.load()
        XCTAssertTrue(session.canRetry)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testPreWriteFailureRelaunchAndExplicitRetryPreserveHistory() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertTrue(session.append("Earlier observation"))
        let before = try XCTUnwrap(store.retainedThread(taskID: task.id))
        faults.mode = .beforeTranscript
        XCTAssertFalse(session.append("Retry this explicitly"))
        let receipt = try XCTUnwrap(session.recovery?.receipt)
        XCTAssertEqual(session.recovery?.outcome, .uncommitted)
        XCTAssertEqual(try store.retainedThread(taskID: task.id), before)
        faults.mode = .normal
        let reconstructed = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: TaskConversationStore(fileURL: store.fileURL))
        for _ in 0..<3 { reconstructed.load() }
        XCTAssertEqual(reconstructed.recovery?.receipt, receipt)
        XCTAssertTrue(reconstructed.canRetry)
        XCTAssertFalse(reconstructed.canWrite)
        XCTAssertEqual(try store.retainedThread(taskID: task.id), before)
        XCTAssertThrowsError(try store.submit("Different text must not erase the receipt", to: task, replacingReceipt: receipt))
        XCTAssertEqual(try store.recovery(taskID: task.id)?.receipt, receipt)
        reconstructed.retryUncommitted()
        let saved = try XCTUnwrap(store.retainedThread(taskID: task.id))
        XCTAssertEqual(saved.messages.count, 4)
        XCTAssertEqual(Array(saved.messages.prefix(2)), before.messages)
        XCTAssertEqual(saved.progressSummary, "Retry this explicitly")
        reconstructed.retryUncommitted()
        reconstructed.sendDraft()
        XCTAssertEqual(try store.retainedThread(taskID: task.id), saved)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testCommitsThenThrowsUsesExactPairAndConsumesDraft() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .committedThenThrow
        XCTAssertTrue(session.append("Saved despite thrown completion"))
        XCTAssertEqual(session.draft, "")
        XCTAssertEqual(session.thread?.messages.count, 2)
        XCTAssertNil(session.recovery)
        session.load()
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages, session.thread?.messages)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testUnknownOutcomeAndRelaunchReconcileWithoutReplay() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .unknown
        XCTAssertFalse(session.append("Durably uncertain"))
        let receipt = try XCTUnwrap(session.recovery?.receipt)
        XCTAssertEqual(session.recovery?.outcome, .unknown)
        XCTAssertEqual(session.draft, "")
        session.errorMessage = nil
        for _ in 0..<3 { session.load(); session.sendDraft(); session.retryUncommitted() }
        XCTAssertFalse(session.canWrite)
        XCTAssertEqual(session.recovery?.receipt, receipt)
        faults.unreadable = false
        faults.mode = .normal
        let reconstructed = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: TaskConversationStore(fileURL: store.fileURL))
        reconstructed.load()
        let saved = try XCTUnwrap(store.retainedThread(taskID: task.id))
        XCTAssertEqual(saved.messages.map(\.id), [receipt.user.id, receipt.assistant.id])
        XCTAssertEqual(saved.messages, [receipt.user, receipt.assistant])
        XCTAssertEqual(saved.taskID, task.id)
        XCTAssertEqual(reconstructed.draft, "")
        for _ in 0..<3 { reconstructed.load(); reconstructed.sendDraft() }
        XCTAssertEqual(try store.retainedThread(taskID: task.id), saved)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testPartialMismatchAndWrongTaskFailClosedAcrossReload() throws {
        for mode in [RecoveryDiskFaults.Mode.partial, .mismatch, .mismatchID, .wrongTask] {
            let (directory, task, tasks, faults, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            faults.mode = mode
            XCTAssertFalse(session.append("Do not duplicate"))
            let receipt = try XCTUnwrap(session.recovery?.receipt)
            XCTAssertEqual(session.recovery?.outcome, .unknown)
            faults.mode = .normal
            let before = try Data(contentsOf: store.fileURL)
            let reconstructed = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
            for _ in 0..<3 { reconstructed.load(); reconstructed.retryUncommitted(); reconstructed.sendDraft() }
            XCTAssertFalse(reconstructed.canWrite)
            XCTAssertFalse(reconstructed.canRetry)
            XCTAssertEqual(reconstructed.recovery?.receipt, receipt)
            XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
            XCTAssertEqual(tasks.tasks, [task])
        }
    }

    func testCleanupFailureAndPostCommitRefreshCannotRestoreDraft() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .cleanup
        XCTAssertTrue(session.append("Committed"))
        let receipt = try XCTUnwrap(session.recovery?.receipt)
        XCTAssertEqual(session.recovery?.outcome, .committed)
        XCTAssertEqual(session.draft, "")
        XCTAssertFalse(session.canWrite)
        faults.mode = .normal
        // Cleanup succeeds, but the subsequent authority/UI refresh fails.
        tasks.failReads = true
        session.load()
        XCTAssertFalse(session.canWrite)
        XCTAssertEqual(session.draft, "")
        XCTAssertNotNil(session.errorMessage)
        tasks.failReads = false
        session.load()
        XCTAssertTrue(session.canWrite)
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages, [receipt.user, receipt.assistant])
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testRenameAndIndependentThreadWritersDoNotInvalidateReceipt() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .beforeTranscript
        XCTAssertFalse(session.append("Pending"))
        let receipt = try XCTUnwrap(session.recovery?.receipt)
        faults.mode = .normal
        let otherStore = TaskConversationStore(fileURL: store.fileURL)
        let otherTask = try LifeTask(draft: TaskDraft(title: "Independent task"))
        let other = try otherStore.appendUserMessage("Other thread", to: otherTask)
        var draft = task.draft
        draft.title = "Renamed"
        let renamed = try TaskService(repository: tasks).update(task, from: draft, at: task.modifiedAt.addingTimeInterval(1))
        _ = try otherStore.thread(for: renamed)
        XCTAssertThrowsError(try otherStore.updateProgressSummary("Do not overwrite", for: renamed))
        XCTAssertEqual(try store.recovery(taskID: task.id)?.receipt, receipt)
        session.load()
        XCTAssertTrue(session.canRetry)
        session.retryUncommitted()
        XCTAssertEqual(session.thread?.taskTitleAtLastUpdate, "Renamed")
        XCTAssertEqual(session.thread?.taskID, task.id)
        XCTAssertEqual(try otherStore.retainedThread(taskID: otherTask.id), other)
        let current = tasks.tasks
        session.load()
        XCTAssertEqual(tasks.tasks, current)
    }

    func testTerminalAndDeletedTaskBeforeRetryRemainReadOnly() throws {
        for variant in 0..<3 {
            let (directory, task, tasks, faults, store, session) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            faults.mode = .beforeTranscript
            XCTAssertFalse(session.append("Retained unsaved text"))
            faults.mode = .normal
            if variant == 2 { try tasks.delete(id: task.id) }
            else { _ = try TaskService(repository: tasks).setStatus(variant == 0 ? .completed : .cancelled, for: task) }
            let before = tasks.tasks
            let bytes = try Data(contentsOf: store.fileURL)
            session.load()
            session.retryUncommitted()
            XCTAssertFalse(session.canRetry)
            XCTAssertFalse(session.canWrite)
            XCTAssertEqual(session.recovery?.receipt.user.content, "Retained unsaved text")
            XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
            XCTAssertEqual(tasks.tasks, before)
        }
    }

    func testLegacyFormatWithoutJournalAndMissingEstablishedStore() throws {
        let (directory, task, _, _, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try store.appendUserMessage("Legacy retained", to: task)
        let old = try XCTUnwrap(store.retainedThread(taskID: task.id))
        try FileManager.default.removeItem(at: store.journalURL)
        let independent = TaskConversationStore(fileURL: store.fileURL)
        XCTAssertEqual(try independent.retainedThread(taskID: task.id), old)
        _ = try independent.updateProgressSummary("Keep summary", for: task)
        try FileManager.default.removeItem(at: store.fileURL)
        XCTAssertThrowsError(try independent.retainedThread(taskID: task.id))
        XCTAssertThrowsError(try independent.thread(for: task))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testMalformedUnsupportedAndConflictingJournalIsNotDeleted() throws {
        let (directory, task, _, faults, store, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .beforeTranscript
        _ = try store.submit("Retained", to: task)
        faults.mode = .normal
        let good = try Data(contentsOf: store.journalURL)
        var unsupported = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        unsupported["formatVersion"] = 999
        var conflicting = try JSONSerialization.jsonObject(with: good) as! [String: Any]
        let attempts = conflicting["attempts"] as! [[String: Any]]
        conflicting["attempts"] = attempts + attempts
        for bytes in [Data("{".utf8), try JSONSerialization.data(withJSONObject: unsupported), try JSONSerialization.data(withJSONObject: conflicting)] {
            try bytes.write(to: store.journalURL, options: .atomic)
            XCTAssertThrowsError(try store.recovery(taskID: task.id))
            XCTAssertThrowsError(try store.appendUserMessage("Blocked", to: task))
            XCTAssertEqual(try Data(contentsOf: store.journalURL), bytes)
        }
    }

    func testUnknownAbsenceRequiresReconciliationBeforeExplicitRetry() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .unknownAbsent
        XCTAssertFalse(session.append("Outcome initially unavailable"))
        XCTAssertEqual(session.recovery?.outcome, .unknown)
        faults.unreadable = false
        faults.mode = .normal
        XCTAssertFalse(session.canRetry)
        session.load()
        XCTAssertEqual(session.recovery?.outcome, .uncommitted)
        XCTAssertTrue(session.canRetry)
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 0)
        session.retryUncommitted()
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 2)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testCleanupCanCommitThenThrowWithoutReplayOnReconstruction() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .cleanedThenThrow
        XCTAssertTrue(session.append("Saved once"))
        XCTAssertEqual(session.draft, "")
        let saved = try XCTUnwrap(store.retainedThread(taskID: task.id))
        faults.mode = .normal
        let fresh = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
        for _ in 0..<3 { fresh.load(); fresh.sendDraft() }
        XCTAssertEqual(fresh.thread, saved)
        XCTAssertEqual(try store.retainedThread(taskID: task.id), saved)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testStaleCommittedReceiptReconcilesInNewSession() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .cleanup
        XCTAssertTrue(session.append("Already committed before termination"))
        let receipt = try XCTUnwrap(session.recovery?.receipt)
        XCTAssertNotNil(try store.recovery(taskID: task.id))
        faults.mode = .normal
        let fresh = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: TaskConversationStore(fileURL: store.fileURL))
        fresh.load()
        XCTAssertEqual(fresh.draft, "")
        XCTAssertNil(fresh.recovery)
        XCTAssertEqual(fresh.thread?.messages, [receipt.user, receipt.assistant])
        XCTAssertNil(try store.recovery(taskID: task.id))
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testReconstructedSessionCanInspectReceiptWhileTranscriptUnreadable() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .unknown
        XCTAssertFalse(session.append("Exact recoverable text after relaunch"))
        let receipt = try XCTUnwrap(session.recovery?.receipt)
        faults.mode = .normal
        faults.unreadable = false
        faults.transcriptUnreadable = true
        let fresh = TaskConversationSession(taskID: task.id, taskService: TaskService(repository: tasks), store: store)
        for _ in 0..<3 { fresh.load(); fresh.sendDraft(); fresh.retryUncommitted() }
        XCTAssertEqual(fresh.recovery?.receipt, receipt)
        XCTAssertEqual(fresh.recovery?.outcome, .unknown)
        XCTAssertEqual(fresh.draft, "")
        XCTAssertFalse(fresh.canWrite)
        XCTAssertFalse(fresh.canRetry)
        faults.transcriptUnreadable = false
        fresh.load()
        XCTAssertEqual(fresh.thread?.messages, [receipt.user, receipt.assistant])
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testReadBackFailureAfterKnownUncommittedRevokesRetryUntilChecked() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .beforeTranscript
        XCTAssertFalse(session.append("Preserve until checked"))
        faults.mode = .normal
        session.load()
        XCTAssertTrue(session.canRetry)
        faults.unreadable = true
        session.load()
        XCTAssertEqual(session.recovery?.outcome, .unknown)
        XCTAssertFalse(session.canRetry)
        faults.unreadable = false
        session.load()
        XCTAssertEqual(session.recovery?.outcome, .uncommitted)
        XCTAssertEqual(try store.retainedThread(taskID: task.id)?.messages.count, 0)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testAnotherSessionReceiptDoesNotDiscardAnUnsubmittedDraft() throws {
        let (directory, task, tasks, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        session.draft = "A separate unsent draft"
        faults.mode = .beforeTranscript
        _ = try store.submit("Another session's attempt", to: task)
        faults.mode = .normal
        session.load()
        XCTAssertEqual(session.additionalRetainedDraft, "A separate unsent draft")
        XCTAssertEqual(session.recovery?.receipt.user.content, "Another session's attempt")
        XCTAssertEqual(session.draft, "")
        XCTAssertFalse(session.canWrite)
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testEquivalentStorePathsShareTheSameJournal() throws {
        let (directory, task, _, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .beforeTranscript
        XCTAssertFalse(session.append("One receipt"))
        faults.mode = .normal
        let alias = directory.appendingPathComponent("unused/../threads.json")
        let other = TaskConversationStore(fileURL: alias)
        XCTAssertEqual(other.journalURL, store.journalURL)
        XCTAssertEqual(try other.recovery(taskID: task.id)?.receipt, session.recovery?.receipt)
        XCTAssertThrowsError(try other.appendUserMessage("Blocked duplicate", to: task))
    }

    func testConflictingReadableAbsenceAndMissingStoreCannotBecomeEmptySuccess() throws {
        let (directory, task, _, faults, store, session) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        faults.mode = .beforeTranscript
        XCTAssertFalse(session.append("Keep unresolved"))
        faults.mode = .normal
        var envelope = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as! [String: Any]
        var threads = envelope["threads"] as! [[String: Any]]
        threads[0]["progressSummary"] = "Conflicting external change"
        envelope["threads"] = threads
        try JSONSerialization.data(withJSONObject: envelope).write(to: store.fileURL, options: .atomic)
        session.load()
        XCTAssertEqual(session.recovery?.outcome, .unknown)
        XCTAssertFalse(session.canRetry)
        let receiptBytes = try Data(contentsOf: store.journalURL)
        try FileManager.default.removeItem(at: store.fileURL)
        session.load()
        XCTAssertFalse(session.canWrite)
        XCTAssertNotNil(session.errorMessage)
        XCTAssertEqual(try Data(contentsOf: store.journalURL), receiptBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }
}

/// Transfer only this test fixture across Dispatch threads. The production
/// global ownership boundary, not this wrapper, serializes store operations.
private final class ParallelRecoveryWriters: @unchecked Sendable {
    let stores: [TaskConversationStore]
    let tasks: [LifeTask]
    let failureLock = NSLock()
    private var failures: [String] = []
    init(url: URL) throws {
        stores = [TaskConversationStore(fileURL: url), TaskConversationStore(fileURL: url)]
        tasks = try ["First", "Second"].map { try LifeTask(draft: TaskDraft(title: $0)) }
    }
    func run(_ index: Int) {
        do {
            for number in 0..<20 {
                _ = try stores[index].appendUserMessage("Observation \(number)", to: tasks[index])
                _ = try stores[index].updateProgressSummary("Summary \(number)", for: tasks[index])
            }
        } catch {
            failureLock.lock()
            failures.append(error.localizedDescription)
            failureLock.unlock()
        }
    }
    func errors() -> [String] {
        failureLock.lock()
        defer { failureLock.unlock() }
        return failures
    }
}

extension TaskConversationStoreTests {
    func testIndependentConcurrentStoreInstancesPreserveBothThreads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LW018-parallel-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try ParallelRecoveryWriters(url: directory.appendingPathComponent("threads.json"))
        DispatchQueue.concurrentPerform(iterations: 2) { fixture.run($0) }
        XCTAssertEqual(fixture.errors(), [])
        for index in 0..<2 {
            let thread = try XCTUnwrap(fixture.stores[index].retainedThread(taskID: fixture.tasks[index].id))
            XCTAssertEqual(thread.messages.count, 40)
            XCTAssertEqual(Set(thread.messages.map(\.id)).count, 40)
            XCTAssertEqual(thread.progressSummary, "Summary 19")
            XCTAssertEqual(thread.messages.filter { $0.role == .user }.map(\.content), (0..<20).map { "Observation \($0)" })
        }
    }
}

final class TaskConversationStoreTests: XCTestCase {
    func testThreadUsesStableTaskIdentityAcrossRenameAndCompletion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardThreadTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"))
        let taskID = UUID()
        let original = try LifeTask(id: taskID, draft: TaskDraft(id: taskID, title: "Fix toilet"), createdAt: Date(timeIntervalSinceReferenceDate: 10))
        let created = try XCTUnwrap(store.thread(for: original, now: Date(timeIntervalSinceReferenceDate: 20)))
        XCTAssertEqual(created.taskID, taskID)
        let renamed = try LifeTask(id: taskID, draft: TaskDraft(id: taskID, title: "Fix running toilet", status: .completed), createdAt: original.createdAt, modifiedAt: Date(timeIntervalSinceReferenceDate: 30))
        let saved = try store.appendUserMessage("It still leaks", to: renamed, now: Date(timeIntervalSinceReferenceDate: 40))
        XCTAssertEqual(saved.taskID, taskID)
        XCTAssertEqual(saved.taskTitleAtLastUpdate, "Fix running toilet")
        XCTAssertEqual(saved.progressSummary, "It still leaks")
        XCTAssertEqual(saved.messages.map(\.role), [.user, .assistant])
        let reloaded = try XCTUnwrap(TaskConversationStore(fileURL: store.fileURL).thread(for: renamed, createIfNeeded: false))
        XCTAssertEqual(reloaded.messages, saved.messages)
        XCTAssertEqual(reloaded.taskTitleAtLastUpdate, "Fix running toilet")
    }

    func testMissingTaskDoesNotDeleteOrMixArchivedThread() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardThreadTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"))
        let first = try LifeTask(draft: TaskDraft(title: "First task"))
        let second = try LifeTask(draft: TaskDraft(title: "Second task"))
        _ = try store.appendUserMessage("First observation", to: first)
        _ = try store.appendUserMessage("Second observation", to: second)
        let threads = try store.allThreads()
        XCTAssertEqual(Set(threads.map(\.taskID)), Set([first.id, second.id]))
        XCTAssertEqual(threads.first { $0.taskID == first.id }?.messages.first?.content, "First observation")
    }

    func testInvalidOrEmptyWritesCannotReplaceExistingThread() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardThreadTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"))
        let task = try LifeTask(draft: TaskDraft(title: "Protect record"))
        let original = try store.appendUserMessage("Observation", to: task)
        XCTAssertThrowsError(try store.appendUserMessage("  \n", to: task)) { error in
            XCTAssertEqual(error as? TaskConversationStoreError, .emptyMessage)
        }
        XCTAssertEqual(try store.thread(for: task, createIfNeeded: false), original)
    }
}


private actor HeldTaskChatResponder: LocalConversationResponding {
    private var reply: CheckedContinuation<String, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func reply(to prompt: LocalConversationPrompt) async throws -> String {
        await withCheckedContinuation { continuation in
            reply = continuation
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if reply == nil { await withCheckedContinuation { started = $0 } }
    }

    func finish() {
        reply?.resume(returning: "Late answer")
        reply = nil
    }
}
