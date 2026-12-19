import Foundation
import XCTest
@testable import LifeWizard

/// Production approval execution; faults live only at the repository boundary.
@MainActor
final class ApprovalWriteBoundaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func seed(_ operations: [TaskOperation], in history: PortableConversationRepository,
                      terminalEffect: TerminalEffectSnapshot? = nil) throws -> ConversationProposal {
        let proposal = ConversationProposal(sourceText: "Synthetic review", operations: operations,
                                            terminalEffect: terminalEffect)
        try history.save(ConversationMessage(role: .assistant, content: "Synthetic proposal", proposal: proposal))
        return proposal
    }

    private func assertResolved(_ proposal: ConversationProposal, by service: ConversationService,
                                history: PortableConversationRepository,
                                status: ConversationProposalStatus = .rejected) throws {
        let result = try service.approve(proposalID: proposal.id, at: now)
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, status)
        XCTAssertEqual(history.messages.first { $0.proposal?.id == proposal.id }?.proposal?.status, status)
        XCTAssertEqual(history.messages.last?.role, .assistant)
        let durable = history.messages
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now)) {
            XCTAssertEqual($0 as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(history.messages, durable)
    }

    private func assertUncertain(_ proposal: ConversationProposal, by service: ConversationService,
                                 history: PortableConversationRepository) throws {
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now)) {
            XCTAssertEqual($0 as? ConversationError, .approvalOutcomeNeedsRecovery)
        }
        XCTAssertEqual(history.messages.first { $0.proposal?.id == proposal.id }?.proposal?.status, .executing)
        let durable = history.messages
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now)) {
            XCTAssertEqual($0 as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(history.messages, durable)
    }

    func testInvalidDraftRejectionPrecedesEveryTaskWrite() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic invalid", estimatedDurationMinutes: 0))], in: history)
        try assertResolved(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history)
        XCTAssertEqual(tasks.attempts, 0)
        XCTAssertTrue(tasks.base.tasks.isEmpty)
        XCTAssertTrue(history.messages.last?.content.contains("No task changes were made") == true)
    }

    func testInvalidBatchRejectsWithoutSavingEarlierValidDraft() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let proposal = try seed([.createMany(drafts: [TaskDraft(title: "Synthetic valid"), TaskDraft(title: "Synthetic invalid", estimatedDurationMinutes: 0)])], in: history)
        try assertResolved(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history)
        XCTAssertEqual(tasks.attempts, 0)
        XCTAssertTrue(tasks.base.tasks.isEmpty)
    }

    func testRemovingEitherFinalActiveScheduleIsRejectedBeforeWrite() throws {
        for dueOnly in [true, false] {
            let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
            let authority = TaskService(repository: tasks)
            let task = try authority.create(draft: TaskDraft(title: "Synthetic repeat", dueDate: dueOnly ? now : nil,
                scheduledStart: dueOnly ? nil : now, recurrence: .init(frequency: .weekly, interval: 1)), at: now)
            let before = tasks.base.tasks, series = tasks.base.series, attempts = tasks.attempts
            let operation: TaskOperation = dueOnly
                ? .setDeadline(taskID: task.id, title: task.title, deadline: nil, expectedDeadline: now, expectedModifiedAt: now)
                : .setScheduledStart(taskID: task.id, title: task.title, scheduledStart: nil, expectedScheduledStart: now, expectedModifiedAt: now)
            let proposal = try seed([operation], in: history)
            try assertResolved(proposal, by: ConversationService(taskService: authority, repository: history), history: history)
            XCTAssertEqual(tasks.base.tasks, before); XCTAssertEqual(tasks.base.series, series)
            XCTAssertEqual(tasks.attempts, attempts)
        }
    }

    func testAmbiguousMonthlySuccessorRejectsWithoutCompletingOrAdvancing() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.date(from: DateComponents(year: 2027, month: 1, day: 30, hour: 9))!
        let due = calendar.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 17))!
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let authority = TaskService(repository: tasks, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let source = try authority.create(draft: TaskDraft(title: "Synthetic monthly", dueDate: due, scheduledStart: start,
            recurrence: .init(frequency: .monthly, interval: 1)), at: start)
        _ = try authority.setStatus(.completed, for: source, at: start)
        let task = try XCTUnwrap(tasks.base.tasks.first { $0.isOpen })
        let proposal = try seed([.complete(taskID: task.id, title: task.title, expectedStatus: task.status,
            expectedModifiedAt: task.modifiedAt)], in: history,
            terminalEffect: try authority.terminalEffectSnapshot(for: task, resultingStatus: .completed))
        let before = tasks.base.tasks, series = tasks.base.series, attempts = tasks.attempts
        try assertResolved(proposal, by: ConversationService(taskService: authority, repository: history), history: history)
        XCTAssertEqual(tasks.base.tasks, before); XCTAssertEqual(tasks.base.series, series)
        XCTAssertEqual(tasks.attempts, attempts)
    }

    func testKnownRejectionAfterEarlierOperationReportsPartialNotRollback() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic committed")),
            .create(draft: TaskDraft(title: "Synthetic invalid", estimatedDurationMinutes: 0))], in: history)
        try assertResolved(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history, status: .partiallyCompleted)
        XCTAssertEqual(tasks.base.tasks.map(\.title), ["Synthetic committed"])
        XCTAssertEqual(tasks.attempts, 1); XCTAssertEqual(tasks.commits, 1)
        XCTAssertTrue(history.messages.last?.content.contains("Completed 1 change(s)") == true)
    }

    func testRepositoryPrewriteFailureStillHasNoGeneralRollbackGuarantee() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        tasks.failure = .before
        let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic unknown"))], in: history)
        try assertUncertain(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history)
        XCTAssertEqual(tasks.attempts, 1); XCTAssertEqual(tasks.commits, 0)
        XCTAssertTrue(tasks.base.tasks.isEmpty)
    }

    func testCommitThenThrowRemainsExecutingAndCannotReplay() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        tasks.failure = .after
        let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic saved"))], in: history)
        try assertUncertain(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history)
        XCTAssertEqual(tasks.base.tasks.map(\.title), ["Synthetic saved"])
        XCTAssertEqual(tasks.attempts, 1); XCTAssertEqual(tasks.commits, 1)
    }

    func testDomainShapedRepositoryErrorsNeverProveRollback() throws {
        for error: any Error in [TaskValidationError.invalidEstimatedDuration, RecurrenceError.cannotRemoveActiveSchedule] {
            for failure: ApprovalBoundaryTasks.Failure in [.before, .after] {
                let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
                tasks.failure = failure; tasks.error = error
                let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic domain error"))], in: history)
                try assertUncertain(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history)
                XCTAssertEqual(tasks.attempts, 1)
                XCTAssertEqual(tasks.base.tasks.count, failure == .after ? 1 : 0)
                XCTAssertEqual(tasks.commits, failure == .after ? 1 : 0)
            }
        }
    }

    func testOutcomeSaveFailureRetainsExecutingEvenAfterConfirmedCommit() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic outcome"))], in: history)
        history.failMessageSaveAt = history.messageSaveAttempts + 2
        try assertUncertain(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history)
        XCTAssertEqual(tasks.base.tasks.map(\.title), ["Synthetic outcome"])
        XCTAssertEqual(tasks.attempts, 1); XCTAssertEqual(tasks.commits, 1)
    }

    func testConfirmationMessageFailurePreservesDurableApprovedOutcome() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let proposal = try seed([.create(draft: TaskDraft(title: "Synthetic confirmation"))], in: history)
        history.failMessageSaveAt = history.messageSaveAttempts + 3
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: history)
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now)) {
            XCTAssertEqual($0 as? ConversationError, .confirmationMessageNotSaved)
        }
        XCTAssertEqual(history.messages.first?.proposal?.status, .approved)
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now)) {
            XCTAssertEqual($0 as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(tasks.base.tasks.map(\.title), ["Synthetic confirmation"])
        XCTAssertEqual(tasks.attempts, 1); XCTAssertEqual(tasks.commits, 1)
    }

    func testReminderReadFailurePreservesIntentAndExecutingCheckpoint() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let authority = TaskService(repository: tasks)
        let task = try authority.create(draft: TaskDraft(title: "Synthetic reminder"), at: now)
        let original = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 10, minute: 0)))
        let repository = ApprovalBoundaryReminders(original), center = ReminderTestNotificationCenter()
        let reminders = ReminderService(repository: repository, taskRepository: tasks, notificationCenter: center)
        let service = ConversationService(taskService: authority, repository: history, reminderService: reminders)
        let proposal = try seed([.setReminderGuarded(taskID: task.id, title: task.title, expectedModifiedAt: task.modifiedAt,
            expectedReminder: ReminderIntentExpectation(original),
            reminder: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))))], in: history)
        let before = tasks.base.tasks, attempts = tasks.attempts
        repository.failRead = true
        try assertUncertain(proposal, by: service, history: history)
        repository.failRead = false
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now))
        XCTAssertEqual(repository.base.reminders, [original]); XCTAssertEqual(repository.saves, 0)
        XCTAssertEqual(tasks.base.tasks, before); XCTAssertEqual(tasks.attempts, attempts)
        XCTAssertTrue(center.addedRequests.isEmpty)
    }

    func testRecurringCompletionCommitThenDomainErrorCannotReplayOrDuplicateSuccessor() throws {
        for existingSuccessor in [false, true] {
            let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
            let engine = RecurrenceEngine()
            let authority = TaskService(repository: tasks, recurrenceEngine: engine)
            let task = try authority.create(draft: TaskDraft(title: "Synthetic daily", dueDate: now,
                recurrence: .init(frequency: .daily, interval: 1)), at: now)
            if existingSuccessor {
                var completed = task; completed.setStatus(.completed, at: now)
                tasks.base.tasks.append(try XCTUnwrap(engine.successor(for: completed, terminalDate: now)))
            }
            let proposal = try seed([.complete(taskID: task.id, title: task.title, expectedStatus: task.status,
                expectedModifiedAt: task.modifiedAt)], in: history,
                terminalEffect: try authority.terminalEffectSnapshot(for: task, resultingStatus: .completed))
            let attempts = tasks.attempts
            tasks.failure = .after; tasks.error = RecurrenceError.ambiguousSecondaryMonthlyAnchor
            try assertUncertain(proposal, by: ConversationService(taskService: authority, repository: history), history: history)
            XCTAssertEqual(tasks.attempts, attempts + 1)
            XCTAssertEqual(tasks.base.tasks.count, 2)
            let saved = try XCTUnwrap(tasks.base.tasks.first { $0.id == task.id })
            XCTAssertEqual(saved.status, .completed); XCTAssertEqual(saved.hasAdvancedRecurrence, true)
            XCTAssertEqual(Set(tasks.base.tasks.map(\.id)).count, 2)
            XCTAssertEqual(tasks.base.tasks.first { $0.id != task.id }?.recurrenceSeriesID, task.recurrenceSeriesID)
        }
    }

    func testValidApprovalStillCommitsAndAcknowledgesExactlyOnce() throws {
        let tasks = ApprovalBoundaryTasks(), history = PortableConversationRepository()
        let draft = TaskDraft(title: "Synthetic valid")
        let proposal = try seed([.create(draft: draft)], in: history)
        try assertResolved(proposal, by: ConversationService(taskService: TaskService(repository: tasks), repository: history), history: history, status: .approved)
        XCTAssertEqual(tasks.base.tasks.map(\.id), [draft.id])
        XCTAssertEqual(tasks.attempts, 1); XCTAssertEqual(tasks.commits, 1)
    }
}

@MainActor
private final class ApprovalBoundaryTasks: TaskRepository {
    enum Failure { case before, after }
    enum StorageError: Error { case unavailable }
    let base = PortableTaskRepository(tasks: [])
    var failure: Failure?
    var error: any Error = StorageError.unavailable
    private(set) var attempts = 0
    private(set) var commits = 0
    func fetchTasks() throws -> [LifeTask] { try base.fetchTasks() }
    func fetchTask(id: UUID) throws -> LifeTask { try base.fetchTask(id: id) }
    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? { try base.fetchRecurrenceSeries(id: id) }
    func save(_ task: LifeTask) throws { try saveBatch([task], recurrenceSeries: []) }
    func save(_ tasks: [LifeTask]) throws { try saveBatch(tasks, recurrenceSeries: []) }
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }
    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        attempts += 1
        if failure == .before { throw error }
        try base.saveBatch(tasks, recurrenceSeries: recurrenceSeries)
        commits += 1
        if failure == .after { throw error }
    }
    func delete(id: UUID) throws { try base.delete(id: id) }
}

@MainActor
private final class ApprovalBoundaryReminders: ReminderRepository {
    let base: ReminderTestReminderRepository
    var failRead = false
    private(set) var saves = 0
    init(_ reminder: LocalReminder) { base = ReminderTestReminderRepository(reminders: [reminder]) }
    func fetchReminders() throws -> [LocalReminder] {
        if failRead { throw ApprovalBoundaryTasks.StorageError.unavailable }
        return try base.fetchReminders()
    }
    func save(_ reminder: LocalReminder) throws { saves += 1; try base.save(reminder) }
    func delete(id: UUID) throws { try base.delete(id: id) }
    func delete(taskID: UUID) throws { try base.delete(taskID: taskID) }
    func fetchSettings() throws -> DailyReviewSettings { try base.fetchSettings() }
    func saveSettings(_ settings: DailyReviewSettings) throws { try base.saveSettings(settings) }
}
