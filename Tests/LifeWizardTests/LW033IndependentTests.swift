import Foundation
import XCTest
@testable import LifeWizard

// LW033 audit reproductions retained for R1 red/green verification. Synthetic inputs.
@MainActor
private final class LW033ObservedRepository: TaskRepository {
    let storage: PortableTaskRepository
    var exactOverride: LifeTask?
    var fullReadCount = 0
    var saveCount = 0
    var deleteCount = 0
    var onRead: ((Int) throws -> Void)?
    var afterSave: (() -> Void)?
    init(_ rows: [LifeTask]) { storage = PortableTaskRepository(tasks: rows) }
    func fetchTasks() throws -> [LifeTask] {
        fullReadCount += 1
        try onRead?(fullReadCount)
        return try storage.fetchTasks()
    }
    func fetchTask(id: UUID) throws -> LifeTask { try exactOverride ?? storage.fetchTask(id: id) }
    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? { try storage.fetchRecurrenceSeries(id: id) }
    func save(_ task: LifeTask) throws { try saveBatch([task], recurrenceSeries: []) }
    func save(_ tasks: [LifeTask]) throws { try saveBatch(tasks, recurrenceSeries: []) }
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }
    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        saveCount += 1
        try storage.saveBatch(tasks, recurrenceSeries: recurrenceSeries)
        afterSave?()
    }
    func delete(id: UUID) throws { deleteCount += 1; try storage.delete(id: id) }
}

@MainActor
class LW033Fixture: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "03300000-0000-4000-8000-%012x", n))! }
    func row(_ n: Int, title: String? = nil) throws -> LifeTask {
        try LifeTask(id: id(n), draft: TaskDraft(id: id(n), title: title ?? "Synthetic row \(n)"), createdAt: now)
    }
    func directory() throws -> URL {
        let url = try canonicalTestTemporaryDirectory().appendingPathComponent("LW033-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}

@MainActor
final class LW033SupportedBoundaryTests: LW033Fixture {
    func testDisplayedCompletionControlAndChangedTimestampRejection() throws {
        for changed in [false, true] {
            let repository = LW033ObservedRepository([try row(1)]), history = PortableConversationRepository()
            let authority = TaskService(repository: repository)
            let loop = OneActionLoop(taskService: authority, conversationRepository: history)
            guard case let .task(displayed, _) = try loop.reload(at: now).recommendation else { return XCTFail() }
            if changed {
                var draft = displayed.draft; draft.notes = "newer editor"
                _ = try authority.update(displayed, from: draft, at: now.addingTimeInterval(1))
                let before = repository.storage.tasks, writes = repository.saveCount
                XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(2)))
                XCTAssertEqual(repository.storage.tasks, before); XCTAssertEqual(repository.saveCount, writes)
            } else {
                _ = try loop.complete(displayed: displayed, at: now.addingTimeInterval(2))
                XCTAssertEqual(repository.storage.tasks.count, 1)
                XCTAssertEqual(repository.storage.tasks[0].status, .completed)
                XCTAssertEqual(repository.saveCount, 1)
            }
        }
    }
    func testIdenticalAndDifferentDuplicatesRejectEveryPrimaryMutation() throws {
        var first = try row(1)
        first.recurrence = TaskRecurrence(frequency: .daily, interval: 1)
        first.dueDate = now; first.recurrenceSeriesID = id(90)
        first.recurrenceAnchorDate = now; first.recurrenceOccurrenceDate = now
        first.isRecurrenceSeriesActive = true; first.hasAdvancedRecurrence = false
        for identical in [true, false] { for reversed in [false, true] { for action in 0..<8 {
            var other = first; if !identical { other.notes = "different payload" }
            let rows = reversed ? [other, first] : [first, other]
            let repository = LW033ObservedRepository(rows)
            let authority = TaskService(repository: repository)
            var notifications = 0; authority.setMutationHandler { notifications += 1 }
            let selected = rows[0]
            XCTAssertThrowsError(try {
                switch action {
                case 0: _ = try authority.update(selected, from: selected.draft, at: now)
                case 1: _ = try authority.setStatus(.completed, for: selected, at: now)
                case 2: _ = try authority.setStatus(.cancelled, for: selected, at: now)
                case 3: _ = try authority.setOrganization(.later, for: selected, at: now)
                case 4: _ = try authority.endRecurrence(for: selected, at: now)
                case 5: try authority.delete(selected)
                case 6: _ = try authority.createSubtasks(for: selected, titles: ["Synthetic child"], at: now)
                default: _ = try authority.terminalEffectSnapshot(for: selected, resultingStatus: .completed)
                }
            }())
            XCTAssertEqual(repository.storage.tasks, rows)
            XCTAssertTrue(repository.storage.series.isEmpty)
            XCTAssertEqual(repository.saveCount + repository.deleteCount + notifications, 0)
        } } }
    }

    func testExactFullDisagreementAndReadFailuresNeverWrite() throws {
        let original = try row(1)
        for fault in 0..<5 {
            let repository = LW033ObservedRepository([original])
            repository.onRead = { _ in
                switch fault {
                case 0: repository.storage.tasks = []
                case 1: repository.storage.tasks[0].notes = "intervening edit"
                case 2: repository.storage.tasks.append(original)
                case 3: throw TaskRepositoryError.storage("synthetic read failure")
                default: break
                }
            }
            if fault == 4 { repository.exactOverride = try row(2) }
            XCTAssertThrowsError(try TaskService(repository: repository).setOrganization(.later, for: original, at: now))
            XCTAssertEqual(repository.saveCount, 0)
            XCTAssertEqual(repository.deleteCount, 0)
        }
    }

    func testSameClockStaleEditorsCannotOverwriteNewerPayloadOrReinsertedIdentity() throws {
        let original = try row(1)
        for reinsertion in [false, true] {
            var replacement = original
            if reinsertion { replacement = try LifeTask(id: original.id, draft: original.draft,
                createdAt: now.addingTimeInterval(1), modifiedAt: now) }
            else { replacement.notes = "preserve independent editor" }
            let repository = LW033ObservedRepository([replacement])
            var draft = original.draft; draft.title = "stale rename"
            XCTAssertThrowsError(try TaskService(repository: repository).update(original, from: draft, at: now))
            XCTAssertEqual(repository.storage.tasks, [replacement])
            XCTAssertEqual(repository.saveCount, 0)
        }
    }

    func testUniqueReplacementKeepsIdentityDespiteDraftIDAndUnrelatedDuplicates() throws {
        let original = try row(1), a = try row(2), b = try row(2, title: "duplicate other")
        let repository = LW033ObservedRepository([original, a, b])
        let draft = TaskDraft(id: id(2), title: original.title, notes: "intended edit")
        let saved = try TaskService(repository: repository).update(original, from: draft, at: now)
        var expected = original; expected.notes = draft.notes
        XCTAssertEqual(saved, expected)
        XCTAssertEqual(repository.storage.tasks, [expected, a, b])
        XCTAssertEqual(repository.storage.lastStagedTaskIDs, [original.id])
    }

    func testDuplicateTitleSkippingDoesNotAuthorizeAnIDOverwrite() throws {
        let original = try row(1), corrupt = try row(2)
        for sameTitle in [true, false] {
            let repository = LW033ObservedRepository([original, corrupt, corrupt])
            let authority = TaskService(repository: repository)
            let colliding = TaskDraft(id: original.id, title: sameTitle ? original.title : "different title")
            if sameTitle {
                let result = try authority.saveReviewedDrafts([colliding], at: now)
                XCTAssertTrue(result.created.isEmpty)
                XCTAssertEqual(result.skippedDuplicateTitles, [original.title])
                XCTAssertTrue(repository.storage.lastStagedTaskIDs.isEmpty)
            } else { XCTAssertThrowsError(try authority.saveReviewedDrafts([colliding], at: now)) }
            XCTAssertEqual(repository.storage.tasks, [original, corrupt, corrupt])
        }
        let repository = LW033ObservedRepository([])
        let drafts = [TaskDraft(id: id(10), title: "Same"), TaskDraft(id: id(10), title: "Same")]
        let result = try TaskService(repository: repository).saveReviewedDrafts(drafts, at: now)
        XCTAssertEqual(result.created.count, 1); XCTAssertEqual(result.skippedDuplicateTitles, ["Same"])
        XCTAssertEqual(repository.storage.tasks, result.created)
    }

    func testRecurrenceReplacementAndSuccessorSurviveCommitThenThrowWithoutReplay() throws {
        for fault in 0..<3 {
            let repository = LW033ObservedRepository([])
            let service = TaskService(repository: repository)
            let task = try service.create(draft: TaskDraft(id: id(1), title: "Synthetic repeat", dueDate: now,
                                                          recurrence: TaskRecurrence(frequency: .daily, interval: 1)), at: now)
            let series = repository.storage.series
            repository.storage.failBatchAfterStaging = fault == 1
            repository.storage.failAfterBatchCommit = fault == 2
            if fault == 0 { _ = try service.setStatus(.completed, for: task, at: now.addingTimeInterval(1)) }
            else { XCTAssertThrowsError(try service.setStatus(.completed, for: task, at: now.addingTimeInterval(1))) }
            if fault == 1 {
                XCTAssertEqual(repository.storage.tasks, [task]); XCTAssertEqual(repository.storage.series, series)
            } else {
                XCTAssertEqual(repository.storage.tasks.count, 2)
                let saved = try XCTUnwrap(repository.storage.tasks.first { $0.id == task.id })
                let next = try XCTUnwrap(repository.storage.tasks.first { $0.id != task.id })
                XCTAssertEqual(saved.status, .completed); XCTAssertEqual(saved.hasAdvancedRecurrence, true)
                XCTAssertEqual(next.status, .pending); XCTAssertEqual(next.recurrenceSeriesID, task.recurrenceSeriesID)
                XCTAssertGreaterThan(next.dueDate!, task.dueDate!)
                let before = repository.storage.tasks, saves = repository.saveCount
                repository.storage.failAfterBatchCommit = false
                XCTAssertThrowsError(try service.setStatus(.completed, for: task, at: now.addingTimeInterval(2)))
                XCTAssertEqual(repository.storage.tasks, before); XCTAssertEqual(repository.saveCount, saves)
            }
        }
    }

    func testMainReceiptReadFailureAfterTaskCommitDoesNotReplayOnReconstruction() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let repository = LW033ObservedRepository([]), history = PortableConversationRepository()
        let authority = TaskService(repository: repository)
        let service = ConversationService(taskService: authority, repository: history, submissionPolicy: .routineOnSubmission)
        let receipts = MainSubmissionReceiptStore(directory: root, scopeID: id(90))
        let session = MainSubmissionRecoverySession(service: service, receipts: receipts)
        let input = "  Add synthetic verification note.\n"
        try session.prepare(input, attemptID: id(91), messageID: id(92), at: now)
        repository.storage.failAfterBatchCommit = true
        XCTAssertThrowsError(try session.send())
        XCTAssertEqual(repository.storage.tasks.count, 1)
        XCTAssertEqual(history.messages.filter { $0.proposal?.status == .executing }.count, 1)
        let saved = repository.storage.tasks, messages = history.messages, writes = repository.saveCount
        history.failMessageReads = true
        let reopened = MainSubmissionRecoverySession(service: service, receipts: receipts)
        reopened.reload(); XCTAssertEqual(reopened.evidence, .unknown)
        XCTAssertEqual(reopened.recoverableText, input)
        history.failMessageReads = false; repository.storage.failAfterBatchCommit = false
        for _ in 0..<3 { reopened.reload(); XCTAssertThrowsError(try reopened.send()) }
        XCTAssertEqual(reopened.evidence, .inputCommitted(processingReturned: false))
        XCTAssertEqual(repository.storage.tasks, saved); XCTAssertEqual(history.messages, messages)
        XCTAssertEqual(repository.saveCount, writes)
    }

    func testPostCommitRefreshFaultActuallyOccursAfterOneBatch() throws {
        let original = try row(1), repository = LW033ObservedRepository([try row(1)])
        let loop = OneActionLoop(taskService: TaskService(repository: repository), conversationRepository: PortableConversationRepository())
        _ = try loop.reload(at: now)
        var armed = false
        repository.afterSave = { armed = true; repository.storage.failReads = true }
        guard case .needsReload = try loop.complete(displayed: original, at: now.addingTimeInterval(1)) else { return XCTFail("Expected refresh recovery") }
        XCTAssertTrue(armed); XCTAssertEqual(repository.saveCount, 1)
        XCTAssertEqual(repository.storage.tasks.first?.status, .completed)
        repository.storage.failReads = false
        XCTAssertThrowsError(try loop.complete(displayed: original, at: now.addingTimeInterval(2)))
        XCTAssertEqual(repository.saveCount, 1)
    }

    func testProjectBatchFaultsAndSubtasksPreserveActualIdentities() throws {
        for fault in 0..<3 {
            let repository = LW033ObservedRepository([])
            let service = TaskService(repository: repository)
            repository.storage.failBatchAfterStaging = fault == 1
            repository.storage.failAfterBatchCommit = fault == 2
            if fault == 0 { _ = try service.createProject(title: "Synthetic project", subtaskTitles: ["Synthetic A", "Synthetic B"], at: now) }
            else { XCTAssertThrowsError(try service.createProject(title: "Synthetic project", subtaskTitles: ["Synthetic A", "Synthetic B"], at: now)) }
            if fault == 1 { XCTAssertTrue(repository.storage.tasks.isEmpty) }
            else {
                let before = repository.storage.tasks
                XCTAssertEqual(before.count, 3); XCTAssertEqual(Set(before.map(\.id)).count, 3)
                let parent = try XCTUnwrap(before.first { $0.title == "Synthetic project" })
                XCTAssertEqual(before.filter { $0.parentTaskID == parent.id }.map(\.title).sorted(), ["Synthetic A", "Synthetic B"])
                repository.storage.failAfterBatchCommit = false
                let child = try service.createSubtasks(for: parent, titles: ["Synthetic C"], at: now)
                XCTAssertEqual(child.count, 1); XCTAssertEqual(child.first?.parentTaskID, parent.id)
                XCTAssertEqual(repository.storage.tasks, before + child)
            }
        }
    }
}

@MainActor
final class LW033CounterexampleTests: LW033Fixture {
    // Desired safety assertions remain RED when the application violates them.
    func testDisplayedCompletionCannotAdoptSameClockRecurrenceEdit() throws {
        let repository = LW033ObservedRepository([])
        let service = TaskService(repository: repository)
        let original = try service.create(draft: TaskDraft(id: id(1), title: "Synthetic displayed task", dueDate: now), at: now)
        let loop = OneActionLoop(taskService: service, conversationRepository: PortableConversationRepository())
        guard case let .task(displayed, _) = try loop.reload(at: now).recommendation else { return XCTFail("Missing display") }
        XCTAssertEqual(displayed, original)
        var draft = original.draft; draft.recurrence = TaskRecurrence(frequency: .daily, interval: 1)
        let edited = try service.update(original, from: draft, at: now) // Real independent editor, colliding clock.
        let before = repository.storage.tasks, series = repository.storage.series, saves = repository.saveCount
        XCTAssertNotEqual(edited, displayed); XCTAssertEqual(edited.modifiedAt, displayed.modifiedAt)
        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(1)))
        XCTAssertEqual(repository.storage.tasks, before)
        XCTAssertEqual(repository.storage.series, series)
        XCTAssertEqual(repository.saveCount, saves)
    }

    func testAmbiguousReferenceCannotBecomeNewParentOrDependency() throws {
        for parent in [false, true] { for reversed in [false, true] {
            let target = try row(1), open = try row(2)
            var closed = open; closed.status = .completed; closed.title = "Synthetic other reference"
            let rows = [target] + (reversed ? [closed, open] : [open, closed])
            let repository = LW033ObservedRepository(rows), service = TaskService(repository: repository)
            XCTAssertThrowsError(try {
                if parent { _ = try service.move(target, toParent: open.id, at: now) }
                else { _ = try service.setDependencies([open.id], for: target, at: now) }
            }())
            XCTAssertEqual(repository.storage.tasks, rows)
            XCTAssertEqual(repository.saveCount, 0)
        } }
    }

    func testDuplicateOtherRowCannotHideIncomingReferenceAndPermitDeletion() throws {
        for parent in [false, true] { for reversed in [false, true] {
            let target = try row(1)
            var dependent = try row(2)
            if parent { dependent.parentTaskID = target.id } else { dependent.dependencyIDs = [target.id] }
            let unrelated = try row(2, title: "Synthetic other row")
            let rows = [target] + (reversed ? [unrelated, dependent] : [dependent, unrelated])
            let repository = LW033ObservedRepository(rows)
            XCTAssertThrowsError(try TaskService(repository: repository).delete(target))
            XCTAssertEqual(repository.storage.tasks, rows)
            XCTAssertEqual(repository.deleteCount, 0)
        } }
    }

    func testDurableDeletionApprovalCannotRemoveReferencedUniqueTarget() throws {
        let target = try row(1, title: "Synthetic parent")
        var child = try row(2, title: "Synthetic child"); child.parentTaskID = target.id
        let obscuring = try row(2, title: "Synthetic duplicate unrelated")
        let rows = [target, child, obscuring], repository = LW033ObservedRepository([target, child, obscuring])
        let history = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: repository), repository: history)
        _ = try service.submit("Delete Synthetic parent", at: now)
        let proposal = try XCTUnwrap(history.messages.compactMap(\.proposal).last)
        XCTAssertEqual(proposal.status, .pending); XCTAssertNotNil(proposal.deletionSnapshot)
        _ = try? service.approve(proposalID: proposal.id, at: now.addingTimeInterval(1))
        // No assumption that throwing means rollback: inspect task and durable approval.
        XCTAssertEqual(repository.storage.tasks, rows)
        XCTAssertEqual(repository.deleteCount, 0)
        XCTAssertNotEqual(history.messages.first { $0.proposal?.id == proposal.id }?.proposal?.status, .approved)
        let after = repository.storage.tasks, writes = repository.deleteCount
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now.addingTimeInterval(2)))
        XCTAssertEqual(repository.storage.tasks, after); XCTAssertEqual(repository.deleteCount, writes)
    }

    func testTaskThreadMustRejectAmbiguousOpenAndClosedTaskIdentity() throws {
        for reversed in [false, true] {
            let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
            let open = try row(1); var closed = open; closed.status = .completed; closed.title = "Other title"
            let rows = reversed ? [closed, open] : [open, closed]
            let repository = LW033ObservedRepository(rows)
            let store = TaskConversationStore(fileURL: root.appendingPathComponent("synthetic.json"))
            let session = TaskConversationSession(taskID: open.id, taskService: TaskService(repository: repository), store: store)
            session.load(); XCTAssertFalse(session.canWrite)
            XCTAssertFalse(session.append("Synthetic ambiguous observation"))
            XCTAssertTrue(try store.retainedThread(taskID: open.id)?.messages.isEmpty ?? true)
            XCTAssertEqual(repository.storage.tasks, rows)
            XCTAssertEqual(repository.saveCount, 0)
        }
    }

    func testEditorReminderMustRejectAmbiguousTaskIdentity() async throws {
        let first = try row(1), other = try row(1, title: "Other identity payload")
        let tasks = LW033ObservedRepository([first])
        var draft = first.draft; draft.notes = "synthetic editor write"
        let saved = try TaskService(repository: tasks).update(first, from: draft, at: now)
        let reminders = ReminderTestReminderRepository(reminders: [])
        let center = ReminderTestNotificationCenter()
        center.authorization = .notDetermined; center.suspendNextAuthorization = true
        let service = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)
        let work = Task { try await service.saveEditorReminder(taskID: first.id,
            draft: ReminderDraft(schedule: .relative(minutes: 10)), expectedReminder: ReminderIntentExpectation(nil), at: now) }
        await center.waitForSuspendedAuthorization()
        // Corruption supplied by the test during the real authorization suspension.
        // This is NOT evidence that SwiftData can create duplicate unique rows.
        tasks.storage.tasks.append(other)
        center.resumeSuspendedAuthorization()
        do {
            _ = try await work.value
            XCTFail("Ambiguous UUID must not acquire new reminder intent")
        } catch { /* Rejection before durable reminder write is expected. */ }
        XCTAssertTrue(reminders.reminders.isEmpty)
        XCTAssertEqual(tasks.storage.tasks, [saved, other])
        XCTAssertTrue(center.addedRequests.isEmpty) // No reconciliation or native action requested by this audit.
    }
}

@MainActor
final class LW033ContractLimitTests: LW033Fixture {
    func testInjectedWriterBetweenChecksIsOutsideAtomicGuarantee() throws {
        let original = try row(1), repository = LW033ObservedRepository([try row(1)])
        repository.onRead = { count in if count == 2 { repository.storage.tasks[0].notes = "Injected independent commit" } }
        // Models an external/context writer. No ordinary MainActor app interleave is claimed.
        _ = try TaskService(repository: repository).setOrganization(.later, for: original, at: now)
        XCTAssertNil(repository.storage.tasks[0].notes)
        XCTAssertEqual(repository.saveCount, 1)
    }

    func testUniqueSameIDProposalPayloadReplacementIsNotBoundToDisplayedBody() throws {
        let tasks = PortableTaskRepository(tasks: []), history = PortableConversationRepository()
        let original = ConversationProposal(id: id(1), sourceText: "Synthetic Alpha", operations: [.create(draft: TaskDraft(title: "Synthetic Alpha"))])
        let message = ConversationMessage(id: id(2), role: .assistant, content: "Review Alpha", proposal: original)
        try history.save(message)
        let review = PendingProposalReview(service: ConversationService(taskService: TaskService(repository: tasks), repository: history))
        review.load(); XCTAssertEqual(review.messages, [message])
        var substituted = message; substituted.proposal?.operations = [.create(draft: TaskDraft(title: "Synthetic Beta"))]
        try history.save(substituted) // Conditional adapter writer; no production pending-body replacement path demonstrated.
        review.approve(original.id)
        XCTAssertEqual(tasks.tasks.map(\.title), ["Synthetic Beta"])
        XCTAssertEqual(history.messages.first?.proposal?.status, .approved)
    }
}

@MainActor
final class LW033R1NeighborTests: LW033Fixture {
    func testSafeDeletionAndRelationshipRepairBesideUnrelatedDuplicates() throws {
        let target = try row(1), a = try row(2), b = try row(2, title: "Duplicate other")
        let repository = LW033ObservedRepository([target, a, b])
        try TaskService(repository: repository).delete(target)
        XCTAssertEqual(repository.storage.tasks, [a, b])
        var linked = target; linked.dependencyIDs = [a.id]; linked.parentTaskID = a.id
        repository.storage.tasks = [linked, a, b]
        let authority = TaskService(repository: repository)
        XCTAssertThrowsError(try authority.update(linked, from: linked.draft, at: now))
        XCTAssertEqual(repository.storage.tasks, [linked, a, b])
        var repair = linked.draft; repair.dependencyIDs = []; repair.parentTaskID = nil
        let saved = try authority.update(linked, from: repair, at: now)
        XCTAssertEqual(repository.storage.tasks, [saved, a, b])
        XCTAssertEqual(saved, target)
    }

    func testThreadSummaryAndArchiveInspectionDoNotWriteOnAmbiguity() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try row(1), repository = LW033ObservedRepository([try row(1)])
        let authority = TaskService(repository: repository)
        let store = TaskConversationStore(fileURL: root.appendingPathComponent("threads.json"))
        let session = TaskConversationSession(taskID: original.id, taskService: authority, store: store)
        session.load(); XCTAssertTrue(session.append("Synthetic previous observation"))
        session.updateProgressSummary("Synthetic retained summary")
        XCTAssertNil(session.errorMessage)
        let transcript = try Data(contentsOf: store.fileURL), journal = try Data(contentsOf: store.journalURL)
        repository.storage.tasks.append(try row(1, title: "Other task"))
        session.draft = "Retain unsent text"
        session.load(); session.updateProgressSummary("Must not save")
        XCTAssertFalse(session.canWrite); XCTAssertNotNil(session.errorMessage)
        XCTAssertEqual(session.draft, "Retain unsent text")
        XCTAssertTrue(try authority.unambiguousTasksByID().isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), transcript)
        XCTAssertEqual(try Data(contentsOf: store.journalURL), journal)
        XCTAssertEqual(try store.retainedThread(taskID: original.id)?.progressSummary, "Synthetic retained summary")
    }

    func testAmbiguousLoadRetainsOutstandingReceiptWithoutCleanup() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try row(1), tasks = LW033ObservedRepository([try row(1)])
        let store = TaskConversationStore(fileURL: root.appendingPathComponent("threads.json"))
        let result = try store.submit("Synthetic durable text", to: original, now: now)
        XCTAssertEqual(result.outcome, .committed)
        let transcript = try Data(contentsOf: store.fileURL), journal = try Data(contentsOf: store.journalURL)
        tasks.storage.tasks.append(original)
        let session = TaskConversationSession(taskID: original.id, taskService: TaskService(repository: tasks), store: store)
        session.load(); session.load()
        XCTAssertFalse(session.canWrite)
        XCTAssertEqual(session.recovery?.receipt, result.receipt)
        XCTAssertEqual(try Data(contentsOf: store.fileURL), transcript)
        XCTAssertEqual(try Data(contentsOf: store.journalURL), journal)
    }

    func testAmbiguousReminderSaveDisableAndRemovalPreserveIntentAndRequests() async throws {
        let original = try row(1), tasks = LW033ObservedRepository([try row(1)])
        let reminders = ReminderTestReminderRepository(reminders: [])
        let center = ReminderTestNotificationCenter()
        let service = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)
        let saved = try service.saveReminder(taskID: original.id, draft: ReminderDraft(schedule: .relative(minutes: 10)), at: now)
        let identifier = ReminderSchedulePlanner().requestIdentifier(reminderID: saved.id)
        center.pendingIdentifiers = [identifier]
        tasks.storage.tasks.append(try row(1, title: "Ambiguous identity"))
        XCTAssertThrowsError(try service.saveReminder(taskID: original.id, draft: ReminderDraft(schedule: .relative(minutes: 20)), at: now))
        do { _ = try await service.disableReminder(taskID: original.id, at: now); XCTFail() } catch {}
        do { try await service.removeReminder(taskID: original.id); XCTFail() } catch {}
        do { _ = try await service.saveEditorReminder(taskID: original.id, draft: nil,
            expectedReminder: ReminderIntentExpectation(saved), at: now); XCTFail() } catch {}
        XCTAssertEqual(reminders.reminders, [saved]); XCTAssertEqual(center.pendingIdentifiers, [identifier])
        XCTAssertTrue(center.addedRequests.isEmpty)
        tasks.storage.tasks = [original]
        _ = try await service.disableReminder(taskID: original.id, at: now)
        XCTAssertEqual(reminders.reminders.first?.status, .disabled)
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)
    }
}
