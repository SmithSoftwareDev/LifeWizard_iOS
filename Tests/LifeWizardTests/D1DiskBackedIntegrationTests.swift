import XCTest
import SwiftData
@testable import LifeWizard

@MainActor
final class D1DiskBackedIntegrationTests: XCTestCase {
    func testRoutineConversationCaptureCompletionAndHistoricalPendingProposalSurviveDiskReopen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardRoutineConversation-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSinceReferenceDate: 75_000_000)
        let taskID: UUID
        let captureID: UUID
        let pendingMessage: ConversationMessage
        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
            let conversation = SwiftDataConversationRepository(context: context)
            let legacy = ConversationService(taskService: tasks, repository: conversation)
            pendingMessage = try XCTUnwrap(legacy.submit("Add historical pending task", at: now).last)
            let routine = ConversationService(taskService: tasks, repository: conversation, submissionPolicy: .routineOnSubmission)
            let result = try XCTUnwrap(routine.submit("Remind me to buy milk", at: now.addingTimeInterval(1)).last)
            captureID = try XCTUnwrap(result.proposal?.id)
            XCTAssertEqual(result.proposal?.status, .approved)
            let saved = try XCTUnwrap(tasks.allTasks().first)
            taskID = saved.id
            XCTAssertEqual(saved.title, "buy milk")
            XCTAssertEqual(try tasks.allTasks().count, 1)
            try conversation.saveSession(CapacityContext(availableMinutes: 15, focusedTaskID: taskID))
        }
        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
            let conversation = SwiftDataConversationRepository(context: context)
            let routine = ConversationService(taskService: tasks, repository: conversation, submissionPolicy: .routineOnSubmission)
            XCTAssertEqual(try tasks.allTasks().first?.id, taskID)
            XCTAssertEqual(try tasks.allTasks().first?.status, .pending)
            XCTAssertEqual(try conversation.fetchSession().availableMinutes, 15)
            XCTAssertEqual(try conversation.fetchMessages().first { $0.id == pendingMessage.id }, pendingMessage)
            let result = try routine.submit("did buy milk already", at: now.addingTimeInterval(2))
            XCTAssertEqual(result.last?.proposal?.status, .approved)
        }
        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
            let conversation = SwiftDataConversationRepository(context: context)
            let routine = ConversationService(taskService: tasks, repository: conversation, submissionPolicy: .routineOnSubmission)
            XCTAssertEqual(try tasks.allTasks().count, 1)
            XCTAssertEqual(try tasks.allTasks().first?.id, taskID)
            XCTAssertEqual(try tasks.allTasks().first?.status, .completed)
            XCTAssertNil(try conversation.fetchSession().focusedTaskID)
            XCTAssertEqual(try conversation.fetchSession().availableMinutes, 15)
            XCTAssertEqual(try routine.allMessages().first { $0.id == pendingMessage.id }, pendingMessage)
            XCTAssertThrowsError(try routine.approve(proposalID: captureID))
            XCTAssertEqual(try tasks.allTasks().count, 1)
            XCTAssertTrue(try SwiftDataReminderRepository(context: context).fetchReminders().isEmpty)
        }
    }

    func testOneActionLoopPersistsContextCompletionFocusAndLeavesSkipLocalAcrossDiskReopen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardD1Disk-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let now = Date(timeIntervalSinceReferenceDate: 75_000_000)
        let eligibleID = UUID(uuidString: "00000000-0000-0000-0000-000000000401")!
        let incompatibleID = UUID(uuidString: "00000000-0000-0000-0000-000000000402")!
        let persistedContext = CapacityContext(
            physicalEnergy: .low,
            mentalCapacity: .low,
            availableMinutes: 15,
            focusedTaskID: eligibleID
        )
        let incompatibleBefore: LifeTask

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
            let conversation = SwiftDataConversationRepository(context: context)
            _ = try tasks.create(
                draft: TaskDraft(
                    id: eligibleID,
                    title: "Persisted focused task",
                    estimatedDurationMinutes: 10,
                    physicalEffort: .low,
                    mentalEffort: .low
                ),
                at: now
            )
            incompatibleBefore = try tasks.create(
                draft: TaskDraft(
                    id: incompatibleID,
                    title: "Persisted incompatible task",
                    estimatedDurationMinutes: 30,
                    physicalEffort: .high,
                    mentalEffort: .high
                ),
                at: now
            )
            try conversation.saveSession(persistedContext)
        }

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let loop = OneActionLoop(
                taskService: TaskService(repository: SwiftDataTaskRepository(context: context)),
                conversationRepository: SwiftDataConversationRepository(context: context)
            )
            let displayed = try recommended(loop.reload(at: now))
            XCTAssertEqual(displayed.id, eligibleID)

            XCTAssertEqual(try loop.skip(displayed: displayed, at: now).recommendation, .skippedExhausted)
        }

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let taskRepository = SwiftDataTaskRepository(context: context)
            let conversation = SwiftDataConversationRepository(context: context)
            let loop = OneActionLoop(
                taskService: TaskService(repository: taskRepository),
                conversationRepository: conversation
            )
            let displayed = try recommended(loop.reload(at: now))
            XCTAssertEqual(displayed.id, eligibleID, "Skip state must not survive OneActionLoop or container recreation.")

            guard case .reloaded = try loop.complete(displayed: displayed, at: now.addingTimeInterval(60)) else {
                return XCTFail("A persisted completion with a writable focused session must reload Today.")
            }
        }

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let context = ModelContext(container)
            let taskRepository = SwiftDataTaskRepository(context: context)
            let conversation = SwiftDataConversationRepository(context: context)
            let finalTasks = try taskRepository.fetchTasks()
            let completed = try XCTUnwrap(finalTasks.first(where: { $0.id == eligibleID }))
            let unchanged = try XCTUnwrap(finalTasks.first(where: { $0.id == incompatibleID }))

            XCTAssertEqual(finalTasks.count, 2)
            XCTAssertEqual(finalTasks.filter { $0.id == eligibleID }.count, 1)
            XCTAssertEqual(completed.status, .completed)
            XCTAssertEqual(unchanged, incompatibleBefore)
            XCTAssertTrue(finalTasks.allSatisfy { $0.recurrence == nil })
            XCTAssertTrue(try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()).isEmpty)

            var expectedContext = persistedContext
            expectedContext.focusedTaskID = nil
            XCTAssertEqual(try conversation.fetchSession(), expectedContext)

            let loop = OneActionLoop(
                taskService: TaskService(repository: taskRepository),
                conversationRepository: conversation
            )
            if case let .task(task, _) = try loop.reload(at: now.addingTimeInterval(60)).recommendation {
                XCTAssertNotEqual(task.id, eligibleID)
            }
        }
    }

    func testOneActionLoopRecurringCompletionPersistsOneSuccessorAcrossDiskReopen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LifeWizardD1RecurringDisk-\(UUID().uuidString)", isDirectory: true)
        let storeURL = directory.appendingPathComponent("tasks.store")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.date(from: DateComponents(year: 2027, month: 5, day: 10, hour: 9))!
        let completedAt = start.addingTimeInterval(60)
        let nextStart = calendar.date(byAdding: .day, value: 1, to: start)!
        let sourceID = UUID(uuidString: "00000000-0000-0000-0000-000000000403")!
        let unrelatedID = UUID(uuidString: "00000000-0000-0000-0000-000000000404")!
        let context = CapacityContext(
            physicalEnergy: .low,
            mentalCapacity: .low,
            availableMinutes: 15,
            focusedTaskID: sourceID
        )
        let unrelatedBefore: LifeTask
        let staleDisplayed: LifeTask

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let modelContext = ModelContext(container)
            let tasks = TaskService(
                repository: SwiftDataTaskRepository(context: modelContext),
                recurrenceEngine: RecurrenceEngine(calendar: calendar)
            )
            let conversation = SwiftDataConversationRepository(context: modelContext)
            _ = try tasks.create(
                draft: TaskDraft(
                    id: sourceID,
                    title: "Persisted recurring task",
                    dueDate: start.addingTimeInterval(2 * 60 * 60),
                    scheduledStart: start,
                    recurrence: TaskRecurrence(frequency: .daily, interval: 1),
                    estimatedDurationMinutes: 10,
                    physicalEffort: .low,
                    mentalEffort: .low
                ),
                at: start
            )
            unrelatedBefore = try tasks.create(
                draft: TaskDraft(
                    id: unrelatedID,
                    title: "Persisted unrelated task",
                    estimatedDurationMinutes: 30,
                    physicalEffort: .high,
                    mentalEffort: .high
                ),
                at: start
            )
            try conversation.saveSession(context)
        }

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let modelContext = ModelContext(container)
            let taskRepository = SwiftDataTaskRepository(context: modelContext)
            let loop = OneActionLoop(
                taskService: TaskService(
                    repository: taskRepository,
                    recurrenceEngine: RecurrenceEngine(calendar: calendar)
                ),
                conversationRepository: SwiftDataConversationRepository(context: modelContext)
            )
            staleDisplayed = try recommended(loop.reload(at: start))
            XCTAssertEqual(staleDisplayed.id, sourceID)
            guard case .reloaded = try loop.complete(displayed: staleDisplayed, at: completedAt) else {
                return XCTFail("A recurring completion with a persisted focused session must reload Today.")
            }

            let afterCompletion = try taskRepository.fetchTasks()
            let source = try XCTUnwrap(afterCompletion.first(where: { $0.id == sourceID }))
            let successors = afterCompletion.filter { $0.recurrenceSeriesID == source.recurrenceSeriesID && $0.id != sourceID }
            XCTAssertEqual(successors.count, 1)
            XCTAssertEqual(source.status, .completed)
            XCTAssertEqual(source.hasAdvancedRecurrence, true)
            XCTAssertEqual(successors[0].status, .pending)
            XCTAssertEqual(successors[0].scheduledStart, nextStart)
            XCTAssertEqual(successors[0].dueDate, calendar.date(byAdding: .day, value: 1, to: start.addingTimeInterval(2 * 60 * 60)))
            XCTAssertEqual(successors[0].hasAdvancedRecurrence, false)
            let seriesID = try XCTUnwrap(source.recurrenceSeriesID)
            XCTAssertEqual(successors[0].recurrenceSeriesID, seriesID)
            XCTAssertEqual(try taskRepository.fetchRecurrenceSeries(id: seriesID)?.isActive, true)
        }

        do {
            let container = try TaskModelContainer.make(storeURL: storeURL)
            let modelContext = ModelContext(container)
            let taskRepository = SwiftDataTaskRepository(context: modelContext)
            let conversation = SwiftDataConversationRepository(context: modelContext)
            let loop = OneActionLoop(
                taskService: TaskService(
                    repository: taskRepository,
                    recurrenceEngine: RecurrenceEngine(calendar: calendar)
                ),
                conversationRepository: conversation
            )
            let reloaded = try taskRepository.fetchTasks()
            let source = try XCTUnwrap(reloaded.first(where: { $0.id == sourceID }))
            let successors = reloaded.filter { $0.recurrenceSeriesID == source.recurrenceSeriesID && $0.id != sourceID }
            let seriesID = try XCTUnwrap(source.recurrenceSeriesID)

            XCTAssertEqual(reloaded.count, 3)
            XCTAssertEqual(source.status, .completed)
            XCTAssertEqual(source.hasAdvancedRecurrence, true)
            XCTAssertEqual(successors.count, 1)
            XCTAssertEqual(successors[0].scheduledStart, nextStart)
            XCTAssertEqual(try taskRepository.fetchRecurrenceSeries(id: seriesID)?.isActive, true)
            XCTAssertEqual(try XCTUnwrap(reloaded.first(where: { $0.id == unrelatedID })), unrelatedBefore)
            XCTAssertNil(try conversation.fetchSession().focusedTaskID)

            XCTAssertThrowsError(try loop.complete(displayed: staleDisplayed, at: completedAt.addingTimeInterval(60))) { error in
                XCTAssertEqual(error as? OneActionLoopError, .staleRecommendation)
            }
            let afterStaleAttempt = try taskRepository.fetchTasks()
            XCTAssertEqual(afterStaleAttempt.count, 3)
            XCTAssertEqual(afterStaleAttempt.filter { $0.recurrenceSeriesID == seriesID && $0.id != sourceID }.count, 1)
        }
    }

    private func recommended(_ snapshot: OneActionLoopSnapshot) throws -> LifeTask {
        guard case let .task(task, _) = snapshot.recommendation else {
            XCTFail("Expected one persisted eligible task, got \(snapshot.recommendation)")
            throw TaskRepositoryError.invalidStoredData
        }
        return task
    }
}
