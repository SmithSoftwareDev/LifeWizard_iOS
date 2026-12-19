import Foundation
import XCTest
@testable import LifeWizard

/// Regression coverage for the real Foundation-only services. The repositories
/// model transactional commits and injected storage failures without replacing
/// any production business rules.
@MainActor
final class PortableServiceRegressionTests: XCTestCase {
    private let startedAt = Date(timeIntervalSinceReferenceDate: 50_000_000)

    func testSameTimestampChangedSnapshotCannotOverwriteRenamedTask() throws {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let original = try LifeTask(draft: TaskDraft(title: "Original"), createdAt: date)
        let repository = PortableTaskRepository(tasks: [original])
        let service = TaskService(repository: repository)
        var rename = original.draft
        rename.title = "Renamed"
        let saved = try service.update(original, from: rename, at: date)
        XCTAssertEqual(saved.modifiedAt, original.modifiedAt)
        var staleDraft = original.draft
        staleDraft.title = "Wrong overwrite"
        XCTAssertThrowsError(try service.update(original, from: staleDraft, at: date.addingTimeInterval(1))) {
            XCTAssertEqual($0 as? TaskRepositoryError, .staleTask)
        }
        XCTAssertEqual(repository.tasks, [saved])
    }

    func testSameTimestampChangedSnapshotCannotDeleteOrCompleteTask() throws {
        for operation in 0...1 {
            let date = Date(timeIntervalSinceReferenceDate: 100)
            let original = try LifeTask(draft: TaskDraft(title: "Original"), createdAt: date)
            let repository = PortableTaskRepository(tasks: [original])
            let service = TaskService(repository: repository)
            let saved = try service.setOrganization(.later, for: original, at: date)
            XCTAssertEqual(saved.modifiedAt, original.modifiedAt)
            XCTAssertThrowsError(try {
                if operation == 0 { try service.delete(original) }
                else { _ = try service.setStatus(.completed, for: original, at: date.addingTimeInterval(1)) }
            }()) { XCTAssertEqual($0 as? TaskRepositoryError, .staleTask) }
            XCTAssertEqual(repository.tasks, [saved])
        }
    }

    func testRoutineNextActionPhrasesUseSavedContextAndSharedRankingWithoutMutation() throws {
        let tasks = PortableTaskRepository(tasks: [
            try LifeTask(draft: TaskDraft(title: "Short eligible", estimatedDurationMinutes: 10, mentalEffort: .low), createdAt: startedAt),
            try LifeTask(draft: TaskDraft(title: "Too demanding", priority: .urgent, estimatedDurationMinutes: 30, mentalEffort: .high), createdAt: startedAt),
            try LifeTask(draft: TaskDraft(title: "Parked urgent", priority: .urgent, organization: .later, estimatedDurationMinutes: 5, mentalEffort: .low), createdAt: startedAt),
        ])
        let before = tasks.tasks
        let conversations = PortableConversationRepository()
        conversations.session = CapacityContext(mentalCapacity: .low, availableMinutes: 15)
        let service = routineService(tasks, conversations)
        guard case let .task(selected, expected) = NextActionSelector().select(from: before, using: conversations.session, now: startedAt) else {
            return XCTFail("Expected one genuine eligible task")
        }
        XCTAssertEqual(selected.title, "Short eligible")
        for phrase in ["What can I do now?", "What can I do right now?", "What should I do?", "What should I work on?", "What should I do next?", "What’s next?", "Give me something to do.", "  WHAT can I do   now?! ", "What should I work on next?", "What is next?"] {
            let response = try XCTUnwrap(service.submit(phrase, at: startedAt).last)
            XCTAssertEqual(response.content, expected, phrase)
            XCTAssertNil(response.proposal)
        }
        guard case .taskSearch(.available) = OfflineTaskInterpreter().interpret("What can I do?", tasks: before),
              case .todayQuery(.quick(minutes: 15)) = OfflineTaskInterpreter().interpret("What can I do in 15 minutes?", tasks: before) else {
            return XCTFail("Availability lists and quick requests must retain distinct routes")
        }
        XCTAssertEqual(tasks.tasks, before)
        XCTAssertNil(conversations.session.focusedTaskID)
        conversations.session.isPaused = true
        XCTAssertTrue(try XCTUnwrap(service.submit("What can I do now?", at: startedAt).last).content.contains("paused"))
    }

    func testNaturalCompletionPhrasesKeepExactTaskIdentity() throws {
        let target = try task(id: "00000000-0000-0000-0000-000000000081", title: "iPhone test")
        let other = try task(id: "00000000-0000-0000-0000-000000000082", title: "iPhone")
        let tasks = PortableTaskRepository(tasks: [target, other])
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)

        let result = try service.submit("Done with iPhone test", at: startedAt)
        XCTAssertEqual(result.last?.proposal?.status, .approved)
        XCTAssertEqual(tasks.tasks.first { $0.id == target.id }?.status, .completed)
        XCTAssertEqual(tasks.tasks.first { $0.id == other.id }?.status, .pending)

        let interpreter = OfflineTaskInterpreter()
        XCTAssertEqual(interpreter.interpret("Completed", tasks: tasks.tasks), .finishFocusedTaskRequest)
    }

    func testTaskThreadNavigationOnlyOpensOneResolvedTaskWithoutMutation() throws {
        let first = try task(id: "00000000-0000-0000-0000-000000000083", title: "Fix running toilet")
        let second = try task(id: "00000000-0000-0000-0000-000000000084", title: "Call plumber")
        let tasks = PortableTaskRepository(tasks: [first, second])
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)
        XCTAssertEqual(try service.submitTaskThreadNavigation("Open the conversation about Fix running toilet", at: startedAt), .opened(first))
        XCTAssertEqual(tasks.tasks, [first, second])
        XCTAssertEqual(conversations.messages.count, 2)
        XCTAssertEqual(try service.submitTaskThreadNavigation("Open the conversation about missing", at: startedAt.addingTimeInterval(1)), .handledWithoutTarget)
        XCTAssertEqual(tasks.tasks, [first, second])
        XCTAssertEqual(try service.submitTaskThreadNavigation("Help with toilet", at: startedAt.addingTimeInterval(2)), .notRequested)
        XCTAssertEqual(tasks.tasks, [first, second])
    }

    func testRoutineCaptureSavesExactlyOnceWithoutPendingApprovalOrInventedReminder() throws {
        for (input, title) in [("Remind me to buy milk", "buy milk"), ("Add buy eggs", "buy eggs"), ("I need to clean the kitchen", "clean the kitchen"), ("Create a task to call the dentist", "call the dentist"), ("Buy stamps", "Buy stamps"), ("Add turn on the lights", "turn on the lights"), ("I need to check in with the office", "check in with the office")] {
            let tasks = PortableTaskRepository(tasks: [])
            let conversations = PortableConversationRepository()
            let taskService = TaskService(repository: tasks)
            var writes = 0
            taskService.setMutationHandler { writes += 1 }
            let service = ConversationService(taskService: taskService, repository: conversations, submissionPolicy: .routineOnSubmission)
            let response = try XCTUnwrap(service.submit(input, at: startedAt).last)
            let saved = try XCTUnwrap(tasks.tasks.first)
            XCTAssertEqual(response.content, "Added: \(title)")
            XCTAssertEqual(response.proposal?.status, .approved)
            XCTAssertEqual(tasks.tasks.count, 1)
            XCTAssertEqual(saved.title, title)
            XCTAssertNil(saved.dueDate)
            XCTAssertNil(saved.scheduledStart)
            XCTAssertEqual(writes, 1)
            let restarted = routineService(tasks, conversations)
            XCTAssertEqual(try restarted.allMessages(), conversations.messages)
            XCTAssertThrowsError(try restarted.approve(proposalID: XCTUnwrap(response.proposal?.id)))
            _ = try restarted.submit(input, at: startedAt.addingTimeInterval(1))
            XCTAssertEqual(tasks.tasks, [saved])
            XCTAssertEqual(writes, 1)
            XCTAssertFalse(conversations.messages.contains { $0.proposal?.status == .pending })
        }
    }

    func testRoutineEditsCompletionReopeningAndRecommendationRefreshUseAuthoritativeTask() throws {
        let target = try task(id: "00000000-0000-0000-0000-000000000071", title: "Buy milk")
        let other = try task(id: "00000000-0000-0000-0000-000000000072", title: "Other action")
        let tasks = PortableTaskRepository(tasks: [target, other])
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)
        for (index, input) in ["Rename Buy milk to Buy oat milk", "Make Buy oat milk high", "Put Buy oat milk in Now", "did Buy oat milk"].enumerated() {
            let response = try XCTUnwrap(service.submit(input, at: startedAt.addingTimeInterval(Double(index + 1))).last)
            XCTAssertEqual(response.proposal?.status, .approved, input)
        }
        let completed = try XCTUnwrap(tasks.tasks.first { $0.id == target.id })
        XCTAssertEqual(completed.title, "Buy oat milk")
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.priority, .high)
        XCTAssertEqual(completed.organization, .now)
        let response = try XCTUnwrap(service.submit("What can I do now?", at: startedAt.addingTimeInterval(5)).last)
        XCTAssertTrue(response.content.contains(other.title))
        XCTAssertFalse(response.content.contains(completed.title))
        _ = try service.submit("Reopen Buy oat milk", at: startedAt.addingTimeInterval(6))
        XCTAssertEqual(tasks.tasks.first { $0.id == target.id }?.status, .pending)
        XCTAssertEqual(tasks.tasks.first { $0.id == other.id }, other)
    }

    func testRoutineDuplicateTitlesClarifyBeforeOneVersionBoundSelection() throws {
        let first = try task(id: "00000000-0000-0000-0000-000000000073", title: "Buy milk")
        let second = try task(id: "00000000-0000-0000-0000-000000000074", title: "Buy milk")
        let tasks = PortableTaskRepository(tasks: [first, second])
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)
        _ = try service.submit("did Buy milk", at: startedAt)
        let choice = try XCTUnwrap(conversations.session.activeClarification)
        XCTAssertEqual(tasks.tasks, [first, second])
        let result = try service.selectClarification(clarificationID: choice.id, candidateID: second.id, at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(result.last?.proposal?.status, .approved)
        XCTAssertNil(conversations.session.activeClarification)
        XCTAssertEqual(tasks.tasks.first { $0.id == second.id }?.status, .completed)
        XCTAssertEqual(tasks.tasks.first { $0.id == first.id }, first)
        _ = try service.selectClarification(clarificationID: choice.id, candidateID: second.id, at: startedAt.addingTimeInterval(2))
        XCTAssertEqual(tasks.tasks.count, 2)
    }

    func testRoutineClarificationRejectsModifiedOrDeletedChoiceAndRollsBackFailedCheckpoint() throws {
        for change in ["modified", "deleted", "pairedFailure"] {
            let first = try task(id: "00000000-0000-0000-0000-000000000075", title: "Laundry")
            let second = try task(id: "00000000-0000-0000-0000-000000000076", title: "Laundry")
            let tasks = PortableTaskRepository(tasks: [first, second])
            let conversations = PortableConversationRepository()
            let service = routineService(tasks, conversations)
            _ = try service.submit("did Laundry", at: startedAt)
            let choice = try XCTUnwrap(conversations.session.activeClarification)
            if change == "modified" {
                var draft = first.draft
                draft.title = "Renamed laundry"
                _ = try TaskService(repository: tasks).update(first, from: draft, at: startedAt.addingTimeInterval(1))
            } else if change == "deleted" {
                tasks.tasks.removeAll { $0.id == first.id }
            } else {
                conversations.failSessionSaves = true
            }
            let beforeTasks = tasks.tasks
            let beforeMessages = conversations.messages
            if change == "pairedFailure" {
                XCTAssertThrowsError(try service.selectClarification(clarificationID: choice.id, candidateID: first.id, at: startedAt.addingTimeInterval(2)))
                XCTAssertEqual(conversations.session.activeClarification, choice)
                XCTAssertEqual(conversations.messages, beforeMessages)
            } else {
                _ = try service.selectClarification(clarificationID: choice.id, candidateID: first.id, at: startedAt.addingTimeInterval(2))
                XCTAssertNil(conversations.session.activeClarification)
            }
            XCTAssertEqual(tasks.tasks, beforeTasks)
        }
    }

    func testRoutineCheckpointFailureMakesNoTaskWriteAndCanRetrySafely() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        conversations.failMessageSaveAt = 2 // User saved; execution checkpoint fails.
        let service = routineService(tasks, conversations)
        XCTAssertThrowsError(try service.submit("Buy milk", at: startedAt))
        XCTAssertTrue(tasks.tasks.isEmpty)
        XCTAssertEqual(conversations.messages.count, 1)
        conversations.failMessageSaveAt = nil
        _ = try service.submit("Buy milk", at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(tasks.tasks.count, 1)
    }

    func testRoutineTaskWriteFailureDoesNotClaimRollbackOrReplay() throws {
        let tasks = PortableTaskRepository(tasks: [])
        tasks.failWrites = true
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)
        XCTAssertThrowsError(try service.submit("Buy milk", at: startedAt)) {
            XCTAssertEqual($0 as? ConversationError, .submissionNeedsRecovery)
        }
        let failed = try XCTUnwrap(conversations.messages.last)
        XCTAssertEqual(failed.proposal?.status, .executing)
        XCTAssertFalse(failed.content.contains("No task changes were made"))
        XCTAssertTrue(tasks.tasks.isEmpty)
        tasks.failWrites = false
        _ = try service.allMessages()
        XCTAssertTrue(tasks.tasks.isEmpty)
        XCTAssertThrowsError(try service.approve(proposalID: XCTUnwrap(failed.proposal?.id)))
    }

    func testRoutineOutcomePersistenceFailureNeverAuthorizesReplayAfterReload() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        conversations.failMessageSaveAt = 3 // Outcome write after authoritative create.
        let service = routineService(tasks, conversations)
        XCTAssertThrowsError(try service.submit("Buy milk", at: startedAt)) { error in
            XCTAssertEqual(error as? ConversationError, .submissionNeedsRecovery)
        }
        XCTAssertEqual(tasks.tasks.count, 1)
        let record = try XCTUnwrap(conversations.messages.last?.proposal)
        XCTAssertEqual(record.status, .executing)
        conversations.failMessageSaveAt = nil
        let restoredMessages = try JSONDecoder().decode([ConversationMessage].self, from: JSONEncoder().encode(conversations.messages))
        conversations.messages = restoredMessages
        let restarted = routineService(tasks, conversations)
        _ = try restarted.allMessages()
        XCTAssertThrowsError(try restarted.approve(proposalID: record.id))
        XCTAssertEqual(tasks.tasks.count, 1)
    }

    func testRoutineFailedPostWriteTranscriptReadRecoversWithoutAnotherMutation() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        conversations.failMessageReads = true
        let service = routineService(tasks, conversations)
        XCTAssertThrowsError(try service.submit("Buy milk", at: startedAt)) { error in
            XCTAssertEqual(error as? ConversationError, .submissionNeedsRecovery)
        }
        let saved = try XCTUnwrap(tasks.tasks.first)
        let record = try XCTUnwrap(conversations.messages.last?.proposal)
        XCTAssertEqual(record.status, .approved)
        conversations.failMessageReads = false
        let restarted = routineService(tasks, conversations)
        _ = try restarted.allMessages()
        XCTAssertThrowsError(try restarted.approve(proposalID: record.id))
        XCTAssertEqual(tasks.tasks, [saved])
    }

    func testRoutineNextActionEmptyPoolAndReadFailuresNeverInventOrMutateTasks() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)
        let empty = try XCTUnwrap(service.submit("What can I do now?", at: startedAt).last)
        XCTAssertTrue(empty.content.contains("no actionable open tasks"))
        XCTAssertNil(empty.proposal)
        tasks.failReads = true
        XCTAssertThrowsError(try service.submit("What can I do now?", at: startedAt))
        XCTAssertTrue(tasks.tasks.isEmpty)
        tasks.failReads = false
        conversations.failReads = true
        XCTAssertThrowsError(try service.submit("What can I do now?", at: startedAt))
        XCTAssertTrue(tasks.tasks.isEmpty)
    }

    func testRoutineModePreservesHistoricalPendingProposalsAndHazardousConfirmation() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let legacy = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
        let pending = try XCTUnwrap(legacy.submit("Add historical task", at: startedAt).last)
        let service = routineService(tasks, conversations)
        _ = try service.allMessages()
        XCTAssertTrue(tasks.tasks.isEmpty)
        _ = try service.submit("Buy milk", at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(conversations.messages.first { $0.id == pending.id }, pending)
        for input in ["Delete Buy milk", "Add wash dishes and buy groceries", "Create a project called Home with paint walls"] {
            let before = tasks.tasks
            let message = try XCTUnwrap(service.submit(input, at: startedAt.addingTimeInterval(2)).last)
            XCTAssertEqual(message.proposal?.status, .pending, input)
            XCTAssertEqual(tasks.tasks, before)
        }
        _ = try service.approve(proposalID: XCTUnwrap(pending.proposal?.id), at: startedAt.addingTimeInterval(3))
        XCTAssertEqual(Set(tasks.tasks.map(\.title)), ["historical task", "Buy milk"])
    }

    func testRoutineDetailLookupPreservesLiteralIdentityAndDoesNotMutate() throws {
        let plain = try task(id: "00000000-0000-0000-0000-000000000077", title: "Release")
        let punctuated = try LifeTask(draft: TaskDraft(title: "Release!", taskDescription: "Ship safely", notes: "Private local notes", estimatedDurationMinutes: 10), createdAt: startedAt)
        let tasks = PortableTaskRepository(tasks: [plain, punctuated])
        let service = routineService(tasks, PortableConversationRepository())
        let result = try XCTUnwrap(service.submit("Show details for Release!", at: startedAt).last)
        XCTAssertTrue(result.content.hasPrefix("Release! —"))
        XCTAssertTrue(result.content.contains("Private local notes"))
        XCTAssertTrue(result.content.contains("Ship safely"))
        XCTAssertTrue(result.content.contains("10 minutes"))
        XCTAssertNil(result.proposal)
        XCTAssertEqual(tasks.tasks, [plain, punctuated])
    }

    private func routineService(_ tasks: PortableTaskRepository, _ conversations: PortableConversationRepository) -> ConversationService {
        ConversationService(taskService: TaskService(repository: tasks), repository: conversations, submissionPolicy: .routineOnSubmission)
    }

    func testRoutineUncertainCaptureAndUnsupportedTimingDoNotSaveImmediately() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = routineService(tasks, conversations)
        for input in ["Add maybe buy milk", "need laundry done clean kitchen get supplies maybe sort files"] {
            let result = try XCTUnwrap(service.submit(input, at: startedAt).last)
            XCTAssertEqual(result.proposal?.status, .pending)
            XCTAssertTrue(tasks.tasks.isEmpty)
        }
        for input in ["Buy milk in 30 minutes", "Add buy milk tomorrow", "Remind me to buy milk tomorrow"] {
            let result = try XCTUnwrap(service.submit(input, at: startedAt).last)
            XCTAssertNil(result.proposal, input)
            XCTAssertTrue(tasks.tasks.isEmpty)
        }
    }

    func testRoutineDeadlineUsesResolvedDateAndRejectsStaleOrDeletedRename() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let original = try task(id: "00000000-0000-0000-0000-000000000078", title: "Buy milk")
        let tasks = PortableTaskRepository(tasks: [original])
        let conversations = PortableConversationRepository()
        let service = ConversationService(
            taskService: TaskService(repository: tasks), repository: conversations,
            interpreter: OfflineTaskInterpreter(now: { self.startedAt }, calendar: calendar),
            submissionPolicy: .routineOnSubmission
        )
        _ = try service.submit("Set Buy milk deadline to tomorrow at 9 AM", at: startedAt)
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: startedAt))
        let expected = try XCTUnwrap(calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow))
        XCTAssertEqual(tasks.tasks[0].dueDate, expected)
        let staleProposal = ConversationProposal(sourceText: "Rename Buy milk to Wrong", operations: [
            .rename(taskID: original.id, title: original.title, newTitle: "Wrong", expectedModifiedAt: original.modifiedAt),
        ])
        // A version that really differs from the original capture.
        var updated = tasks.tasks[0].draft
        updated.notes = "Concurrent edit"
        _ = try TaskService(repository: tasks).update(tasks.tasks[0], from: updated, at: startedAt.addingTimeInterval(1))
        let before = tasks.tasks
        let staleService = ConversationService(taskService: TaskService(repository: tasks), repository: conversations,
            interpreter: FixedRoutineInterpreter(proposal: staleProposal), submissionPolicy: .routineOnSubmission)
        let rejected = try staleService.submit("Rename Buy milk to Wrong", at: startedAt.addingTimeInterval(2))
        XCTAssertEqual(rejected.last?.proposal?.status, .rejected)
        XCTAssertEqual(tasks.tasks, before)
        tasks.tasks = []
        _ = try staleService.submit("Rename Buy milk to Wrong", at: startedAt.addingTimeInterval(3))
        XCTAssertTrue(tasks.tasks.isEmpty)
    }

    func testRoutineRecurringCompletionPersistsOneSuccessorAndCannotReplayAfterFocusFailure() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let tasks = PortableTaskRepository(tasks: [])
        let taskService = TaskService(repository: tasks, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let source = try taskService.create(draft: TaskDraft(title: "Daily laundry", scheduledStart: startedAt,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)), at: startedAt)
        let conversations = PortableConversationRepository()
        conversations.session.focusedTaskID = source.id
        conversations.failSessionSaves = true
        let service = ConversationService(taskService: taskService, repository: conversations, submissionPolicy: .routineOnSubmission)
        let result = try XCTUnwrap(service.submit("did Daily laundry", at: startedAt.addingTimeInterval(60)).last)
        XCTAssertEqual(result.proposal?.status, .partiallyCompleted)
        XCTAssertTrue(result.content.contains("task change was saved"))
        XCTAssertEqual(tasks.tasks.first { $0.id == source.id }?.status, .completed)
        XCTAssertEqual(tasks.tasks.count, 2)
        let successor = try XCTUnwrap(tasks.tasks.first { $0.id != source.id })
        XCTAssertEqual(successor.status, .pending)
        XCTAssertEqual(successor.recurrenceSeriesID, source.recurrenceSeriesID)
        XCTAssertEqual(tasks.series.count, 1)
        XCTAssertTrue(try XCTUnwrap(tasks.series[source.recurrenceSeriesID!]).isActive)
        conversations.failSessionSaves = false
        let reloaded = routineService(tasks, conversations)
        _ = try reloaded.allMessages()
        XCTAssertThrowsError(try reloaded.approve(proposalID: XCTUnwrap(result.proposal?.id)))
        XCTAssertEqual(tasks.tasks.count, 2)
        XCTAssertEqual(tasks.tasks.first { $0.id == successor.id }, successor)
    }

    func testRoutineCompletionKeepsLiteralPunctuationIdentityWithoutApproval() throws {
        let plain = try task(id: "00000000-0000-0000-0000-000000000079", title: "Release")
        let bang = try task(id: "00000000-0000-0000-0000-000000000080", title: "Release!")
        let tasks = PortableTaskRepository(tasks: [plain, bang])
        let result = try routineService(tasks, PortableConversationRepository()).submit("did Release!", at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(result.last?.content, "Completed: Release!")
        XCTAssertEqual(result.last?.proposal?.status, .approved)
        XCTAssertEqual(tasks.tasks.first { $0.id == plain.id }, plain)
        XCTAssertEqual(tasks.tasks.first { $0.id == bang.id }?.status, .completed)
    }

    func testSharedRecommendationLoopKeepsConversationSkipCycleConsistent() throws {
        let first = try LifeTask(draft: TaskDraft(title: "First action"), createdAt: startedAt)
        let second = try LifeTask(draft: TaskDraft(title: "Second action"), createdAt: startedAt.addingTimeInterval(1))
        let tasks = PortableTaskRepository(tasks: [first, second])
        let conversations = PortableConversationRepository()
        let taskService = TaskService(repository: tasks)
        let loop = OneActionLoop(taskService: taskService, conversationRepository: conversations)
        let service = ConversationService(
            taskService: taskService,
            repository: conversations,
            submissionPolicy: .routineOnSubmission,
            recommendationLoop: loop
        )

        guard case let .task(initial, _) = try loop.reload(at: startedAt).recommendation else {
            return XCTFail("Expected initial recommendation")
        }
        XCTAssertEqual(initial.id, first.id)
        let afterFirstSkip = try XCTUnwrap(service.submit("Skip this suggestion.", at: startedAt).last)
        XCTAssertTrue(afterFirstSkip.content.contains(second.title))
        guard case let .task(replacement, _) = try loop.reload(at: startedAt).recommendation else {
            return XCTFail("Expected card replacement after conversational skip")
        }
        XCTAssertEqual(replacement.id, second.id)
        let exhausted = try XCTUnwrap(service.submit("Give me another one.", at: startedAt).last)
        XCTAssertTrue(exhausted.content.contains("Every currently eligible task has been skipped"))
        guard case .skippedExhausted = try loop.reload(at: startedAt).recommendation else {
            return XCTFail("The card must share conversational exhaustion")
        }
        guard case let .task(restored, _) = try loop.resetSkipped(at: startedAt).recommendation else {
            return XCTFail("Expected reset to restore eligible recommendations")
        }
        XCTAssertEqual(restored.id, first.id)
        XCTAssertEqual(tasks.tasks, [first, second])
    }

    func testSharedRecommendationSkipCycleResetsForEligibilityContextChanges() throws {
        let action = try LifeTask(
            draft: TaskDraft(title: "Timed action", estimatedDurationMinutes: 10),
            createdAt: startedAt
        )
        let tasks = PortableTaskRepository(tasks: [action])
        let conversations = PortableConversationRepository()
        let taskService = TaskService(repository: tasks)
        let loop = OneActionLoop(taskService: taskService, conversationRepository: conversations)
        let service = ConversationService(
            taskService: taskService,
            repository: conversations,
            submissionPolicy: .routineOnSubmission,
            recommendationLoop: loop
        )

        _ = try loop.reload(at: startedAt)
        _ = try service.submit("Skip this suggestion", at: startedAt)
        guard case .skippedExhausted = try loop.reload(at: startedAt).recommendation else {
            return XCTFail("Expected the one-task cycle to be exhausted")
        }
        conversations.session.availableMinutes = 15
        guard case let .task(restored, _) = try loop.reload(at: startedAt).recommendation else {
            return XCTFail("A new eligibility context must begin a fresh cycle")
        }
        XCTAssertEqual(restored.id, action.id)
    }

    func testRecommendationFollowUpsBindCompletionAndDetailsToDisplayedVersion() throws {
        let target = try LifeTask(draft: TaskDraft(title: "Displayed action", notes: "Local note"), createdAt: startedAt)
        let other = try LifeTask(draft: TaskDraft(title: "Other action"), createdAt: startedAt.addingTimeInterval(1))
        let tasks = PortableTaskRepository(tasks: [target, other])
        let conversations = PortableConversationRepository()
        let taskService = TaskService(repository: tasks)
        let loop = OneActionLoop(taskService: taskService, conversationRepository: conversations)
        let service = ConversationService(
            taskService: taskService,
            repository: conversations,
            submissionPolicy: .routineOnSubmission,
            recommendationLoop: loop
        )

        _ = try loop.reload(at: startedAt)
        let details = try XCTUnwrap(service.submit("Show me details about that.", at: startedAt).last)
        XCTAssertTrue(details.content.contains("Local note"))
        XCTAssertEqual(tasks.tasks, [target, other])
        let completion = try XCTUnwrap(service.submit("Complete that task.", at: startedAt).last)
        XCTAssertEqual(completion.proposal?.status, .approved)
        XCTAssertEqual(tasks.tasks.first { $0.id == target.id }?.status, .completed)
        XCTAssertEqual(tasks.tasks.first { $0.id == other.id }, other)

        let newTarget = try LifeTask(draft: TaskDraft(title: "Changed action"), createdAt: startedAt)
        let changedTasks = PortableTaskRepository(tasks: [newTarget])
        let changedConversations = PortableConversationRepository()
        let changedService = TaskService(repository: changedTasks)
        let changedLoop = OneActionLoop(taskService: changedService, conversationRepository: changedConversations)
        let changedConversation = ConversationService(
            taskService: changedService,
            repository: changedConversations,
            submissionPolicy: .routineOnSubmission,
            recommendationLoop: changedLoop
        )
        _ = try changedLoop.reload(at: startedAt)
        var draft = newTarget.draft
        draft.priority = .high
        _ = try changedService.update(newTarget, from: draft, at: startedAt.addingTimeInterval(1))
        let refusal = try changedConversation.submit("Complete that task.", at: startedAt.addingTimeInterval(2))
        XCTAssertTrue(refusal.last?.content.contains("No task changes were made") == true)
        XCTAssertNil(refusal.last?.proposal)
        XCTAssertEqual(changedTasks.tasks.first?.status, .pending)
    }

    func testImmediateTimedReminderCreateUsesCheckpointAndReportsIntentOutcome() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let reminders = ReminderTestReminderRepository(reminders: [])
        let center = ReminderTestNotificationCenter()
        let taskService = TaskService(repository: tasks)
        let reminderService = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)
        let service = ConversationService(
            taskService: taskService,
            repository: conversations,
            reminderService: reminderService,
            submissionPolicy: .routineOnSubmission
        )

        let response = try XCTUnwrap(service.submit("Remind me in 45 minutes to call dentist", at: startedAt).last)
        XCTAssertEqual(response.proposal?.status, .approved)
        XCTAssertEqual(tasks.tasks.count, 1)
        let created = try XCTUnwrap(tasks.tasks.first)
        let reminder = try XCTUnwrap(reminders.reminders.first)
        XCTAssertEqual(reminder.taskID, created.id)
        XCTAssertTrue(response.content.contains("Local reminder requested"))
        XCTAssertThrowsError(try service.approve(proposalID: XCTUnwrap(response.proposal?.id)))

        let failures = PortableConversationRepository()
        let failedTasks = PortableTaskRepository(tasks: [])
        let failedService = ConversationService(
            taskService: TaskService(repository: failedTasks),
            repository: failures,
            reminderService: ReminderService(repository: ReminderTestReminderRepository(reminders: []), taskRepository: failedTasks, notificationCenter: ReminderTestNotificationCenter()),
            submissionPolicy: .routineOnSubmission
        )
        failures.failMessageSaveAt = 2
        XCTAssertThrowsError(try failedService.submit("Remind me in 45 minutes to call dentist", at: startedAt))
        XCTAssertTrue(failedTasks.tasks.isEmpty)

        let partialTasks = PortableTaskRepository(tasks: [])
        let partialReminders = ReminderTestReminderRepository(reminders: [])
        partialReminders.failWrites = true
        let partialService = ConversationService(
            taskService: TaskService(repository: partialTasks),
            repository: PortableConversationRepository(),
            reminderService: ReminderService(repository: partialReminders, taskRepository: partialTasks, notificationCenter: ReminderTestNotificationCenter()),
            submissionPolicy: .routineOnSubmission
        )
        let partial = try XCTUnwrap(partialService.submit("Remind me in 45 minutes to call dentist", at: startedAt).last)
        XCTAssertEqual(partial.proposal?.status, .partiallyCompleted)
        XCTAssertEqual(partialTasks.tasks.count, 1)
        XCTAssertTrue(partialReminders.reminders.isEmpty)
        XCTAssertThrowsError(try partialService.approve(proposalID: XCTUnwrap(partial.proposal?.id)))
        XCTAssertEqual(partialTasks.tasks.count, 1)
    }

    func testRoutineRemindersPreserveLiteralIdentityAndTaskMutationsPreserveScriptureAndOtherIntent() async throws {
        let plain = try task(id: "00000000-0000-0000-0000-000000000081", title: "Release")
        let bang = try task(id: "00000000-0000-0000-0000-000000000082", title: "Release!")
        let tasks = PortableTaskRepository(tasks: [plain, bang])
        let taskService = TaskService(repository: tasks)
        let conversations = PortableConversationRepository()
        let existing = LocalReminder(taskID: plain.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0)), updatedAt: startedAt)
        let reminders = ReminderTestReminderRepository(reminders: [existing], settings: DailyReviewSettings(morningEnabled: true, eveningEnabled: true))
        let center = ReminderTestNotificationCenter()
        let reminderService = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)
        let service = ConversationService(taskService: taskService, repository: conversations, reminderService: reminderService,
            submissionPolicy: .routineOnSubmission)
        _ = try service.submit("Remind me to buy milk", at: startedAt)
        XCTAssertEqual(reminders.reminders, [existing], "Untimed capture must not invent a reminder")
        let result = try service.submit("Remind me in 45 minutes to Release!", at: startedAt)
        XCTAssertEqual(result.last?.proposal?.status, .approved)
        let saved = try XCTUnwrap(reminders.reminders.first { $0.taskID == bang.id })
        guard case let .oneTime(fireDate, _) = saved.schedule else { return XCTFail("Expected resolved reminder") }
        XCTAssertEqual(fireDate, startedAt.addingTimeInterval(45 * 60))
        XCTAssertEqual(reminders.reminders.first { $0.taskID == plain.id }, existing)
        _ = try service.submit("Rename Release! to Ship release", at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(reminders.reminders.first { $0.taskID == bang.id }, saved)
        _ = await reminderService.reconcile(now: startedAt.addingTimeInterval(2))
        let scriptureIDs = Set(center.pendingIdentifiers.filter { $0.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix) })
        XCTAssertEqual(scriptureIDs.count, 7)
        let plainID = ReminderSchedulePlanner().requestIdentifier(reminderID: existing.id)
        let bangID = ReminderSchedulePlanner().requestIdentifier(reminderID: saved.id)
        XCTAssertNotNil(center.requestsByIdentifier[plainID])
        XCTAssertNotNil(center.requestsByIdentifier[bangID])
        _ = try service.submit("did Ship release", at: startedAt.addingTimeInterval(3))
        let outcome = await reminderService.reconcile(now: startedAt.addingTimeInterval(4))
        XCTAssertTrue(outcome.taskRemindersVerified)
        XCTAssertFalse(center.pendingIdentifiers.contains(bangID))
        XCTAssertTrue(center.pendingIdentifiers.contains(plainID))
        XCTAssertTrue(scriptureIDs.isSubset(of: center.pendingIdentifiers))
        XCTAssertTrue(center.pendingIdentifiers.contains(ReminderSchedulePlanner.eveningReviewIdentifier))
        XCTAssertEqual(reminders.reminders.first { $0.taskID == plain.id }?.schedule, existing.schedule)
        XCTAssertEqual(tasks.tasks.first { $0.id == plain.id }, plain)
    }

    func testDeletedSnapshotCannotResurrectTask() throws {
        let original = try task(id: "00000000-0000-0000-0000-000000000001", title: "Deleted snapshot")
        let repository = PortableTaskRepository(tasks: [original])
        let service = TaskService(repository: repository)

        try service.delete(original)
        XCTAssertTrue(repository.tasks.isEmpty)

        var draft = original.draft
        draft.priority = .high
        XCTAssertThrowsError(try service.update(original, from: draft, at: startedAt.addingTimeInterval(1))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .taskNotFound)
        }
        XCTAssertTrue(repository.tasks.isEmpty)
    }

    func testStaleEditCannotOverwriteNewerTaskVersion() throws {
        let original = try task(id: "00000000-0000-0000-0000-000000000002", title: "Versioned task")
        var newer = original
        var newerDraft = newer.draft
        newerDraft.title = "Newer version"
        try newer.update(from: newerDraft, at: startedAt.addingTimeInterval(1))
        let repository = PortableTaskRepository(tasks: [newer])
        let service = TaskService(repository: repository)

        var staleDraft = original.draft
        staleDraft.priority = .urgent
        XCTAssertThrowsError(try service.update(original, from: staleDraft, at: startedAt.addingTimeInterval(2))) { error in
            XCTAssertEqual(error as? TaskRepositoryError, .staleTask)
        }
        XCTAssertEqual(repository.tasks, [newer])
    }

    func testTaskReadAndWriteFailuresDoNotReportMutations() throws {
        let repository = PortableTaskRepository(tasks: [])
        let service = TaskService(repository: repository)
        let counter = PortableNotificationCounter()
        let token = NotificationCenter.default.addObserver(
            forName: .lifeWizardTasksDidChange, object: service, queue: nil
        ) { _ in
            counter.record()
        }
        defer { NotificationCenter.default.removeObserver(token) }

        repository.failWrites = true
        XCTAssertThrowsError(try service.create(draft: TaskDraft(title: "Write failure"), at: startedAt))
        XCTAssertTrue(repository.tasks.isEmpty)
        XCTAssertEqual(counter.count, 0)

        repository.failWrites = false
        repository.failReads = true
        XCTAssertThrowsError(try service.create(draft: TaskDraft(title: "Read failure"), at: startedAt))
        XCTAssertTrue(repository.tasks.isEmpty)
        XCTAssertEqual(counter.count, 0)
    }

    func testBatchTaskSaveFailureLeavesRepositoryUnchanged() throws {
        let existing = try task(id: "00000000-0000-0000-0000-000000000003", title: "Existing task")
        let repository = PortableTaskRepository(tasks: [existing])
        repository.failBatchAfterStaging = true
        let service = TaskService(repository: repository)
        var mutationCount = 0
        service.setMutationHandler { mutationCount += 1 }
        let originalSeries = repository.series

        XCTAssertThrowsError(try service.saveReviewedDrafts([
            TaskDraft(
                id: uuid("00000000-0000-0000-0000-000000000004"),
                title: "Recurring batch task",
                scheduledStart: startedAt,
                recurrence: TaskRecurrence(frequency: .daily, interval: 1)
            ),
            TaskDraft(id: uuid("00000000-0000-0000-0000-000000000005"), title: "Second batch task"),
        ], at: startedAt))

        XCTAssertEqual(repository.lastStagedTaskIDs, [
            uuid("00000000-0000-0000-0000-000000000004"),
            uuid("00000000-0000-0000-0000-000000000005"),
        ])
        XCTAssertEqual(repository.lastStagedSeries.count, 1)
        XCTAssertEqual(repository.tasks, [existing])
        XCTAssertEqual(repository.series, originalSeries)
        XCTAssertEqual(mutationCount, 0)
    }

    func testClarificationPromptAndSessionCommitAtomically() throws {
        let alpha = try task(id: "00000000-0000-0000-0000-000000000006", title: "Alpha report")
        let beta = try task(id: "00000000-0000-0000-0000-000000000007", title: "Beta report")
        let tasks = PortableTaskRepository(tasks: [alpha, beta])
        let conversations = PortableConversationRepository()
        conversations.failSessionSaves = true
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        XCTAssertThrowsError(try service.submit("Mark report complete", at: startedAt))
        XCTAssertNil(conversations.session.activeClarification)
        XCTAssertEqual(conversations.messages.count, 1, "The staged assistant clarification must roll back when session persistence fails.")
        guard case .user? = conversations.messages.first?.role else {
            return XCTFail("The pre-existing message must remain the original user input.")
        }
        XCTAssertEqual(conversations.messages.first?.content, "Mark report complete")
        XCTAssertFalse(conversations.messages.contains { $0.proposal != nil })
        XCTAssertEqual(tasks.tasks.map(\.status), [.pending, .pending])
    }

    func testProposalDoesNotMutateTaskBeforeExplicitApproval() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let proposal = try XCTUnwrap(service.submit("Add approval boundary task.", at: startedAt).last?.proposal)
        XCTAssertEqual(proposal.status, .pending)
        XCTAssertTrue(tasks.tasks.isEmpty)
        XCTAssertEqual(conversations.messages.filter { $0.proposal?.id == proposal.id }.count, 1)
    }

    func testInformalMultiTaskCaptureBuildsOneReviewableProposal() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let proposal = try XCTUnwrap(service.submit(
            "need laundry done clean kitchen get supplies maybe sort files",
            at: startedAt
        ).last?.proposal)
        guard case let .createMany(drafts) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Informal capture must produce one reviewable multi-task proposal.")
        }
        XCTAssertEqual(drafts.map(\.title), ["laundry", "clean kitchen", "get supplies", "sort files"])
        XCTAssertTrue(tasks.tasks.isEmpty)

        _ = try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(tasks.tasks.map(\.title), ["laundry", "clean kitchen", "get supplies", "sort files"])
    }

    func testNaturalImperativeAndCommaListCapturePersistOnlyAfterApproval() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let single = try XCTUnwrap(service.submit("Buy milk", at: startedAt).last?.proposal)
        guard case let .create(singleDraft) = try XCTUnwrap(single.operations.first) else {
            return XCTFail("A simple imperative must remain one reviewable create proposal.")
        }
        XCTAssertEqual(singleDraft.title, "Buy milk")
        XCTAssertTrue(tasks.tasks.isEmpty)
        _ = try service.approve(proposalID: single.id, at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(tasks.tasks.map(\.title), ["Buy milk"])

        let list = try XCTUnwrap(service.submit("laundry, dishes, and groceries", at: startedAt.addingTimeInterval(2)).last?.proposal)
        guard case let .createMany(drafts) = try XCTUnwrap(list.operations.first) else {
            return XCTFail("A short comma list must remain one reviewable batch proposal.")
        }
        XCTAssertEqual(drafts.map(\.title), ["laundry", "dishes", "groceries"])
        XCTAssertEqual(tasks.tasks.map(\.title), ["Buy milk"])
        _ = try service.approve(proposalID: list.id, at: startedAt.addingTimeInterval(3))
        XCTAssertEqual(tasks.tasks.map(\.title), ["Buy milk", "laundry", "dishes", "groceries"])
    }

    func testBareCaptureRefusesTemporalLanguageItCannotResolve() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let message = try XCTUnwrap(service.submit("I should call the dentist tomorrow", at: startedAt).last)

        XCTAssertNil(message.proposal)
        XCTAssertTrue(message.content.contains("isn’t supported offline"))
        XCTAssertTrue(tasks.tasks.isEmpty)
    }

    func testCommaCaptureDoesNotTurnMixedCapacityLanguageIntoTasks() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let message = try XCTUnwrap(service.submit("I have 30 minutes, and I need a quiet room.", at: startedAt).last)

        XCTAssertNil(message.proposal)
        XCTAssertTrue(message.content.contains("isn’t supported offline"))
        XCTAssertNil(try service.currentCapacity().availableMinutes)
        XCTAssertTrue(tasks.tasks.isEmpty)
    }

    func testColloquialCompletionUsesResolvedTaskAndStillRequiresApproval() throws {
        let laundry = try task(id: "00000000-0000-0000-0000-000000000010", title: "Do laundry")
        let tasks = PortableTaskRepository(tasks: [laundry])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let proposal = try XCTUnwrap(service.submit("did the laundry already", at: startedAt).last?.proposal)
        guard case let .complete(taskID, _, expectedStatus, _) = try XCTUnwrap(proposal.operations.first) else {
            return XCTFail("Colloquial completion must remain an ID-bound proposal.")
        }
        XCTAssertEqual(taskID, laundry.id)
        XCTAssertEqual(expectedStatus, .pending)
        XCTAssertEqual(tasks.tasks.first?.status, .pending)

        _ = try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(tasks.tasks.first?.status, .completed)
    }

    func testColloquialCompletionClarifiesRatherThanChoosingSimilarTasks() throws {
        let first = try task(id: "00000000-0000-0000-0000-000000000011", title: "Laundry")
        let second = try task(id: "00000000-0000-0000-0000-000000000012", title: "Laundry")
        let tasks = PortableTaskRepository(tasks: [first, second])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let messages = try service.submit("did the laundry already", at: startedAt)

        XCTAssertNil(messages.last?.proposal)
        XCTAssertEqual(Set(try service.currentCapacity().activeClarification?.candidates.map(\.id) ?? []), Set([first.id, second.id]))
        XCTAssertEqual(tasks.tasks.map(\.status), [.pending, .pending])
    }

    func testColloquialCompletionPreservesLiteralPunctuationAndArticlesThroughApproval() throws {
        let release = try task(id: "00000000-0000-0000-0000-000000000014", title: "Release")
        let punctuated = try task(id: "00000000-0000-0000-0000-000000000015", title: "Release!")
        let plan = try task(id: "00000000-0000-0000-0000-000000000016", title: "Plan")
        let thePlan = try task(id: "00000000-0000-0000-0000-000000000017", title: "the Plan")
        let tasks = PortableTaskRepository(tasks: [release, punctuated, plan, thePlan])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let punctuationProposal = try XCTUnwrap(service.submit("did Release!", at: startedAt).last?.proposal)
        guard case let .complete(targetID, _, _, _) = try XCTUnwrap(punctuationProposal.operations.first) else {
            return XCTFail("Expected an ID-bound completion proposal for the punctuated title.")
        }
        XCTAssertEqual(targetID, punctuated.id)
        _ = try service.approve(proposalID: punctuationProposal.id, at: startedAt.addingTimeInterval(1))
        XCTAssertEqual(tasks.tasks.first(where: { $0.id == release.id })?.status, .pending)
        XCTAssertEqual(tasks.tasks.first(where: { $0.id == punctuated.id })?.status, .completed)

        let articleProposal = try XCTUnwrap(service.submit("did the Plan already", at: startedAt.addingTimeInterval(2)).last?.proposal)
        guard case let .complete(articleTargetID, _, _, _) = try XCTUnwrap(articleProposal.operations.first) else {
            return XCTFail("Expected an ID-bound completion proposal for the literal article title.")
        }
        XCTAssertEqual(articleTargetID, thePlan.id)
        _ = try service.approve(proposalID: articleProposal.id, at: startedAt.addingTimeInterval(3))
        XCTAssertEqual(tasks.tasks.first(where: { $0.id == plan.id })?.status, .pending)
        XCTAssertEqual(tasks.tasks.first(where: { $0.id == thePlan.id })?.status, .completed)
    }

    func testColloquialCompletionClarifiesWhenAlreadyCanBePartOfTheTitle() throws {
        let plan = try task(id: "00000000-0000-0000-0000-000000000018", title: "Plan")
        let titledAlready = try task(id: "00000000-0000-0000-0000-000000000019", title: "Plan already")
        let tasks = PortableTaskRepository(tasks: [plan, titledAlready])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let messages = try service.submit("did Plan already", at: startedAt)

        XCTAssertNil(messages.last?.proposal)
        XCTAssertEqual(Set(try service.currentCapacity().activeClarification?.candidates.map(\.id) ?? []), Set([plan.id, titledAlready.id]))
        XCTAssertEqual(tasks.tasks.map(\.status), [.pending, .pending])
    }

    func testInformalCaptureRejectsUnsafeSegmentationAndTemporalIntent() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        for request in ["need to buy a clean shirt", "Buy milk in 30 minutes"] {
            let message = try XCTUnwrap(service.submit(request, at: startedAt).last)
            XCTAssertNil(message.proposal, request)
            XCTAssertTrue(message.content.contains("isn’t supported offline"), request)
            XCTAssertTrue(tasks.tasks.isEmpty, request)
        }
    }

    func testConversationAvailabilityUsesSavedEligibilityAndExcludesLaterTasks() throws {
        let eligible = try LifeTask(id: uuid("00000000-0000-0000-0000-000000000020"), draft: TaskDraft(id: uuid("00000000-0000-0000-0000-000000000020"), title: "Short task", estimatedDurationMinutes: 5, mentalEffort: .low), createdAt: startedAt)
        let later = try LifeTask(id: uuid("00000000-0000-0000-0000-000000000021"), draft: TaskDraft(id: uuid("00000000-0000-0000-0000-000000000021"), title: "Later task", organization: .later, estimatedDurationMinutes: 5, mentalEffort: .low), createdAt: startedAt)
        let tooLong = try LifeTask(id: uuid("00000000-0000-0000-0000-000000000022"), draft: TaskDraft(id: uuid("00000000-0000-0000-0000-000000000022"), title: "Long task", estimatedDurationMinutes: 30, mentalEffort: .low), createdAt: startedAt)
        let tooDemanding = try LifeTask(id: uuid("00000000-0000-0000-0000-000000000023"), draft: TaskDraft(id: uuid("00000000-0000-0000-0000-000000000023"), title: "Demanding task", estimatedDurationMinutes: 5, mentalEffort: .high), createdAt: startedAt)
        let tasks = PortableTaskRepository(tasks: [eligible, later, tooLong, tooDemanding])
        let conversations = PortableConversationRepository()
        conversations.session = CapacityContext(mentalCapacity: .low, availableMinutes: 10)
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)

        let response = try XCTUnwrap(service.submit("What can I do", at: startedAt).last?.content)

        XCTAssertTrue(response.contains("Short task"))
        XCTAssertFalse(response.contains("Later task"))
        XCTAssertFalse(response.contains("Long task"))
        XCTAssertFalse(response.contains("Demanding task"))
    }

    func testInformalStatusAndCapacityShorthandStayBounded() throws {
        let interpreter = OfflineTaskInterpreter()
        XCTAssertEqual(interpreter.interpret("Status?", tasks: []), .todayQuery(.status))

        guard case let .capacityUpdate(update, _) = interpreter.interpret("20 mins brain fried", tasks: []) else {
            return XCTFail("Expected the bounded time and mental-capacity shorthand.")
        }
        XCTAssertEqual(update.availableMinutes, 20)
        XCTAssertEqual(update.mentalCapacity, .low)

        guard case let .response(message) = interpreter.interpret("home 20 mins brain fried", tasks: []) else {
            return XCTFail("Named location must not be silently persisted before it is supported.")
        }
        XCTAssertTrue(message.contains("named locations are not supported"))
    }

    func testStatusResponseUsesPersistedTasksAndOneActualRecommendation() throws {
        let task = try task(id: "00000000-0000-0000-0000-000000000013", title: "Call office")
        let response = TodayPlanner().response(
            to: .status,
            tasks: [task],
            context: CapacityContext(),
            now: startedAt
        )

        XCTAssertTrue(response.contains("1 open task"))
        XCTAssertTrue(response.contains("Next: Call office."))
    }

    func testInterruptedApprovalCannotExecuteTwice() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
        let proposal = try XCTUnwrap(service.submit("Add interrupted approval task.", at: startedAt).last?.proposal)

        conversations.failMessageSaveAt = conversations.messageSaveAttempts + 2
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(1))) { error in
            XCTAssertEqual(error as? ConversationError, .approvalOutcomeNeedsRecovery)
        }
        XCTAssertEqual(tasks.tasks.count, 1)
        XCTAssertEqual(try proposalStatus(id: proposal.id, in: conversations), .executing)

        conversations.failMessageSaveAt = nil
        let restarted = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
        XCTAssertThrowsError(try restarted.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(2))) { error in
            XCTAssertEqual(error as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(tasks.tasks.count, 1)
    }

    func testFailedApprovalCheckpointLeavesProposalPendingUntilOneSuccessfulApproval() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
        let proposal = try XCTUnwrap(service.submit("Add checkpoint guard task.", at: startedAt).last?.proposal)

        conversations.failMessageSaveAt = conversations.messageSaveAttempts + 1
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(1)))
        XCTAssertTrue(tasks.tasks.isEmpty)
        XCTAssertEqual(try proposalStatus(id: proposal.id, in: conversations), .pending)

        conversations.failMessageSaveAt = nil
        _ = try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(2))
        XCTAssertEqual(tasks.tasks.count, 1)
        XCTAssertEqual(try proposalStatus(id: proposal.id, in: conversations), .approved)
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(3))) { error in
            XCTAssertEqual(error as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(tasks.tasks.count, 1)
    }

    func testFailedApprovalOutcomeAndConfirmationCannotAuthorizeReplay() throws {
        for failureOffset in [2, 3] {
            let tasks = PortableTaskRepository(tasks: [])
            let conversations = PortableConversationRepository()
            let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
            let proposal = try XCTUnwrap(service.submit("Add durable approval \(failureOffset).", at: startedAt).last?.proposal)
            conversations.failMessageSaveAt = conversations.messageSaveAttempts + failureOffset

            XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(1))) { error in
                XCTAssertEqual(
                    error as? ConversationError,
                    failureOffset == 2 ? .approvalOutcomeNeedsRecovery : .confirmationMessageNotSaved
                )
            }
            XCTAssertEqual(tasks.tasks.count, 1)
            XCTAssertEqual(try proposalStatus(id: proposal.id, in: conversations), failureOffset == 2 ? .executing : .approved)

            conversations.failMessageSaveAt = nil
            let restarted = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
            XCTAssertThrowsError(try restarted.approve(proposalID: proposal.id, at: startedAt.addingTimeInterval(2))) { error in
                XCTAssertEqual(error as? ConversationError, .proposalNotPending)
            }
            XCTAssertEqual(tasks.tasks.count, 1)
        }
    }

    func testStaleClarificationChoiceCannotTargetChangedTask() throws {
        let alpha = try task(id: "00000000-0000-0000-0000-000000000008", title: "Alpha report")
        let beta = try task(id: "00000000-0000-0000-0000-000000000009", title: "Beta report")
        let tasks = PortableTaskRepository(tasks: [alpha, beta])
        let conversations = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversations)
        _ = try service.submit("Mark report complete", at: startedAt)
        let clarification = try XCTUnwrap(conversations.session.activeClarification)
        let staleCandidate = try XCTUnwrap(clarification.candidates.first(where: { $0.id == alpha.id }))

        var changed = alpha
        var changedDraft = changed.draft
        changedDraft.title = "Alpha report revised"
        try changed.update(from: changedDraft, at: startedAt.addingTimeInterval(1))
        tasks.tasks = [changed, beta]

        let messages = try service.selectClarification(
            clarificationID: clarification.id,
            candidateID: staleCandidate.id,
            at: startedAt.addingTimeInterval(2)
        )
        XCTAssertNil(conversations.session.activeClarification)
        XCTAssertNil(messages.last?.proposal)
        XCTAssertTrue(messages.last?.content.contains("changed or is no longer available") == true)
        XCTAssertEqual(tasks.tasks.map(\.status), [.pending, .pending])
    }

    private func task(id: String, title: String) throws -> LifeTask {
        try LifeTask(id: uuid(id), draft: TaskDraft(id: uuid(id), title: title), createdAt: startedAt)
    }

    private func uuid(_ value: String) -> UUID {
        UUID(uuidString: value)!
    }

    private func proposalStatus(id: UUID, in repository: PortableConversationRepository) throws -> ConversationProposalStatus {
        try XCTUnwrap(repository.messages.first(where: { $0.proposal?.id == id })?.proposal?.status)
    }
}

private enum PortableStorageError: Error {
    case unavailable
}

private struct FixedRoutineInterpreter: TaskRequestInterpreting {
    let proposal: ConversationProposal

    func interpret(_ input: String, tasks: [LifeTask]) -> ConversationInterpretation {
        .proposal(proposal, introduction: "Captured before a concurrent edit")
    }
}

private final class PortableNotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCount
    }

    func record() {
        lock.lock()
        storedCount += 1
        lock.unlock()
    }
}

@MainActor
final class PortableTaskRepository: TaskRepository {
    var tasks: [LifeTask]
    var series: [UUID: RecurrenceSeriesState] = [:]
    var failReads = false
    var failWrites = false
    var failBatchAfterStaging = false
    var failAfterBatchCommit = false
    private(set) var lastStagedTaskIDs: [UUID] = []
    private(set) var lastStagedSeries: [RecurrenceSeriesState] = []

    init(tasks: [LifeTask]) {
        self.tasks = tasks
    }

    func fetchTasks() throws -> [LifeTask] {
        if failReads { throw PortableStorageError.unavailable }
        return tasks
    }

    func fetchTask(id: UUID) throws -> LifeTask {
        if failReads { throw PortableStorageError.unavailable }
        guard let task = tasks.first(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        return task
    }

    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? {
        if failReads { throw PortableStorageError.unavailable }
        return series[id]
    }

    func save(_ task: LifeTask) throws {
        try saveBatch([task], recurrenceSeries: [])
    }

    func save(_ tasks: [LifeTask]) throws {
        try saveBatch(tasks, recurrenceSeries: [])
    }

    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }

    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        if failWrites { throw PortableStorageError.unavailable }
        var stagedTasks = self.tasks
        var stagedSeries = series
        for task in tasks {
            if let index = stagedTasks.firstIndex(where: { $0.id == task.id }) { stagedTasks[index] = task }
            else { stagedTasks.append(task) }
        }
        for state in recurrenceSeries { stagedSeries[state.id] = state }
        lastStagedTaskIDs = tasks.map(\.id)
        lastStagedSeries = recurrenceSeries
        if failBatchAfterStaging { throw PortableStorageError.unavailable }
        self.tasks = stagedTasks
        series = stagedSeries
        if failAfterBatchCommit { throw PortableStorageError.unavailable }
    }

    func delete(id: UUID) throws {
        if failWrites { throw PortableStorageError.unavailable }
        guard tasks.contains(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        tasks.removeAll { $0.id == id }
    }
}

@MainActor
final class PortableConversationRepository: ConversationRepository {
    var messages: [ConversationMessage] = []
    var session = CapacityContext()
    var failReads = false
    var failMessageReads = false
    var failPairedSaves = false
    var failSessionSaves = false
    var failMessageSaveAt: Int?
    private(set) var messageSaveAttempts = 0

    func fetchMessages() throws -> [ConversationMessage] {
        if failReads || failMessageReads { throw PortableStorageError.unavailable }
        return messages
    }

    func save(_ message: ConversationMessage) throws {
        messageSaveAttempts += 1
        if failMessageSaveAt == messageSaveAttempts { throw PortableStorageError.unavailable }
        if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index] = message }
        else { messages.append(message) }
    }

    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        if failPairedSaves { throw PortableStorageError.unavailable }
        let originalMessages = messages
        let originalSession = self.session
        do {
            try save(message)
            try saveSession(session)
        } catch {
            messages = originalMessages
            self.session = originalSession
            throw error
        }
    }

    func deleteAll() throws {
        if failPairedSaves { throw PortableStorageError.unavailable }
        messages = []
    }

    func deleteAll(session: CapacityContext) throws {
        if failPairedSaves { throw PortableStorageError.unavailable }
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

    func fetchSession() throws -> CapacityContext {
        if failReads { throw PortableStorageError.unavailable }
        return session
    }

    func saveSession(_ context: CapacityContext) throws {
        if failSessionSaves { throw PortableStorageError.unavailable }
        session = context
    }
}

@MainActor
final class FullTaskInventoryTests: XCTestCase {
    func testInventoryUsesAllStoredTasksWithoutMutatingThem() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var tasks = try (0..<9).map { index in
            try LifeTask(draft: TaskDraft(title: index < 2 ? "Same title" : "Task \(index)"), createdAt: now)
        }
        tasks[2].status = .completed
        tasks[3].status = .waiting
        tasks[4].status = .cancelled
        tasks[5].organization = .later
        tasks[6].scheduledStart = now.addingTimeInterval(3600)
        tasks[7].dependencyIDs = [tasks[0].id]
        let repository = PortableTaskRepository(tasks: tasks)
        let conversation = PortableConversationRepository()
        conversation.session = CapacityContext(availableMinutes: 1)
        for index in 0..<125 {
            conversation.messages.append(ConversationMessage(role: .assistant, content: "Old \(index)", createdAt: now))
        }
        let service = ConversationService(taskService: TaskService(repository: repository), repository: conversation)
        for request in ["show all my tasks", "full status", "show my entire backlog"] {
            let result = try service.submit(request, at: now)
            let text = try XCTUnwrap(result.last?.content)
            let inventory = try service.taskInventory()
            XCTAssertEqual(Set(inventory.rows.map(\.id)), Set(tasks.map(\.id)))
            XCTAssertEqual(inventory.rows.filter { $0.title == "Same title" }.count, 2)
            XCTAssertEqual(text.components(separatedBy: "\nSame title\n").count - 1, 2)
            for task in tasks { XCTAssertFalse(text.contains(task.id.uuidString)) }
            XCTAssertTrue(text.contains("Status: Completed"))
            XCTAssertTrue(text.contains("Status: Waiting"))
            XCTAssertTrue(text.contains("Status: Cancelled"))
            XCTAssertTrue(text.contains("Organization: Later"))
            XCTAssertTrue(text.contains("Scheduled:"))
            XCTAssertTrue(text.contains("Prerequisites: Same title"))
            XCTAssertTrue(text.contains("Blocked by unfinished or missing prerequisites"))
            XCTAssertEqual(repository.tasks, tasks)
            XCTAssertTrue(repository.lastStagedTaskIDs.isEmpty)
        }
        let followup = try service.submit("remove the second one", at: now)
        XCTAssertNil(followup.last?.proposal)
        XCTAssertEqual(repository.tasks, tasks)
    }

    func testReadFailureDoesNotReturnEmptyInventory() throws {
        let repository = PortableTaskRepository(tasks: [])
        let conversation = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: repository), repository: conversation)
        repository.failReads = true
        XCTAssertThrowsError(try service.submit("full status"))
        XCTAssertFalse(conversation.messages.contains { $0.content.contains("no stored tasks") })
    }

    func testSettingsReadsInventoryAndQuickActionWithoutWritingOrChangingConversationAuthority() throws {
        let task = try LifeTask(draft: TaskDraft(title: "File report", organization: .now))
        let tasks = PortableTaskRepository(tasks: [task])
        let conversation = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: conversation)
        XCTAssertEqual(try service.taskInventory().rows.map(\.id), [task.id])
        XCTAssertTrue(try service.quickAction().contains(task.title))
        XCTAssertNil(service.displayedRecommendation)
        XCTAssertEqual(tasks.tasks, [task])
        XCTAssertTrue(tasks.lastStagedTaskIDs.isEmpty)
        XCTAssertTrue(conversation.messages.isEmpty)
        conversation.session.isPaused = true
        XCTAssertTrue(try service.quickAction().contains("paused"))
        XCTAssertTrue(conversation.session.isPaused)
        tasks.failReads = true
        XCTAssertThrowsError(try service.taskInventory())
        XCTAssertThrowsError(try service.quickAction())
    }

    func testExplicitRequestsAndQuickStatusStayDistinct() {
        let interpreter = OfflineTaskInterpreter()
        for request in ["show all my tasks", "full status", "show my entire backlog"] {
            XCTAssertEqual(interpreter.interpret(request, tasks: []), .todayQuery(.fullInventory))
        }
        XCTAssertEqual(interpreter.interpret("Status?", tasks: []), .todayQuery(.status))
        XCTAssertEqual(TodayPlanner().response(to: .fullInventory, tasks: []), "Task inventory: no stored tasks.")
    }
}
