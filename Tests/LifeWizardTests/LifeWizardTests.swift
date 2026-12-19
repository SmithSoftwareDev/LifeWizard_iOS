import XCTest
import SwiftData
@testable import LifeWizard

@MainActor
final class LifeWizardTests: XCTestCase {
    func testCreatingAnUnscheduledTaskKeepsDueDateNil() throws {
        let (_, service) = try makeService()

        let task = try service.create(draft: TaskDraft(title: "Take out trash"))

        XCTAssertEqual(task.title, "Take out trash")
        XCTAssertEqual(task.status, .pending)
        XCTAssertNil(task.dueDate)
        XCTAssertNil(task.scheduledStart)
        XCTAssertNil(task.completedAt)
    }

    func testUpdatingCompletingAndReopeningTask() throws {
        let (_, service) = try makeService()
        let createdAt = Date(timeIntervalSinceReferenceDate: 100)
        let completedAt = Date(timeIntervalSinceReferenceDate: 200)
        let reopenedAt = Date(timeIntervalSinceReferenceDate: 300)
        let task = try service.create(draft: TaskDraft(title: "Fold towels"), at: createdAt)

        let updated = try service.update(
            task,
            from: TaskDraft(
                title: "Fold clean towels",
                taskDescription: "Put them in the closet",
                status: .inProgress,
                priority: .high,
                notes: "Keep pairs together"
            ),
            at: completedAt
        )
        XCTAssertEqual(updated.title, "Fold clean towels")
        XCTAssertEqual(updated.status, .inProgress)
        XCTAssertEqual(updated.priority, .high)
        XCTAssertEqual(updated.notes, "Keep pairs together")

        let completed = try service.update(
            updated,
            from: TaskDraft(title: updated.title, status: .completed, priority: updated.priority),
            at: completedAt
        )
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.completedAt, completedAt)

        let reopened = try service.setStatus(.pending, for: completed, at: reopenedAt)
        XCTAssertEqual(reopened.status, .pending)
        XCTAssertNil(reopened.completedAt)
    }

    func testTasksPersistAcrossRepositoryInstances() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let firstService = TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(container))
        )
        let created = try firstService.create(
            draft: TaskDraft(
                title: "Check the truck",
                dueDate: Date(timeIntervalSinceReferenceDate: 5_000),
                priority: .urgent,
                recurrence: TaskRecurrence(frequency: .weekly, interval: 2)
            )
        )

        let secondService = TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(container))
        )
        let loaded = try secondService.allTasks()

        XCTAssertEqual(loaded, [created])
    }

    func testTasksPersistToDiskAcrossContainers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let created = try createTaskInDiskStore(at: storeURL)
        let reloadedContainer = try TaskModelContainer.make(storeURL: storeURL)
        let reloadedService = TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(reloadedContainer))
        )

        XCTAssertEqual(try reloadedService.allTasks(), [created])
    }

    func testMultipleTaskParserPreservesIndependentTasks() throws {
        let drafts = try TaskInputParser().parse("Take out trash, fold towels, and check the truck.")

        XCTAssertEqual(drafts.map(\.title), ["Take out trash", "fold towels", "check the truck"])
        XCTAssertTrue(drafts.allSatisfy { $0.dueDate == nil && $0.priority == .normal })
    }

    func testRepeatedBulkSubmissionDoesNotCreateOpenDuplicates() throws {
        let (_, service) = try makeService()
        let drafts = try TaskInputParser().parse("Take out trash, fold towels, and check the truck.")

        let firstSave = try service.saveReviewedDrafts(drafts)
        let secondSave = try service.saveReviewedDrafts(drafts)

        XCTAssertEqual(firstSave.created.count, 3)
        XCTAssertTrue(firstSave.skippedDuplicateTitles.isEmpty)
        XCTAssertTrue(secondSave.created.isEmpty)
        XCTAssertEqual(secondSave.skippedDuplicateTitles, ["Take out trash", "fold towels", "check the truck"])
        XCTAssertEqual(try service.allTasks().count, 3)
    }

    func testValidationRejectsBlankTitlesAndDeletingMissingTaskReportsError() throws {
        let (_, service) = try makeService()

        XCTAssertThrowsError(try service.create(draft: TaskDraft(title: "  "))) { error in
            XCTAssertEqual(error as? TaskValidationError, .emptyTitle)
        }
        XCTAssertThrowsError(try TaskInputParser().parse(" , ; ")) { error in
            XCTAssertEqual(error as? TaskInputParserError, .noTasksFound)
        }

        let missing = try LifeTask(draft: TaskDraft(title: "Missing"))
        XCTAssertThrowsError(try service.delete(missing)) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .taskNotFound)
        }
    }

    func testDeletingTaskRemovesItFromStorage() throws {
        let (_, service) = try makeService()
        let task = try service.create(draft: TaskDraft(title: "Discard old receipt"))

        try service.delete(task)

        XCTAssertTrue(try service.allTasks().isEmpty)
    }

    func testConversationCreatesUnscheduledTaskOnlyAfterApproval() throws {
        let (_, taskService, conversation) = try makeConversationServices()

        let messages = try conversation.submit("Add review outline.")
        let proposal = try XCTUnwrap(messages.last?.proposal)
        XCTAssertEqual(proposal.status, .pending)
        guard case let .create(draft) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected a create operation")
        }
        XCTAssertEqual(draft.title, "review outline")
        XCTAssertTrue(try taskService.allTasks().isEmpty)

        _ = try conversation.approve(proposalID: proposal.id)
        let tasks = try taskService.allTasks()
        XCTAssertEqual(tasks.map(\.title), ["review outline"])
        XCTAssertNil(tasks[0].dueDate)
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id)) { error in
            XCTAssertEqual(error as? ConversationError, .proposalNotPending)
        }
    }

    func testConversationParsesMultipleTasksAndHonorsCancellation() throws {
        let (_, taskService, conversation) = try makeConversationServices()

        let messages = try conversation.submit("Create draft slides, check references, and archive notes.")
        let proposal = try XCTUnwrap(messages.last?.proposal)
        guard case let .createMany(drafts) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected a multiple-create operation")
        }
        XCTAssertEqual(drafts.map(\.title), ["draft slides", "check references", "archive notes"])

        _ = try conversation.cancel(proposalID: proposal.id)
        XCTAssertTrue(try taskService.allTasks().isEmpty)
        XCTAssertEqual(try XCTUnwrap(conversation.allMessages().first(where: { $0.proposal?.id == proposal.id })?.proposal).status, .cancelled)
    }

    func testConversationResolvesTaskOperationsAndRejectsStaleProposal() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let outline = try taskService.create(draft: TaskDraft(title: "Review outline"))

        let completionMessages = try conversation.submit("Mark review outline complete.")
        let completionProposal = try XCTUnwrap(completionMessages.last?.proposal)
        _ = try conversation.approve(proposalID: completionProposal.id)
        XCTAssertEqual(try XCTUnwrap(try taskService.allTasks().first).status, .completed)

        let priorityMessages = try conversation.submit("Make review outline urgent.")
        let priorityProposal = try XCTUnwrap(priorityMessages.last?.proposal)
        _ = try conversation.approve(proposalID: priorityProposal.id)
        XCTAssertEqual(try XCTUnwrap(try taskService.allTasks().first).priority, .urgent)

        let reopenMessages = try conversation.submit("Reopen review outline.")
        let reopenProposal = try XCTUnwrap(reopenMessages.last?.proposal)
        _ = try conversation.approve(proposalID: reopenProposal.id)
        XCTAssertEqual(try XCTUnwrap(try taskService.allTasks().first).status, .pending)

        let deleteMessages = try conversation.submit("Delete review outline.")
        let deleteProposal = try XCTUnwrap(deleteMessages.last?.proposal)
        // Simulate an external deletion using the current authoritative row;
        // the original creation snapshot is intentionally stale by now.
        try taskService.delete(try XCTUnwrap(try taskService.allTasks().first(where: { $0.id == outline.id })))
        let afterApproval = try conversation.approve(proposalID: deleteProposal.id)
        XCTAssertEqual(try XCTUnwrap(afterApproval.first(where: { $0.proposal?.id == deleteProposal.id })?.proposal).status, .rejected)
        XCTAssertTrue(try taskService.allTasks().isEmpty)
    }

    func testInterpreterReportsAmbiguousMissingAndUnsupportedRequests() throws {
        let interpreter = OfflineTaskInterpreter()
        let alpha = try LifeTask(draft: TaskDraft(title: "Review outline"))
        let beta = try LifeTask(draft: TaskDraft(title: "Review notes"))

        guard case let .clarification(clarification) = interpreter.interpret("Mark review complete.", tasks: [alpha, beta]) else {
            return XCTFail("Expected a typed clarification")
        }
        XCTAssertEqual(clarification.intent, .complete)
        XCTAssertEqual(clarification.candidates.map(\.title), ["Review notes", "Review outline"])
        XCTAssertEqual(
            interpreter.interpret("Delete absent task.", tasks: []),
            .response("I couldn’t find a task named absent task.")
        )
        guard case let .response(message) = interpreter.interpret("Plan the whole week for me", tasks: []) else {
            return XCTFail("Expected unsupported response")
        }
        XCTAssertTrue(message.contains("isn’t supported offline"))
    }

    func testConversationPersistsAcrossDiskContainersWithoutExecutingPendingProposal() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardConversationTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let proposalID = try createPendingConversation(at: storeURL)
        let container = try TaskModelContainer.make(storeURL: storeURL)
        let tasks = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let conversation = ConversationService(
            taskService: tasks,
            repository: SwiftDataConversationRepository(context: ModelContext(container))
        )

        XCTAssertTrue(try tasks.allTasks().isEmpty)
        XCTAssertEqual(try XCTUnwrap(conversation.allMessages().first(where: { $0.proposal?.id == proposalID })?.proposal).status, .pending)
    }

    func testCapacityUpdatesDoNotCreateTasksAndPausePreservesTaskState() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let task = try taskService.create(draft: TaskDraft(title: "Draft slides"))

        _ = try conversation.submit("I have 15 minutes.")
        XCTAssertEqual(try conversation.currentCapacity().availableMinutes, 15)
        XCTAssertEqual(try taskService.allTasks(), [task])

        _ = try conversation.submit("Pause.")
        XCTAssertTrue(try conversation.currentCapacity().isPaused)
        _ = try conversation.submit("Continue.")
        XCTAssertFalse(try conversation.currentCapacity().isPaused)
        XCTAssertEqual(try taskService.allTasks(), [task])
    }

    func testTaskCreationWithDurationDoesNotChangeCapacity() throws {
        let (_, taskService, conversation) = try makeConversationServices()

        let messages = try conversation.submit("Add a 15-minute exercise task.")
        let proposal = try XCTUnwrap(messages.last?.proposal)
        guard case let .create(draft) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected a create proposal")
        }

        XCTAssertEqual(draft.title, "a 15-minute exercise task")
        XCTAssertNil(try conversation.currentCapacity().availableMinutes)
        XCTAssertTrue(try taskService.allTasks().isEmpty)
    }

    func testCombinedCapacityUpdatesRejectUnsupportedClauseWithoutPartialSessionWrite() throws {
        let (_, _, conversation) = try makeConversationServices()

        _ = try conversation.submit("I have 15 minutes, low mental capacity, and high physical energy.")
        let context = try conversation.currentCapacity()
        XCTAssertEqual(context.availableMinutes, 15)
        XCTAssertEqual(context.mentalCapacity, .low)
        XCTAssertEqual(context.physicalEnergy, .high)

        let messages = try conversation.submit("I have 30 minutes, and I need a quiet room.")
        XCTAssertEqual(try conversation.currentCapacity().availableMinutes, 15)
        XCTAssertTrue(try XCTUnwrap(messages.last).content.contains("isn’t supported"))
    }

    func testTargetProposalsRejectRelevantChangesButAllowSafeUnrelatedChanges() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let createdAt = Date(timeIntervalSinceReferenceDate: 100)
        let task = try taskService.create(draft: TaskDraft(title: "Review outline"), at: createdAt)

        let completionProposal = try XCTUnwrap(try conversation.submit("Mark review outline complete.").last?.proposal)
        var notesOnlyDraft = task.draft
        notesOnlyDraft.notes = "Use the latest source"
        _ = try taskService.update(task, from: notesOnlyDraft, at: Date(timeIntervalSinceReferenceDate: 200))
        _ = try conversation.approve(proposalID: completionProposal.id, at: Date(timeIntervalSinceReferenceDate: 300))
        XCTAssertEqual(try XCTUnwrap(try taskService.allTasks().first).status, .completed)

        let priorityProposal = try XCTUnwrap(try conversation.submit("Make review outline urgent.").last?.proposal)
        let completedTask = try XCTUnwrap(try taskService.allTasks().first)
        var changedPriorityDraft = completedTask.draft
        changedPriorityDraft.priority = .high
        _ = try taskService.update(completedTask, from: changedPriorityDraft, at: Date(timeIntervalSinceReferenceDate: 400))
        let messages = try conversation.approve(proposalID: priorityProposal.id)
        XCTAssertEqual(
            try XCTUnwrap(messages.first(where: { $0.proposal?.id == priorityProposal.id })?.proposal).status,
            .rejected
        )

        let deleteProposal = try XCTUnwrap(try conversation.submit("Delete review outline.").last?.proposal)
        let priorityChangedTask = try XCTUnwrap(try taskService.allTasks().first)
        var changedNotesDraft = priorityChangedTask.draft
        changedNotesDraft.notes = "Changed after delete proposal"
        _ = try taskService.update(priorityChangedTask, from: changedNotesDraft, at: Date(timeIntervalSinceReferenceDate: 500))
        let afterDeleteApproval = try conversation.approve(proposalID: deleteProposal.id)
        XCTAssertEqual(
            try XCTUnwrap(afterDeleteApproval.first(where: { $0.proposal?.id == deleteProposal.id })?.proposal).status,
            .rejected
        )
    }

    func testNextActionSelectorRequiresVerifiableMetadataAndUsesPriorityOrdering() throws {
        let selector = NextActionSelector()
        let lowEffort = try LifeTask(
            draft: TaskDraft(
                title: "Review outline",
                priority: .high,
                estimatedDurationMinutes: 15,
                physicalEffort: .low,
                mentalEffort: .low,
                requiresLeavingHome: false,
                requiresInteraction: false,
                isInterruptible: true
            )
        )
        let overBudget = try LifeTask(
            draft: TaskDraft(
                title: "Archive notes",
                priority: .urgent,
                estimatedDurationMinutes: 30,
                physicalEffort: .low,
                mentalEffort: .low,
                requiresLeavingHome: false,
                requiresInteraction: false,
                isInterruptible: true
            )
        )
        let unknown = try LifeTask(draft: TaskDraft(title: "Unknown effort"))
        let context = CapacityContext(
            physicalEnergy: .low,
            mentalCapacity: .low,
            leavingHomePermitted: false,
            interactionPermitted: false,
            availableMinutes: 15,
            interruptionLikely: true
        )

        XCTAssertEqual(selector.select(from: [overBudget, unknown, lowEffort], using: context), .task(lowEffort, explanation: "Suggested Review outline because it has high priority and it is interruptible."))
        XCTAssertEqual(
            selector.select(from: [unknown], using: context),
            .noConfidentMatch("I couldn’t verify a task that fits the current constraints. Add estimated duration, physical effort, mental effort, whether a task can be done at home, whether a task requires interaction, whether a task is interruptible to a task, or relax a constraint.")
        )
    }

    func testNextActionSelectorSeparatesConstraintsAndExcludesWaitingTasks() throws {
        let selector = NextActionSelector()
        let leaveHomeOnly = try LifeTask(
            draft: TaskDraft(
                title: "Return sample kit",
                priority: .urgent,
                physicalEffort: .low,
                mentalEffort: .low,
                requiresLeavingHome: true,
                requiresInteraction: false
            )
        )
        let interactionOnly = try LifeTask(
            draft: TaskDraft(
                title: "Call project partner",
                priority: .urgent,
                physicalEffort: .low,
                mentalEffort: .low,
                requiresLeavingHome: false,
                requiresInteraction: true
            )
        )
        let lowPhysicalHighMental = try LifeTask(
            draft: TaskDraft(
                title: "Review technical appendix",
                priority: .high,
                physicalEffort: .low,
                mentalEffort: .high,
                requiresLeavingHome: false,
                requiresInteraction: false
            )
        )
        let waiting = try LifeTask(
            draft: TaskDraft(
                title: "Await approval",
                status: .waiting,
                priority: .urgent,
                physicalEffort: .low,
                mentalEffort: .low,
                requiresLeavingHome: false,
                requiresInteraction: false
            )
        )

        let stayHomeContext = CapacityContext(
            physicalEnergy: .low,
            mentalCapacity: .high,
            leavingHomePermitted: false,
            interactionPermitted: true
        )
        XCTAssertEqual(
            selector.select(from: [leaveHomeOnly, interactionOnly, lowPhysicalHighMental, waiting], using: stayHomeContext),
            .task(interactionOnly, explanation: "Suggested Call project partner because it is urgent.")
        )

        let noInteractionContext = CapacityContext(
            physicalEnergy: .low,
            mentalCapacity: .low,
            leavingHomePermitted: true,
            interactionPermitted: false
        )
        XCTAssertEqual(
            selector.select(from: [leaveHomeOnly, interactionOnly, lowPhysicalHighMental, waiting], using: noInteractionContext),
            .task(leaveHomeOnly, explanation: "Suggested Return sample kit because it is urgent.")
        )
    }

    func testNextActionSelectorExcludesFutureScheduledTasks() throws {
        let selector = NextActionSelector()
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let futureUrgent = try LifeTask(
            draft: TaskDraft(title: "Future task", scheduledStart: now.addingTimeInterval(600), priority: .urgent)
        )
        let availableNormal = try LifeTask(
            draft: TaskDraft(title: "Available task", priority: .normal)
        )

        XCTAssertEqual(
            selector.select(from: [futureUrgent, availableNormal], using: CapacityContext(), now: now),
            .task(availableNormal, explanation: "Suggested Available task because it is an eligible open task.")
        )
    }

    func testRelativeReminderResolvesAtApprovalAndRejectsPastAbsoluteTime() throws {
        let approval = Date(timeIntervalSinceReferenceDate: 10_000)
        let relative = try ReminderScheduleDraft.relative(minutes: 45).resolve(
            at: approval,
            timeZone: TimeZone(identifier: "America/Chicago")!
        )
        XCTAssertEqual(
            relative,
            .oneTime(
                fireDate: approval.addingTimeInterval(45 * 60),
                timeZoneIdentifier: "America/Chicago"
            )
        )
        XCTAssertThrowsError(
            try ReminderScheduleDraft.oneTime(
                fireDate: approval.addingTimeInterval(-1),
                timeZoneIdentifier: "UTC"
            ).resolve(at: approval)
        ) { error in
            XCTAssertEqual(error as? ReminderValidationError, .pastFireDate)
        }
    }

    func testTimedReminderInterpreterPreservesUntimedBehaviorAndSupportsRepeats() throws {
        let interpreter = OfflineTaskInterpreter()
        guard case let .proposal(relativeProposal, _) = interpreter.interpret(
            "Remind me in 45 minutes to review sample report.", tasks: []
        ), case let .createWithReminder(draft, reminder) = try XCTUnwrap(relativeProposal.operations.first) else {
            return XCTFail("Expected a relative reminder proposal")
        }
        XCTAssertEqual(draft.title, "review sample report")
        XCTAssertEqual(reminder.schedule, .relative(minutes: 45))

        guard case let .proposal(dailyProposal, _) = interpreter.interpret(
            "Remind me daily at 8 AM to stretch.", tasks: []
        ), case let .createWithReminder(_, dailyReminder) = try XCTUnwrap(dailyProposal.operations.first) else {
            return XCTFail("Expected a daily reminder proposal")
        }
        XCTAssertEqual(dailyReminder.schedule, .daily(time: try ReminderTime(hour: 8, minute: 0)))

        guard case let .proposal(weekdaysProposal, _) = interpreter.interpret(
            "Remind me every Monday and Wednesday at 8 AM to check sample schedule.", tasks: []
        ), case let .createWithReminder(_, weekdaysReminder) = try XCTUnwrap(weekdaysProposal.operations.first) else {
            return XCTFail("Expected a weekday reminder proposal")
        }
        XCTAssertEqual(
            weekdaysReminder.schedule,
            .weekdays(weekdays: [2, 4], time: try ReminderTime(hour: 8, minute: 0))
        )

        guard case let .proposal(untimedProposal, introduction) = interpreter.interpret("Remind me to file sample notes.", tasks: []),
              case .create = try XCTUnwrap(untimedProposal.operations.first) else {
            return XCTFail("Expected the existing unscheduled-task behavior")
        }
        XCTAssertTrue(introduction.contains("No notification"))
    }

    func testUnsupportedTimedReminderDoesNotFallBackToTaskCreation() throws {
        let interpretation = OfflineTaskInterpreter().interpret("Remind me tomorrow to call sample office.", tasks: [])
        guard case let .response(message) = interpretation else {
            return XCTFail("Expected an explanation instead of a task proposal")
        }
        XCTAssertTrue(message.contains("No task or notification was changed"))
    }

    func testReminderPlannerUsesStableIdentifiersAndGenericContent() throws {
        let reminder = LocalReminder(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000123")!,
            taskID: UUID(),
            schedule: .weekdays(
                weekdays: [2, 4],
                time: try ReminderTime(hour: 8, minute: 30)
            )
        )
        let requests = try ReminderSchedulePlanner().requests(
            for: reminder,
            taskTitle: "Sensitive sample title",
            includeTaskTitle: false,
            now: Date(timeIntervalSinceReferenceDate: 1)
        )
        XCTAssertEqual(requests.map(\.identifier), [
            "org.smithsoftware.lifewizard.reminder.00000000-0000-0000-0000-000000000123.weekday2",
            "org.smithsoftware.lifewizard.reminder.00000000-0000-0000-0000-000000000123.weekday4"
        ])
        XCTAssertTrue(requests.allSatisfy { !$0.title.contains("Sensitive") && !$0.body.contains("Sensitive") })
        XCTAssertTrue(requests.allSatisfy {
            if case let .calendar(_, repeats) = $0.trigger { return repeats }
            return false
        })
    }

    func testReminderIntentPersistsAcrossDiskContainersWithoutChangingExistingTask() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardReminderTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let task = try createTaskAndReminderInDiskStore(at: storeURL)
        let reloadedContainer = try TaskModelContainer.make(storeURL: storeURL)
        let taskRepository = SwiftDataTaskRepository(context: ModelContext(reloadedContainer))
        let reminderRepository = SwiftDataReminderRepository(context: ModelContext(reloadedContainer))

        XCTAssertEqual(try taskRepository.fetchTasks(), [task])
        let reloaded = try XCTUnwrap(reminderRepository.fetchReminders().first)
        XCTAssertEqual(reloaded.taskID, task.id)
        XCTAssertEqual(reloaded.schedule, .daily(time: try ReminderTime(hour: 9, minute: 0)))
    }

    func testDisabledReminderStaysDisabledAndExistingTasksGainNoReminder() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let task = try taskService.create(draft: TaskDraft(title: "Existing sample task"))
        XCTAssertTrue(try reminderService.reminders().isEmpty)

        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(isEnabled: false, schedule: .daily(time: try ReminderTime(hour: 9, minute: 0)))
        )
        await reminderService.reconcile(now: Date(timeIntervalSinceReferenceDate: 1))

        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .disabled)
        XCTAssertTrue(center.addedRequests.isEmpty)
    }

    func testReconciliationSchedulesOnceAndCancelsCompletedTaskReminder() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        let task = try taskService.create(draft: TaskDraft(title: "Review sample report"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .oneTime(fireDate: now.addingTimeInterval(3_600), timeZoneIdentifier: "UTC")),
            at: now
        )

        await reminderService.reconcile(now: now)
        await reminderService.reconcile(now: now)
        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .scheduled)

        _ = try taskService.setStatus(.completed, for: task, at: now.addingTimeInterval(1))
        await reminderService.reconcile(now: now.addingTimeInterval(1))
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .cancelled)
        XCTAssertEqual(center.pendingIdentifiers.count, 0)
    }

    func testReminderEditRemovesObsoleteWeekdayRequests() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 15_000)
        let task = try taskService.create(draft: TaskDraft(title: "Edit sample reminder"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .weekdays(
                weekdays: [2, 4], time: try ReminderTime(hour: 8, minute: 0)
            )),
            at: now
        )
        await reminderService.reconcile(now: now)
        XCTAssertEqual(center.pendingIdentifiers.count, 2)

        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))),
            at: now.addingTimeInterval(1)
        )
        await reminderService.reconcile(now: now.addingTimeInterval(1))
        XCTAssertEqual(center.pendingIdentifiers.count, 1)
        XCTAssertFalse(center.pendingIdentifiers.contains { $0.hasSuffix(".weekday2") || $0.hasSuffix(".weekday4") })
    }

    func testReconciliationReportsPermissionCapacityAndSchedulingFailuresThenRetries() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 20_000)
        let task = try taskService.create(draft: TaskDraft(title: "Check sample calendar"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .oneTime(fireDate: now.addingTimeInterval(3_600), timeZoneIdentifier: "UTC")),
            at: now
        )

        center.authorization = .denied
        await reminderService.reconcile(now: now)
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .pendingPermission)

        center.authorization = .authorized
        center.addError = MockNotificationCenterError.unavailable
        await reminderService.reconcile(now: now)
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .failed)

        center.addError = nil
        await reminderService.reconcile(now: now)
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .scheduled)

        center.pendingIdentifiers = Set((0..<64).map { "other.\($0)" })
        let another = try taskService.create(draft: TaskDraft(title: "Another sample reminder"), at: now)
        _ = try reminderService.saveReminder(
            taskID: another.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now
        )
        await reminderService.reconcile(now: now)
        XCTAssertEqual(try reminderService.reminder(for: another.id)?.status, .failed)
    }

    func testDailyReviewSettingsUseDatedScriptureAndGenericEveningRequest() async throws {
        let (_, _, reminderService, center) = try makeReminderServices()
        let settings = DailyReviewSettings(
            morningEnabled: true,
            morningTime: try ReminderTime(hour: 8, minute: 0),
            eveningEnabled: true,
            eveningTime: try ReminderTime(hour: 18, minute: 0)
        )
        try await reminderService.updateReviewSettings(settings)
        await reminderService.reconcile(now: Date(timeIntervalSinceReferenceDate: 1))
        await reminderService.reconcile(now: Date(timeIntervalSinceReferenceDate: 1))

        let scriptureRequests = center.addedRequests.filter {
            $0.identifier.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix)
        }
        XCTAssertEqual(scriptureRequests.count, ReminderSchedulePlanner.scriptureHorizonDays)
        XCTAssertTrue(scriptureRequests.allSatisfy { $0.title == "LifeWizard — Daily Scripture" })
        XCTAssertNotNil(center.requestsByIdentifier[ReminderSchedulePlanner.eveningReviewIdentifier])
        XCTAssertEqual(center.addedRequests.count, ReminderSchedulePlanner.scriptureHorizonDays + 1)
    }

    func testTaskLoadingFailurePreservesPendingReminderRequests() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Keep scheduled sample"))
        let reminder = LocalReminder(
            taskID: task.id,
            schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)),
            status: .scheduled
        )
        let taskRepository = ControllableTaskRepository(tasks: [task])
        let reminderRepository = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        let identifier = ReminderSchedulePlanner().requestIdentifier(reminderID: reminder.id)
        center.pendingIdentifiers = [identifier]
        center.requestsByIdentifier[identifier] = try XCTUnwrap(
            ReminderSchedulePlanner().requests(for: reminder, taskTitle: task.title, includeTaskTitle: false, now: Date(timeIntervalSinceReferenceDate: 1)).first
        )
        taskRepository.fetchError = TestStorageError.unavailable
        let service = ReminderService(
            repository: reminderRepository,
            taskRepository: taskRepository,
            notificationCenter: center
        )

        await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 1))

        XCTAssertEqual(center.pendingIdentifiers, [identifier])
        XCTAssertEqual(reminderRepository.reminders.first?.status, .scheduled)
        XCTAssertNotNil(service.lastReconciliationError)
    }

    func testReconciliationReplacesSameIdentifierForScheduleAndTitleChanges() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 30_000)
        let task = try taskService.create(draft: TaskDraft(title: "Original sample title"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now
        )
        await reminderService.reconcile(now: now)
        let identifier = try XCTUnwrap(center.pendingIdentifiers.first)
        let original = try XCTUnwrap(center.requestsByIdentifier[identifier])

        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))),
            at: now.addingTimeInterval(1)
        )
        await reminderService.reconcile(now: now.addingTimeInterval(1))
        let rescheduled = try XCTUnwrap(center.requestsByIdentifier[identifier])
        XCTAssertNotEqual(original.trigger, rescheduled.trigger)

        try await reminderService.updateReviewSettings(DailyReviewSettings(includeTaskTitles: true))
        let renamed = try taskService.update(
            task,
            from: TaskDraft(title: "Renamed sample title"),
            at: now.addingTimeInterval(2)
        )
        await reminderService.reconcile(now: now.addingTimeInterval(2))
        let renamedRequest = try XCTUnwrap(center.requestsByIdentifier[identifier])
        XCTAssertTrue(renamedRequest.title.contains(renamed.title))
        XCTAssertTrue(renamedRequest.body.contains(renamed.title))
        XCTAssertEqual(center.pendingIdentifiers, [identifier])
    }

    func testPrivacyAndDailyReviewChangesReplaceOwnedPendingRequests() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 45_000)
        let task = try taskService.create(draft: TaskDraft(title: "Private title sample"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now
        )
        try await reminderService.updateReviewSettings(DailyReviewSettings(
            morningEnabled: true,
            morningTime: try ReminderTime(hour: 8, minute: 0),
            dailyScriptureEnabled: false,
            includeTaskTitles: true
        ))
        await reminderService.reconcile(now: now)
        let reminderID = try XCTUnwrap(center.pendingIdentifiers.first(where: { $0.hasPrefix(ReminderSchedulePlanner.namespace) }))
        XCTAssertTrue(try XCTUnwrap(center.requestsByIdentifier[reminderID]).body.contains(task.title))
        let originalReview = try XCTUnwrap(center.requestsByIdentifier[ReminderSchedulePlanner.morningReviewIdentifier])

        try await reminderService.updateReviewSettings(DailyReviewSettings(
            morningEnabled: true,
            morningTime: try ReminderTime(hour: 9, minute: 0),
            dailyScriptureEnabled: false,
            includeTaskTitles: false
        ))
        XCTAssertFalse(center.pendingIdentifiers.contains(reminderID))
        await reminderService.reconcile(now: now.addingTimeInterval(1))
        let generic = try XCTUnwrap(center.requestsByIdentifier[reminderID])
        let changedReview = try XCTUnwrap(center.requestsByIdentifier[ReminderSchedulePlanner.morningReviewIdentifier])
        XCTAssertFalse(generic.body.contains(task.title))
        XCTAssertNotEqual(originalReview.trigger, changedReview.trigger)
    }

    func testReviewReconciliationReplacesStaleRequestAfterServiceRestartAtCapacity() async throws {
        let oldSettings = DailyReviewSettings(morningEnabled: true, morningTime: try ReminderTime(hour: 8, minute: 0), dailyScriptureEnabled: false)
        let newSettings = DailyReviewSettings(morningEnabled: true, morningTime: try ReminderTime(hour: 9, minute: 0), dailyScriptureEnabled: false)
        let center = MockNotificationCenter()
        let oldRequest = try XCTUnwrap(ReminderSchedulePlanner().reviewRequests(settings: oldSettings, scriptureProvider: nil, now: Date(timeIntervalSinceReferenceDate: 50_000)).first)
        center.requestsByIdentifier[oldRequest.identifier] = oldRequest
        center.pendingIdentifiers = Set((0..<63).map { "other.\($0)" } + [oldRequest.identifier])
        let reminders = ControllableReminderRepository(settings: newSettings)
        let service = ReminderService(
            repository: reminders,
            taskRepository: ControllableTaskRepository(tasks: []),
            notificationCenter: center
        )

        await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 50_000))
        let replaced = try XCTUnwrap(center.requestsByIdentifier[oldRequest.identifier])
        XCTAssertNotEqual(replaced.trigger, oldRequest.trigger)
        XCTAssertEqual(center.addedRequests.count, 1)
        await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 50_001))
        XCTAssertEqual(center.addedRequests.count, 1)
    }

    func testRestartPrivacyReconciliationReplacesStaleTitleAndLeavesUnrelatedRequests() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 55_000)
        let task = try LifeTask(draft: TaskDraft(title: "Restart private title"), createdAt: now)
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let taskRepository = ControllableTaskRepository(tasks: [task])
        let reminderRepository = ControllableReminderRepository(
            reminders: [reminder],
            settings: DailyReviewSettings(includeTaskTitles: true)
        )
        let center = MockNotificationCenter()
        let first = ReminderService(repository: reminderRepository, taskRepository: taskRepository, notificationCenter: center)
        await first.reconcile(now: now)
        let identifier = ReminderSchedulePlanner().requestIdentifier(reminderID: reminder.id)
        XCTAssertTrue(try XCTUnwrap(center.requestsByIdentifier[identifier]).body.contains(task.title))
        center.pendingIdentifiers.insert("unrelated.sample")
        reminderRepository.settings.includeTaskTitles = false // Simulates termination after settings persistence.

        let restarted = ReminderService(repository: reminderRepository, taskRepository: taskRepository, notificationCenter: center)
        await restarted.reconcile(now: now.addingTimeInterval(1))
        XCTAssertFalse(try XCTUnwrap(center.requestsByIdentifier[identifier]).body.contains(task.title))
        XCTAssertTrue(center.pendingIdentifiers.contains("unrelated.sample"))
    }

    func testFullCapacityRejectsNewReviewButAllowsExistingReminderReplacement() async throws {
        let center = MockNotificationCenter()
        center.pendingIdentifiers = Set((0..<64).map { "other.\($0)" })
        let fullService = ReminderService(
            repository: ControllableReminderRepository(settings: DailyReviewSettings(morningEnabled: true, dailyScriptureEnabled: false)),
            taskRepository: ControllableTaskRepository(tasks: []),
            notificationCenter: center
        )
        await fullService.reconcile(now: Date(timeIntervalSinceReferenceDate: 60_000))
        XCTAssertTrue(center.addedRequests.isEmpty)
        XCTAssertNotNil(fullService.lastReconciliationError)
    }

    func testDisabledDeletedAndOrphanedRemindersAreCleanedUp() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 40_000)
        let task = try taskService.create(draft: TaskDraft(title: "Cleanup sample"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now
        )
        await reminderService.reconcile(now: now)
        let identifier = try XCTUnwrap(center.pendingIdentifiers.first)

        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(isEnabled: false, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now.addingTimeInterval(1)
        )
        await reminderService.reconcile(now: now.addingTimeInterval(1))
        XCTAssertFalse(center.pendingIdentifiers.contains(identifier))

        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now.addingTimeInterval(2)
        )
        await reminderService.reconcile(now: now.addingTimeInterval(2))
        try taskService.delete(task)
        await reminderService.reconcile(now: now.addingTimeInterval(3))
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)

        center.pendingIdentifiers = ["org.smithsoftware.lifewizard.reminder.orphaned"]
        await reminderService.reconcile(now: now.addingTimeInterval(4))
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)
    }

    func testPartialWeekdaySchedulingRemainsFailedUntilAllRequestsAreAccepted() async throws {
        let (_, taskService, reminderService, center) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 50_000)
        let task = try taskService.create(draft: TaskDraft(title: "Weekday sample"), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .weekdays(
                weekdays: [2, 4], time: try ReminderTime(hour: 8, minute: 0)
            )),
            at: now
        )
        center.failOnAddAttempt = 2
        await reminderService.reconcile(now: now)
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .failed)
        XCTAssertEqual(center.pendingIdentifiers.count, 1)

        center.failOnAddAttempt = nil
        await reminderService.reconcile(now: now.addingTimeInterval(1))
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .scheduled)
        XCTAssertEqual(center.pendingIdentifiers.count, 2)
    }

    func testExpiredOneTimeReminderIsNotRescheduled() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Expired sample"))
        let reminder = LocalReminder(
            taskID: task.id,
            schedule: .oneTime(fireDate: Date(timeIntervalSinceReferenceDate: 1), timeZoneIdentifier: "UTC")
        )
        let taskRepository = ControllableTaskRepository(tasks: [task])
        let reminderRepository = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        let service = ReminderService(repository: reminderRepository, taskRepository: taskRepository, notificationCenter: center)

        await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 2))

        XCTAssertEqual(reminderRepository.reminders.first?.status, .expired)
        XCTAssertTrue(center.addedRequests.isEmpty)
    }

    func testOverlappingReconciliationConvergesAfterTaskRemoval() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Concurrent sample"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let taskRepository = ControllableTaskRepository(tasks: [task])
        let reminderRepository = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        let service = ReminderService(repository: reminderRepository, taskRepository: taskRepository, notificationCenter: center)
        center.yieldAfterAdd = true
        center.onAdd = {
            taskRepository.tasks = []
            Task { await service.reconcile() }
        }

        await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 60_000))

        XCTAssertEqual(reminderRepository.reminders.first?.status, .cancelled)
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)
    }

    func testConversationReportsTaskCreationWhenReminderPersistenceFails() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let taskRepository = SwiftDataTaskRepository(context: ModelContext(container))
        let taskService = TaskService(repository: taskRepository)
        let reminderService = ReminderService(
            repository: ControllableReminderRepository(failSaves: true),
            taskRepository: taskRepository,
            notificationCenter: MockNotificationCenter()
        )
        let conversation = ConversationService(
            taskService: taskService,
            repository: SwiftDataConversationRepository(context: ModelContext(container)),
            reminderService: reminderService
        )
        let proposal = try XCTUnwrap(conversation.submit("Remind me in 45 minutes to preserve sample task.").last?.proposal)

        let messages = try conversation.approve(proposalID: proposal.id, at: Date(timeIntervalSinceReferenceDate: 70_000))
        let storedProposal = try XCTUnwrap(messages.first(where: { $0.proposal?.id == proposal.id })?.proposal)

        XCTAssertEqual(storedProposal.status, .partiallyCompleted)
        XCTAssertEqual(try taskService.allTasks().map(\.title), ["preserve sample task"])
        XCTAssertTrue(messages.contains { $0.content.contains("Created preserve sample task") })
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id))
    }

    func testConversationUpdatesDeadlineAndScheduledStartUsingResolvedDate() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let taskService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let fixedNow = Date(timeIntervalSinceReferenceDate: 700_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let conversation = ConversationService(
            taskService: taskService,
            repository: SwiftDataConversationRepository(context: ModelContext(container)),
            interpreter: OfflineTaskInterpreter(now: { fixedNow }, calendar: calendar)
        )
        let task = try taskService.create(draft: TaskDraft(title: "Sample report"), at: fixedNow)

        let deadlineProposal = try XCTUnwrap(
            conversation.submit("Set the sample report deadline to 2026-10-20 at 2 PM.", at: fixedNow).last?.proposal
        )
        guard case let .setDeadline(_, _, deadline, _, _) = try XCTUnwrap(deadlineProposal.operations.first) else {
            return XCTFail("Expected a deadline operation")
        }
        _ = try conversation.approve(proposalID: deadlineProposal.id, at: fixedNow.addingTimeInterval(1))

        let scheduledMessages = try conversation.submit(
            "Schedule sample report to start tomorrow at 9 AM.",
            at: fixedNow.addingTimeInterval(2)
        )
        guard let scheduledProposal = scheduledMessages.last?.proposal else {
            return XCTFail("Scheduled-start response: \(scheduledMessages.last?.content ?? "missing")")
        }
        guard case let .setScheduledStart(_, _, scheduledStart, _, _) = try XCTUnwrap(scheduledProposal.operations.first) else {
            return XCTFail("Expected a scheduled-start operation")
        }
        _ = try conversation.approve(proposalID: scheduledProposal.id, at: fixedNow.addingTimeInterval(3))

        let stored = try XCTUnwrap(try taskService.allTasks().first(where: { $0.id == task.id }))
        XCTAssertEqual(stored.dueDate, deadline)
        XCTAssertEqual(stored.scheduledStart, scheduledStart)
    }

    func testDateUpdatesRejectAmbiguityAndRelevantStaleness() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let task = try taskService.create(draft: TaskDraft(title: "Sample appointment"))
        guard case let .response(message) = OfflineTaskInterpreter().interpret("Move sample appointment to Friday.", tasks: [task]) else {
            return XCTFail("Expected a clarification")
        }
        XCTAssertTrue(message.contains("deadline or scheduled start"))

        let proposal = try XCTUnwrap(conversation.submit("Set sample appointment deadline to 2026-11-01 at 9 AM.").last?.proposal)
        var revised = task.draft
        revised.dueDate = Date(timeIntervalSinceReferenceDate: 99)
        _ = try taskService.update(task, from: revised, at: Date(timeIntervalSinceReferenceDate: 100))
        let messages = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(
            try XCTUnwrap(messages.first(where: { $0.proposal?.id == proposal.id })?.proposal).status,
            .rejected
        )
    }

    func testRecurringCompletionCreatesOneCalendarAnchoredSuccessor() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let engine = RecurrenceEngine(calendar: calendar)
        let january31 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 9)))
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let serviceWithCalendar = TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(container)),
            recurrenceEngine: engine
        )
        let original = try serviceWithCalendar.create(draft: TaskDraft(
            title: "Monthly sample",
            scheduledStart: january31,
            recurrence: TaskRecurrence(frequency: .monthly, interval: 1)
        ), at: january31)

        var completionDraft = original.draft
        completionDraft.status = .completed
        _ = try serviceWithCalendar.update(original, from: completionDraft, at: january31.addingTimeInterval(60))
        // A stale editor snapshot cannot overwrite the completed occurrence
        // or create another successor.
        XCTAssertThrowsError(try serviceWithCalendar.update(original, from: completionDraft, at: january31.addingTimeInterval(120))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .staleTask)
        }
        let tasks = try serviceWithCalendar.allTasks()
        XCTAssertEqual(tasks.count, 2)
        let successor = try XCTUnwrap(tasks.first(where: { $0.id != original.id }))
        XCTAssertEqual(calendar.component(.month, from: successor.scheduledStart!), 2)
        XCTAssertEqual(calendar.component(.day, from: successor.scheduledStart!), 28)
        XCTAssertEqual(successor.recurrenceSeriesID, original.recurrenceSeriesID)

        _ = try serviceWithCalendar.setStatus(.completed, for: successor, at: successor.scheduledStart!.addingTimeInterval(60))
        let marchSuccessor = try XCTUnwrap(try serviceWithCalendar.allTasks().first {
            $0.id != original.id && $0.id != successor.id
        })
        XCTAssertEqual(calendar.component(.month, from: marchSuccessor.scheduledStart!), 3)
        XCTAssertEqual(calendar.component(.day, from: marchSuccessor.scheduledStart!), 31)
    }

    func testRecurringIntervalsLegacyMetadataAndSeriesEnding() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let engine = RecurrenceEngine(calendar: calendar)
        let anchor = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 1, hour: 9)))
        let fortnight = TaskRecurrence(frequency: .weekly, interval: 2)
        XCTAssertEqual(try engine.advance(anchor, recurrence: fortnight, intervals: 1), calendar.date(byAdding: .day, value: 14, to: anchor))
        let january31 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 9)))
        let quarterly = TaskRecurrence(frequency: .monthly, interval: 3)
        let april = try engine.advance(january31, recurrence: quarterly, intervals: 1)
        XCTAssertEqual(calendar.component(.month, from: april), 4)
        XCTAssertEqual(calendar.component(.day, from: april), 30)
        let missed = try engine.nextOccurrence(
            after: january31,
            anchor: january31,
            recurrence: TaskRecurrence(frequency: .monthly, interval: 1),
            notBefore: try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 4, day: 15, hour: 9)))
        )
        XCTAssertEqual(calendar.component(.month, from: missed.date), 4)
        XCTAssertEqual(calendar.component(.day, from: missed.date), 30)

        var chicago = Calendar(identifier: .gregorian)
        chicago.timeZone = TimeZone(identifier: "America/Chicago")!
        let beforeDST = try XCTUnwrap(chicago.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 9)))
        let afterDST = try RecurrenceEngine(calendar: chicago).advance(
            beforeDST, recurrence: TaskRecurrence(frequency: .daily, interval: 1), intervals: 1
        )
        XCTAssertEqual(chicago.component(.day, from: afterDST), 8)
        XCTAssertEqual(chicago.component(.hour, from: afterDST), 9)

        let (container, service) = try makeService()
        // This simulates a pre-M5 row that already had recurrence metadata
        // without an anchor. New recurring drafts are intentionally rejected.
        let legacy = try LifeTask(draft: TaskDraft(title: "Legacy sample", recurrence: fortnight), createdAt: anchor)
        try SwiftDataTaskRepository(context: ModelContext(container)).save(legacy)
        _ = try service.setStatus(.completed, for: legacy, at: anchor.addingTimeInterval(60))
        XCTAssertEqual(try service.allTasks().count, 1)

        let scheduled = try service.create(draft: TaskDraft(
            title: "End series sample", scheduledStart: anchor, recurrence: fortnight
        ), at: anchor)
        _ = try service.endRecurrence(for: scheduled, at: anchor.addingTimeInterval(1))
        let ended = try XCTUnwrap(try service.allTasks().first(where: { $0.id == scheduled.id }))
        _ = try service.setStatus(.cancelled, for: ended, at: anchor.addingTimeInterval(2))
        XCTAssertEqual(try service.allTasks().filter { $0.title == "End series sample" }.count, 1)
    }

    func testTodayPlanReadOnlyQueriesAndFutureScheduling() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 10, hour: 10)))
        let overdue = try LifeTask(draft: TaskDraft(title: "Overdue sample", dueDate: now.addingTimeInterval(-86_400)))
        let dueToday = try LifeTask(draft: TaskDraft(title: "Due sample", dueDate: now.addingTimeInterval(3_600)))
        let available = try LifeTask(draft: TaskDraft(title: "Available sample", scheduledStart: now.addingTimeInterval(-60)))
        let future = try LifeTask(draft: TaskDraft(title: "Future sample", scheduledStart: now.addingTimeInterval(3_600), priority: .urgent))
        let waiting = try LifeTask(draft: TaskDraft(title: "Waiting sample", status: .waiting))
        let plan = TodayPlanner(calendar: calendar).plan(tasks: [overdue, dueToday, available, future, waiting], now: now)
        XCTAssertEqual(plan.overdue.map(\.id), [overdue.id])
        XCTAssertEqual(plan.dueToday.map(\.id), [dueToday.id])
        XCTAssertEqual(plan.scheduledNow.map(\.id), [available.id])
        XCTAssertEqual(plan.waiting.map(\.id), [waiting.id])
        XCTAssertFalse(plan.urgentUndated.contains { $0.id == future.id })

        let (_, taskService, conversation) = try makeConversationServices()
        _ = try taskService.create(draft: TaskDraft(title: "Read-only sample", dueDate: now))
        let messages = try conversation.submit("What's overdue?", at: now)
        XCTAssertNil(messages.last?.proposal)
        XCTAssertEqual(try taskService.allTasks().count, 1)
    }

    func testCapacitySynonymsAndFocusedTaskApproval() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let task = try taskService.create(draft: TaskDraft(title: "Focused sample"))
        _ = try conversation.submit("I'm physically exhausted but mentally fine.")
        XCTAssertEqual(try conversation.currentCapacity().physicalEnergy, .low)
        XCTAssertEqual(try conversation.currentCapacity().mentalCapacity, .medium)

        let startProposal = try XCTUnwrap(conversation.submit("Start working on focused sample.").last?.proposal)
        _ = try conversation.approve(proposalID: startProposal.id)
        XCTAssertEqual(try conversation.currentCapacity().focusedTaskID, task.id)

        let finishProposal = try XCTUnwrap(conversation.submit("I finished that.").last?.proposal)
        _ = try conversation.approve(proposalID: finishProposal.id)
        XCTAssertEqual(try conversation.currentCapacity().focusedTaskID, nil)
        XCTAssertEqual(try XCTUnwrap(try taskService.allTasks().first).status, .completed)
    }

    func testM5SeriesFieldsPersistAcrossDiskContainers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardM5Tests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let container = try TaskModelContainer.make(storeURL: storeURL)
        let service = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let task = try service.create(draft: TaskDraft(
            title: "Persisted series sample",
            scheduledStart: Date(timeIntervalSinceReferenceDate: 500_000),
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ))
        let reloadedContainer = try TaskModelContainer.make(storeURL: storeURL)
        let reloaded = try TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(reloadedContainer))
        ).allTasks()
        XCTAssertEqual(reloaded, [task])
        XCTAssertNotNil(reloaded.first?.recurrenceSeriesID)
        XCTAssertTrue(reloaded.first?.isRecurrenceSeriesActive == true)
    }

    func testRecurringSuccessorDoesNotCopyReminderIntent() async throws {
        let (_, taskService, reminderService, _) = try makeReminderServices()
        let now = Date(timeIntervalSinceReferenceDate: 800_000)
        let task = try taskService.create(draft: TaskDraft(
            title: "Separate reminder sample",
            scheduledStart: now,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ), at: now)
        _ = try reminderService.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .oneTime(fireDate: now.addingTimeInterval(3_600), timeZoneIdentifier: "UTC")),
            at: now
        )

        _ = try taskService.setStatus(.completed, for: task, at: now.addingTimeInterval(60))
        let successor = try XCTUnwrap(try taskService.allTasks().first(where: { $0.id != task.id }))
        XCTAssertNil(try reminderService.reminder(for: successor.id))
        await reminderService.reconcile(now: now.addingTimeInterval(60))
        XCTAssertEqual(try reminderService.reminder(for: task.id)?.status, .cancelled)
    }

    func testDeletedTaskSnapshotsCannotBeSavedOrCompleted() throws {
        let original = try LifeTask(
            draft: TaskDraft(title: "Deleted sample"),
            createdAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let repository = ControllableTaskRepository(tasks: [original])
        let service = TaskService(repository: repository)
        var draft = original.draft
        draft.title = "Attempted resurrection"

        repository.tasks = []
        XCTAssertThrowsError(try service.update(original, from: draft, at: Date(timeIntervalSinceReferenceDate: 200))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .taskNotFound)
        }
        XCTAssertThrowsError(try service.setStatus(.completed, for: original, at: Date(timeIntervalSinceReferenceDate: 200))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .taskNotFound)
        }
        XCTAssertTrue(repository.tasks.isEmpty)
    }

    func testStaleSnapshotsAndReadFailuresDoNotOverwriteOrNotify() throws {
        let original = try LifeTask(
            draft: TaskDraft(title: "Conflict sample", priority: .normal),
            createdAt: Date(timeIntervalSinceReferenceDate: 100)
        )
        let repository = ControllableTaskRepository(tasks: [original])
        let service = TaskService(repository: repository)
        var notifications = 0
        service.setMutationHandler { notifications += 1 }

        var firstDraft = original.draft
        firstDraft.title = "Current title"
        let current = try service.update(original, from: firstDraft, at: Date(timeIntervalSinceReferenceDate: 200))
        var staleDraft = original.draft
        staleDraft.priority = .urgent
        XCTAssertThrowsError(try service.update(original, from: staleDraft, at: Date(timeIntervalSinceReferenceDate: 300))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .staleTask)
        }
        XCTAssertEqual(repository.tasks, [current])

        repository.fetchError = TestStorageError.unavailable
        XCTAssertThrowsError(try service.setStatus(.completed, for: current, at: Date(timeIntervalSinceReferenceDate: 400)))
        XCTAssertEqual(repository.tasks, [current])
        XCTAssertEqual(notifications, 1)
    }

    func testStaleSnapshotsRejectDeadlineStatusRecurrenceAndPriorityConflicts() throws {
        let anchor = Date(timeIntervalSinceReferenceDate: 200_000)
        let (_, service) = try makeService()
        let original = try service.create(draft: TaskDraft(
            title: "Conflict dimensions sample",
            dueDate: anchor.addingTimeInterval(3_600),
            scheduledStart: anchor,
            priority: .normal,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ), at: anchor)
        var titleEdit = original.draft
        titleEdit.title = "Current conflict dimensions sample"
        let current = try service.update(original, from: titleEdit, at: anchor.addingTimeInterval(1))

        var deadlineEdit = original.draft
        deadlineEdit.dueDate = anchor.addingTimeInterval(7_200)
        XCTAssertThrowsError(try service.update(original, from: deadlineEdit, at: anchor.addingTimeInterval(2)))
        var recurrenceEdit = original.draft
        recurrenceEdit.recurrence = TaskRecurrence(frequency: .weekly, interval: 2)
        XCTAssertThrowsError(try service.update(original, from: recurrenceEdit, at: anchor.addingTimeInterval(3)))
        var priorityEdit = original.draft
        priorityEdit.priority = .urgent
        XCTAssertThrowsError(try service.update(original, from: priorityEdit, at: anchor.addingTimeInterval(4)))
        XCTAssertThrowsError(try service.setStatus(.completed, for: original, at: anchor.addingTimeInterval(5)))

        let stored = try XCTUnwrap(try service.allTasks().first)
        XCTAssertEqual(stored, current)
        XCTAssertEqual(stored.title, "Current conflict dimensions sample")
        XCTAssertEqual(stored.status, .pending)
        XCTAssertEqual(stored.priority, .normal)
        XCTAssertEqual(stored.recurrence, TaskRecurrence(frequency: .daily, interval: 1))
    }

    func testEndingSeriesSurvivesStaleEditsReopenAndRestart() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardSeriesTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let anchor = Date(timeIntervalSinceReferenceDate: 900_000)
        let firstContainer = try TaskModelContainer.make(storeURL: storeURL)
        let first = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(firstContainer)))
        let occurrence = try first.create(draft: TaskDraft(
            title: "Ended series sample",
            scheduledStart: anchor,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ), at: anchor)
        let stale = occurrence
        let ended = try first.endRecurrence(for: occurrence, at: anchor.addingTimeInterval(1))
        XCTAssertThrowsError(try first.setStatus(.completed, for: stale, at: anchor.addingTimeInterval(2))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .staleTask)
        }

        let secondContainer = try TaskModelContainer.make(storeURL: storeURL)
        let restarted = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(secondContainer)))
        let reloaded = try XCTUnwrap(try restarted.allTasks().first)
        XCTAssertEqual(reloaded.id, ended.id)
        let completed = try restarted.setStatus(.completed, for: reloaded, at: anchor.addingTimeInterval(3))
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(try restarted.allTasks().count, 1)
        let reopened = try restarted.setStatus(.pending, for: completed, at: anchor.addingTimeInterval(4))
        _ = try restarted.setStatus(.completed, for: reopened, at: anchor.addingTimeInterval(5))
        XCTAssertEqual(try restarted.allTasks().count, 1)
    }

    func testNewRecurringDraftsRequireSchedulesWhileLegacyMetadataRemainsReadable() throws {
        let (_, service) = try makeService()
        let recurrence = TaskRecurrence(frequency: .weekly, interval: 2)
        XCTAssertThrowsError(try service.create(draft: TaskDraft(title: "New unanchored series", recurrence: recurrence))) { error in
            XCTAssertEqual(error as? TaskValidationError, .recurrenceNeedsSchedule)
        }
        XCTAssertThrowsError(try service.saveReviewedDrafts([
            TaskDraft(title: "Valid batch task"),
            TaskDraft(title: "Invalid batch series", recurrence: recurrence)
        ])) { error in
            XCTAssertEqual(error as? TaskValidationError, .recurrenceNeedsSchedule)
        }
        XCTAssertTrue(try service.allTasks().isEmpty)
    }

    func testRecurringSaveFailureRollsBackAndRetryCreatesOneSuccessor() throws {
        let anchor = Date(timeIntervalSinceReferenceDate: 1_000_000)
        var engine = RecurrenceEngine()
        var original = try LifeTask(draft: TaskDraft(
            title: "Retry series sample",
            scheduledStart: anchor,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ), createdAt: anchor)
        try engine.establishSeries(for: &original)
        let repository = ControllableTaskRepository(tasks: [original])
        let service = TaskService(repository: repository, recurrenceEngine: engine)
        repository.saveError = TestStorageError.unavailable
        XCTAssertThrowsError(try service.setStatus(.completed, for: original, at: anchor.addingTimeInterval(1)))
        XCTAssertEqual(repository.tasks, [original])

        repository.saveError = nil
        _ = try service.setStatus(.completed, for: original, at: anchor.addingTimeInterval(2))
        XCTAssertEqual(repository.tasks.count, 2)
        XCTAssertThrowsError(try service.setStatus(.completed, for: original, at: anchor.addingTimeInterval(3))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .staleTask)
        }
        XCTAssertEqual(repository.tasks.count, 2)
    }

    func testTodayKeepsDueTodayTasksVisibleBeforeTheirScheduledStart() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 10, hour: 10)))
        let dueButLater = try LifeTask(draft: TaskDraft(
            title: "Due but later sample",
            dueDate: now.addingTimeInterval(3_600),
            scheduledStart: now.addingTimeInterval(3_600),
            priority: .urgent
        ))
        let plan = TodayPlanner(calendar: calendar).plan(tasks: [dueButLater], now: now)
        XCTAssertEqual(plan.dueToday.map(\.id), [dueButLater.id])
        XCTAssertTrue(plan.scheduledNow.isEmpty)
        XCTAssertTrue(plan.urgentUndated.isEmpty)
        XCTAssertEqual(
            NextActionSelector().select(from: [dueButLater], using: CapacityContext(), now: now),
            .noConfidentMatch("I couldn’t identify a confident next task from the current task state.")
        )
    }

    func testRecurrenceBoundaryLeapYearAndEveryNIntervals() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let engine = RecurrenceEngine(calendar: calendar)
        let leapDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29, hour: 9)))
        let yearlyEquivalent = try engine.advance(
            leapDay,
            recurrence: TaskRecurrence(frequency: .monthly, interval: 12),
            intervals: 1
        )
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: yearlyEquivalent), DateComponents(year: 2025, month: 2, day: 28))
        let boundary = try engine.nextOccurrence(
            after: leapDay,
            anchor: leapDay,
            recurrence: TaskRecurrence(frequency: .daily, interval: 2),
            notBefore: leapDay
        )
        XCTAssertEqual(boundary.date, calendar.date(byAdding: .day, value: 2, to: leapDay))
        XCTAssertEqual(
            try engine.advance(leapDay, recurrence: TaskRecurrence(frequency: .weekly, interval: 3), intervals: 1),
            calendar.date(byAdding: .day, value: 21, to: leapDay)
        )
    }

    func testReviewedBatchPersistsMixedTasksAndDistinctSeriesTogether() throws {
        let date = Date(timeIntervalSinceReferenceDate: 2_000_000)
        let existing = try LifeTask(draft: TaskDraft(title: "Existing batch duplicate"), createdAt: date)
        let repository = ControllableTaskRepository(tasks: [existing])
        let service = TaskService(repository: repository)
        let result = try service.saveReviewedDrafts([
            TaskDraft(title: "Existing batch duplicate"),
            TaskDraft(title: "Batch ordinary"),
            TaskDraft(
                title: "Batch recurring daily",
                scheduledStart: date.addingTimeInterval(3_600),
                recurrence: TaskRecurrence(frequency: .daily, interval: 1)
            ),
            TaskDraft(
                title: "Batch recurring weekly",
                dueDate: date.addingTimeInterval(7_200),
                recurrence: TaskRecurrence(frequency: .weekly, interval: 1)
            ),
            TaskDraft(title: "Batch ordinary")
        ], at: date)

        XCTAssertEqual(result.created.map(\.title), ["Batch ordinary", "Batch recurring daily", "Batch recurring weekly"])
        XCTAssertEqual(result.skippedDuplicateTitles, ["Existing batch duplicate", "Batch ordinary"])
        XCTAssertTrue(result.created.allSatisfy { $0.createdAt == date })
        XCTAssertEqual(repository.tasks.count, 4)
        let recurring = result.created.filter { $0.recurrence != nil }
        XCTAssertEqual(recurring.count, 2)
        let seriesIDs = try recurring.map { try XCTUnwrap($0.recurrenceSeriesID) }
        XCTAssertEqual(Set(seriesIDs).count, 2)
        XCTAssertTrue(seriesIDs.allSatisfy { repository.series[$0]?.isActive == true })

        let retry = try service.saveReviewedDrafts([
            TaskDraft(title: "Batch ordinary"),
            TaskDraft(
                title: "Batch recurring daily",
                scheduledStart: date.addingTimeInterval(3_600),
                recurrence: TaskRecurrence(frequency: .daily, interval: 1)
            )
        ], at: date.addingTimeInterval(1))
        XCTAssertTrue(retry.created.isEmpty)
        XCTAssertEqual(retry.skippedDuplicateTitles, ["Batch ordinary", "Batch recurring daily"])
        XCTAssertEqual(repository.tasks.count, 4)
        XCTAssertEqual(repository.series.count, 2)
    }

    func testReviewedBatchRollsBackAfterStagingAndRetriesWithoutOrphans() throws {
        let date = Date(timeIntervalSinceReferenceDate: 2_100_000)
        let repository = ControllableTaskRepository(tasks: [])
        let service = TaskService(repository: repository)
        let drafts = [
            TaskDraft(title: "Rollback ordinary"),
            TaskDraft(
                title: "Rollback recurring",
                scheduledStart: date,
                recurrence: TaskRecurrence(frequency: .monthly, interval: 1)
            )
        ]

        repository.failBatchAfterStaging = true
        XCTAssertThrowsError(try service.saveReviewedDrafts(drafts, at: date))
        XCTAssertTrue(repository.tasks.isEmpty)
        XCTAssertTrue(repository.series.isEmpty)

        repository.failBatchAfterStaging = false
        let retry = try service.saveReviewedDrafts(drafts, at: date)
        XCTAssertEqual(retry.created.count, 2)
        XCTAssertEqual(repository.tasks.count, 2)
        XCTAssertEqual(repository.series.count, 1)
        XCTAssertEqual(try service.saveReviewedDrafts(drafts, at: date).created.count, 0)
        XCTAssertEqual(repository.tasks.count, 2)
        XCTAssertEqual(repository.series.count, 1)
    }

    func testReviewedBatchAndSeriesPersistAcrossDiskReopen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardBatchTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let date = Date(timeIntervalSinceReferenceDate: 2_200_000)
        let firstContainer = try TaskModelContainer.make(storeURL: storeURL)
        let first = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(firstContainer)))
        let batch = try first.saveReviewedDrafts([
            TaskDraft(title: "Disk batch ordinary"),
            TaskDraft(
                title: "Disk batch recurring",
                scheduledStart: date,
                recurrence: TaskRecurrence(frequency: .weekly, interval: 2)
            )
        ], at: date)

        let secondContainer = try TaskModelContainer.make(storeURL: storeURL)
        let secondRepository = SwiftDataTaskRepository(context: ModelContext(secondContainer))
        let reloaded = try secondRepository.fetchTasks()
        XCTAssertEqual(Set(reloaded.map(\.id)), Set(batch.created.map(\.id)))
        let recurring = try XCTUnwrap(reloaded.first(where: { $0.recurrence != nil }))
        let seriesID = try XCTUnwrap(recurring.recurrenceSeriesID)
        XCTAssertEqual(try secondRepository.fetchRecurrenceSeries(id: seriesID)?.isActive, true)
    }

    func testSessionWritesNotifyOnlyAfterPersistenceAndCoverCapacityPauseAndFocus() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Focused refresh sample"))
        let taskRepository = ControllableTaskRepository(tasks: [task])
        let sessionRepository = ControllableConversationRepository()
        let conversation = ConversationService(taskService: TaskService(repository: taskRepository), repository: sessionRepository)
        let counter = SessionNotificationCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: .lifeWizardSessionDidChange,
            object: conversation,
            queue: nil
        ) { _ in
            counter.count += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        _ = try conversation.submit("I have 15 minutes, low mental capacity, and high physical energy.")
        _ = try conversation.submit("I need to stay home and I don't want to deal with people.")
        _ = try conversation.submit("Interruptions are likely.")
        _ = try conversation.submit("Pause.")
        _ = try conversation.submit("Continue.")
        let start = try XCTUnwrap(conversation.submit("Start working on focused refresh sample.").last?.proposal)
        _ = try conversation.approve(proposalID: start.id)
        XCTAssertEqual(counter.count, 6)
        XCTAssertEqual(try conversation.currentCapacity().focusedTaskID, task.id)

        sessionRepository.failSessionSaves = true
        XCTAssertThrowsError(try conversation.submit("I'm mentally tired."))
        XCTAssertEqual(counter.count, 6)
    }

    func testTodayRecommendationRespectsPersistedCapacityAndPauseWithoutChangingTasks() throws {
        let now = Date(timeIntervalSinceReferenceDate: 2_300_000)
        let lowEffort = try LifeTask(draft: TaskDraft(
            title: "Low effort sample",
            estimatedDurationMinutes: 10,
            physicalEffort: .low,
            mentalEffort: .low,
            requiresInteraction: false
        ), createdAt: now)
        let demanding = try LifeTask(draft: TaskDraft(
            title: "Demanding sample",
            estimatedDurationMinutes: 30,
            physicalEffort: .high,
            mentalEffort: .high,
            requiresInteraction: true
        ), createdAt: now)
        let planner = TodayRecommendationPlanner()
        let constrained = CapacityContext(
            physicalEnergy: .low,
            mentalCapacity: .low,
            interactionPermitted: false,
            availableMinutes: 15
        )
        guard case let .selection(.task(selected, _)) = planner.recommendation(from: [demanding, lowEffort], context: constrained, now: now) else {
            return XCTFail("Expected the constrained task recommendation")
        }
        XCTAssertEqual(selected.id, lowEffort.id)
        XCTAssertEqual(planner.recommendation(from: [demanding, lowEffort], context: CapacityContext(isPaused: true), now: now), .paused)
        XCTAssertEqual(lowEffort.status, .pending)
        XCTAssertEqual(demanding.status, .pending)
    }

    func testTodayRefreshPlannerUsesScheduledStartsAndLocalDayBoundaries() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let now = try XCTUnwrap(utc.date(from: DateComponents(year: 2026, month: 5, day: 10, hour: 14)))
        let firstStart = now.addingTimeInterval(3_600)
        let laterStart = now.addingTimeInterval(7_200)
        let task = try LifeTask(draft: TaskDraft(title: "Scheduled refresh sample", scheduledStart: firstStart))
        let later = try LifeTask(draft: TaskDraft(title: "Later refresh sample", scheduledStart: laterStart))
        let planner = TodayRefreshPlanner(calendar: utc)
        XCTAssertEqual(planner.nextRefresh(after: now, tasks: [later, task]), firstStart)

        var edited = task.draft
        edited.scheduledStart = laterStart
        let rearmed = try LifeTask(id: task.id, draft: edited, createdAt: task.createdAt, modifiedAt: now)
        XCTAssertEqual(planner.nextRefresh(after: now, tasks: [later, rearmed]), laterStart)
        let waiting = try LifeTask(draft: TaskDraft(title: "Waiting refresh sample", status: .waiting, scheduledStart: firstStart))
        XCTAssertEqual(
            planner.nextRefresh(after: now, tasks: [waiting]),
            utc.date(byAdding: .day, value: 1, to: utc.startOfDay(for: now))
        )

        var chicago = Calendar(identifier: .gregorian)
        chicago.timeZone = TimeZone(identifier: "America/Chicago")!
        let dstDay = try XCTUnwrap(chicago.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 10)))
        let nextDay = TodayRefreshPlanner(calendar: chicago).nextRefresh(after: dstDay, tasks: [])
        XCTAssertEqual(chicago.component(.day, from: try XCTUnwrap(nextDay)), 9)
        XCTAssertEqual(chicago.component(.hour, from: try XCTUnwrap(nextDay)), 0)
    }

    func testGraphRelationshipsCyclesDeletionAndProgress() throws {
        let (_, service) = try makeService()
        let project = try service.create(draft: TaskDraft(title: "Project sample"))
        let child = try service.create(draft: TaskDraft(title: "Child sample", parentTaskID: project.id))
        let grandchild = try service.create(draft: TaskDraft(title: "Grandchild sample", parentTaskID: child.id))
        let prerequisite = try service.create(draft: TaskDraft(title: "Prerequisite sample"))
        let dependent = try service.create(draft: TaskDraft(title: "Dependent sample", dependencyIDs: [prerequisite.id]))
        XCTAssertEqual(try service.projectProgress(for: project.id), ProjectProgress(total: 1, open: 1, completed: 0, cancelled: 0))
        XCTAssertEqual(TaskGraph(tasks: try service.allTasks()).descendants(of: project.id).map(\.task.id), [child.id, grandchild.id])
        XCTAssertEqual(try service.blockers(for: dependent.id).map(\.id), [prerequisite.id])
        XCTAssertThrowsError(try service.move(project, toParent: child.id)) { error in
            XCTAssertEqual(error as? TaskGraphError, .parentCycle)
        }
        XCTAssertThrowsError(try service.setDependencies([dependent.id], for: prerequisite)) { error in
            XCTAssertEqual(error as? TaskGraphError, .dependencyCycle)
        }
        XCTAssertThrowsError(try service.delete(project)) { error in
            XCTAssertEqual(error as? TaskGraphError, .referencedByChildren(1))
        }
        XCTAssertThrowsError(try service.delete(prerequisite)) { error in
            XCTAssertEqual(error as? TaskGraphError, .referencedByDependencies(1))
        }
        _ = try service.move(child, toParent: nil)
        _ = try service.setDependencies([], for: dependent)
        try service.delete(project)
        try service.delete(prerequisite)
    }

    func testProjectCreationIsAtomicAndDependenciesAffectRecommendations() throws {
        let (_, service) = try makeService()
        let created = try service.createProject(title: "Garage sample", subtaskTitles: ["Sort sample", "Sweep sample"])
        let project = created[0]
        let children = created.dropFirst()
        XCTAssertEqual(Set(children.compactMap(\.parentTaskID)), [project.id])
        XCTAssertEqual(try service.allTasks().count, 3)

        let prerequisite = try service.create(draft: TaskDraft(title: "Prime sample"))
        let dependent = try service.create(draft: TaskDraft(title: "Paint sample", priority: .urgent, dependencyIDs: [prerequisite.id]))
        let selection = NextActionSelector().select(from: try service.allTasks(), using: CapacityContext())
        if case let .task(task, _) = selection { XCTAssertNotEqual(task.id, dependent.id) }
        let completed = try service.setStatus(.completed, for: prerequisite)
        XCTAssertEqual(completed.status, .completed)
        let after = NextActionSelector().select(from: try service.allTasks(), using: CapacityContext())
        if case let .task(task, _) = after { XCTAssertEqual(task.id, dependent.id) }
        else { XCTFail("Expected dependent task after prerequisite completion") }
    }

    func testGraphRejectsMissingReferencesAndProjectConversationRequiresApproval() throws {
        let (_, service, conversation) = try makeConversationServices()
        XCTAssertThrowsError(try service.create(draft: TaskDraft(title: "Missing parent", parentTaskID: UUID())))
        XCTAssertThrowsError(try service.create(draft: TaskDraft(title: "Missing dependency", dependencyIDs: [UUID()])))
        let messages = try conversation.submit("Create a project called Cleanup sample with sort sample and sweep sample.")
        let proposal = try XCTUnwrap(messages.last?.proposal)
        XCTAssertTrue(try service.allTasks().isEmpty)
        guard case let .createProject(title, subtasks) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected project creation proposal")
        }
        XCTAssertEqual(title, "Cleanup sample")
        XCTAssertEqual(subtasks, ["sort sample", "sweep sample"])
        _ = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(try service.allTasks().count, 3)
    }

    func testProjectSubtasksAndReadOnlySearchDoNotMutateTasks() throws {
        let (_, service, conversation) = try makeConversationServices()
        let project = try service.create(draft: TaskDraft(title: "Garden sample"))
        let proposal = try XCTUnwrap(conversation.submit("Add gather tools and water beds under Garden sample.").last?.proposal)
        guard case let .createSubtasks(parentID, _, _, titles) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected subtask proposal")
        }
        XCTAssertEqual(parentID, project.id)
        XCTAssertEqual(titles, ["gather tools", "water beds"])
        XCTAssertEqual(try service.allTasks().count, 1)
        _ = try conversation.approve(proposalID: proposal.id)
        let beforeSearch = try service.allTasks()
        let answer = try XCTUnwrap(conversation.submit("What's still open in Garden sample.").last)
        XCTAssertTrue(answer.content.contains("Garden sample"))
        XCTAssertEqual(try service.allTasks(), beforeSearch)
    }

    func testFocusRecoveryUnpausesWithoutChangingTaskAndExplainsBlocker() throws {
        let (_, service, conversation) = try makeConversationServices()
        let prerequisite = try service.create(draft: TaskDraft(title: "Prepare sample"))
        let focused = try service.create(draft: TaskDraft(title: "Continue sample", dependencyIDs: [prerequisite.id]))
        let start = try XCTUnwrap(conversation.submit("Start working on Continue sample.").last?.proposal)
        _ = try conversation.approve(proposalID: start.id)
        _ = try conversation.submit("Pause.")
        let recovered = try XCTUnwrap(conversation.submit("Continue where I left off.").last)
        XCTAssertTrue(recovered.content.contains("blocked by Prepare sample"))
        XCTAssertFalse(try conversation.currentCapacity().isPaused)
        XCTAssertEqual(try service.allTasks().first(where: { $0.id == focused.id })?.status, .inProgress)
    }

    func testSearchAndBreakdownClarificationAreReadOnly() throws {
        let (_, service, conversation) = try makeConversationServices()
        _ = try service.create(draft: TaskDraft(title: "Clean sample", status: .inProgress, priority: .urgent))
        let before = try service.allTasks()
        let found = try XCTUnwrap(conversation.submit("Find my unfinished clean tasks.").last)
        XCTAssertTrue(found.content.contains("Clean sample"))
        let clarification = try XCTUnwrap(conversation.submit("Break Clean sample into smaller tasks.").last)
        XCTAssertTrue(clarification.content.contains("Please name the subtasks"))
        XCTAssertEqual(try service.allTasks(), before)
    }

    func testFocusedRecoveryChecksEligibilityInsteadOfGlobalRanking() throws {
        let (_, service, conversation) = try makeConversationServices()
        _ = try service.create(draft: TaskDraft(title: "Urgent alternative", priority: .urgent))
        let focused = try service.create(draft: TaskDraft(title: "Focused normal", priority: .normal))
        let start = try XCTUnwrap(conversation.submit("Start working on Focused normal.").last?.proposal)
        _ = try conversation.approve(proposalID: start.id)

        let recovery = try XCTUnwrap(conversation.submit("Continue where I left off.").last)
        XCTAssertTrue(recovery.content.contains("You can continue Focused normal"))
        guard case let .task(selected, _) = NextActionSelector().select(from: try service.allTasks(), using: try conversation.currentCapacity()) else {
            return XCTFail("Expected a recommendation")
        }
        XCTAssertEqual(selected.title, "Urgent alternative")
        XCTAssertEqual(try service.allTasks().first(where: { $0.id == focused.id })?.status, .inProgress)
    }

    func testDependencyBlockersDescribeMissingAndNonCompletedPrerequisites() throws {
        let now = Date(timeIntervalSinceReferenceDate: 3_000_000)
        let waiting = try LifeTask(draft: TaskDraft(title: "Waiting prerequisite", status: .waiting), createdAt: now)
        let cancelled = try LifeTask(draft: TaskDraft(title: "Cancelled prerequisite", status: .cancelled), createdAt: now)
        let complete = try LifeTask(draft: TaskDraft(title: "Complete prerequisite", status: .completed), createdAt: now)
        let missingID = UUID()
        let dependent = try LifeTask(draft: TaskDraft(title: "Dependent", dependencyIDs: [waiting.id, cancelled.id, complete.id, missingID]), createdAt: now)
        let graph = TaskGraph(tasks: [waiting, cancelled, complete, dependent])
        let blockers = graph.blockers(for: dependent)
        XCTAssertEqual(blockers.count, 3)
        XCTAssertTrue(blockers.contains(.prerequisite(waiting)))
        XCTAssertTrue(blockers.contains(.prerequisite(cancelled)))
        XCTAssertTrue(blockers.contains(.missing(missingID)))
        XCTAssertTrue(graph.hasUnresolvedDependencies(dependent))
        let answer = TaskSearchService().response(to: .blockers("Dependent"), tasks: [waiting, cancelled, complete, dependent], now: now)
        XCTAssertTrue(answer.contains("Waiting prerequisite"))
        XCTAssertTrue(answer.contains("Cancelled prerequisite"))
        XCTAssertTrue(answer.contains("missing prerequisite"))
    }

    func testLegacyMalformedGraphAllowsUnrelatedEditsButRejectsWorseningRelationships() throws {
        let malformed = try LifeTask(draft: TaskDraft(title: "Legacy malformed", dependencyIDs: [UUID()]))
        let ordinary = try LifeTask(draft: TaskDraft(title: "Ordinary task"))
        let repository = ControllableTaskRepository(tasks: [malformed, ordinary])
        let service = TaskService(repository: repository)

        var ordinaryDraft = ordinary.draft
        ordinaryDraft.title = "Edited ordinary task"
        XCTAssertEqual(try service.update(ordinary, from: ordinaryDraft).title, "Edited ordinary task")

        var badDraft = malformed.draft
        badDraft.dependencyIDs = [UUID()]
        XCTAssertThrowsError(try service.update(malformed, from: badDraft))
        var repairedDraft = malformed.draft
        repairedDraft.dependencyIDs = []
        XCTAssertTrue((try service.update(malformed, from: repairedDraft)).dependencyIDs.isEmpty)
    }

    func testProjectCreationFailureRollsBackAndRetryCreatesLinkedTasks() throws {
        let repository = ControllableTaskRepository(tasks: [])
        repository.failBatchAfterStaging = true
        let service = TaskService(repository: repository)
        XCTAssertThrowsError(try service.createProject(title: "Atomic project", subtaskTitles: ["Atomic child one", "Atomic child two"]))
        XCTAssertTrue(repository.tasks.isEmpty)
        repository.failBatchAfterStaging = false
        let created = try service.createProject(title: "Atomic project", subtaskTitles: ["Atomic child one", "Atomic child two"])
        XCTAssertEqual(repository.tasks.count, 3)
        XCTAssertEqual(Set(created.dropFirst().compactMap(\.parentTaskID)), [created[0].id])
    }

    func testGraphRelationshipsPersistAcrossDiskStoreReopening() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LifeWizard-graph-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let first = try TaskModelContainer.make(storeURL: storeURL)
        let firstService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(first)))
        let project = try firstService.create(draft: TaskDraft(title: "Persistent project"))
        let prerequisite = try firstService.create(draft: TaskDraft(title: "Persistent prerequisite"))
        _ = try firstService.create(draft: TaskDraft(title: "Persistent child", parentTaskID: project.id, dependencyIDs: [prerequisite.id]))

        let second = try TaskModelContainer.make(storeURL: storeURL)
        let reloaded = try TaskService(repository: SwiftDataTaskRepository(context: ModelContext(second))).allTasks()
        let child = try XCTUnwrap(reloaded.first(where: { $0.title == "Persistent child" }))
        XCTAssertEqual(child.parentTaskID, project.id)
        XCTAssertEqual(child.dependencyIDs, [prerequisite.id])
    }

    func testInterruptedApprovalIsMarkedExecutingAndCannotReplay() throws {
        let taskRepository = ControllableTaskRepository(tasks: [])
        let conversationRepository = ControllableConversationRepository()
        let conversation = ConversationService(
            taskService: TaskService(repository: taskRepository),
            repository: conversationRepository
        )
        let proposal = try XCTUnwrap(conversation.submit("Add interrupted approval sample.").last?.proposal)
        // User and assistant messages consume the first two writes; the
        // executing checkpoint is third, and the final proposal state is
        // deliberately failed after the task batch has committed.
        conversationRepository.failMessageSaveAt = 4
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id)) { error in
            XCTAssertEqual(error as? ConversationError, .approvalOutcomeNeedsRecovery)
        }
        XCTAssertEqual(taskRepository.tasks.filter { $0.title == "interrupted approval sample" }.count, 1)
        let interrupted = try XCTUnwrap(conversation.allMessages().first(where: { $0.proposal?.id == proposal.id })?.proposal)
        XCTAssertEqual(interrupted.status, .executing)

        conversationRepository.failMessageSaveAt = nil
        let afterRestart = ConversationService(taskService: TaskService(repository: taskRepository), repository: conversationRepository)
        XCTAssertThrowsError(try afterRestart.approve(proposalID: proposal.id)) { error in
            XCTAssertEqual(error as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(taskRepository.tasks.filter { $0.title == "interrupted approval sample" }.count, 1)
    }

    func testApprovalCheckpointAndConfirmationFailuresDoNotDuplicateMutations() throws {
        let taskRepository = ControllableTaskRepository(tasks: [])
        let conversationRepository = ControllableConversationRepository()
        let conversation = ConversationService(taskService: TaskService(repository: taskRepository), repository: conversationRepository)
        let proposal = try XCTUnwrap(conversation.submit("Add checkpoint sample.").last?.proposal)

        conversationRepository.failMessageSaveAt = 3
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id))
        XCTAssertTrue(taskRepository.tasks.isEmpty)
        XCTAssertEqual(try XCTUnwrap(conversation.allMessages().first(where: { $0.proposal?.id == proposal.id })?.proposal).status, .pending)

        conversationRepository.failMessageSaveAt = 6
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id)) { error in
            XCTAssertEqual(error as? ConversationError, .confirmationMessageNotSaved)
        }
        XCTAssertEqual(taskRepository.tasks.filter { $0.title == "checkpoint sample" }.count, 1)
        XCTAssertEqual(try XCTUnwrap(conversation.allMessages().first(where: { $0.proposal?.id == proposal.id })?.proposal).status, .approved)
        conversationRepository.failMessageSaveAt = nil
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id))
        XCTAssertEqual(taskRepository.tasks.filter { $0.title == "checkpoint sample" }.count, 1)
    }

    func testM8EverydayCaptureIntentPrecedenceAndConservativeSplitting() throws {
        let interpreter = OfflineTaskInterpreter()

        for input in [
            "I need to clean the kitchen.",
            "I have to take the trash out.",
            "Put laundry on my list.",
            "Don't forget to wash the truck."
        ] {
            guard case let .proposal(proposal, _) = interpreter.interpret(input, tasks: []),
                  case .create = try XCTUnwrap(proposal.operations.first) else {
                return XCTFail("Expected a capture proposal for \(input)")
            }
        }

        guard case let .proposal(batch, _) = interpreter.interpret("I need to call the mechanic and pick up groceries.", tasks: []),
              case let .createMany(drafts) = try XCTUnwrap(batch.operations.first) else {
            return XCTFail("Expected two clearly independent tasks")
        }
        XCTAssertEqual(drafts.map(\.title), ["call the mechanic", "pick up groceries"])

        guard case let .proposal(single, _) = interpreter.interpret("Add Buy peanut butter and jelly.", tasks: []),
              case let .create(draft) = try XCTUnwrap(single.operations.first) else {
            return XCTFail("Expected the conjunction to remain one task")
        }
        XCTAssertEqual(draft.title, "Buy peanut butter and jelly")

        guard case let .response(message) = interpreter.interpret("I need to move the report to tomorrow.", tasks: []) else {
            return XCTFail("Expected a safe clarification rather than capture")
        }
        XCTAssertTrue(message.contains("won’t create a task"))
        XCTAssertEqual(interpreter.interpret("What should I do next?", tasks: []), .nextActionRequest)
        guard case let .response(quickMessage) = interpreter.interpret("Anything quick I can do?", tasks: []) else {
            return XCTFail("Expected a bounded quick-task question")
        }
        XCTAssertTrue(quickMessage.contains("How much time"))

        let kitchen = try LifeTask(draft: TaskDraft(title: "Clean the kitchen"))
        guard case let .proposal(completion, _) = interpreter.interpret("I've already cleaned kitchen.", tasks: [kitchen]),
              case let .complete(taskID, _, _, _) = try XCTUnwrap(completion.operations.first) else {
            return XCTFail("Expected deterministic completion synonym matching")
        }
        XCTAssertEqual(taskID, kitchen.id)

        guard case let .proposal(waiting, _) = interpreter.interpret("I'm waiting on Clean the kitchen.", tasks: [kitchen]),
              case let .setStatus(_, _, status, _, _) = try XCTUnwrap(waiting.operations.first) else {
            return XCTFail("Expected a waiting status proposal")
        }
        XCTAssertEqual(status, .waiting)
    }

    func testM8ClarificationSelectionCreatesProposalButDoesNotMutate() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let weekly = try taskService.create(draft: TaskDraft(title: "Weekly report"))
        let expense = try taskService.create(draft: TaskDraft(title: "Expense report"))

        let messages = try conversation.submit("Mark report complete.")
        XCTAssertNil(messages.last?.proposal)
        let clarification = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        XCTAssertEqual(clarification.candidates.map(\.title), ["Expense report", "Weekly report"])
        XCTAssertTrue(try XCTUnwrap(messages.last).content.contains("1. Expense report"))

        let invalid = try conversation.submit("Number 4", expectedClarification: clarification.typedResponseExpectation)
        XCTAssertNil(invalid.last?.proposal)
        XCTAssertNotNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try XCTUnwrap(invalid.last).content.contains("Please choose"))

        let selectedMessages = try conversation.submit("Number 2", expectedClarification: clarification.typedResponseExpectation)
        let proposal = try XCTUnwrap(selectedMessages.last?.proposal)
        guard case let .complete(taskID, _, _, _) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected a completion proposal")
        }
        XCTAssertEqual(taskID, weekly.id)
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try taskService.allTasks().allSatisfy { $0.status == .pending })

        _ = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(try taskService.allTasks().first(where: { $0.id == weekly.id })?.status, .completed)
        XCTAssertEqual(try taskService.allTasks().first(where: { $0.id == expense.id })?.status, .pending)
    }

    func testM8ClarificationCancelsSupersedesAndInvalidatesChangedCandidates() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        _ = try taskService.create(draft: TaskDraft(title: "Alpha report"))
        _ = try taskService.create(draft: TaskDraft(title: "Beta report"))

        _ = try conversation.submit("Mark report complete")
        XCTAssertNotNil(try conversation.currentCapacity().activeClarification)
        let cancelled = try conversation.submit("Cancel")
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try XCTUnwrap(cancelled.last).content.contains("Cancelled"))

        _ = try conversation.submit("Mark report complete")
        try conversation.deleteHistory()
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try conversation.allMessages().isEmpty)

        _ = try conversation.submit("Mark report complete")
        let superseding = try conversation.submit("Add a fresh sample task")
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertNotNil(superseding.last?.proposal)

        _ = try conversation.submit("Mark report complete")
        let candidate = try XCTUnwrap(try conversation.currentCapacity().activeClarification?.candidates.first)
        let current = try XCTUnwrap(try taskService.allTasks().first(where: { $0.id == candidate.id }))
        var draft = current.draft
        draft.notes = "Changed after choice list"
        _ = try taskService.update(current, from: draft)
        let stale = try conversation.submit("First one", expectedClarification: try XCTUnwrap(try conversation.currentCapacity().activeClarification?.typedResponseExpectation))
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try XCTUnwrap(stale.last).content.contains("changed or is no longer available"))
        XCTAssertTrue(try taskService.allTasks().filter { $0.status == .completed }.isEmpty)
    }

    func testM8ClarificationSurvivesDiskReopenAndOldSessionDecodes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardM8Clarification-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let firstContainer = try TaskModelContainer.make(storeURL: storeURL)
        let firstTasks = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(firstContainer)))
        _ = try firstTasks.create(draft: TaskDraft(title: "Archive report"))
        _ = try firstTasks.create(draft: TaskDraft(title: "Budget report"))
        let firstConversation = ConversationService(
            taskService: firstTasks,
            repository: SwiftDataConversationRepository(context: ModelContext(firstContainer))
        )
        _ = try firstConversation.submit("Mark report complete")

        let secondContainer = try TaskModelContainer.make(storeURL: storeURL)
        let secondTasks = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(secondContainer)))
        let secondConversation = ConversationService(
            taskService: secondTasks,
            repository: SwiftDataConversationRepository(context: ModelContext(secondContainer))
        )
        XCTAssertEqual(try secondConversation.currentCapacity().activeClarification?.candidates.map(\.title), ["Archive report", "Budget report"])
        let selected = try secondConversation.submit(
            "Budget report",
            expectedClarification: try XCTUnwrap(try secondConversation.currentCapacity().activeClarification?.typedResponseExpectation)
        )
        XCTAssertEqual(try XCTUnwrap(selected.last?.proposal).status, .pending)
        XCTAssertTrue(try secondTasks.allTasks().allSatisfy { $0.status == .pending })

        let legacy = Data("{\"isPaused\":true}".utf8)
        let decoded = try JSONDecoder().decode(CapacityContext.self, from: legacy)
        XCTAssertTrue(decoded.isPaused)
        XCTAssertNil(decoded.activeClarification)
    }

    func testM8QuickQueryUsesDependencyAndScheduleEligibilityWithoutPersistingTime() throws {
        let now = Date(timeIntervalSinceReferenceDate: 4_000_000)
        let prerequisite = try LifeTask(draft: TaskDraft(title: "Prerequisite sample", estimatedDurationMinutes: 5), createdAt: now)
        let blocked = try LifeTask(draft: TaskDraft(title: "Blocked quick sample", dependencyIDs: [prerequisite.id], estimatedDurationMinutes: 5), createdAt: now)
        let missing = try LifeTask(draft: TaskDraft(title: "Missing quick sample", dependencyIDs: [UUID()], estimatedDurationMinutes: 5), createdAt: now)
        let future = try LifeTask(draft: TaskDraft(title: "Future quick sample", scheduledStart: now.addingTimeInterval(60), estimatedDurationMinutes: 5), createdAt: now)
        let eligible = try LifeTask(draft: TaskDraft(title: "Eligible quick sample", estimatedDurationMinutes: 10), createdAt: now)
        let saved = CapacityContext(availableMinutes: 60)

        let response = TodayPlanner().response(
            to: .quick(minutes: 15),
            tasks: [prerequisite, blocked, missing, future, eligible],
            context: saved,
            now: now
        )
        XCTAssertTrue(response.contains("Eligible quick sample"))
        XCTAssertFalse(response.contains("Blocked quick sample"))
        XCTAssertFalse(response.contains("Missing quick sample"))
        XCTAssertFalse(response.contains("Future quick sample"))
        XCTAssertEqual(saved.availableMinutes, 60)
    }

    func testM8CapacityVariantsKeepPhysicalAndMentalContextSeparate() throws {
        let (_, _, conversation) = try makeConversationServices()
        _ = try conversation.submit("I'm physically exhausted, I can do something simple mentally, I have about half an hour, and I can't interact with anyone today.")
        let context = try conversation.currentCapacity()
        XCTAssertEqual(context.physicalEnergy, .low)
        XCTAssertEqual(context.mentalCapacity, .low)
        XCTAssertEqual(context.availableMinutes, 30)
        XCTAssertEqual(context.interactionPermitted, false)
    }

    func testM8ClarificationSelectionRejectsDuplicateNormalizedTitlesAndSupportsEveryVisibleNumber() throws {
        let duplicateOne = try LifeTask(draft: TaskDraft(title: "Sample Report"))
        let duplicateTwo = try LifeTask(draft: TaskDraft(title: "sample report"))
        let unique = try LifeTask(draft: TaskDraft(title: "Unique Report"))
        let duplicateClarification = ConversationClarification(
            sourceText: "Mark report complete",
            intent: .complete,
            candidates: [
                ClarificationCandidate(task: duplicateOne),
                ClarificationCandidate(task: duplicateTwo),
                ClarificationCandidate(task: unique)
            ]
        )
        XCTAssertEqual(duplicateClarification.selection(for: "SAMPLE REPORT"), .ambiguousTitle)
        XCTAssertEqual(duplicateClarification.selection(for: "Unique Report"), .candidate(ClarificationCandidate(task: unique)))
        XCTAssertEqual(duplicateClarification.selection(for: "Number 2"), .candidate(ClarificationCandidate(task: duplicateTwo)))
        XCTAssertEqual(duplicateClarification.selection(for: "0"), .invalid)
        XCTAssertEqual(duplicateClarification.selection(for: "number nope"), .invalid)

        let many = try (1...ConversationClarification.maximumCandidateCount).map {
            try LifeTask(draft: TaskDraft(title: "Report candidate \($0)"))
        }
        let tenChoices = ConversationClarification(
            sourceText: "Mark report complete",
            intent: .complete,
            candidates: many.map { ClarificationCandidate(task: $0) }
        )
        let fiveChoices = ConversationClarification(
            sourceText: "Mark report complete",
            intent: .complete,
            candidates: Array(many.prefix(5)).map { ClarificationCandidate(task: $0) }
        )
        XCTAssertEqual(fiveChoices.selection(for: "5"), .candidate(ClarificationCandidate(task: many[4])))
        XCTAssertEqual(tenChoices.selection(for: "10"), .candidate(ClarificationCandidate(task: many[9])))
        XCTAssertEqual(tenChoices.selection(for: "Number 11"), .invalid)
    }

    func testM8InterpreterBoundsClarificationCandidatesBeforePersistence() throws {
        let ten = try (1...ConversationClarification.maximumCandidateCount).map {
            try LifeTask(draft: TaskDraft(title: "Report \($0)"))
        }
        guard case let .clarification(clarification) = OfflineTaskInterpreter().interpret("Mark report complete", tasks: ten) else {
            return XCTFail("Expected a bounded clarification")
        }
        XCTAssertEqual(clarification.candidates.count, ConversationClarification.maximumCandidateCount)

        let eleven = try (1...(ConversationClarification.maximumCandidateCount + 1)).map {
            try LifeTask(draft: TaskDraft(title: "Report extra \($0)"))
        }
        guard case let .response(message) = OfflineTaskInterpreter().interpret("Mark report complete", tasks: eleven) else {
            return XCTFail("Expected a request for a more specific title")
        }
        XCTAssertTrue(message.contains("more specific"))
    }

    func testM8NativeClarificationSelectionBindsClarificationAndCandidateIdentity() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        _ = try taskService.create(draft: TaskDraft(title: "Alpha report"))
        _ = try taskService.create(draft: TaskDraft(title: "Beta report"))
        _ = try conversation.submit("Mark report complete")
        let first = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        let candidate = try XCTUnwrap(first.candidates.first)

        let mismatched = try conversation.selectClarification(
            clarificationID: UUID(),
            candidateID: candidate.id
        )
        XCTAssertNil(mismatched.last?.proposal)
        XCTAssertEqual(try conversation.currentCapacity().activeClarification?.id, first.id)
        XCTAssertTrue(try XCTUnwrap(mismatched.last).content.contains("older clarification"))

        let selected = try conversation.selectClarification(
            clarificationID: first.id,
            candidateID: candidate.id
        )
        let proposal = try XCTUnwrap(selected.last?.proposal)
        XCTAssertEqual(proposal.status, .pending)
        XCTAssertTrue(try taskService.allTasks().allSatisfy { $0.status == .pending })
        XCTAssertNil(try conversation.currentCapacity().activeClarification)

        let repeated = try conversation.selectClarification(
            clarificationID: first.id,
            candidateID: candidate.id
        )
        XCTAssertNil(repeated.last?.proposal)
        XCTAssertTrue(try XCTUnwrap(repeated.last).content.contains("no longer available"))
        XCTAssertTrue(try taskService.allTasks().allSatisfy { $0.status == .pending })

        _ = try conversation.submit("Mark report complete")
        let cancelled = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        _ = try conversation.submit("Cancel")
        let afterCancellation = try conversation.selectClarification(
            clarificationID: cancelled.id,
            candidateID: try XCTUnwrap(cancelled.candidates.first).id
        )
        XCTAssertNil(afterCancellation.last?.proposal)
        XCTAssertTrue(try XCTUnwrap(afterCancellation.last).content.contains("no longer available"))

        _ = try conversation.submit("Mark report complete")
        let newer = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        let staleButton = try conversation.selectClarification(
            clarificationID: first.id,
            candidateID: candidate.id
        )
        XCTAssertNil(staleButton.last?.proposal)
        XCTAssertEqual(try conversation.currentCapacity().activeClarification?.id, newer.id)

        let changedCandidate = try XCTUnwrap(newer.candidates.first)
        let changedTask = try XCTUnwrap(try taskService.allTasks().first(where: { $0.id == changedCandidate.id }))
        var changedDraft = changedTask.draft
        changedDraft.notes = "Changed before button selection"
        _ = try taskService.update(changedTask, from: changedDraft)
        let changed = try conversation.selectClarification(
            clarificationID: newer.id,
            candidateID: changedCandidate.id
        )
        XCTAssertNil(changed.last?.proposal)
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try XCTUnwrap(changed.last).content.contains("changed or is no longer available"))
    }

    func testM8ClarificationExpiresAtBoundaryAndAfterDiskRestart() throws {
        let start = Date(timeIntervalSinceReferenceDate: 5_000_000)
        let (_, taskService, conversation) = try makeConversationServices()
        _ = try taskService.create(draft: TaskDraft(title: "Alpha report"))
        _ = try taskService.create(draft: TaskDraft(title: "Beta report"))
        _ = try conversation.submit("Mark report complete", at: start)
        let active = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        let beforeExpiry = try conversation.selectClarification(
            clarificationID: active.id,
            candidateID: try XCTUnwrap(active.candidates.first).id,
            at: start.addingTimeInterval(ConversationClarification.lifetime - 1)
        )
        XCTAssertEqual(try XCTUnwrap(beforeExpiry.last?.proposal).status, .pending)

        _ = try conversation.submit("Mark report complete", at: start)
        let expiring = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        let expired = try conversation.selectClarification(
            clarificationID: expiring.id,
            candidateID: try XCTUnwrap(expiring.candidates.first).id,
            at: start.addingTimeInterval(ConversationClarification.lifetime)
        )
        XCTAssertNil(expired.last?.proposal)
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertTrue(try XCTUnwrap(expired.last).content.contains("expired"))
        XCTAssertTrue(try taskService.allTasks().allSatisfy { $0.status == .pending })

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardM8Expiry-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstContainer = try TaskModelContainer.make(storeURL: storeURL)
        let firstTasks = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(firstContainer)))
        _ = try firstTasks.create(draft: TaskDraft(title: "Disk alpha report"))
        _ = try firstTasks.create(draft: TaskDraft(title: "Disk beta report"))
        let firstConversation = ConversationService(taskService: firstTasks, repository: SwiftDataConversationRepository(context: ModelContext(firstContainer)))
        _ = try firstConversation.submit("Mark report complete", at: start)

        let secondContainer = try TaskModelContainer.make(storeURL: storeURL)
        let secondTasks = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(secondContainer)))
        let secondConversation = ConversationService(taskService: secondTasks, repository: SwiftDataConversationRepository(context: ModelContext(secondContainer)))
        XCTAssertNil(try secondConversation.activeClarification(at: start.addingTimeInterval(ConversationClarification.lifetime + 1)))
        XCTAssertNil(try secondConversation.currentCapacity().activeClarification)
        XCTAssertTrue(try secondTasks.allTasks().allSatisfy { $0.status == .pending })
    }

    func testM8PairedClarificationFailuresDoNotCreateOrphanedAuthority() throws {
        let alpha = try LifeTask(draft: TaskDraft(title: "Alpha report"))
        let beta = try LifeTask(draft: TaskDraft(title: "Beta report"))
        let taskRepository = ControllableTaskRepository(tasks: [alpha, beta])
        let conversationRepository = ControllableConversationRepository()
        let conversation = ConversationService(taskService: TaskService(repository: taskRepository), repository: conversationRepository)

        conversationRepository.failPairedSaves = true
        XCTAssertThrowsError(try conversation.submit("Mark report complete"))
        XCTAssertNil(conversationRepository.session.activeClarification)
        XCTAssertEqual(conversationRepository.messages.count, 1) // User input only; no visible prompt was committed.
        XCTAssertEqual(taskRepository.tasks.map(\.status), [.pending, .pending])

        conversationRepository.failPairedSaves = false
        _ = try conversation.submit("Mark report complete")
        let active = try XCTUnwrap(conversationRepository.session.activeClarification)
        conversationRepository.failPairedSaves = true
        XCTAssertThrowsError(try conversation.submit("Cancel"))
        XCTAssertEqual(conversationRepository.session.activeClarification, active)

        conversationRepository.failPairedSaves = false
        conversationRepository.failSessionSaves = true
        XCTAssertThrowsError(try conversation.submit("Add a superseding task"))
        XCTAssertEqual(conversationRepository.session.activeClarification, active)
        conversationRepository.failSessionSaves = false

        conversationRepository.failPairedSaves = true
        XCTAssertThrowsError(try conversation.selectClarification(
            clarificationID: active.id,
            candidateID: try XCTUnwrap(active.candidates.first).id
        ))
        XCTAssertEqual(conversationRepository.session.activeClarification, active)
        XCTAssertFalse(conversationRepository.messages.contains { $0.proposal != nil })

        XCTAssertThrowsError(try conversation.deleteHistory())
        XCTAssertEqual(conversationRepository.session.activeClarification, active)
        conversationRepository.failPairedSaves = false
        try conversation.deleteHistory()
        XCTAssertNil(conversationRepository.session.activeClarification)
        XCTAssertTrue(conversationRepository.messages.isEmpty)
    }

    func testM8StrictClarificationNumbersAndExpiredIndependentCommand() throws {
        let start = Date(timeIntervalSinceReferenceDate: 8_000_000)
        let (_, taskService, conversation) = try makeConversationServices()
        _ = try taskService.create(draft: TaskDraft(title: "Alpha report"), at: start)
        _ = try taskService.create(draft: TaskDraft(title: "Beta report"), at: start)
        _ = try conversation.submit("Mark report complete", at: start)
        for response in ["-1", "-2", "+1", "1.5", "0", "11", "Number -2", "Number 1.5"] {
            let messages = try conversation.submit(
                response,
                expectedClarification: try XCTUnwrap(try conversation.currentCapacity().activeClarification?.typedResponseExpectation),
                at: start.addingTimeInterval(1)
            )
            XCTAssertNil(messages.last?.proposal, response)
            XCTAssertNotNil(try conversation.currentCapacity().activeClarification, response)
        }
        let active = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        let selected = try conversation.submit(
            "10",
            expectedClarification: try XCTUnwrap(try conversation.currentCapacity().activeClarification?.typedResponseExpectation),
            at: start.addingTimeInterval(2)
        )
        XCTAssertNil(selected.last?.proposal)
        XCTAssertNotNil(try conversation.currentCapacity().activeClarification)
        let expiredCommand = try conversation.submit(
            "Add groceries",
            at: start.addingTimeInterval(ConversationClarification.lifetime + 1)
        )
        XCTAssertNotNil(expiredCommand.last?.proposal)
        XCTAssertNil(try conversation.currentCapacity().activeClarification)
        XCTAssertEqual(active.candidates.count, 2)
    }

    func testM8TaskDurationsDoNotChangeCapacityOrResolveWeakPronouns() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Write report", estimatedDurationMinutes: 15))
        let interpreter = OfflineTaskInterpreter()
        for input in ["Mark 15-minute exercise complete", "Delete 15-minute exercise", "Is my 15-minute exercise task complete?"] {
            if case .capacityUpdate = interpreter.interpret(input, tasks: [task]) {
                XCTFail("Task command must not update capacity: \(input)")
            }
        }
        guard case let .response(response) = interpreter.interpret("Make it urgent", tasks: [task]) else {
            return XCTFail("Weak pronoun should not select Write report")
        }
        XCTAssertTrue(response.contains("couldn’t find"))
        guard case let .response(compound) = interpreter.interpret("Mark report and dishes complete", tasks: [task]) else {
            return XCTFail("Compound reference must not partially match")
        }
        XCTAssertTrue(compound.contains("couldn’t find"))
    }

    func testLW04LiteralReferencesWinBeforeConservativeMatchingAcrossOperations() throws {
        let report = try LifeTask(draft: TaskDraft(title: "Report"))
        let reportTask = try LifeTask(draft: TaskDraft(title: "Report task"))
        let plan = try LifeTask(draft: TaskDraft(title: "Plan"))
        let thePlan = try LifeTask(draft: TaskDraft(title: "the Plan"))
        let clean = try LifeTask(draft: TaskDraft(title: "Clean"))
        let cleanTask = try LifeTask(draft: TaskDraft(title: "Clean task"))
        let project = try LifeTask(draft: TaskDraft(title: "Project task"))
        let interpreter = OfflineTaskInterpreter()

        func operation(for request: String) throws -> TaskOperation {
            guard case let .proposal(proposal, _) = interpreter.interpret(request, tasks: [report, reportTask, plan, thePlan, clean, cleanTask, project]) else {
                throw TestStorageError.unavailable
            }
            return try XCTUnwrap(proposal.operations.first)
        }

        guard case let .complete(id, _, _, _) = try operation(for: "Mark Report task complete") else { return XCTFail("Expected completion") }
        XCTAssertEqual(id, reportTask.id)
        guard case let .delete(id, _, _) = try operation(for: "Delete Clean task") else { return XCTFail("Expected deletion") }
        XCTAssertEqual(id, cleanTask.id)
        guard case let .updatePriority(id, _, _, _, _) = try operation(for: "Make the Plan urgent") else { return XCTFail("Expected priority") }
        XCTAssertEqual(id, thePlan.id)
        guard case let .setDeadline(id, _, _, _, _) = try operation(for: "Set Report task deadline to 2026-10-20 at 2 PM") else { return XCTFail("Expected deadline") }
        XCTAssertEqual(id, reportTask.id)
        guard case let .rename(id, _, _, _) = try operation(for: "Rename Report task to Final report") else { return XCTFail("Expected rename") }
        XCTAssertEqual(id, reportTask.id)
        guard case let .moveToParent(id, _, parentID, _, _) = try operation(for: "Move Report task under Project task") else { return XCTFail("Expected project move") }
        XCTAssertEqual(id, reportTask.id)
        XCTAssertEqual(parentID, project.id)
        guard case let .setDependenciesGuarded(id, _, dependencies, _, _) = try operation(for: "Make Report task depend on Project task") else { return XCTFail("Expected dependency") }
        XCTAssertEqual(id, reportTask.id)
        XCTAssertEqual(dependencies, [project.id])

        let duplicate = try LifeTask(draft: TaskDraft(title: "REPORT TASK"))
        guard case .clarification = interpreter.interpret("Mark report task complete", tasks: [reportTask, duplicate]) else {
            return XCTFail("Exact normalized title collisions must clarify")
        }
    }

    func testLW04LiteralMatchingNormalizesInternalWhitespaceBeforeVariants() throws {
        let literal = try LifeTask(draft: TaskDraft(title: "Report task"))
        let variant = try LifeTask(draft: TaskDraft(title: "the Report task"))
        guard case let .proposal(proposal, _) = OfflineTaskInterpreter().interpret(
            "Mark REPORT   task complete", tasks: [literal, variant]
        ), case let .complete(taskID, _, _, _) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("A whitespace-only variation must select the literal title")
        }
        XCTAssertEqual(taskID, literal.id)
    }

    func testLW05TypedClarificationBindingRejectsUnseenReplacementAndAllowsIndependentCommand() throws {
        let alpha = try LifeTask(draft: TaskDraft(title: "Alpha report"))
        let beta = try LifeTask(draft: TaskDraft(title: "Beta report"))
        let tasks = ControllableTaskRepository(tasks: [alpha, beta])
        let repository = ControllableConversationRepository()
        let conversation = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        _ = try conversation.submit("Mark report complete")
        let first = try XCTUnwrap(repository.session.activeClarification)
        let expectation = first.typedResponseExpectation
        let replacement = ConversationClarification(
            sourceText: "Mark report complete",
            intent: .complete,
            candidates: Array(first.candidates.reversed())
        )
        repository.session.activeClarification = replacement

        let staleNumber = try conversation.submit("Number 2", expectedClarification: expectation)
        XCTAssertNil(staleNumber.last?.proposal)
        XCTAssertEqual(repository.session.activeClarification?.id, replacement.id)
        XCTAssertTrue(try XCTUnwrap(staleNumber.last).content.contains("choices changed"))
        let staleTitle = try conversation.submit("Alpha report", expectedClarification: expectation)
        XCTAssertNil(staleTitle.last?.proposal)
        XCTAssertEqual(repository.session.activeClarification?.id, replacement.id)
        let unbound = try conversation.submit("Number 1")
        XCTAssertNil(unbound.last?.proposal)
        XCTAssertEqual(repository.session.activeClarification?.id, replacement.id)

        let independent = try conversation.submit("Add synthetic independent item", expectedClarification: expectation)
        XCTAssertNotNil(independent.last?.proposal)
        XCTAssertNil(repository.session.activeClarification)
        XCTAssertTrue(tasks.tasks.allSatisfy { $0.status == .pending })
    }

    func testLW05ReplacementOnlyCandidateCannotResolveOldTypedAnswer() throws {
        let alpha = try LifeTask(draft: TaskDraft(title: "Alpha report"))
        let beta = try LifeTask(draft: TaskDraft(title: "Beta report"))
        let gamma = try LifeTask(draft: TaskDraft(title: "Gamma review"))
        let tasks = ControllableTaskRepository(tasks: [alpha, beta, gamma])
        let repository = ControllableConversationRepository()
        let conversation = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        _ = try conversation.submit("Mark report complete")
        let original = try XCTUnwrap(repository.session.activeClarification)
        let expectation = original.typedResponseExpectation

        let replacement = ConversationClarification(
            sourceText: original.sourceText,
            intent: .complete,
            candidates: [ClarificationCandidate(task: gamma), ClarificationCandidate(task: beta)]
        )
        repository.session.activeClarification = replacement

        let stale = try conversation.submit("Gamma review", expectedClarification: expectation)
        XCTAssertNil(stale.last?.proposal)
        XCTAssertTrue(try XCTUnwrap(stale.last).content.contains("choices changed"))
        XCTAssertEqual(repository.session.activeClarification?.id, replacement.id)
        XCTAssertTrue(tasks.tasks.allSatisfy { $0.status == .pending })

        // Also reject a replaced candidate snapshot that reuses the same UUID.
        let reusedID = ConversationClarification(
            id: original.id,
            sourceText: original.sourceText,
            intent: .complete,
            candidates: [ClarificationCandidate(task: gamma), ClarificationCandidate(task: beta)],
            createdAt: original.createdAt
        )
        repository.session.activeClarification = reusedID
        let staleReusedID = try conversation.submit("Gamma review", expectedClarification: expectation)
        XCTAssertNil(staleReusedID.last?.proposal)
        XCTAssertTrue(try XCTUnwrap(staleReusedID.last).content.contains("choices changed"))
        XCTAssertEqual(repository.session.activeClarification?.id, reusedID.id)

        // The same UUID and candidates with a different mutation intent are
        // not the clarification the user composed an answer for.
        let changedIntent = ConversationClarification(
            id: original.id, sourceText: "Mark report waiting", intent: .setStatus(.waiting),
            candidates: original.candidates, createdAt: original.createdAt
        )
        repository.session.activeClarification = changedIntent
        let staleIntent = try conversation.submit("Alpha report", expectedClarification: expectation)
        XCTAssertNil(staleIntent.last?.proposal)
        XCTAssertEqual(repository.session.activeClarification?.id, changedIntent.id)

        // A replacement candidate that looks like a legitimate standalone
        // capacity command must not update session context from a stale reply.
        let capacityNamedTask = try LifeTask(draft: TaskDraft(title: "I have 15 minutes"))
        let capacityReplacement = ConversationClarification(
            sourceText: "Mark an item complete", intent: .complete,
            candidates: [ClarificationCandidate(task: capacityNamedTask), ClarificationCandidate(task: beta)]
        )
        repository.session.activeClarification = capacityReplacement
        let beforeCapacity = try conversation.currentCapacity()
        let staleCapacity = try conversation.submit("I have 15 minutes", expectedClarification: expectation)
        XCTAssertNil(staleCapacity.last?.proposal)
        XCTAssertEqual(try conversation.currentCapacity(), beforeCapacity)
        XCTAssertEqual(repository.session.activeClarification?.id, capacityReplacement.id)

        let independent = try conversation.submit("Add independently named item", expectedClarification: expectation)
        XCTAssertNotNil(independent.last?.proposal)
        XCTAssertNil(repository.session.activeClarification)
        XCTAssertTrue(tasks.tasks.allSatisfy { $0.status == .pending })
    }

    func testLW05ViewModelBindsTypedInputAtCompositionStart() throws {
        let alpha = try LifeTask(draft: TaskDraft(title: "Alpha report"))
        let beta = try LifeTask(draft: TaskDraft(title: "Beta report"))
        let tasks = ControllableTaskRepository(tasks: [alpha, beta])
        let repository = ControllableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        let viewModel = ConversationViewModel(service: service, receiptStore: try isolatedMainReceiptStore())
        viewModel.input = "Mark report complete"
        viewModel.send()
        let first = try XCTUnwrap(repository.session.activeClarification)
        viewModel.input = "Number 2" // Captures the list currently displayed by the model.
        let replacement = ConversationClarification(sourceText: "Mark report complete", intent: .complete, candidates: Array(first.candidates.reversed()))
        repository.session.activeClarification = replacement

        viewModel.send()

        XCTAssertNil(repository.messages.last?.proposal)
        XCTAssertEqual(viewModel.activeClarification?.id, replacement.id)
        XCTAssertTrue(tasks.tasks.allSatisfy { $0.status == .pending })
    }

    func testLW08ExpiryRejectsFormerTitleButProcessesIndependentCommand() throws {
        let start = Date(timeIntervalSinceReferenceDate: 8_500_000)
        let alpha = try LifeTask(draft: TaskDraft(title: "Alpha report"), createdAt: start)
        let beta = try LifeTask(draft: TaskDraft(title: "Beta report"), createdAt: start)
        let tasks = ControllableTaskRepository(tasks: [alpha, beta])
        let repository = ControllableConversationRepository()
        let conversation = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        _ = try conversation.submit("Mark report complete", at: start)
        let active = try XCTUnwrap(repository.session.activeClarification)

        let staleTitle = try conversation.submit("Alpha report", at: active.expiresAt)
        XCTAssertNil(staleTitle.last?.proposal)
        XCTAssertNil(repository.session.activeClarification)
        XCTAssertTrue(tasks.tasks.allSatisfy { $0.status == .pending })

        _ = try conversation.submit("Mark report complete", at: start)
        let independent = try conversation.submit("Add synthetic item", at: start.addingTimeInterval(ConversationClarification.lifetime + 1))
        XCTAssertNotNil(independent.last?.proposal)
        XCTAssertNil(repository.session.activeClarification)
    }

    func testLW09StrictNumericGrammarNeverFallsBackToTaskTitle() throws {
        let one = try LifeTask(draft: TaskDraft(title: "1"))
        let two = try LifeTask(draft: TaskDraft(title: "Two"))
        let clarification = ConversationClarification(
            sourceText: "Mark task complete",
            intent: .complete,
            candidates: [ClarificationCandidate(task: one), ClarificationCandidate(task: two)]
        )
        for value in [".1", "..1", "+1", "-1", "1.2", "1-2", "0", "11", "Number -2", "Number 1.5"] {
            XCTAssertEqual(clarification.selection(for: value), .invalid, value)
        }
        XCTAssertEqual(clarification.selection(for: "1."), .candidate(ClarificationCandidate(task: one)))
        XCTAssertEqual(clarification.selection(for: "Number 2!"), .candidate(ClarificationCandidate(task: two)))
        XCTAssertEqual(clarification.selection(for: "second"), .candidate(ClarificationCandidate(task: two)))
        XCTAssertEqual(clarification.selection(for: "two?"), .candidate(ClarificationCandidate(task: two)))
    }

    func testLW09RejectsNonASCIIAndPrefixedNumericTitles() throws {
        let arabicOne = try LifeTask(draft: TaskDraft(title: "١"))
        let asciiOne = try LifeTask(draft: TaskDraft(title: "1"))
        let clarification = ConversationClarification(
            sourceText: "Mark task complete", intent: .complete,
            candidates: [ClarificationCandidate(task: arabicOne), ClarificationCandidate(task: asciiOne)]
        )
        for attemptedChoice in ["١", "１", "?1", "#1", "№1", "Number ١"] {
            XCTAssertEqual(clarification.selection(for: attemptedChoice), .invalid, attemptedChoice)
            XCTAssertTrue(clarification.isSelectionAttempt(attemptedChoice), attemptedChoice)
        }
        XCTAssertEqual(clarification.selection(for: "1."), .candidate(ClarificationCandidate(task: arabicOne)))
    }

    func testLW07CapacityRequiresExplicitWholeStatement() throws {
        let interpreter = OfflineTaskInterpreter()
        guard case let .capacityUpdate(update, _) = interpreter.interpret("I have 15 minutes", tasks: []) else { return XCTFail("Expected explicit capacity") }
        XCTAssertEqual(update.availableMinutes, 15)
        guard case let .capacityUpdate(halfHour, _) = interpreter.interpret("I have half an hour", tasks: []) else { return XCTFail("Expected half-hour capacity") }
        XCTAssertEqual(halfHour.availableMinutes, 30)
        guard case let .proposal(meeting, _) = interpreter.interpret("I have to review the 15-minute exercise plan", tasks: []) else { return XCTFail("Task capture must remain a proposal") }
        XCTAssertNotNil(meeting.operations.first)
        for request in ["I have a 15-minute meeting", "I have 15 minutes and something unsupported"] {
            if case .capacityUpdate = interpreter.interpret(request, tasks: []) {
                XCTFail("Unexpected capacity mutation for \(request)")
            }
        }
        guard case let .capacityUpdate(compound, _) = interpreter.interpret("I have 15 minutes, low mental capacity, and high physical energy", tasks: []) else { return XCTFail("Expected supported compound capacity") }
        XCTAssertEqual(compound.availableMinutes, 15)
        XCTAssertEqual(compound.mentalCapacity, .low)
        XCTAssertEqual(compound.physicalEnergy, .high)
    }

    func testLW07EmbeddedEffortAndUnsupportedLocationClausesNeverPersist() throws {
        let (_, _, conversation) = try makeConversationServices()
        _ = try conversation.submit("I have 15 minutes, low mental capacity, and high physical energy")
        let original = try conversation.currentCapacity()
        for statement in [
            "I have high physical energy for tomorrow",
            "low mental capacity today",
            "I have low mental capacity because I'm tired",
            "I can't leave the house because of a meeting",
            "I have 30 minutes, low mental capacity after lunch"
        ] {
            _ = try conversation.submit(statement)
            XCTAssertEqual(try conversation.currentCapacity(), original, statement)
        }
        _ = try conversation.submit("I can't leave the house today")
        XCTAssertEqual(try conversation.currentCapacity().leavingHomePermitted, false)
    }

    func testLW15DependencyRemovalPreviewUsesSafeDeltaAndRetainsOtherPrerequisites() throws {
        let first = try LifeTask(draft: TaskDraft(title: "First prerequisite"))
        let second = try LifeTask(draft: TaskDraft(title: "Second prerequisite"))
        let dependent = try LifeTask(draft: TaskDraft(title: "Dependent", dependencyIDs: [first.id, second.id]))
        guard case let .proposal(proposal, _) = OfflineTaskInterpreter().interpret("Remove dependency on First prerequisite from Dependent", tasks: [first, second, dependent]),
              case let .setDependenciesGuarded(_, _, ids, references, _) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected dependency proposal")
        }
        XCTAssertEqual(ids, [second.id])
        XCTAssertEqual(Set(references.map(\.id)), [first.id, second.id])
        XCTAssertEqual(try XCTUnwrap(proposal.operations.first).preview, "Set prerequisites for Dependent: Second prerequisite")
        XCTAssertFalse(try XCTUnwrap(proposal.operations.first).preview.contains("Remove all"))
    }

    func testM8RecurringReopenDoesNotCreateDuplicateSuccessor() throws {
        let anchor = Date(timeIntervalSinceReferenceDate: 8_100_000)
        let repository = ControllableTaskRepository(tasks: [])
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let original = try service.create(draft: TaskDraft(
            title: "Recurring sample", scheduledStart: anchor,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ), at: anchor)
        let completed = try service.setStatus(.completed, for: original, at: anchor.addingTimeInterval(60))
        XCTAssertEqual(repository.tasks.count, 2)
        let reopened = try service.setStatus(.pending, for: completed, at: anchor.addingTimeInterval(120))
        _ = try service.setStatus(.completed, for: reopened, at: anchor.addingTimeInterval(180))
        XCTAssertEqual(repository.tasks.count, 2)
        XCTAssertEqual(Set(repository.tasks.compactMap(\.recurrenceOccurrenceDate)).count, 2)
    }

    func testM8OneTimeReminderPreservesSecondsAndRejectsOverflow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let approval = Date(timeIntervalSinceReferenceDate: 8_200_059)
        let schedule = try ReminderScheduleDraft.relative(minutes: 1).resolve(at: approval, calendar: calendar, timeZone: calendar.timeZone)
        guard case let .oneTime(fireDate, _) = schedule else { return XCTFail("Expected one-time reminder") }
        let reminder = LocalReminder(taskID: UUID(), schedule: .oneTime(fireDate: fireDate, timeZoneIdentifier: "GMT"))
        let request = try XCTUnwrap(ReminderSchedulePlanner().requests(for: reminder, taskTitle: "Synthetic", includeTaskTitle: false, now: approval, calendar: calendar).first)
        guard case let .calendar(components, repeats) = request.trigger else { return XCTFail("Expected calendar trigger") }
        XCTAssertFalse(repeats)
        XCTAssertEqual(components.second, calendar.component(.second, from: fireDate))
        XCTAssertThrowsError(try ReminderScheduleDraft.relative(minutes: Int.max).resolve(at: approval))
    }

    func testM8ReminderWeekdaysRejectUnsupportedTokens() throws {
        let interpreter = OfflineTaskInterpreter()
        guard case let .response(message) = interpreter.interpret(
            "Remind me every Monday, Funday, and Wednesday at 8 AM to review synthetic notes", tasks: []
        ) else { return XCTFail("Invalid weekday must not become a partial reminder") }
        XCTAssertTrue(message.contains("couldn’t understand"))
    }

    func testM8QuickRecommendationsRespectPause() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Quick synthetic", estimatedDurationMinutes: 5))
        let response = TodayPlanner().response(
            to: .quick(minutes: 15), tasks: [task],
            context: CapacityContext(isPaused: true), now: Date(timeIntervalSinceReferenceDate: 8_300_000)
        )
        XCTAssertTrue(response.contains("paused"))
        XCTAssertFalse(response.contains(task.title))
    }

    func testM8ViewModelInvalidatesChoicesWhenCommittedClarificationCannotReload() throws {
        let alpha = try LifeTask(draft: TaskDraft(title: "Alpha report"))
        let beta = try LifeTask(draft: TaskDraft(title: "Beta report"))
        let taskRepository = ControllableTaskRepository(tasks: [alpha, beta])
        let conversationRepository = ControllableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: taskRepository), repository: conversationRepository)
        let viewModel = ConversationViewModel(service: service, receiptStore: try isolatedMainReceiptStore())
        viewModel.input = "Mark report complete"
        viewModel.send()
        XCTAssertNotNil(viewModel.activeClarification)
        conversationRepository.failMessageFetch = true
        viewModel.input = "Make report urgent"
        viewModel.send()
        XCTAssertNil(viewModel.activeClarification)
        XCTAssertNotNil(conversationRepository.session.activeClarification)
        viewModel.input = "Number 2"
        viewModel.send()
        XCTAssertFalse(conversationRepository.messages.contains { $0.proposal != nil })
        XCTAssertNotNil(conversationRepository.session.activeClarification)
    }

    func testRS06PrivacyScrubsTitleRequestWhenTaskReadFails() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic private title"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let taskRepository = ControllableTaskRepository(tasks: [task])
        taskRepository.fetchError = TestStorageError.unavailable
        let reminderRepository = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        let request = try XCTUnwrap(ReminderSchedulePlanner().requests(for: reminder, taskTitle: task.title, includeTaskTitle: true, now: Date()).first)
        center.pendingIdentifiers = [request.identifier, "unrelated.synthetic"]
        center.requestsByIdentifier[request.identifier] = request
        let service = ReminderService(repository: reminderRepository, taskRepository: taskRepository, notificationCenter: center)

        let outcome = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 100))

        XCTAssertTrue(outcome.privacyVerified)
        XCTAssertFalse(center.pendingIdentifiers.contains(request.identifier))
        XCTAssertTrue(center.pendingIdentifiers.contains("unrelated.synthetic"))
        XCTAssertEqual(reminderRepository.reminders.first?.status, .requested)
    }

    func testRS07UnverifiableOwnedIdentifierIsScrubbedUnderPrivacyOff() async throws {
        let center = MockNotificationCenter()
        let owned = "org.smithsoftware.lifewizard.reminder.synthetic"
        let settings = DailyReviewSettings(morningEnabled: true, dailyScriptureEnabled: false)
        let review = try XCTUnwrap(ReminderSchedulePlanner().reviewRequests(settings: settings, scriptureProvider: nil, now: Date(timeIntervalSinceReferenceDate: 200)).first)
        center.pendingIdentifiers = [owned, ReminderSchedulePlanner.morningReviewIdentifier, "other.synthetic"]
        center.requestsByIdentifier[review.identifier] = review
        let service = ReminderService(
            repository: ControllableReminderRepository(settings: settings),
            taskRepository: ControllableTaskRepository(tasks: []),
            notificationCenter: center
        )

        _ = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 200))

        XCTAssertFalse(center.pendingIdentifiers.contains(owned))
        XCTAssertTrue(center.pendingIdentifiers.contains(ReminderSchedulePlanner.morningReviewIdentifier))
        XCTAssertTrue(center.pendingIdentifiers.contains("other.synthetic"))
    }

    func testRS01LateFailureCannotOverwriteNewReminderIntent() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic race"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let tasks = ControllableTaskRepository(tasks: [task])
        let reminders = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        center.suspendNextAdd = true
        center.failSuspendedAddAfterResume = true
        let service = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)

        let first = Task { await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 300)) }
        await center.waitForSuspendedAdd()
        _ = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))),
            at: Date(timeIntervalSinceReferenceDate: 301)
        )
        center.resumeSuspendedAdd()
        _ = await first.value
        _ = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 302))

        XCTAssertEqual(try reminderRepository(reminders, taskID: task.id).schedule, .daily(time: try ReminderTime(hour: 9, minute: 0)))
        XCTAssertNotEqual(reminders.reminders.first?.status, .failed)
    }

    func testRS02LateSuccessfulObsoleteAddIsReplacedByCurrentReminderIntent() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic obsolete native add"))
        let initial = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let tasks = ControllableTaskRepository(tasks: [task])
        let reminders = ControllableReminderRepository(reminders: [initial])
        let center = MockNotificationCenter()
        center.suspendNextAdd = true
        let service = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)

        let first = Task { await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 310)) }
        await center.waitForSuspendedAdd()
        let updated = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))),
            at: Date(timeIntervalSinceReferenceDate: 311)
        )
        center.resumeSuspendedAdd()
        let settled = await first.value

        let persisted = try reminderRepository(reminders, taskID: task.id)
        let expected = try ReminderSchedulePlanner().requests(
            for: updated,
            taskTitle: task.title,
            includeTaskTitle: false,
            now: Date(timeIntervalSinceReferenceDate: 312)
        )
        XCTAssertTrue(settled.isSettled)
        XCTAssertTrue(settled.taskRemindersVerified)
        let pendingRequests = await center.pendingRequests()
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: pendingRequests.map { ($0.identifier, $0) }),
            Dictionary(uniqueKeysWithValues: expected.map { ($0.identifier, $0) })
        )
        XCTAssertEqual(persisted.schedule, updated.schedule)
        XCTAssertEqual(persisted.status, .scheduled)
        XCTAssertEqual(persisted.scheduledFingerprint, try reminderFingerprint(expected))
    }

    func testE07MissingAuthoritativeReminderIsNotVerifiedAndDoesNotRequireAnotherTaskWrite() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic missing reminder"))
        let outcome = ReminderReconciliationOutcome(
            isSettled: true,
            privacyVerified: true,
            reviewsVerified: true,
            taskRemindersVerified: true,
            errorDescription: nil
        )

        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(
            reminderRequested: true,
            taskID: task.id,
            reminder: nil,
            outcome: outcome
        ))
        XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(
            reminderRequested: false,
            taskID: task.id,
            reminder: nil,
            outcome: outcome
        ))
    }

    func testE08UnrelatedReminderFailureDoesNotInvalidateAnEditedTaskWithoutReminder() throws {
        let editedTask = try LifeTask(draft: TaskDraft(title: "Notes-only edit"))
        let unrelatedFailure = ReminderReconciliationOutcome(
            isSettled: true,
            privacyVerified: true,
            reviewsVerified: true,
            taskRemindersVerified: false,
            errorDescription: "One or more task reminders could not be verified or scheduled."
        )

        XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(
            reminderRequested: false,
            taskID: editedTask.id,
            reminder: nil,
            outcome: unrelatedFailure
        ))
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(
            reminderRequested: false,
            taskID: editedTask.id,
            reminder: nil,
            outcome: ReminderReconciliationOutcome(
                isSettled: true,
                privacyVerified: false,
                taskRemindersVerified: false,
                errorDescription: "Privacy cleanup is pending verification."
            )
        ))
    }

    func testE01CommittedCreateSurvivesRefreshFailure() throws {
        let repository = ControllableTaskRepository(tasks: [])
        let service = TaskService(repository: repository)
        let viewModel = TaskListViewModel(service: service)
        repository.failFetchOnCall = 2 // graph validation reads first; post-commit refresh reads second.

        let saved = try viewModel.create(TaskDraft(title: "Synthetic committed task"))

        XCTAssertEqual(repository.tasks.map(\.id), [saved.id])
        XCTAssertFalse(viewModel.hasAuthoritativeSnapshot)
        XCTAssertTrue(viewModel.errorMessage?.contains("was saved") == true)
    }

    func testE04PrecommitFailureDoesNotCreateTask() throws {
        let repository = ControllableTaskRepository(tasks: [])
        repository.saveError = TestStorageError.unavailable
        let viewModel = TaskListViewModel(service: TaskService(repository: repository))

        XCTAssertThrowsError(try viewModel.create(TaskDraft(title: "Synthetic rollback")))
        XCTAssertTrue(repository.tasks.isEmpty)
    }

    func testE01ReloadRecoversWithoutRepeatingCommittedCreate() throws {
        let repository = ControllableTaskRepository(tasks: [])
        repository.failFetchOnCall = 2
        let viewModel = TaskListViewModel(service: TaskService(repository: repository))
        _ = try viewModel.create(TaskDraft(title: "Synthetic reload recovery"))
        XCTAssertFalse(viewModel.hasAuthoritativeSnapshot)
        repository.failFetchOnCall = nil

        viewModel.load()

        XCTAssertTrue(viewModel.hasAuthoritativeSnapshot)
        XCTAssertEqual(repository.tasks.count, 1)
        XCTAssertEqual(viewModel.tasks.count, 1)
    }

    func testLW13ReviewOutcomeRequiresPendingIdentifiersAndDisabledRemoval() async throws {
        let enabled = DailyReviewSettings(morningEnabled: true, dailyScriptureEnabled: false)
        let center = MockNotificationCenter()
        center.ignoreAddIdentifiers = [ReminderSchedulePlanner.morningReviewIdentifier]
        let service = ReminderService(
            repository: ControllableReminderRepository(settings: enabled),
            taskRepository: ControllableTaskRepository(tasks: []),
            notificationCenter: center
        )

        let missingEnabled = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 400))
        XCTAssertFalse(missingEnabled.reviewsVerified)
        XCTAssertNotNil(missingEnabled.errorDescription)

        center.ignoreAddIdentifiers = []
        let review = try XCTUnwrap(ReminderSchedulePlanner().reviewRequests(settings: enabled, scriptureProvider: nil, now: Date(timeIntervalSinceReferenceDate: 400)).first)
        center.pendingIdentifiers = [review.identifier]
        center.requestsByIdentifier[review.identifier] = review
        center.ignoredRemovalIdentifiers = [review.identifier]
        let disabled = try await service.updateReviewSettings(DailyReviewSettings())
        let missingRemoval = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 401))
        XCTAssertTrue(disabled.isSettled)
        XCTAssertFalse(missingRemoval.reviewsVerified)
    }

    func testLW13TaskFailureIsNotOverallVerifiedScheduling() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic task reminder failure"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let center = MockNotificationCenter()
        center.addError = MockNotificationCenterError.unavailable
        let service = ReminderService(
            repository: ControllableReminderRepository(reminders: [reminder]),
            taskRepository: ControllableTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let outcome = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 402))

        XCTAssertFalse(outcome.taskRemindersVerified)
        XCTAssertTrue(outcome.reviewsVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .failed)
    }

    func testLW13VerifiedReviewsRemainDistinctFromTaskReminderFailure() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic unrelated reminder failure"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let settings = DailyReviewSettings(morningEnabled: true, dailyScriptureEnabled: false)
        let center = MockNotificationCenter()
        center.failOnAddAttempt = 1 // The task reminder is attempted before the review request.
        let service = ReminderService(
            repository: ControllableReminderRepository(reminders: [reminder], settings: settings),
            taskRepository: ControllableTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let outcome = await service.reconcile(now: Date(timeIntervalSinceReferenceDate: 403))
        let morning = try XCTUnwrap(ReminderSchedulePlanner().reviewRequests(settings: settings, scriptureProvider: nil, now: Date(timeIntervalSinceReferenceDate: 403)).first)

        XCTAssertTrue(outcome.isSettled)
        XCTAssertTrue(outcome.privacyVerified)
        XCTAssertTrue(outcome.reviewsVerified)
        XCTAssertFalse(outcome.taskRemindersVerified)
        XCTAssertEqual(center.requestsByIdentifier[morning.identifier], morning)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .failed)
    }

    private func reminderRepository(_ repository: ControllableReminderRepository, taskID: UUID) throws -> LocalReminder {
        try XCTUnwrap(repository.reminders.first { $0.taskID == taskID })
    }

    private func reminderFingerprint(_ requests: [PlannedNotificationRequest]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(requests.sorted { $0.identifier < $1.identifier }), as: UTF8.self)
    }

    func testOrganizationDefaultsToInboxAndPersistsAcrossReopening() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardOrganizationTests-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let firstContainer = try TaskModelContainer.make(storeURL: storeURL)
        let firstService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(firstContainer)))
        let created = try firstService.create(draft: TaskDraft(title: "Synthetic inbox task"))
        XCTAssertEqual(created.organization, .inbox)
        let moved = try firstService.setOrganization(.now, for: created)
        XCTAssertEqual(moved.organization, .now)

        let secondContainer = try TaskModelContainer.make(storeURL: storeURL)
        let secondService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(secondContainer)))
        XCTAssertEqual(try XCTUnwrap(secondService.allTasks().first).organization, .now)
    }

    func testLegacyTaskDraftWithoutOrganizationDecodesAsInbox() throws {
        let id = UUID()
        let legacy = """
        {"id":"\(id.uuidString)","title":"Legacy synthetic task","status":"pending","priority":"normal","dependencyIDs":[]}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(TaskDraft.self, from: legacy)
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.organization, .inbox)
    }

    func testUnknownPersistedOrganizationIsReportedAsInvalidData() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Invalid organization sample"))
        let record = try PersistedTask(task: task)
        record.organizationRawValue = "unexpected-location"
        XCTAssertThrowsError(try record.task()) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .invalidStoredData)
        }
    }

    func testOrganizationMoveRejectsStaleSnapshotAndNoOpDoesNotModifyTask() throws {
        let (_, service) = try makeService()
        let original = try service.create(draft: TaskDraft(title: "Organization safety sample"), at: Date(timeIntervalSinceReferenceDate: 100))
        let unchanged = try service.setOrganization(.inbox, for: original, at: Date(timeIntervalSinceReferenceDate: 200))
        XCTAssertEqual(unchanged.modifiedAt, original.modifiedAt)
        let current = try service.setOrganization(.now, for: original, at: Date(timeIntervalSinceReferenceDate: 300))
        XCTAssertThrowsError(try service.setOrganization(.later, for: original, at: Date(timeIntervalSinceReferenceDate: 400)))
        XCTAssertEqual(try XCTUnwrap(service.allTasks().first).organization, current.organization)
    }

    func testOrdinaryTaskUpdatePreservesOrganization() throws {
        let (_, service) = try makeService()
        let original = try service.create(draft: TaskDraft(title: "Preserve organization", organization: .later))
        var draft = original.draft
        draft.title = "Preserved organization"
        let updated = try service.update(original, from: draft)
        XCTAssertEqual(updated.organization, .later)
    }

    func testRecurringSuccessorInheritsOrganization() throws {
        let (_, service) = try makeService()
        let anchor = Date(timeIntervalSinceReferenceDate: 10_000)
        let occurrence = try service.create(
            draft: TaskDraft(
                title: "Recurring organization sample",
                scheduledStart: anchor,
                organization: .now,
                recurrence: TaskRecurrence(frequency: .weekly, interval: 1)
            ),
            at: anchor
        )
        _ = try service.setStatus(.completed, for: occurrence, at: anchor.addingTimeInterval(60))
        let successor = try XCTUnwrap(try service.allTasks().first(where: { $0.id != occurrence.id && $0.isOpen }))
        XCTAssertEqual(successor.organization, .now)
    }

    func testOrganizationRecommendationPrecedenceAndLaterExclusion() throws {
        let now = Date(timeIntervalSinceReferenceDate: 20_000)
        let overdueInbox = try LifeTask(draft: TaskDraft(title: "Overdue inbox", dueDate: now.addingTimeInterval(-60), organization: .inbox), createdAt: now)
        let normalNow = try LifeTask(draft: TaskDraft(title: "Normal now", organization: .now), createdAt: now)
        let later = try LifeTask(draft: TaskDraft(title: "Later task", priority: .urgent, organization: .later), createdAt: now)
        guard case let .task(first, _) = NextActionSelector().select(from: [normalNow, later, overdueInbox], using: CapacityContext(), now: now) else {
            return XCTFail("Expected a recommendation")
        }
        XCTAssertEqual(first.id, overdueInbox.id)
        guard case let .task(second, _) = NextActionSelector().select(from: [normalNow, later], using: CapacityContext(), now: now) else {
            return XCTFail("Expected a recommendation")
        }
        XCTAssertEqual(second.id, normalNow.id)
    }

    func testLaterDeadlineRemainsInTodayWhileLaterIsNotRecommended() throws {
        let now = Date(timeIntervalSinceReferenceDate: 25_000)
        let laterDue = try LifeTask(draft: TaskDraft(title: "Later deadline", dueDate: now, organization: .later), createdAt: now)
        let today = TodayPlanner().plan(tasks: [laterDue], now: now)
        XCTAssertEqual(today.dueToday.map(\.id), [laterDue.id])
        guard case let .noConfidentMatch(message) = NextActionSelector().select(from: [laterDue], using: CapacityContext(), now: now) else {
            return XCTFail("Later task must not be recommended")
        }
        XCTAssertFalse(message.isEmpty)
    }

    func testOrganizationReviewGroupsAreReadOnlyAndDeterministic() throws {
        let now = Date(timeIntervalSinceReferenceDate: 30_000)
        let prerequisite = try LifeTask(draft: TaskDraft(title: "Prerequisite", status: .pending), createdAt: now)
        let blocked = try LifeTask(draft: TaskDraft(title: "Blocked now", organization: .now, dependencyIDs: [prerequisite.id]), createdAt: now)
        let future = try LifeTask(draft: TaskDraft(title: "Future now", scheduledStart: now.addingTimeInterval(60), organization: .now), createdAt: now)
        let laterDue = try LifeTask(draft: TaskDraft(title: "Later due", dueDate: now, organization: .later), createdAt: now)
        let tasks = [prerequisite, blocked, future, laterDue]
        let groups = OrganizationReviewPlanner().groups(tasks: tasks, now: now)
        let blockedGroup = try XCTUnwrap(groups.first(where: { $0.0 == .blockedNow })?.1)
        let futureGroup = try XCTUnwrap(groups.first(where: { $0.0 == .futureNow })?.1)
        let laterGroup = try XCTUnwrap(groups.first(where: { $0.0 == .laterCommitments })?.1)
        XCTAssertTrue(blockedGroup.contains(where: { $0.id == blocked.id }))
        XCTAssertTrue(futureGroup.contains(where: { $0.id == future.id }))
        XCTAssertTrue(laterGroup.contains(where: { $0.id == laterDue.id }))
        let organizations: [TaskOrganization] = tasks.map { $0.organization }
        XCTAssertEqual(organizations, [.inbox, .now, .now, .later])
    }

    func testConversationOrganizationMoveRequiresApprovalAndQueriesStayReadOnly() throws {
        let (_, taskService, conversation) = try makeConversationServices()
        let task = try taskService.create(draft: TaskDraft(title: "Laundry synthetic"))
        let messages = try conversation.submit("Move laundry synthetic to Now")
        let proposal = try XCTUnwrap(messages.last?.proposal)
        guard case let .setOrganization(taskID, _, organization, expectedOrganization, _) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Expected organization operation")
        }
        XCTAssertEqual(taskID, task.id)
        XCTAssertEqual(organization, .now)
        XCTAssertEqual(expectedOrganization, .inbox)
        XCTAssertEqual(try XCTUnwrap(taskService.allTasks().first).organization, .inbox)
        _ = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(try XCTUnwrap(taskService.allTasks().first).organization, .now)
        let before = try taskService.allTasks()
        let response = try conversation.submit("Show Later")
        XCTAssertNil(response.last?.proposal)
        XCTAssertEqual(try taskService.allTasks(), before)
    }

    func testStandaloneLaterStillPausesRecommendations() throws {
        let (_, _, conversation) = try makeConversationServices()
        _ = try conversation.submit("Later")
        XCTAssertTrue(try conversation.currentCapacity().isPaused)
    }

    func testM9F1OrganizationReferencesKeepLiteralWordsBeforeVariants() throws {
        let now = Date(timeIntervalSinceReferenceDate: 40_000)
        let interpreter = OfflineTaskInterpreter(now: { now })
        for title in ["Check in now", "Plan later to review", "Washed truck log"] {
            let intended = try LifeTask(draft: TaskDraft(title: title), createdAt: now)
            let competitor = try LifeTask(draft: TaskDraft(title: title == "Washed truck log" ? "Wash truck" : "Check"), createdAt: now)
            let reference = title == "Washed truck log" ? "Washed truck" : title
            guard case let .proposal(proposal, _) = interpreter.interpret("Move \(reference) to Now", tasks: [competitor, intended]),
                  case let .setOrganization(id, _, _, _, _) = proposal.operations.first else {
                return XCTFail("Expected literal organization target for \(reference)")
            }
            XCTAssertEqual(id, intended.id)
        }
        let first = try LifeTask(draft: TaskDraft(title: "Review now in office"), createdAt: now)
        let second = try LifeTask(draft: TaskDraft(title: "Review now in garden"), createdAt: now)
        guard case let .clarification(clarification) = interpreter.interpret("Put Review now in Later", tasks: [second, first]) else {
            return XCTFail("Partial reference must ask for a choice")
        }
        XCTAssertEqual(Set(clarification.candidates.map(\.id)), Set([first.id, second.id]))
    }

    func testM9F2QuickAndNextPreferNowAfterEligibilityAndUrgency() throws {
        let now = Date(timeIntervalSinceReferenceDate: 40_000)
        let inbox = try LifeTask(draft: TaskDraft(title: "A inbox", estimatedDurationMinutes: 5), createdAt: now)
        let intentional = try LifeTask(draft: TaskDraft(title: "Z now", organization: .now, estimatedDurationMinutes: 5), createdAt: now)
        let tasks = [inbox, intentional]
        XCTAssertEqual(TodayPlanner().response(to: .quick(minutes: 5), tasks: tasks, now: now), "Tasks that fit 5 minutes: Z now, A inbox.")
        guard case let .task(selected, _) = NextActionSelector().select(from: tasks, using: CapacityContext(), now: now) else {
            return XCTFail("Expected next action")
        }
        XCTAssertEqual(selected.id, intentional.id)
        let urgent = try LifeTask(draft: TaskDraft(title: "Urgent inbox", priority: .urgent, estimatedDurationMinutes: 5), createdAt: now)
        let blocked = try LifeTask(draft: TaskDraft(title: "Blocked now", organization: .now, dependencyIDs: [UUID()], estimatedDurationMinutes: 5), createdAt: now)
        let long = try LifeTask(draft: TaskDraft(title: "Long now", organization: .now, estimatedDurationMinutes: 30), createdAt: now)
        let future = try LifeTask(draft: TaskDraft(title: "Future now", scheduledStart: now.addingTimeInterval(60), organization: .now, estimatedDurationMinutes: 5), createdAt: now)
        let parked = try LifeTask(draft: TaskDraft(title: "Later urgent", priority: .urgent, organization: .later, estimatedDurationMinutes: 5), createdAt: now)
        let context = CapacityContext(availableMinutes: 1)
        XCTAssertEqual(TodayPlanner().response(to: .quick(minutes: 5), tasks: [long, blocked, future, parked, intentional, urgent], context: context, now: now), "Tasks that fit 5 minutes: Urgent inbox, Z now.")
        XCTAssertEqual(context.availableMinutes, 1)
    }

    func testM9F4ReviewIncludesMissingParentWithoutRewritingLegacyLinks() throws {
        let parentMissing = try LifeTask(draft: TaskDraft(title: "Orphan", organization: .later, parentTaskID: UUID()))
        let dependencyMissing = try LifeTask(draft: TaskDraft(title: "Missing dependency", dependencyIDs: [UUID()]))
        let repository = ControllableTaskRepository(tasks: [parentMissing, dependencyMissing])
        let service = TaskService(repository: repository)
        let before = try service.allTasks()
        let group = try XCTUnwrap(OrganizationReviewPlanner().groups(tasks: before).first { $0.0 == .missingReferences })
        XCTAssertEqual(Set(group.1.map(\.id)), Set(before.map(\.id)))
        XCTAssertEqual(try service.allTasks(), before)
    }

    func testM9F3NowContextIncludesBlockersProjectAndProgress() throws {
        let project = try LifeTask(draft: TaskDraft(title: "Project"))
        let prerequisite = try LifeTask(draft: TaskDraft(title: "Prerequisite"))
        let task = try LifeTask(draft: TaskDraft(title: "Blocked Now", organization: .now, parentTaskID: project.id, dependencyIDs: [prerequisite.id]))
        let tasks = [project, prerequisite, task]
        let context = OrganizationTaskContext(task: task, tasks: tasks)
        XCTAssertEqual(context.blockers, [prerequisite.title])
        XCTAssertEqual(context.availability, "Blocked by: Prerequisite")
        XCTAssertEqual(context.parent, project.title)
        XCTAssertEqual(OrganizationTaskContext(task: project, tasks: tasks).progress.total, 1)
        XCTAssertEqual(tasks, [project, prerequisite, task])
        let orphan = try LifeTask(draft: TaskDraft(title: "Orphan", parentTaskID: UUID(), dependencyIDs: [UUID()]))
        XCTAssertTrue(OrganizationTaskContext(task: orphan, tasks: [orphan]).parent?.contains("Missing project") == true)
        XCTAssertTrue(OrganizationTaskContext(task: orphan, tasks: [orphan]).availability?.contains("missing prerequisite") == true)
    }

    func testM9F5FailedReloadBlocksEditorWriteAndRetainsDraft() throws {
        let original = try LifeTask(draft: TaskDraft(title: "Original"))
        let repository = ControllableTaskRepository(tasks: [original])
        let viewModel = TaskListViewModel(service: TaskService(repository: repository))
        viewModel.load()
        var draft = original.draft
        draft.title = "Unsaved edit"
        repository.fetchError = TestStorageError.unavailable
        viewModel.load()
        repository.fetchError = nil
        XCTAssertThrowsError(try viewModel.update(original, from: draft))
        XCTAssertEqual(repository.tasks, [original])
        XCTAssertEqual(draft.title, "Unsaved edit")
        viewModel.load()
        let saved = try viewModel.update(original, from: draft)
        XCTAssertEqual(saved.title, draft.title)
    }

    func testM9F6DisabledReminderRequiresVerifiedPostWriteState() throws {
        let taskID = UUID()
        let enabled = LocalReminder(taskID: taskID, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)), status: .scheduled)
        let success = ReminderReconciliationOutcome(isSettled: true, privacyVerified: true, errorDescription: nil)
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: false, taskID: taskID, reminder: enabled, outcome: success))
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: false, taskID: taskID, reminder: nil, outcome: .stillProcessing))
        var disabled = enabled
        disabled.isEnabled = false
        disabled.status = .disabled
        XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(reminderRequested: false, taskID: taskID, reminder: disabled, outcome: success))
    }

    func testM9F5EditorRetriesRefreshWithoutRepeatingCommittedUpdate() throws {
        let original = try LifeTask(draft: TaskDraft(title: "Before refresh failure"))
        let repository = ControllableTaskRepository(tasks: [original])
        let viewModel = TaskListViewModel(service: TaskService(repository: repository))
        viewModel.load()
        var draft = original.draft
        draft.notes = "User edits survive"
        // Arm the read fault only after the actual task/series commit. The
        // authority and graph validation reads must still run successfully.
        repository.failReadsAfterNextCommit = true
        var state = TaskEditorCommitState()
        var writeCount = 0
        let saved = try state.commit {
            writeCount += 1
            return try viewModel.update(original, from: draft)
        }
        XCTAssertFalse(viewModel.hasAuthoritativeSnapshot)
        XCTAssertEqual(repository.committedBatches, 1)
        XCTAssertEqual(repository.postCommitReadFailures, 1)
        XCTAssertEqual(repository.tasks, [saved])
        let retried = try state.commit {
            writeCount += 1
            return try viewModel.update(original, from: draft)
        }
        XCTAssertEqual(writeCount, 1)
        XCTAssertEqual(repository.committedBatches, 1)
        XCTAssertEqual(retried, saved)
        repository.fetchError = nil
        viewModel.load()
        XCTAssertTrue(viewModel.hasAuthoritativeSnapshot)
        XCTAssertEqual(viewModel.tasks, [saved])
        XCTAssertEqual(saved.notes, draft.notes)
    }

    func testM9F5FailedTaskCommitKeepsEditorRetryable() throws {
        var state = TaskEditorCommitState()
        XCTAssertThrowsError(try state.commit { throw TestStorageError.unavailable })
        XCTAssertNil(state.committedTask)
        let task = try LifeTask(draft: TaskDraft(title: "Retry after storage returns"))
        XCTAssertEqual(try state.commit { task }, task)
    }

    func testM9F6ScheduledWrongReminderIntentCannotVerifyEditor() throws {
        let taskID = UUID()
        let expected = LocalReminder(taskID: taskID, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)), status: .scheduled)
        let outcome = ReminderReconciliationOutcome(isSettled: true, privacyVerified: true, errorDescription: nil)
        var changed = expected
        changed.schedule = .daily(time: try ReminderTime(hour: 9, minute: 0))
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: changed, outcome: outcome, expectedReminder: expected))
        changed = LocalReminder(taskID: taskID, schedule: expected.schedule, status: .scheduled, updatedAt: expected.updatedAt)
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: changed, outcome: outcome, expectedReminder: expected))
        XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: expected, outcome: outcome, expectedReminder: expected))
    }

    func testM9OrganizationApprovalRejectsChangedTaskAndClarificationNeedsApproval() throws {
        let (_, service, conversation) = try makeConversationServices()
        let first = try service.create(draft: TaskDraft(title: "Sample report now"))
        _ = try service.create(draft: TaskDraft(title: "Sample report later"))
        let clarificationMessages = try conversation.submit("Move Sample report to Now")
        XCTAssertNil(clarificationMessages.last?.proposal)
        let clarification = try XCTUnwrap(try conversation.currentCapacity().activeClarification)
        let index = try XCTUnwrap(clarification.candidates.firstIndex { $0.id == first.id })
        let chosen = try conversation.submit("\(index + 1)", expectedClarification: clarification.typedResponseExpectation)
        let proposal = try XCTUnwrap(chosen.last?.proposal)
        XCTAssertEqual(try service.allTasks().first { $0.id == first.id }?.organization, .inbox)
        _ = try service.setOrganization(.later, for: first)
        let result = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .rejected)
        XCTAssertEqual(try service.allTasks().first { $0.id == first.id }?.organization, .later)
    }

    func testM9OrganizationMovePreservesAllOtherTaskFieldsSeriesAndReminderIntent() throws {
        let date = Date(timeIntervalSinceReferenceDate: 60_000)
        let seriesID = UUID()
        let source = try LifeTask(draft: TaskDraft(title: "Legacy occurrence", taskDescription: "Keep description", dueDate: date, scheduledStart: date, priority: .high, recurrence: .init(frequency: .daily, interval: 1), notes: "Keep notes", estimatedDurationMinutes: 5, physicalEffort: .low, mentalEffort: .medium, requiresLeavingHome: false, requiresInteraction: true, isInterruptible: true), createdAt: date, recurrenceSeriesID: seriesID, recurrenceAnchorDate: date, recurrenceOccurrenceDate: date, isRecurrenceSeriesActive: true, hasAdvancedRecurrence: nil)
        let repository = ControllableTaskRepository(tasks: [source])
        let series = RecurrenceSeriesState(id: seriesID, isActive: true, modifiedAt: date)
        repository.series[seriesID] = series
        let reminder = LocalReminder(taskID: source.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let reminders = ControllableReminderRepository(reminders: [reminder])
        let service = TaskService(repository: repository)
        let moved = try service.setOrganization(.now, for: source, at: date.addingTimeInterval(1))
        var expected = source
        expected.organization = .now
        expected.modifiedAt = date.addingTimeInterval(1)
        XCTAssertEqual(moved, expected)
        XCTAssertEqual(repository.tasks, [expected])
        XCTAssertEqual(repository.series, [seriesID: series])
        XCTAssertEqual(reminders.reminders, [reminder])
        XCTAssertNil(moved.hasAdvancedRecurrence)
    }

    func testM9F6IgnoredNativeRemovalIsNotVerified() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Removal verification"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let repository = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        let request = try XCTUnwrap(ReminderSchedulePlanner().requests(for: reminder, taskTitle: task.title, includeTaskTitle: false, now: Date()).first)
        center.pendingIdentifiers = [request.identifier]
        center.requestsByIdentifier[request.identifier] = request
        center.ignoredRemovalIdentifiers = [request.identifier]
        let service = ReminderService(repository: repository, taskRepository: ControllableTaskRepository(tasks: [task]), notificationCenter: center)
        let disabledIntent = try await service.disableReminder(taskID: task.id)
        XCTAssertEqual(disabledIntent?.id, reminder.id)
        XCTAssertEqual(disabledIntent?.isEnabled, false)
        let outcome = await service.reconcile()
        XCTAssertFalse(outcome.taskRemindersVerified)
        XCTAssertNotNil(outcome.errorDescription)
        center.ignoredRemovalIdentifiers = []
        let recovered = await service.reconcile()
        XCTAssertTrue(recovered.taskRemindersVerified)
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .disabled)
    }

    func testM9F7EqualAndCaseCollidingTitlesHaveStableIDOrder() throws {
        let date = Date(timeIntervalSinceReferenceDate: 50_000)
        let lowID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let highID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        for titles in [("Same", "Same"), ("SAME", "same")] {
            let first = try LifeTask(id: lowID, draft: TaskDraft(id: lowID, title: titles.0, dueDate: date), createdAt: date)
            let second = try LifeTask(id: highID, draft: TaskDraft(id: highID, title: titles.1, dueDate: date), createdAt: date)
            for tasks in [[second, first], [first, second]] {
                let viewModel = TaskListViewModel(service: TaskService(repository: ControllableTaskRepository(tasks: tasks)))
                viewModel.load()
                XCTAssertEqual(viewModel.openTasks.map(\.id), [lowID, highID])
                let group = try XCTUnwrap(OrganizationReviewPlanner().groups(tasks: tasks).first { $0.0 == .unsorted })
                XCTAssertEqual(group.1.map(\.id), [lowID, highID])
            }
        }
    }

    func testM9F7AbsentDeadlineAndSentinelCollisionStillUseID() throws {
        let date = Date(timeIntervalSinceReferenceDate: 50_000)
        let first = try LifeTask(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, draft: TaskDraft(title: "Same"), createdAt: date)
        let second = try LifeTask(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, draft: TaskDraft(title: "Same", dueDate: .distantFuture), createdAt: date)
        for tasks in [[second, first], [first, second]] {
            let group = try XCTUnwrap(OrganizationReviewPlanner().groups(tasks: tasks).first { $0.0 == .unsorted })
            XCTAssertEqual(group.1.map(\.id), [first.id, second.id])
        }
    }

    func testPostM9F1ConflictingMovementFailsClosed() throws {
        let (_, tasks, conversation) = try makeConversationServices()
        for title in ["Box under bed", "Box", "bed to Later"] {
            _ = try tasks.create(draft: TaskDraft(title: title))
        }
        let before = try tasks.allTasks()
        let response = try conversation.submit("Move Box under bed to Later")
        XCTAssertNil(response.last?.proposal)
        XCTAssertTrue(response.last?.content.contains("organization or project membership") == true)
        XCTAssertEqual(try tasks.allTasks(), before)
        let explicit = try XCTUnwrap(conversation.submit("Put Box under bed in Later").last?.proposal)
        guard case let .setOrganization(id, title, organization, _, _) = explicit.operations.first else {
            return XCTFail("Explicit rephrasing must retain the full title")
        }
        XCTAssertEqual(title, "Box under bed")
        XCTAssertEqual(organization, .later)
        XCTAssertEqual(id, before.first { $0.title == title }?.id)
        let project = try XCTUnwrap(conversation.submit("Move Box under \"bed to Later\"").last?.proposal)
        guard case let .moveToParent(projectTaskID, _, parentID, _, _) = project.operations.first else {
            return XCTFail("Quoting the existing project title must permit explicit project movement")
        }
        XCTAssertEqual(projectTaskID, before.first { $0.title == "Box" }?.id)
        XCTAssertEqual(parentID, before.first { $0.title == "bed to Later" }?.id)
        XCTAssertEqual(try tasks.allTasks(), before)
    }

    func testPostM9F1UnambiguousMovementKeepsBothFeatures() throws {
        let interpreter = OfflineTaskInterpreter()
        let box = try LifeTask(draft: TaskDraft(title: "Box"))
        let project = try LifeTask(draft: TaskDraft(title: "bed to Later"))
        guard case let .proposal(proposal, _) = interpreter.interpret("Move Box under bed to Later", tasks: [box, project]),
              case let .moveToParent(id, _, parentID, _, _) = proposal.operations.first else {
            return XCTFail("A project ending in an organization name is still a project")
        }
        XCTAssertEqual(id, box.id)
        XCTAssertEqual(parentID, project.id)
        let underTitle = try LifeTask(draft: TaskDraft(title: "Box under bed"))
        let underParent = try LifeTask(draft: TaskDraft(title: "Storage under stairs"))
        guard case let .proposal(nested, _) = interpreter.interpret("Move Box under bed under Storage under stairs", tasks: [box, underTitle, underParent]),
              case let .moveToParent(nestedID, _, nestedParentID, _, _) = nested.operations.first else {
            return XCTFail("An unambiguous delimiter inside either title must be preserved")
        }
        XCTAssertEqual(nestedID, underTitle.id)
        XCTAssertEqual(nestedParentID, underParent.id)
        let competingParent = try LifeTask(draft: TaskDraft(title: "bed under Storage under stairs"))
        guard case .response = interpreter.interpret("Move Box under bed under Storage under stairs", tasks: [box, underTitle, underParent, competingParent]) else {
            return XCTFail("Competing project splits must not choose another task")
        }
        for title in ["Box under bed", "Check in now", "Plan to review under desk"] {
            let task = try LifeTask(draft: TaskDraft(title: title))
            for location in TaskOrganization.allCases where location != .inbox {
                guard case let .proposal(move, _) = interpreter.interpret("Move \(title) to \(location.displayName)", tasks: [task]),
                      case let .setOrganization(id, _, target, _, _) = move.operations.first else {
                    return XCTFail("Unambiguous organization move lost its literal title")
                }
                XCTAssertEqual(id, task.id)
                XCTAssertEqual(target, location)
            }
        }
    }

    func testPostM9F2LiteralPartialCompetesWithMorphologyAcrossOperations() throws {
        let interpreter = OfflineTaskInterpreter()
        let wash = try LifeTask(draft: TaskDraft(title: "Wash truck"))
        let log = try LifeTask(draft: TaskDraft(title: "Washed truck log"))
        let tasks = [wash, log]
        guard case let .response(response) = interpreter.interpret("Delete Washed truck", tasks: tasks) else {
            return XCTFail("Deletion must not choose the morphological target")
        }
        XCTAssertTrue(response.contains("multiple"))
        for request in ["Mark Washed truck complete", "Mark Washed truck as waiting", "Make Washed truck urgent"] {
            guard case let .clarification(clarification) = interpreter.interpret(request, tasks: tasks) else {
                return XCTFail("Competing task identities must clarify: \(request)")
            }
            XCTAssertEqual(Set(clarification.candidates.map(\.id)), Set(tasks.map(\.id)))
        }
        guard case let .proposal(exact, _) = interpreter.interpret("Delete Wash truck", tasks: tasks),
              case let .delete(id, _, version) = exact.operations.first else { return XCTFail("Literal exact must win") }
        XCTAssertEqual(id, wash.id)
        XCTAssertEqual(version, wash.modifiedAt)
        XCTAssertTrue(exact.requiresDeletionConfirmation)
    }

    func testPostM9F2ClarificationRemainsVersionBoundAndApprovalRequired() throws {
        let (_, tasks, conversation) = try makeConversationServices()
        _ = try tasks.create(draft: TaskDraft(title: "Wash truck"))
        let log = try tasks.create(draft: TaskDraft(title: "Washed truck log"))
        _ = try conversation.submit("Mark Washed truck complete")
        let clarification = try XCTUnwrap(conversation.currentCapacity().activeClarification)
        let selected = try conversation.selectClarification(clarificationID: clarification.id, candidateID: log.id)
        let proposal = try XCTUnwrap(selected.last?.proposal)
        XCTAssertEqual(try tasks.allTasks().first { $0.id == log.id }?.status, .pending)
        _ = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(try tasks.allTasks().first { $0.id == log.id }?.status, .completed)
    }

    func testPostM9F3ReminderApprovalRejectsChangedAbsentDeletedAndRecreatedIntent() throws {
        for scenario in ["changed", "deleted", "recreated", "absent", "disabled", "version"] {
            let (_, context, tasks, reminders, _) = try makePostM9ReminderServices()
            let task = try tasks.create(draft: TaskDraft(title: "Intent snapshot"))
            let date = Date(timeIntervalSinceReferenceDate: 90_000)
            let original: LocalReminder?
            if scenario == "absent" { original = nil }
            else {
                original = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))), at: date)
            }
            let repository = SwiftDataReminderRepository(context: context)
            let messages = SwiftDataConversationRepository(context: context)
            let conversation = ConversationService(taskService: tasks, repository: messages, reminderService: reminders)
            let proposal = try XCTUnwrap(conversation.submit("Remind me daily at 9 AM to Intent snapshot").last?.proposal)
            switch scenario {
            case "deleted": try repository.delete(taskID: task.id)
            case "recreated":
                let prior = try XCTUnwrap(original)
                try repository.delete(taskID: task.id)
                try repository.save(LocalReminder(taskID: task.id, schedule: prior.schedule, updatedAt: prior.updatedAt))
            case "disabled":
                var changed = try XCTUnwrap(original)
                changed.isEnabled = false // Same timestamp still cannot conceal changed intent.
                try repository.save(changed)
            case "version":
                var changed = try XCTUnwrap(original)
                changed.updatedAt = date.addingTimeInterval(1)
                try repository.save(changed)
            default:
                _ = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 10, minute: 0))), at: date)
            }
            let before = try reminders.reminder(for: task.id)
            let restarted = ConversationService(taskService: tasks, repository: messages, reminderService: reminders)
            let result = try restarted.approve(proposalID: proposal.id)
            XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .rejected, scenario)
            XCTAssertEqual(try reminders.reminder(for: task.id), before, scenario)
            XCTAssertEqual(try tasks.allTasks(), [task])
            XCTAssertThrowsError(try restarted.approve(proposalID: proposal.id))
        }
    }

    func testPostM9F3DerivedReminderStateDoesNotInvalidateIntent() throws {
        let (_, context, tasks, reminders, _) = try makePostM9ReminderServices()
        let task = try tasks.create(draft: TaskDraft(title: "Derived snapshot"))
        let original = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))))
        let repository = SwiftDataConversationRepository(context: context)
        let conversation = ConversationService(taskService: tasks, repository: repository, reminderService: reminders)
        let proposal = try XCTUnwrap(conversation.submit("Remind me daily at 9 AM to Derived snapshot").last?.proposal)
        var derived = original
        derived.status = .failed
        derived.lastSchedulingError = "Synthetic scheduling failure"
        derived.scheduledFingerprint = "derived"
        try SwiftDataReminderRepository(context: context).save(derived)
        let result = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .approved)
        XCTAssertEqual(try reminders.reminder(for: task.id)?.schedule, .daily(time: try ReminderTime(hour: 9, minute: 0)))
    }

    func testPostM9F3ReminderReadFailuresNeverInventAbsence() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Unavailable reminder"))
        let tasks = ControllableTaskRepository(tasks: [task])
        let original = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 10, minute: 0)))
        let reminders = ControllableReminderRepository(reminders: [original])
        let messages = ControllableConversationRepository()
        let service = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: MockNotificationCenter())
        let conversation = ConversationService(taskService: TaskService(repository: tasks), repository: messages, reminderService: service)
        reminders.fetchError = TestStorageError.unavailable
        XCTAssertThrowsError(try conversation.submit("Remind me daily at 9 AM to Unavailable reminder"))
        XCTAssertTrue(messages.messages.compactMap(\.proposal).isEmpty)
        reminders.fetchError = nil
        let proposal = try XCTUnwrap(conversation.submit("Remind me daily at 9 AM to Unavailable reminder").last?.proposal)
        reminders.fetchError = TestStorageError.unavailable
        // An unreadable reminder is not an absent reminder. There is no
        // repository-wide rollback guarantee: retain the executing checkpoint.
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id)) {
            XCTAssertEqual($0 as? ConversationError, .approvalOutcomeNeedsRecovery)
        }
        XCTAssertEqual(messages.messages.first { $0.proposal?.id == proposal.id }?.proposal?.status, .executing)
        let durable = messages.messages
        reminders.fetchError = nil
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id)) {
            XCTAssertEqual($0 as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(messages.messages, durable)
        XCTAssertEqual(reminders.reminders, [original])
        XCTAssertEqual(tasks.tasks, [task])
    }

    func testPostM9F3GuardedAbsencePersistsAcrossDiskRelaunchAndExecutesOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Approval queues native reconciliation beyond this synchronous test.
        // This synthetic runner-temporary store must outlive that work; the
        // runner cleans it after process exit, not while contexts are still live.
        let url = directory.appendingPathComponent("tasks.store")
        let proposalID: UUID
        let taskID: UUID
        do {
            let container = try TaskModelContainer.make(storeURL: url)
            let context = ModelContext(container)
            let taskRepository = SwiftDataTaskRepository(context: context)
            let tasks = TaskService(repository: taskRepository)
            let reminders = ReminderService(repository: SwiftDataReminderRepository(context: context), taskRepository: taskRepository, notificationCenter: MockNotificationCenter())
            let conversation = ConversationService(taskService: tasks, repository: SwiftDataConversationRepository(context: context), reminderService: reminders)
            taskID = try tasks.create(draft: TaskDraft(title: "Relaunch reminder")).id
            let proposal = try XCTUnwrap(conversation.submit("Remind me daily at 9 AM to Relaunch reminder").last?.proposal)
            guard case let .setReminderGuarded(_, _, _, expectation, _) = proposal.operations.first else { return XCTFail("Missing guarded operation") }
            XCTAssertEqual(expectation, .absent)
            XCTAssertNil(try reminders.reminder(for: taskID))
            proposalID = proposal.id
        }
        let reopened = try TaskModelContainer.make(storeURL: url)
        let reopenedContext = ModelContext(reopened)
        let taskRepository = SwiftDataTaskRepository(context: reopenedContext)
        let reminders = ReminderService(repository: SwiftDataReminderRepository(context: reopenedContext), taskRepository: taskRepository, notificationCenter: MockNotificationCenter())
        let conversation = ConversationService(taskService: TaskService(repository: taskRepository), repository: SwiftDataConversationRepository(context: reopenedContext), reminderService: reminders)
        let result = try conversation.approve(proposalID: proposalID)
        XCTAssertEqual(result.first { $0.proposal?.id == proposalID }?.proposal?.status, .approved)
        XCTAssertEqual(try reminders.reminders().count, 1)
        XCTAssertThrowsError(try conversation.approve(proposalID: proposalID))
        XCTAssertEqual(try reminders.reminders().count, 1)
    }

    func testPostM9F3HistoricalReminderProposalDecodesButCannotOverwrite() throws {
        // Literal pre-change synthesized Codable representation, not a new encoder round-trip.
        let data = Data(#"{"id":"00000000-0000-0000-0000-000000000801","sourceText":"Remind me daily at 9 AM to Legacy","createdAt":0,"status":"pending","operations":[{"setReminder":{"taskID":"00000000-0000-0000-0000-000000000802","title":"Legacy","expectedModifiedAt":0,"reminder":{"isEnabled":true,"schedule":{"daily":{"time":{"hour":9,"minute":0}}}}}}]}"#.utf8)
        let proposal = try JSONDecoder().decode(ConversationProposal.self, from: data)
        guard case .setReminder = proposal.operations.first else { return XCTFail("Historical case changed") }
        let task = try LifeTask(id: UUID(uuidString: "00000000-0000-0000-0000-000000000802")!, draft: TaskDraft(title: "Legacy"), createdAt: Date(timeIntervalSinceReferenceDate: 0))
        let tasks = ControllableTaskRepository(tasks: [task])
        let original = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 10, minute: 0)))
        let reminderRepository = ControllableReminderRepository(reminders: [original])
        let reminderService = ReminderService(repository: reminderRepository, taskRepository: tasks, notificationCenter: MockNotificationCenter())
        let messages = ControllableConversationRepository()
        try messages.save(ConversationMessage(role: .assistant, content: "Legacy", proposal: proposal))
        let conversation = ConversationService(taskService: TaskService(repository: tasks), repository: messages, reminderService: reminderService)
        let result = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .rejected)
        XCTAssertTrue(result.last?.content.contains("resubmit") == true)
        XCTAssertEqual(tasks.tasks, [task])
        XCTAssertEqual(reminderRepository.reminders, [original])
        let roundTrip = try JSONDecoder().decode(ConversationProposal.self, from: JSONEncoder().encode(proposal))
        XCTAssertEqual(roundTrip, proposal)
    }

    func testPostM9F3GuardedPayloadRequiresExplicitPreconditionAndKeepsTaskGuard() throws {
        let (_, _, tasks, reminders, _) = try makePostM9ReminderServices()
        let task = try tasks.create(draft: TaskDraft(title: "Guarded task"))
        let expected = ReminderIntentExpectation.absent
        let operation = TaskOperation.setReminderGuarded(taskID: task.id, title: task.title, expectedModifiedAt: task.modifiedAt, expectedReminder: expected, reminder: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))))
        let encoded = try JSONEncoder().encode(operation)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var payload = try XCTUnwrap(json["setReminderGuarded"] as? [String: Any])
        payload.removeValue(forKey: "expectedReminder")
        json["setReminderGuarded"] = payload
        XCTAssertThrowsError(try JSONDecoder().decode(TaskOperation.self, from: JSONSerialization.data(withJSONObject: json)))
        let messages = ControllableConversationRepository()
        let proposal = ConversationProposal(sourceText: "Synthetic guarded proposal", operations: [operation])
        try messages.save(ConversationMessage(role: .assistant, content: "Guarded", proposal: proposal))
        _ = try tasks.setOrganization(.now, for: task)
        let conversation = ConversationService(taskService: tasks, repository: messages, reminderService: reminders)
        let result = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .rejected)
        XCTAssertNil(try reminders.reminder(for: task.id))
    }

    func testPostM9F4PendingReminderCreatesRejectCaseAndWhitespaceDuplicates() throws {
        for secondTitle in ["stretch", "STRETCH", "  stretch  ", "Stretch   arms"] {
            let (_, context, tasks, reminders, _) = try makePostM9ReminderServices()
            let conversation = ConversationService(taskService: tasks, repository: SwiftDataConversationRepository(context: context), reminderService: reminders)
            let firstTitle = secondTitle.contains("arms") ? "stretch arms" : "stretch"
            let first = try XCTUnwrap(conversation.submit("Remind me daily at 8 AM to \(firstTitle)").last?.proposal)
            let second = try XCTUnwrap(conversation.submit("Remind me daily at 8 AM to \(secondTitle)").last?.proposal)
            guard case let .createWithReminder(firstDraft, _) = first.operations.first,
                  case let .createWithReminder(secondDraft, _) = second.operations.first else { return XCTFail("Expected pending creates") }
            XCTAssertNotEqual(firstDraft.id, secondDraft.id)
            _ = try conversation.approve(proposalID: first.id)
            let originalIntent = try reminders.reminders()
            let result = try conversation.approve(proposalID: second.id)
            XCTAssertEqual(result.first { $0.proposal?.id == second.id }?.proposal?.status, .rejected)
            XCTAssertTrue(result.last?.content.contains("duplicate") == true)
            XCTAssertEqual(try tasks.allTasks().count, 1)
            XCTAssertEqual(try reminders.reminders(), originalIntent)
        }
    }

    func testPostM9F4CompletedTitleDoesNotBlockDistinctReminderTask() throws {
        let (_, context, tasks, reminders, _) = try makePostM9ReminderServices()
        let conversation = ConversationService(taskService: tasks, repository: SwiftDataConversationRepository(context: context), reminderService: reminders)
        let proposal = try XCTUnwrap(conversation.submit("Remind me daily at 8 AM to stretch").last?.proposal)
        _ = try tasks.create(draft: TaskDraft(title: "stretch", status: .completed))
        _ = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(try tasks.allTasks().count, 2)
        XCTAssertEqual(try reminders.reminders().count, 1)
    }

    func testPostM9F5TerminalAndExpiredVerificationRequiresObservedAbsence() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        for status in [TaskStatus.completed, .cancelled, .pending] {
            for repeating in [false, true] where status != .pending || !repeating {
                let task = try LifeTask(draft: TaskDraft(title: "Lifecycle", status: status))
                let schedule: ReminderSchedule = repeating ? .daily(time: try ReminderTime(hour: 8, minute: 0)) : .oneTime(fireDate: now.addingTimeInterval(-1), timeZoneIdentifier: "UTC")
                let reminder = LocalReminder(taskID: task.id, schedule: schedule, updatedAt: now)
                let repository = ControllableReminderRepository(reminders: [reminder])
                let center = MockNotificationCenter()
                let id = ReminderSchedulePlanner().requestIdentifier(reminderID: reminder.id)
                center.pendingIdentifiers = [id]
                center.ignoredRemovalIdentifiers = [id]
                let service = ReminderService(repository: repository, taskRepository: ControllableTaskRepository(tasks: [task]), notificationCenter: center)
                let delayed = await service.reconcile(now: now)
                let terminal = try XCTUnwrap(service.reminder(for: task.id))
                XCTAssertEqual(terminal.status, status.isOpen ? .expired : .cancelled)
                XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: task.id, reminder: terminal, outcome: delayed, expectedReminder: reminder, taskStatus: status, now: now))
                XCTAssertFalse(delayed.verifiedAbsentReminderIDs.contains(reminder.id))
                center.ignoredRemovalIdentifiers = []
                let settled = await service.reconcile(now: now)
                let verified = try XCTUnwrap(service.reminder(for: task.id))
                XCTAssertTrue(settled.verifiedAbsentReminderIDs.contains(reminder.id))
                XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: task.id, reminder: verified, outcome: settled, expectedReminder: reminder, taskStatus: status, now: now))
                XCTAssertNotNil(ReminderEditorSchedulingDecision.lifecycleExplanation(reminder: verified, taskStatus: status))
                XCTAssertEqual(verified.updatedAt, reminder.updatedAt)
                XCTAssertEqual(verified.schedule, reminder.schedule)
                XCTAssertTrue(center.pendingIdentifiers.isEmpty)
            }
        }
    }

    func testPostM9F5StatusAloneAndWrongIntentCannotVerifyLifecycle() throws {
        let taskID = UUID()
        let now = Date()
        let expected = LocalReminder(taskID: taskID, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)), status: .cancelled)
        let noEvidence = ReminderReconciliationOutcome(isSettled: true, privacyVerified: true, errorDescription: nil)
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: expected, outcome: noEvidence, expectedReminder: expected, taskStatus: .completed))
        let absent = ReminderReconciliationOutcome(isSettled: true, privacyVerified: true, errorDescription: nil, verifiedAbsentReminderIDs: [expected.id])
        var wrong = expected
        wrong.updatedAt = now.addingTimeInterval(10)
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: wrong, outcome: absent, expectedReminder: expected, taskStatus: .completed))
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: nil, outcome: absent, expectedReminder: expected, taskStatus: .completed))
        XCTAssertFalse(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: taskID, reminder: expected, outcome: .stillProcessing, expectedReminder: expected, taskStatus: .completed))
    }

    func testPostM9F5ReadFailureCannotCertifyRemovalAndRetryNeverRecommitsTask() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let task = try LifeTask(draft: TaskDraft(title: "Committed lifecycle", status: .completed))
        let tasks = ControllableTaskRepository(tasks: [task])
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let service = ReminderService(repository: ControllableReminderRepository(reminders: [reminder]), taskRepository: tasks, notificationCenter: MockNotificationCenter())
        var commit = TaskEditorCommitState()
        var writes = 0
        _ = try commit.commit { writes += 1; return task }
        tasks.fetchError = TestStorageError.unavailable
        let failed = await service.reconcile(now: now)
        XCTAssertFalse(failed.taskRemindersVerified)
        XCTAssertTrue(failed.verifiedAbsentReminderIDs.isEmpty)
        tasks.fetchError = nil
        _ = try commit.commit { writes += 1; return task }
        let recovered = await service.reconcile(now: now)
        XCTAssertEqual(writes, 1)
        XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: task.id, reminder: try service.reminder(for: task.id), outcome: recovered, expectedReminder: reminder, taskStatus: task.status, now: now))
    }

    func testPostM9F5ActiveFailuresDoNotBecomeTerminalSuccess() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Active lifecycle"))
        let reminder = LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))
        let repository = ControllableReminderRepository(reminders: [reminder])
        let center = MockNotificationCenter()
        let service = ReminderService(repository: repository, taskRepository: ControllableTaskRepository(tasks: [task]), notificationCenter: center)
        for failure in ["permission", "capacity", "missingNative", "unreadableNative", "success"] {
            center.authorization = failure == "permission" ? .denied : .authorized
            center.pendingIdentifiers = failure == "capacity" ? Set((0..<64).map { "other.\($0)" }) : []
            center.requestsByIdentifier = [:]
            center.omitPendingRequestSnapshots = failure == "unreadableNative"
            center.ignoreAddIdentifiers = failure == "missingNative" ? [ReminderSchedulePlanner().requestIdentifier(reminderID: reminder.id)] : []
            let outcome = await service.reconcile()
            let current = try service.reminder(for: task.id)
            XCTAssertEqual(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: task.id, reminder: current, outcome: outcome, expectedReminder: reminder), failure == "success", failure)
        }
    }

    func testPostM9F5RecurringCommitRetryPreservesSuccessorAndReminderIntent() async throws {
        let (_, context, tasks, reminders, center) = try makePostM9ReminderServices()
        let now = Date()
        let task = try tasks.create(draft: TaskDraft(title: "Recurring editor boundary", dueDate: now, recurrence: .init(frequency: .daily, interval: 1)))
        let expected = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))))
        let identifier = ReminderSchedulePlanner().requestIdentifier(reminderID: expected.id)
        center.pendingIdentifiers = [identifier]
        center.ignoredRemovalIdentifiers = [identifier]
        var commit = TaskEditorCommitState()
        var writes = 0
        let saved = try commit.commit { writes += 1; return try tasks.setStatus(.completed, for: task) }
        let first = await reminders.reconcile()
        XCTAssertFalse(first.taskRemindersVerified)
        XCTAssertEqual(try tasks.allTasks().count, 2)
        _ = try commit.commit { writes += 1; return try tasks.setStatus(.completed, for: task) }
        center.ignoredRemovalIdentifiers = []
        let recovered = await reminders.reconcile()
        let intent = try reminders.reminder(for: task.id)
        XCTAssertTrue(ReminderEditorSchedulingDecision.isVerified(reminderRequested: true, taskID: task.id, reminder: intent, outcome: recovered, expectedReminder: expected, taskStatus: saved.status))
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(try tasks.allTasks().count, 2)
        XCTAssertEqual(intent.map(ReminderIntentSnapshot.init), ReminderIntentSnapshot(expected))
        XCTAssertEqual(try SwiftDataTaskRepository(context: context).fetchTask(id: task.id).hasAdvancedRecurrence, true)
    }

    func testPostM9PrivacyChangeStopsRemainingObsoleteWeekdayAdds() async throws {
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic private weekday title"))
        let reminder = LocalReminder(taskID: task.id, schedule: .weekdays(weekdays: [2, 4], time: try ReminderTime(hour: 8, minute: 0)))
        let repository = ControllableReminderRepository(reminders: [reminder], settings: DailyReviewSettings(includeTaskTitles: true))
        let center = MockNotificationCenter()
        center.suspendNextAdd = true
        let service = ReminderService(repository: repository, taskRepository: ControllableTaskRepository(tasks: [task]), notificationCenter: center)
        let running = Task { await service.reconcile() }
        await center.waitForSuspendedAdd()
        _ = try await service.updateReviewSettings(DailyReviewSettings(includeTaskTitles: false))
        center.resumeSuspendedAdd()
        let outcome = await running.value
        XCTAssertTrue(outcome.isSettled)
        XCTAssertTrue(outcome.privacyVerified)
        XCTAssertTrue(outcome.taskRemindersVerified)
        // One previously in-flight add may finish. No second obsolete add is allowed.
        XCTAssertEqual(center.addedRequests.filter { $0.title.contains(task.title) }.count, 1)
        let pending = await center.pendingRequests()
        XCTAssertEqual(pending.count, 2)
        XCTAssertTrue(pending.allSatisfy { $0.title == "LifeWizard reminder" && $0.body == "Open LifeWizard to review your task." })
        XCTAssertEqual(repository.settings.includeTaskTitles, false)
        XCTAssertEqual(try service.reminder(for: task.id)?.updatedAt, reminder.updatedAt)
    }

    func testPostAstraEditorRejectsCompetingReminderWritesDuringAuthorization() async throws {
        for scenario in ["changed", "created", "deleted", "recreated", "deletedTask", "cancelled"] {
            let (_, context, tasks, reminders, center) = try makePostM9ReminderServices()
            let task = try tasks.create(draft: TaskDraft(title: "Concurrent editor intent"))
            let original: LocalReminder?
            if scenario == "created" { original = nil }
            else { original = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)))) }
            var commit = TaskEditorCommitState()
            var writes = 0
            var draft = task.draft
            draft.notes = "Already committed editor fields"
            let savedTask = try commit.commit { writes += 1; return try tasks.update(task, from: draft) }
            center.authorization = .notDetermined
            center.suspendNextAuthorization = true
            let running = Task {
                try await reminders.saveEditorReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))), expectedReminder: ReminderIntentExpectation(original))
            }
            await center.waitForSuspendedAuthorization()
            let repository = SwiftDataReminderRepository(context: context)
            switch scenario {
            case "deleted": try repository.delete(taskID: task.id)
            case "recreated":
                try repository.delete(taskID: task.id)
                try repository.save(LocalReminder(taskID: task.id, schedule: try XCTUnwrap(original).schedule))
            case "deletedTask": try tasks.delete(savedTask)
            case "cancelled": running.cancel()
            default:
                _ = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 10, minute: 0))))
            }
            let before = try reminders.reminder(for: task.id)
            center.resumeSuspendedAuthorization()
            do {
                _ = try await running.value
                XCTFail("Stale/cancelled editor must not write: \(scenario)")
            } catch {
                if scenario == "cancelled" { XCTAssertTrue(error is CancellationError) }
                else if scenario != "deletedTask" { XCTAssertEqual(error as? ReminderValidationError, .staleIntent) }
            }
            XCTAssertEqual(try reminders.reminder(for: task.id), before, scenario)
            XCTAssertTrue(center.addedRequests.isEmpty)
            _ = try commit.commit { writes += 1; return try tasks.update(task, from: draft) }
            XCTAssertEqual(writes, 1)
            if scenario != "deletedTask" { XCTAssertEqual(try tasks.allTasks(), [savedTask]) }
        }
    }

    func testPostAstraEditorRejectsStaleDisableAndAcceptsOnlyDerivedChanges() async throws {
        let (_, context, tasks, reminders, _) = try makePostM9ReminderServices()
        let task = try tasks.create(draft: TaskDraft(title: "Disable concurrency"))
        let first = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))))
        let newer = try reminders.saveReminder(taskID: task.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 10, minute: 0))))
        do {
            _ = try await reminders.saveEditorReminder(taskID: task.id, draft: nil, expectedReminder: .present(ReminderIntentSnapshot(first)))
            XCTFail("Stale disable must be rejected")
        } catch { XCTAssertEqual(error as? ReminderValidationError, .staleIntent) }
        XCTAssertEqual(try reminders.reminder(for: task.id), newer)
        var derived = newer
        derived.status = .failed
        derived.lastSchedulingError = "Synthetic native failure"
        try SwiftDataReminderRepository(context: context).save(derived)
        let disabled = try await reminders.saveEditorReminder(taskID: task.id, draft: nil, expectedReminder: .present(ReminderIntentSnapshot(newer)))
        XCTAssertEqual(disabled?.isEnabled, false)
        XCTAssertEqual(disabled?.schedule, newer.schedule)
        XCTAssertEqual(disabled?.id, newer.id)
    }

    func testPostAstraEditorWritesExactApprovedIntentAfterAuthorization() async throws {
        let (_, _, tasks, reminders, center) = try makePostM9ReminderServices()
        let task = try tasks.create(draft: TaskDraft(title: "Approved editor reminder"))
        let approved = ReminderDraft(schedule: .weekdays(weekdays: [2, 4], time: try ReminderTime(hour: 9, minute: 15)))
        center.authorization = .notDetermined
        center.suspendNextAuthorization = true
        let running = Task { try await reminders.saveEditorReminder(taskID: task.id, draft: approved, expectedReminder: .absent) }
        await center.waitForSuspendedAuthorization()
        XCTAssertNil(try reminders.reminder(for: task.id))
        center.resumeSuspendedAuthorization()
        let result = try await running.value
        let saved = try XCTUnwrap(result)
        XCTAssertEqual(saved.schedule, try approved.schedule.resolve(at: Date()))
        XCTAssertEqual(saved.taskID, task.id)
        XCTAssertTrue(saved.isEnabled)
        XCTAssertTrue(center.addedRequests.isEmpty, "Native scheduling remains a separate reconciliation stage")
        XCTAssertEqual(try tasks.allTasks(), [task])
    }

    func testPostAstraInterruptedDependencyOutcomeCannotReplayAfterRelaunch() throws {
        let prerequisite = try LifeTask(draft: TaskDraft(title: "Legal approval"))
        let target = try LifeTask(draft: TaskDraft(title: "Submit report"))
        let tasks = TaskService(repository: ControllableTaskRepository(tasks: [prerequisite, target]))
        let messages = ControllableConversationRepository()
        let conversation = ConversationService(taskService: tasks, repository: messages)
        let pending = try XCTUnwrap(conversation.submit("Make Submit report depend on Legal approval").last?.proposal)
        messages.failMessageSaveAt = messages.messageSaveCount + 2 // Checkpoint succeeds; outcome fails.
        XCTAssertThrowsError(try conversation.approve(proposalID: pending.id))
        XCTAssertEqual(messages.messages.first { $0.proposal?.id == pending.id }?.proposal?.status, .executing)
        let after = try tasks.allTasks()
        XCTAssertEqual(after.first { $0.id == target.id }?.dependencyIDs, [prerequisite.id])
        let restarted = ConversationService(taskService: tasks, repository: messages)
        XCTAssertThrowsError(try restarted.approve(proposalID: pending.id))
        XCTAssertEqual(try tasks.allTasks(), after)
    }

    func testTerminalApprovalCheckpointOutcomeAndConfirmationFailuresNeverReplaySuccessor() throws {
        let start = m10Calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 9))!
        for failureStage in [1, 2, 3] {
            let taskRepository = ControllableTaskRepository(tasks: [])
            let tasks = TaskService(repository: taskRepository, recurrenceEngine: RecurrenceEngine(calendar: m10Calendar))
            let messages = ControllableConversationRepository()
            let conversation = ConversationService(taskService: tasks, repository: messages)
            let source = try tasks.create(draft: TaskDraft(title: "Terminal checkpoint", scheduledStart: start, recurrence: .init(frequency: .daily, interval: 1)), at: start)
            let pending = try XCTUnwrap(conversation.submit("Mark Terminal checkpoint complete", at: start).last?.proposal)
            let seriesBefore = taskRepository.series
            messages.failMessageSaveAt = messages.messageSaveCount + failureStage
            XCTAssertThrowsError(try conversation.approve(proposalID: pending.id, at: start))
            messages.failMessageSaveAt = nil
            let restarted = ConversationService(taskService: tasks, repository: messages)
            if failureStage == 1 {
                XCTAssertEqual(taskRepository.tasks, [source])
                XCTAssertEqual(taskRepository.series, seriesBefore)
                XCTAssertEqual(try restarted.allMessages().compactMap(\.proposal).first { $0.id == pending.id }?.status, .pending)
                _ = try restarted.approve(proposalID: pending.id, at: start)
            } else {
                XCTAssertEqual(try restarted.allMessages().compactMap(\.proposal).first { $0.id == pending.id }?.status, failureStage == 2 ? .executing : .approved)
                XCTAssertThrowsError(try restarted.approve(proposalID: pending.id, at: start))
            }
            XCTAssertEqual(taskRepository.tasks.count, 2)
            XCTAssertEqual(try taskRepository.fetchTask(id: source.id).hasAdvancedRecurrence, true)
            let committed = taskRepository.tasks
            XCTAssertThrowsError(try restarted.approve(proposalID: pending.id, at: start.addingTimeInterval(10 * 86_400)))
            XCTAssertEqual(taskRepository.tasks, committed)
        }
    }

    private var m10Calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private var m10Now: Date {
        m10Calendar.date(from: DateComponents(year: 2026, month: 10, day: 16, hour: 12))!
    }

    private func m10Capture(_ input: String, tasks: [LifeTask] = [], calendar: Calendar? = nil, now: Date? = nil) throws -> (ConversationProposal, TaskDraft) {
        let frozenNow = now ?? m10Now
        let interpreter = OfflineTaskInterpreter(now: { frozenNow }, calendar: calendar ?? m10Calendar)
        guard case let .proposal(proposal, _) = interpreter.interpret(input, tasks: tasks),
              proposal.operations.count == 1, case let .create(draft) = proposal.operations[0] else {
            XCTFail("Expected one strict create for \(input)")
            throw TestStorageError.unavailable
        }
        return (proposal, draft)
    }

    func testM10AExactPayloadFixtureMatrix() throws {
        let now = m10Now
        let due = m10Calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 14))!
        let start = m10Calendar.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 9))!
        let project = try LifeTask(draft: TaskDraft(title: "Home under the stairs"), createdAt: now)
        typealias Fixture = (String, String, (UUID) -> TaskDraft)
        let fixtures: [Fixture] = [
            ("C01", #"Add "call dentist""#, { TaskDraft(id: $0, title: "call dentist") }),
            ("C02", #"Add "call dentist" | organization: Now"#, { TaskDraft(id: $0, title: "call dentist", organization: .now) }),
            ("C03", #"Add "organize receipts" | organization: Later | priority: high"#, { TaskDraft(id: $0, title: "organize receipts", priority: .high, organization: .later) }),
            ("C04", #"Add "send report" | due: 2026-10-20 at 2 PM"#, { TaskDraft(id: $0, title: "send report", dueDate: due) }),
            ("C05", #"Add "draft outline" | start: tomorrow at 9 AM | duration: 15 minutes"#, { TaskDraft(id: $0, title: "draft outline", scheduledStart: start, estimatedDurationMinutes: 15) }),
            ("C06", #"Add "send report" | project: "Home under the stairs" | due: 2026-10-20 at 2 PM | priority: urgent | organization: Now | duration: 1 minute | start: tomorrow at 9 AM"#, { TaskDraft(id: $0, title: "send report", dueDate: due, scheduledStart: start, priority: .urgent, organization: .now, parentTaskID: project.id, estimatedDurationMinutes: 1) }),
            ("C07", #"Add "Buy Now Later merchandise under bed, to review; in office | priority: urgent""#, { TaskDraft(id: $0, title: "Buy Now Later merchandise under bed, to review; in office | priority: urgent") }),
            ("C08", #"Add "He said \"later\" to Sam\'s list \\ folder" | ORGANIZATION: Inbox | priority: low"#, { TaskDraft(id: $0, title: "He said \"later\" to Sam's list \\ folder", priority: .low) })
        ]
        for (id, input, expected) in fixtures {
            let (proposal, draft) = try m10Capture(input, tasks: [project])
            XCTAssertEqual(draft, expected(draft.id), id)
            XCTAssertEqual(proposal.createdAt, now, id)
            XCTAssertEqual(proposal.sourceText, input, id)
            XCTAssertEqual(proposal.status, .pending, id)
            XCTAssertEqual(proposal.creationParent?.id, draft.parentTaskID, id)
            if draft.parentTaskID != nil { XCTAssertEqual(proposal.creationParent, CreationParentPrecondition(task: project), id) }
            XCTAssertNil(draft.recurrence, id)
            XCTAssertTrue(draft.dependencyIDs.isEmpty, id)
        }
    }

    func testM10AUnsupportedAndBoundaryInputsNeverFallBackToCapture() throws {
        let inputs = [
            #"Add unquoted | priority: high"#, #"Add "unfinished"#, #"Add """#,
            #"Add " outer whitespace ""#, #"Add "one" and "two""#,
            #"Add "call" to Now"#, #"Add "call" under Project"#,
            #"Add "call" due tomorrow"#, #"Add "call" | organization: Unknown"#,
            #"Add "call" | priority: highest"#, #"Add "call" | duration: 0 minutes"#,
            #"Add "call" | duration: -1 minutes"#, #"Add "call" | duration: 1.5 minutes"#,
            #"Add "call" | duration: 999999999999999999999999999999 minutes"#,
            #"Add "call" | duration: 15m"#, #"Add "call" | priority: high | PRIORITY: low"#,
            #"Add "call" | reminder: tomorrow at 9 AM"#, #"Add "call" | recurrence: daily"#,
            #"Add "call" | dependency: other"#, #"Add "call" | priority:"#,
            #"Add "call" | priority: high |"#, #"Add "call" || priority: high"#,
            #"Add "call" | priority: high extra text"#, #"Add "call" | project: Home"#,
            #"Add "call" | project: "Home" extra"#, #"Add "call" | due: tomorrow"#,
            #"Add "call" | due: Friday at 2 PM"#, #"Add "call" | due: 2026-02-30 at 2 PM"#,
            #"Add "call" | due: 2026-10-20 at 13 PM"#, #"Add "call" | due: 2026-10-20 at 2:60 PM"#,
            #"Add "call" | due: 0000-01-01 at 2 PM"#, #"Add "call" | due: 2026-10-20 at 2 PM ignored"#,
            #"Add "call" | due: 2026-10-20 at 2 PM | start: 2026-10-20 at 3 PM"#,
            #"Add "bad\n escape""#, "Add \"two\nlines\"", "Add \"call\" | priority: high\nAdd other"
        ]
        let (_, tasks, conversation) = try makeConversationServices()
        let frozenNow = m10Now
        for input in inputs {
            let interpretation = OfflineTaskInterpreter(now: { frozenNow }, calendar: m10Calendar).interpret(input, tasks: [])
            guard case .response = interpretation else { return XCTFail("Must reject complete input: \(input)") }
            let messages = try conversation.submit(input)
            XCTAssertNil(messages.last?.proposal, input)
            XCTAssertTrue(try tasks.allTasks().isEmpty, input)
        }
    }

    func testM10AProjectReferencesAreExactUniqueOpenAndQuoteBounded() throws {
        let home = try LifeTask(draft: TaskDraft(title: "Home"))
        let duplicate = try LifeTask(draft: TaskDraft(title: "HOME"))
        let partial = try LifeTask(draft: TaskDraft(title: "Home renovation"))
        let closed = try LifeTask(draft: TaskDraft(title: "Closed project", status: .completed))
        let special = try LifeTask(draft: TaskDraft(title: "Home | under \"stairs\""))
        let interpreter = OfflineTaskInterpreter()
        for (input, tasks) in [
            (#"Add "call" | project: "Home""#, [home, duplicate]),
            (#"Add "call" | project: "Home""#, [partial]),
            (#"Add "call" | project: "Closed project""#, [closed]),
            (#"Add "call" | project: "missing""#, [home])
        ] {
            guard case let .response(message) = interpreter.interpret(input, tasks: tasks) else { return XCTFail("Must request explicit project re-entry") }
            XCTAssertTrue(message.contains("Re-enter"))
        }
        let (_, draft) = try m10Capture(#"Add "call" | project: " home ""#, tasks: [home, partial])
        XCTAssertEqual(draft.parentTaskID, home.id)
        let (_, specialDraft) = try m10Capture(#"Add "call" | project: "Home | under \"stairs\"" | priority: high"#, tasks: [special])
        XCTAssertEqual(specialDraft.parentTaskID, special.id)
        XCTAssertEqual(specialDraft.priority, .high)
    }

    func testM10ADateFixturesRejectDSTGapsAndOverlaps() throws {
        let fixtures = [
            ("America/Chicago", "2026-03-08 at 2:30 AM"),
            ("America/Chicago", "2026-11-01 at 1:30 AM"),
            ("Australia/Lord_Howe", "2026-10-04 at 2:15 AM"),
            ("Australia/Lord_Howe", "2026-04-05 at 1:45 AM")
        ]
        for (zone, value) in fixtures {
            var calendar = m10Calendar
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            for field in ["due", "start"] {
                guard case .response = OfflineTaskInterpreter(calendar: calendar).interpret("Add \"DST task\" | \(field): \(value)", tasks: []) else {
                    return XCTFail("Must reject non-unique local time: \(zone), \(value)")
                }
            }
        }
        var chicago = m10Calendar
        chicago.timeZone = TimeZone(identifier: "America/Chicago")!
        let beforeOverlap = chicago.date(from: DateComponents(year: 2026, month: 10, day: 31, hour: 12))!
        guard case .response = OfflineTaskInterpreter(now: { beforeOverlap }, calendar: chicago).interpret(#"Add "call" | due: tomorrow at 1:30 AM"#, tasks: []) else {
            return XCTFail("Tomorrow must use the same overlap policy")
        }
        let (_, ordinary) = try m10Capture(#"Add "call" | due: 2026-11-01 at 2:30 AM"#, calendar: chicago)
        XCTAssertEqual(ordinary.dueDate, chicago.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 2, minute: 30)))
        var unsupported = Calendar(identifier: .buddhist)
        unsupported.timeZone = m10Calendar.timeZone
        guard case .response = OfflineTaskInterpreter(calendar: unsupported).interpret(#"Add "call" | due: 2026-10-20 at 2 PM"#, tasks: []) else { return XCTFail("Unsupported calendar must fail closed") }
        let (_, leap) = try m10Capture(#"Add "leap" | due: 2028-02-29 at 12 AM"#)
        XCTAssertEqual(leap.dueDate, m10Calendar.date(from: DateComponents(year: 2028, month: 2, day: 29)))
    }

    func testM10APreviewDisclosesAllCapturedFieldsAndNoReminder() throws {
        let project = try LifeTask(draft: TaskDraft(title: "Exact project"))
        let (proposal, draft) = try m10Capture(#"Add "report" | project: "Exact project" | organization: Later | priority: high | duration: 20 minutes | due: 2026-10-20 at 2 PM | start: tomorrow at 9 AM"#, tasks: [project])
        let preview = proposal.preview(for: proposal.operations[0])
        for expected in ["Create report", "Organization: Later", "Priority: High", "Duration: 20 minutes", "Deadline:", "Scheduled start:", "Project: Exact project", "Reminder: None", "2026-10-20T14:00:00Z", "2026-10-17T09:00:00Z"] {
            XCTAssertTrue(preview.contains(expected), expected)
        }
        XCTAssertFalse(preview.contains(project.id.uuidString))
        let (_, defaultDraft) = try m10Capture(#"Add "defaults""#)
        XCTAssertTrue(TaskOperation.create(draft: defaultDraft).preview.contains("Organization: Inbox"))
        XCTAssertTrue(TaskOperation.create(draft: defaultDraft).preview.contains("Reminder: None"))
        XCTAssertNil(draft.recurrence)
    }

    func testM10ACreationRequiresApprovalAndPreservesEveryResolvedField() throws {
        let (_, context, tasks, reminders, center) = try makePostM9ReminderServices()
        let project = try tasks.create(draft: TaskDraft(title: "Project"), at: m10Now)
        let originalReminder = try reminders.saveReminder(taskID: project.id, draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))))
        let repository = SwiftDataConversationRepository(context: context)
        let frozenNow = m10Now
        let conversation = ConversationService(taskService: tasks, repository: repository, interpreter: OfflineTaskInterpreter(now: { frozenNow }, calendar: m10Calendar), reminderService: reminders)
        let input = #"Add "report under desk" | organization: Now | priority: urgent | duration: 25 minutes | due: 2026-10-20 at 2 PM | start: tomorrow at 9 AM | project: "Project""#
        let proposal = try XCTUnwrap(conversation.submit(input, at: m10Now).last?.proposal)
        guard case let .create(draft) = proposal.operations[0] else { return XCTFail("Expected a single draft") }
        XCTAssertEqual(try tasks.allTasks(), [project])
        XCTAssertEqual(try reminders.reminders(), [originalReminder])
        let result = try conversation.approve(proposalID: proposal.id, at: m10Now.addingTimeInterval(60))
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .approved)
        let saved = try XCTUnwrap(tasks.allTasks().first { $0.id == draft.id })
        XCTAssertEqual(saved.draft, draft)
        XCTAssertEqual(try reminders.reminders(), [originalReminder])
        XCTAssertTrue(center.addedRequests.isEmpty)
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id))
        XCTAssertEqual(try tasks.allTasks().count, 2)
    }

    func testM10AProjectApprovalRejectsStaleDeletedClosedAndMissingSnapshots() throws {
        for scenario in ["renamed", "edited", "deleted", "closed", "missingSnapshot", "wrongSnapshot"] {
            let (_, tasks, conversation) = try makeConversationServices()
            let project = try tasks.create(draft: TaskDraft(title: "Project"), at: m10Now)
            let captured = try XCTUnwrap(conversation.submit(#"Add "child" | project: "Project""#).last?.proposal)
            switch scenario {
            case "renamed", "edited":
                var draft = project.draft
                if scenario == "renamed" { draft.title = "Renamed" } else { draft.notes = "Changed" }
                _ = try tasks.update(project, from: draft, at: project.modifiedAt.addingTimeInterval(1))
            case "deleted": try tasks.delete(project)
            case "closed": _ = try tasks.setStatus(.completed, for: project)
            default: break
            }
            // Persist malformed variants to verify missing/invalid preconditions
            // cannot downgrade to legacy unguarded linked creation.
            let repository = ControllableConversationRepository()
            var proposal = captured
            if scenario == "missingSnapshot" { proposal.creationParent = nil }
            if scenario == "wrongSnapshot" { proposal.creationParent = CreationParentPrecondition(task: try LifeTask(draft: TaskDraft(title: "Other"))) }
            try repository.save(ConversationMessage(role: .assistant, content: "Captured", proposal: proposal))
            let before = try tasks.allTasks()
            let restarted = ConversationService(taskService: tasks, repository: repository, interpreter: M10NoReparseInterpreter())
            let result = try restarted.approve(proposalID: proposal.id)
            XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .rejected, scenario)
            XCTAssertEqual(try tasks.allTasks(), before, scenario)
        }
    }

    func testM10ADuplicatesRemainProtectedAtApprovalAndCancellationDoesNotCreate() throws {
        let (_, tasks, conversation) = try makeConversationServices()
        let first = try XCTUnwrap(conversation.submit(#"Add "Call dentist" | organization: Now"#).last?.proposal)
        let second = try XCTUnwrap(conversation.submit(#"Add "call   DENTIST" | organization: Later | priority: urgent"#).last?.proposal)
        _ = try conversation.approve(proposalID: first.id)
        let before = try tasks.allTasks()
        let result = try conversation.approve(proposalID: second.id)
        XCTAssertEqual(try tasks.allTasks(), before)
        XCTAssertTrue(result.last?.content.contains("Skipped") == true)
        let cancelled = try XCTUnwrap(conversation.submit(#"Add "cancelled capture" | duration: 10 minutes"#).last?.proposal)
        _ = try conversation.cancel(proposalID: cancelled.id)
        XCTAssertThrowsError(try conversation.approve(proposalID: cancelled.id))
        XCTAssertEqual(try tasks.allTasks(), before)
    }

    func testM10AInvalidDraftAndApprovalFailuresNeverDuplicate() throws {
        let tasks = ControllableTaskRepository(tasks: [])
        let messages = ControllableConversationRepository()
        let service = TaskService(repository: tasks)
        let conversation = ConversationService(taskService: service, repository: messages)
        let invalid = ConversationProposal(sourceText: "Synthetic invalid draft", operations: [.create(draft: TaskDraft(title: "Invalid", estimatedDurationMinutes: 0))])
        try messages.save(ConversationMessage(role: .assistant, content: "Invalid", proposal: invalid))
        _ = try conversation.approve(proposalID: invalid.id)
        XCTAssertTrue(tasks.tasks.isEmpty)
        let proposal = try XCTUnwrap(conversation.submit(#"Add "recoverable" | organization: Now | duration: 10 minutes"#).last?.proposal)
        // Failure after the durable task write must leave an executing checkpoint.
        messages.failMessageSaveAt = messages.messageSaveCount + 2
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id))
        XCTAssertEqual(tasks.tasks.count, 1)
        XCTAssertEqual(tasks.tasks[0].organization, .now)
        messages.failMessageSaveAt = nil
        XCTAssertThrowsError(try conversation.approve(proposalID: proposal.id))
        XCTAssertEqual(tasks.tasks.count, 1)
    }

    func testM10AResolvedProposalSurvivesDiskRelaunchWithoutReparsing() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LifeWizardM10-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let proposalID: UUID
        let expectedDraft: TaskDraft
        let frozenNow = m10Now
        do {
            let container = try TaskModelContainer.make(storeURL: url)
            let context = ModelContext(container)
            let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
            _ = try tasks.create(draft: TaskDraft(title: "Project"), at: m10Now)
            let conversation = ConversationService(taskService: tasks, repository: SwiftDataConversationRepository(context: context), interpreter: OfflineTaskInterpreter(now: { frozenNow }, calendar: m10Calendar))
            let proposal = try XCTUnwrap(conversation.submit(#"Add "saved proposal" | project: "Project" | start: tomorrow at 9 AM | due: 2026-10-20 at 2 PM | organization: Later | priority: high | duration: 15 minutes"#, at: m10Now).last?.proposal)
            guard case let .create(draft) = proposal.operations[0] else { return XCTFail("Expected one create") }
            proposalID = proposal.id
            expectedDraft = draft
            XCTAssertEqual(try tasks.allTasks().count, 1)
        }
        do {
            let container = try TaskModelContainer.make(storeURL: url)
            let context = ModelContext(container)
            let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
            let repository = SwiftDataConversationRepository(context: context)
            let conversation = ConversationService(taskService: tasks, repository: repository, interpreter: M10NoReparseInterpreter())
            let restored = try XCTUnwrap(conversation.allMessages().compactMap(\.proposal).first { $0.id == proposalID })
            XCTAssertNotNil(restored.creationParent)
            XCTAssertEqual(restored.operations, [.create(draft: expectedDraft)])
            let result = try conversation.approve(proposalID: proposalID, at: m10Now.addingTimeInterval(20 * 86_400))
            XCTAssertEqual(result.first { $0.proposal?.id == proposalID }?.proposal?.status, .approved)
            XCTAssertEqual(try tasks.allTasks().first { $0.id == expectedDraft.id }?.draft, expectedDraft)
        }
        let container = try TaskModelContainer.make(storeURL: url)
        let context = ModelContext(container)
        let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
        let conversation = ConversationService(taskService: tasks, repository: SwiftDataConversationRepository(context: context), interpreter: M10NoReparseInterpreter())
        XCTAssertThrowsError(try conversation.approve(proposalID: proposalID))
        XCTAssertEqual(try tasks.allTasks().count, 2)
    }

    func testM10AHistoricalProposalDecodingDefaultsAndGuardCompatibility() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000901","sourceText":"Add legacy","createdAt":0,"status":"pending","operations":[{"create":{"draft":{"id":"00000000-0000-0000-0000-000000000902","title":"legacy"}}}]}"#
        let proposal = try JSONDecoder().decode(ConversationProposal.self, from: Data(json.utf8))
        XCTAssertNil(proposal.creationParent)
        guard case let .create(draft) = proposal.operations[0] else { return XCTFail("Historical create must decode") }
        XCTAssertEqual(draft.organization, .inbox)
        XCTAssertEqual(draft.priority, .normal)
        let (_, tasks, _) = try makeConversationServices()
        let repository = ControllableConversationRepository()
        try repository.save(ConversationMessage(role: .assistant, content: "Legacy", proposal: proposal))
        let conversation = ConversationService(taskService: tasks, repository: repository, interpreter: M10NoReparseInterpreter())
        _ = try conversation.approve(proposalID: proposal.id)
        XCTAssertEqual(try tasks.allTasks().map(\.title), ["legacy"])
        let project = try LifeTask(draft: TaskDraft(title: "Project"))
        let (guarded, _) = try m10Capture(#"Add "child" | project: "Project""#, tasks: [project])
        XCTAssertEqual(try JSONDecoder().decode(ConversationProposal.self, from: JSONEncoder().encode(guarded)), guarded)
    }

    func testM10ALegacyCommandPrecedenceAndCaptureRemainAvailable() throws {
        let interpreter = OfflineTaskInterpreter()
        for input in ["Add call dentist", "I need to clean the kitchen", "I have to take the trash out", "Put laundry on my list", "Don't forget to wash the truck"] {
            guard case let .proposal(proposal, _) = interpreter.interpret(input, tasks: []), case .create = proposal.operations.first else { return XCTFail("Legacy capture changed: \(input)") }
        }
        guard case .capacityUpdate = interpreter.interpret("I have 15 minutes", tasks: []) else { return XCTFail("Capacity precedence changed") }
        XCTAssertEqual(interpreter.interpret("Later", tasks: []), .pause)
        guard case let .proposal(reminder, _) = interpreter.interpret("Remind me tomorrow at 9 AM to call the office", tasks: []), case .createWithReminder = reminder.operations.first else { return XCTFail("Reminder precedence changed") }
        guard case .response = interpreter.interpret("I need to move the appointment to Friday", tasks: []) else { return XCTFail("Mutation must not become capture") }
        let project = try LifeTask(draft: TaskDraft(title: "Project"))
        guard case let .proposal(subtasks, _) = interpreter.interpret("Add call dentist under Project", tasks: [project]), case .createSubtasks = subtasks.operations.first else { return XCTFail("Legacy project subtask command changed") }
    }

    private func makePostM9ReminderServices() throws -> (ModelContainer, ModelContext, TaskService, ReminderService, MockNotificationCenter) {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        // Match the established fixtures with an explicitly constructed context.
        // Share it so tests observe intent edits through the same identity map.
        let context = ModelContext(container)
        let repository = SwiftDataTaskRepository(context: context)
        let center = MockNotificationCenter()
        let reminders = ReminderService(repository: SwiftDataReminderRepository(context: context), taskRepository: repository, notificationCenter: center)
        return (container, context, TaskService(repository: repository), reminders, center)
    }

    private func makeService() throws -> (ModelContainer, TaskService) {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let service = TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(container))
        )
        return (container, service)
    }

    private func createTaskInDiskStore(at storeURL: URL) throws -> LifeTask {
        let container = try TaskModelContainer.make(storeURL: storeURL)
        let service = TaskService(
            repository: SwiftDataTaskRepository(context: ModelContext(container))
        )
        return try service.create(draft: TaskDraft(title: "Persist across containers"))
    }

    private func createTaskAndReminderInDiskStore(at storeURL: URL) throws -> LifeTask {
        let container = try TaskModelContainer.make(storeURL: storeURL)
        let taskRepository = SwiftDataTaskRepository(context: ModelContext(container))
        let task = try TaskService(repository: taskRepository).create(
            draft: TaskDraft(
                title: "Pre-M4 compatible sample",
                scheduledStart: Date(timeIntervalSinceReferenceDate: 1_000),
                recurrence: TaskRecurrence(frequency: .weekly, interval: 2)
            )
        )
        try SwiftDataReminderRepository(context: ModelContext(container)).save(
            LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 9, minute: 0)))
        )
        return task
    }

    private func makeReminderServices() throws -> (ModelContainer, TaskService, ReminderService, MockNotificationCenter) {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let taskService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let center = MockNotificationCenter()
        let reminderService = ReminderService(
            repository: SwiftDataReminderRepository(context: ModelContext(container)),
            taskRepository: SwiftDataTaskRepository(context: ModelContext(container)),
            notificationCenter: center
        )
        return (container, taskService, reminderService, center)
    }

    private func makeConversationServices() throws -> (ModelContainer, TaskService, ConversationService) {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let taskService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let conversation = ConversationService(
            taskService: taskService,
            repository: SwiftDataConversationRepository(context: ModelContext(container))
        )
        return (container, taskService, conversation)
    }

    private func createPendingConversation(at storeURL: URL) throws -> UUID {
        let container = try TaskModelContainer.make(storeURL: storeURL)
        let taskService = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let conversation = ConversationService(
            taskService: taskService,
            repository: SwiftDataConversationRepository(context: ModelContext(container))
        )
        return try XCTUnwrap(conversation.submit("Add review outline.").last?.proposal?.id)
    }
}

private struct M10NoReparseInterpreter: TaskRequestInterpreting {
    func interpret(_ input: String, tasks: [LifeTask]) -> ConversationInterpretation {
        XCTFail("Approval must use stored values without reparsing user text")
        return .response("Unexpected interpretation")
    }
}

private enum MockNotificationCenterError: Error {
    case unavailable
}

private enum TestStorageError: Error {
    case unavailable
}

final class SessionNotificationCounter {
    var count = 0
}

@MainActor
final class ControllableConversationRepository: ConversationRepository {
    var messages: [ConversationMessage] = []
    var session = CapacityContext()
    var failSessionSaves = false
    var failMessageSaveAt: Int?
    var failPairedSaves = false
    var failDeletes = false
    var failMessageFetch = false
    private(set) var pairedSaveCount = 0
    private(set) var sessionSaveCount = 0
    private var messageSaveAttempts = 0
    var messageSaveCount: Int { messageSaveAttempts }

    func fetchMessages() throws -> [ConversationMessage] {
        if failMessageFetch { throw TestStorageError.unavailable }
        return messages
    }

    func save(_ message: ConversationMessage) throws {
        messageSaveAttempts += 1
        if failMessageSaveAt == messageSaveAttempts { throw TestStorageError.unavailable }
        if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index] = message }
        else { messages.append(message) }
    }

    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        if failPairedSaves { throw TestStorageError.unavailable }
        let originalMessages = messages
        let originalSession = self.session
        do {
            try save(message)
            try saveSession(session)
            pairedSaveCount += 1
        } catch {
            messages = originalMessages
            self.session = originalSession
            throw error
        }
    }

    func deleteAll() throws {
        if failDeletes { throw TestStorageError.unavailable }
        messages = []
    }

    func deleteAll(session: CapacityContext) throws {
        if failDeletes || failPairedSaves { throw TestStorageError.unavailable }
        let originalMessages = messages
        let originalSession = self.session
        do {
            messages = []
            try saveSession(session)
        } catch {
            messages = originalMessages
            self.session = originalSession
            throw error
        }
    }

    func fetchSession() throws -> CapacityContext { session }

    func saveSession(_ context: CapacityContext) throws {
        if failSessionSaves { throw TestStorageError.unavailable }
        session = context
        sessionSaveCount += 1
    }
}

@MainActor
final class MockNotificationCenter: LocalNotificationCenterClient {
    var authorization: NotificationAuthorization = .authorized
    var pendingIdentifiers: Set<String> = []
    var addedRequests: [PlannedNotificationRequest] = []
    var addError: Error?
    var failOnAddAttempt: Int?
    var addAttemptCount = 0
    var requestsByIdentifier: [String: PlannedNotificationRequest] = [:]
    var onAdd: (() -> Void)?
    var yieldAfterAdd = false
    var ignoreAddIdentifiers: Set<String> = []
    var omitPendingRequestSnapshots = false
    var ignoredRemovalIdentifiers: Set<String> = []
    var suspendNextAdd = false
    var failSuspendedAddAfterResume = false
    var suspendNextAuthorization = false
    private var didSuspendAuthorization = false
    private var suspendedAuthorization: CheckedContinuation<Void, Never>?
    private var authorizationStarted: CheckedContinuation<Void, Never>?
    private var didSuspendAdd = false
    private var suspendedAdd: CheckedContinuation<Void, Never>?
    private var addStarted: CheckedContinuation<Void, Never>?

    func authorizationStatus() async -> NotificationAuthorization { authorization }

    func requestAuthorization() async throws -> NotificationAuthorization {
        if suspendNextAuthorization {
            suspendNextAuthorization = false
            didSuspendAuthorization = true
            authorizationStarted?.resume()
            authorizationStarted = nil
            await withCheckedContinuation { suspendedAuthorization = $0 }
        }
        authorization = .authorized
        return authorization
    }

    func waitForSuspendedAuthorization() async {
        if didSuspendAuthorization { return }
        await withCheckedContinuation { authorizationStarted = $0 }
    }

    func resumeSuspendedAuthorization() {
        suspendedAuthorization?.resume()
        suspendedAuthorization = nil
    }

    func pendingRequestIdentifiers() async -> Set<String> { pendingIdentifiers }

    func pendingRequests() async -> [PlannedNotificationRequest] {
        omitPendingRequestSnapshots ? [] : Array(requestsByIdentifier.values)
    }

    func add(_ request: PlannedNotificationRequest) async throws {
        addAttemptCount += 1
        if suspendNextAdd {
            suspendNextAdd = false
            didSuspendAdd = true
            addStarted?.resume()
            addStarted = nil
            await withCheckedContinuation { suspendedAdd = $0 }
            if failSuspendedAddAfterResume {
                failSuspendedAddAfterResume = false
                throw MockNotificationCenterError.unavailable
            }
        }
        if failOnAddAttempt == addAttemptCount { throw MockNotificationCenterError.unavailable }
        if let addError { throw addError }
        addedRequests.append(request)
        if !ignoreAddIdentifiers.contains(request.identifier) {
            requestsByIdentifier[request.identifier] = request
            pendingIdentifiers.insert(request.identifier)
        }
        onAdd?()
        if yieldAfterAdd { await Task.yield() }
    }

    func waitForSuspendedAdd() async {
        if didSuspendAdd { return }
        await withCheckedContinuation { addStarted = $0 }
    }

    func resumeSuspendedAdd() {
        suspendedAdd?.resume()
        suspendedAdd = nil
    }

    func removePendingRequests(withIdentifiers identifiers: [String]) {
        let removable = identifiers.filter { !ignoredRemovalIdentifiers.contains($0) }
        pendingIdentifiers.subtract(removable)
        for identifier in removable { requestsByIdentifier.removeValue(forKey: identifier) }
    }
}

@MainActor
final class ControllableTaskRepository: TaskRepository {
    var tasks: [LifeTask]
    var fetchError: Error?
    var saveError: Error?
    var failBatchAfterStaging = false
    var series: [UUID: RecurrenceSeriesState] = [:]
    var fetchCount = 0
    var failFetchOnCall: Int?
    var failReadsAfterNextCommit = false
    private(set) var committedBatches = 0
    private(set) var postCommitReadFailures = 0

    init(tasks: [LifeTask]) {
        self.tasks = tasks
    }

    func fetchTasks() throws -> [LifeTask] {
        fetchCount += 1
        if failFetchOnCall == fetchCount { throw TestStorageError.unavailable }
        if let fetchError {
            if committedBatches > 0 { postCommitReadFailures += 1 }
            throw fetchError
        }
        return tasks
    }

    func fetchTask(id: UUID) throws -> LifeTask {
        if let fetchError { throw fetchError }
        guard let task = tasks.first(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        return task
    }

    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? {
        if let fetchError { throw fetchError }
        return series[id]
    }

    func save(_ task: LifeTask) throws {
        if let saveError { throw saveError }
        if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index] = task }
        else { tasks.append(task) }
    }

    func save(_ tasks: [LifeTask]) throws {
        try saveBatch(tasks, recurrenceSeries: [])
    }

    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }

    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        if let saveError { throw saveError }
        var replacement = self.tasks
        for task in tasks {
            if let index = replacement.firstIndex(where: { $0.id == task.id }) { replacement[index] = task }
            else { replacement.append(task) }
        }
        var replacementSeries = series
        for seriesState in recurrenceSeries {
            replacementSeries[seriesState.id] = seriesState
        }
        // This deliberately fails after every record has been staged in local
        // transaction state, before the simulated commit updates storage.
        if failBatchAfterStaging { throw TestStorageError.unavailable }
        self.tasks = replacement
        series = replacementSeries
        committedBatches += 1
        if failReadsAfterNextCommit {
            failReadsAfterNextCommit = false
            fetchError = TestStorageError.unavailable
        }
    }

    func delete(id: UUID) throws {
        tasks.removeAll { $0.id == id }
    }
}

@MainActor
private final class ControllableReminderRepository: ReminderRepository {
    var reminders: [LocalReminder]
    var settings: DailyReviewSettings
    var failSaves: Bool
    var fetchError: Error?

    init(
        reminders: [LocalReminder] = [],
        settings: DailyReviewSettings = DailyReviewSettings(),
        failSaves: Bool = false
    ) {
        self.reminders = reminders
        self.settings = settings
        self.failSaves = failSaves
    }

    func fetchReminders() throws -> [LocalReminder] {
        if let fetchError { throw fetchError }
        return reminders
    }

    func save(_ reminder: LocalReminder) throws {
        if failSaves { throw TestStorageError.unavailable }
        if let index = reminders.firstIndex(where: { $0.id == reminder.id }) { reminders[index] = reminder }
        else { reminders.append(reminder) }
    }

    func delete(id: UUID) throws {
        if failSaves { throw TestStorageError.unavailable }
        reminders.removeAll { $0.id == id }
    }

    func delete(taskID: UUID) throws {
        if failSaves { throw TestStorageError.unavailable }
        reminders.removeAll { $0.taskID == taskID }
    }

    func fetchSettings() throws -> DailyReviewSettings { settings }

    func saveSettings(_ settings: DailyReviewSettings) throws {
        if failSaves { throw TestStorageError.unavailable }
        self.settings = settings
    }
}
