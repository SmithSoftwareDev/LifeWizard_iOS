import XCTest
import SwiftData
@testable import LifeWizard

@MainActor
final class RecurrenceIntegrityTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private var january1: Date { calendar.date(from: DateComponents(year: 2024, month: 1, day: 1, hour: 9))! }

    func testRecompletionOnLaterDayDoesNotBranch() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let repository = SwiftDataTaskRepository(context: ModelContext(container))
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let original = try service.create(draft: TaskDraft(title: "Synthetic daily", scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), at: january1)
        let completed = try service.setStatus(.completed, for: original, at: january1.addingTimeInterval(60))
        let successor = try XCTUnwrap(service.allTasks().first { $0.id != original.id })
        let reopened = try service.setStatus(.pending, for: completed, at: january1.addingTimeInterval(3 * 86_400))
        _ = try service.setStatus(.completed, for: reopened, at: january1.addingTimeInterval(3 * 86_400 + 60))
        XCTAssertEqual(try service.allTasks().count, 2)
        XCTAssertEqual(try repository.fetchTask(id: successor.id), successor)
    }

    func testDeletedSuccessorDoesNotRestoreAdvancement() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let service = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)), recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let original = try service.create(draft: TaskDraft(title: "Synthetic deleted successor", scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), at: january1)
        let completed = try service.setStatus(.completed, for: original, at: january1.addingTimeInterval(60))
        try service.delete(XCTUnwrap(service.allTasks().first { $0.id != original.id }))
        let reopened = try service.setStatus(.pending, for: completed, at: january1.addingTimeInterval(3 * 86_400))
        _ = try service.setStatus(.completed, for: reopened, at: january1.addingTimeInterval(3 * 86_400 + 60))
        XCTAssertEqual(try service.allTasks().count, 1)
    }

    func testLateCompletionBeyondTwoThousandCycles() throws {
        let threshold = calendar.date(byAdding: .day, value: 3_000, to: january1)!
        let result = try RecurrenceEngine(calendar: calendar).nextOccurrence(after: january1, anchor: january1, recurrence: .init(frequency: .daily, interval: 1), notBefore: threshold)
        XCTAssertEqual(result.cycle, 3_001)
        XCTAssertEqual(result.date, calendar.date(byAdding: .day, value: 3_001, to: january1))
    }

    func testActiveSeriesCannotLoseFinalSchedule() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let service = TaskService(repository: SwiftDataTaskRepository(context: ModelContext(container)))
        let original = try service.create(draft: TaskDraft(title: "Synthetic scheduled", dueDate: january1, recurrence: .init(frequency: .weekly, interval: 1)), at: january1)
        var draft = original.draft
        draft.dueDate = nil
        XCTAssertThrowsError(try service.update(original, from: draft, at: january1.addingTimeInterval(60)))
        draft.recurrence = nil
        XCTAssertThrowsError(try service.update(original, from: draft, at: january1.addingTimeInterval(60)))
        XCTAssertEqual(try service.allTasks(), [original])
    }

    func testIndependentSuccessorsAdvanceAndHistoricalEditsNeverRearm() throws {
        for frequency in TaskRecurrence.Frequency.allCases {
            let repository = RecurrenceTransactionRepository()
            let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
            let source = try service.create(draft: TaskDraft(title: "Synthetic series", scheduledStart: january1, recurrence: .init(frequency: frequency, interval: 1)), at: january1)
            let completed = try service.setStatus(.completed, for: source, at: january1)
            XCTAssertEqual(completed.hasAdvancedRecurrence, true)
            let child = try XCTUnwrap(repository.tasks.first { $0.id != source.id })
            XCTAssertEqual(child.hasAdvancedRecurrence, false)
            let completedChild = try service.setStatus(.completed, for: child, at: child.scheduledStart!)
            XCTAssertEqual(completedChild.hasAdvancedRecurrence, true)
            let snapshot = repository.tasks.filter { $0.id != source.id }
            var draft = completed.draft
            draft.title = "Edited historical occurrence"
            draft.status = .pending
            draft.scheduledStart = january1.addingTimeInterval(60)
            let edited = try service.update(completed, from: draft, at: january1.addingTimeInterval(100))
            XCTAssertEqual(edited.hasAdvancedRecurrence, true)
            _ = try service.setStatus(.cancelled, for: edited, at: january1.addingTimeInterval(100 * 86_400))
            XCTAssertEqual(repository.tasks.filter { $0.id != source.id }, snapshot)
            XCTAssertEqual(repository.tasks.count, 3)
            XCTAssertThrowsError(try service.setStatus(.completed, for: source))
        }
    }

    func testMarkerAndSuccessorRollbackTogetherAndRetryOnce() throws {
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let source = try service.create(draft: TaskDraft(title: "Atomic occurrence", scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), at: january1)
        let seriesBefore = repository.series
        repository.failAfterStaging = true
        XCTAssertThrowsError(try service.setStatus(.completed, for: source, at: january1))
        XCTAssertEqual(repository.stagedTasks.count, 2)
        XCTAssertEqual(repository.stagedTasks.first { $0.id == source.id }?.hasAdvancedRecurrence, true)
        XCTAssertEqual(repository.tasks, [source])
        XCTAssertEqual(repository.series, seriesBefore)
        repository.failAfterStaging = false
        let completed = try service.setStatus(.completed, for: source, at: january1)
        XCTAssertEqual(repository.tasks.count, 2)
        var current = completed
        for day in 2...4 {
            current = try service.setStatus(.pending, for: current, at: january1.addingTimeInterval(Double(day) * 86_400))
            current = try service.setStatus(.completed, for: current, at: january1.addingTimeInterval(Double(day) * 86_400 + 60))
        }
        XCTAssertEqual(repository.tasks.count, 2)
    }

    func testUnknownLegacyHistoryRequiresExplicitConfirmation() throws {
        let repository = RecurrenceTransactionRepository()
        let source = try legacyTask(status: .pending)
        repository.tasks = [source]
        repository.series[source.recurrenceSeriesID!] = .init(id: source.recurrenceSeriesID!, isActive: true, modifiedAt: january1)
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        XCTAssertNil(source.hasAdvancedRecurrence)
        XCTAssertThrowsError(try service.setStatus(.completed, for: source, at: january1)) { error in
            XCTAssertEqual(error as? RecurrenceError, .unknownAdvancementHistory)
        }
        XCTAssertEqual(repository.tasks, [source])
        var draft = source.draft
        draft.status = .completed
        let completed = try service.update(source, from: draft, at: january1, confirmLegacyAdvancement: true)
        XCTAssertEqual(completed.hasAdvancedRecurrence, true)
        XCTAssertEqual(repository.tasks.count, 2)
        let reopened = try service.setStatus(.pending, for: completed, at: january1.addingTimeInterval(100))
        _ = try service.setStatus(.completed, for: reopened, at: january1.addingTimeInterval(8 * 86_400), confirmLegacyAdvancement: true)
        XCTAssertEqual(repository.tasks.count, 2, "Confirmation cannot rearm a consumed occurrence")
    }

    func testLegacyTerminalAndLaterSiblingAreConservativelyConsumed() throws {
        for status in [TaskStatus.pending, .completed, .cancelled] {
            let repository = RecurrenceTransactionRepository()
            let source = try legacyTask(status: status)
            repository.tasks = [source]
            let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
            if status == .pending {
                var sibling = try legacyTask(status: .pending)
                sibling.recurrenceSeriesID = source.recurrenceSeriesID
                sibling.recurrenceOccurrenceDate = january1.addingTimeInterval(86_400)
                sibling.scheduledStart = sibling.recurrenceOccurrenceDate
                repository.tasks.append(sibling)
            }
            let reopened = try service.setStatus(.pending, for: source, at: january1.addingTimeInterval(100))
            XCTAssertEqual(reopened.hasAdvancedRecurrence, true)
            let count = repository.tasks.count
            _ = try service.setStatus(.completed, for: reopened, at: january1.addingTimeInterval(3 * 86_400))
            XCTAssertEqual(repository.tasks.count, count)
        }
    }

    func testEndedSeriesAndFreshTerminalCreationHaveExplicitSemantics() throws {
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let source = try service.create(draft: TaskDraft(title: "Initially terminal", status: .completed, scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), at: january1)
        XCTAssertEqual(source.hasAdvancedRecurrence, false, "Creation did not generate a successor")
        let reopened = try service.setStatus(.pending, for: source, at: january1.addingTimeInterval(60))
        let complete = try service.setStatus(.completed, for: reopened, at: january1.addingTimeInterval(120))
        XCTAssertEqual(repository.tasks.count, 2)
        let ended = try service.endRecurrence(for: complete, at: january1.addingTimeInterval(180))
        let again = try service.setStatus(.pending, for: ended, at: january1.addingTimeInterval(240))
        _ = try service.setStatus(.completed, for: again, at: january1.addingTimeInterval(10 * 86_400))
        XCTAssertEqual(repository.tasks.count, 2)
        XCTAssertEqual(repository.series[source.recurrenceSeriesID!]?.isActive, false)
    }

    func testRetainingOneScheduleAndInertLegacyEditing() throws {
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository)
        var source = try service.create(draft: TaskDraft(title: "Two dates", dueDate: january1.addingTimeInterval(3_600), scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), at: january1)
        var draft = source.draft
        draft.scheduledStart = nil
        source = try service.update(source, from: draft)
        XCTAssertNotNil(source.dueDate)
        draft = source.draft
        draft.dueDate = nil
        XCTAssertThrowsError(try service.update(source, from: draft))
        let inert = try LifeTask(draft: TaskDraft(title: "Unanchored legacy", recurrence: .init(frequency: .weekly, interval: 1)))
        repository.tasks.append(inert)
        var inertDraft = inert.draft
        inertDraft.notes = "Synthetic unrelated edit"
        let edited = try service.update(inert, from: inertDraft)
        XCTAssertNil(edited.recurrenceSeriesID)
        XCTAssertNil(edited.hasAdvancedRecurrence)
        _ = try service.setStatus(.completed, for: edited)
        XCTAssertEqual(repository.tasks.count, 2)
    }

    func testCalendarSearchMonthlyClampingLargeAgesAndBounds() throws {
        let engine = RecurrenceEngine(calendar: calendar)
        for day in [29, 30, 31] {
            let anchor = calendar.date(from: DateComponents(year: 2024, month: 1, day: day, hour: 9))!
            let february = try engine.advance(anchor, recurrence: .init(frequency: .monthly, interval: 1), intervals: 1)
            XCTAssertEqual(calendar.component(.day, from: february), 29)
            let march = try engine.advance(anchor, recurrence: .init(frequency: .monthly, interval: 1), intervals: 2)
            XCTAssertEqual(calendar.component(.day, from: march), day)
        }
        for frequency in TaskRecurrence.Frequency.allCases {
            let rule = TaskRecurrence(frequency: frequency, interval: 2)
            let anchor = calendar.date(from: DateComponents(year: 100, month: 1, day: 1, hour: 9))!
            let old = try engine.advance(anchor, recurrence: rule, intervals: 2_100)
            let next = try engine.nextOccurrence(after: old, anchor: anchor, recurrence: rule, notBefore: old)
            XCTAssertEqual(next.cycle, 2_101)
        }
        XCTAssertThrowsError(try engine.advance(january1, recurrence: .init(frequency: .monthly, interval: Int.max), intervals: 2))
        XCTAssertThrowsError(try engine.advance(january1, recurrence: .init(frequency: .daily, interval: Int.max), intervals: 1))
        XCTAssertThrowsError(try engine.advance(january1, recurrence: .init(frequency: .daily, interval: 0), intervals: 1))
        let limit = calendar.date(from: DateComponents(year: 9999, month: 12, day: 31, hour: 9))!
        XCTAssertThrowsError(try engine.nextOccurrence(after: limit, anchor: january1, recurrence: .init(frequency: .daily, interval: 1), notBefore: limit))
        let repository = RecurrenceTransactionRepository()
        XCTAssertThrowsError(try TaskService(repository: repository).create(draft: TaskDraft(title: "Too large", scheduledStart: january1, recurrence: .init(frequency: .daily, interval: Int.max))))
        XCTAssertTrue(repository.tasks.isEmpty)
    }

    func testOffGridAndDSTCalculationsFailOrAdvanceExplicitly() throws {
        var chicago = Calendar(identifier: .gregorian)
        chicago.timeZone = TimeZone(identifier: "America/Chicago")!
        let engine = RecurrenceEngine(calendar: chicago)
        for components in [DateComponents(year: 2024, month: 3, day: 9, hour: 9), DateComponents(year: 2024, month: 11, day: 2, hour: 9)] {
            let anchor = chicago.date(from: components)!
            let next = try engine.nextOccurrence(after: anchor, anchor: anchor, recurrence: .init(frequency: .daily, interval: 1), notBefore: anchor)
            XCTAssertEqual(chicago.component(.hour, from: next.date), 9)
            XCTAssertNotEqual(next.date.timeIntervalSince(anchor), 86_400)
        }
        var offGrid = try legacyTask(status: .completed)
        offGrid.recurrenceOccurrenceDate = january1.addingTimeInterval(3_600)
        XCTAssertThrowsError(try RecurrenceEngine(calendar: calendar).successor(for: offGrid, terminalDate: january1.addingTimeInterval(7_200))) { error in
            XCTAssertEqual(error as? RecurrenceError, .offGridOccurrence)
        }
    }

    func testConversationCannotRemoveScheduleOrAdvanceUnknownWithoutSpecificConsent() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let context = ModelContext(container)
        let repository = SwiftDataTaskRepository(context: context)
        let service = TaskService(repository: repository)
        let original = try service.create(draft: TaskDraft(title: "Synthetic deadline", dueDate: january1, recurrence: .init(frequency: .weekly, interval: 1)), at: january1)
        let conversation = ConversationService(taskService: service, repository: SwiftDataConversationRepository(context: context))
        let proposal = try XCTUnwrap(conversation.submit("Remove the deadline from Synthetic deadline", at: january1).last?.proposal)
        _ = try conversation.approve(proposalID: proposal.id, at: january1)
        XCTAssertEqual(try repository.fetchTask(id: original.id), original)
        XCTAssertEqual(try conversation.allMessages().compactMap(\.proposal).first { $0.id == proposal.id }?.status, .rejected)
        let legacy = try legacyTask(status: .pending)
        try repository.save(legacy)
        // Missing authoritative series/provenance must now fail before a new
        // terminal proposal can claim any recurrence authority.
        XCTAssertThrowsError(try conversation.submit("Mark Legacy recurrence complete", at: january1)) {
            XCTAssertEqual($0 as? ConversationExecutionError, .terminalStateUnavailable)
        }
        XCTAssertEqual(try repository.fetchTask(id: legacy.id), legacy)
    }

    func testLaterSuccessorChangesAndExistingDuplicateHistoryArePreserved() throws {
        for childStatus in [TaskStatus.pending, .completed, .cancelled] {
            let repository = RecurrenceTransactionRepository()
            let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
            let source = try service.create(draft: TaskDraft(title: "Source history", scheduledStart: january1, recurrence: .init(frequency: .weekly, interval: 2)), at: january1)
            let completed = try service.setStatus(.completed, for: source, at: january1)
            let child = try XCTUnwrap(repository.tasks.first { $0.id != source.id })
            var childDraft = child.draft
            childDraft.title = "Edited successor"
            childDraft.status = childStatus
            _ = try service.update(child, from: childDraft, at: child.scheduledStart!)
            // Synthetic preexisting duplicate lineage is preserved rather than
            // silently deleted/repaired by completing its older source.
            repository.tasks.append(try LifeTask(draft: child.draft, createdAt: child.createdAt))
            let descendants = repository.tasks.filter { $0.id != source.id }
            let reopened = try service.setStatus(.pending, for: completed, at: january1.addingTimeInterval(100))
            _ = try service.setStatus(.completed, for: reopened, at: january1.addingTimeInterval(80 * 86_400))
            XCTAssertEqual(repository.tasks.filter { $0.id != source.id }, descendants)
        }
    }

    func testLateGeneratedSuccessorCanAdvanceBeyondOldCycleCap() throws {
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let original = try service.create(draft: TaskDraft(title: "Long-running calendar series", scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 2)), at: january1)
        let late = calendar.date(byAdding: .day, value: 6_000, to: january1)!
        _ = try service.setStatus(.completed, for: original, at: late)
        let successor = try XCTUnwrap(repository.tasks.first { $0.id != original.id })
        XCTAssertEqual(successor.scheduledStart, calendar.date(byAdding: .day, value: 6_002, to: january1))
        _ = try service.setStatus(.completed, for: successor, at: successor.scheduledStart!)
        XCTAssertEqual(repository.tasks.count, 3)
        XCTAssertTrue(repository.tasks.contains { $0.scheduledStart == calendar.date(byAdding: .day, value: 6_004, to: january1) })
    }

    func testConversationRecompletionCannotRearmAndDraftDoesNotContainMarker() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let context = ModelContext(container)
        let repository = SwiftDataTaskRepository(context: context)
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let conversation = ConversationService(taskService: service, repository: SwiftDataConversationRepository(context: context))
        let source = try service.create(draft: TaskDraft(title: "Conversation recurring source", scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), at: january1)
        _ = try service.setStatus(.completed, for: source, at: january1)
        let child = try XCTUnwrap(service.allTasks().first { $0.id != source.id })
        var childDraft = child.draft
        childDraft.title = "Conversation next occurrence"
        _ = try service.update(child, from: childDraft, at: january1.addingTimeInterval(60))
        let reOpen = try XCTUnwrap(conversation.submit("Reopen Conversation recurring source", at: january1.addingTimeInterval(86_400)).last?.proposal)
        _ = try conversation.approve(proposalID: reOpen.id, at: january1.addingTimeInterval(86_400))
        let complete = try XCTUnwrap(conversation.submit("Mark Conversation recurring source complete", at: january1.addingTimeInterval(3 * 86_400)).last?.proposal)
        _ = try conversation.approve(proposalID: complete.id, at: january1.addingTimeInterval(3 * 86_400))
        XCTAssertEqual(try service.allTasks().count, 2)
        XCTAssertThrowsError(try conversation.approve(proposalID: complete.id))
        let stored = try repository.fetchTask(id: source.id)
        XCTAssertEqual(stored.hasAdvancedRecurrence, true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(stored.draft)) as? [String: Any])
        XCTAssertNil(json["hasAdvancedRecurrence"])
    }

    func testMonthlyIndependentDatesClampOnceThenRejectAmbiguousAnchorWithoutWrites() throws {
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let start = calendar.date(from: DateComponents(year: 2027, month: 1, day: 30, hour: 9))!
        let deadline = calendar.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 17))!
        let source = try service.create(draft: TaskDraft(title: "Independent monthly dates", dueDate: deadline, scheduledStart: start, recurrence: .init(frequency: .monthly, interval: 1)), at: start)
        _ = try service.setStatus(.completed, for: source, at: start.addingTimeInterval(60))
        let february = try XCTUnwrap(repository.tasks.first { $0.id != source.id })
        XCTAssertEqual(february.scheduledStart, calendar.date(from: DateComponents(year: 2027, month: 2, day: 28, hour: 9)))
        XCTAssertEqual(february.dueDate, calendar.date(from: DateComponents(year: 2027, month: 2, day: 28, hour: 17)))
        let tasksBefore = repository.tasks
        let seriesBefore = repository.series
        for _ in 0..<2 {
            XCTAssertThrowsError(try service.setStatus(.completed, for: february, at: february.scheduledStart!.addingTimeInterval(60))) {
                XCTAssertEqual($0 as? RecurrenceError, .ambiguousSecondaryMonthlyAnchor)
            }
            XCTAssertEqual(repository.tasks, tasksBefore)
            XCTAssertEqual(repository.series, seriesBefore)
            XCTAssertEqual(try repository.fetchTask(id: february.id).hasAdvancedRecurrence, false)
        }
        let ended = try service.endRecurrence(for: february)
        _ = try service.setStatus(.completed, for: ended)
        XCTAssertEqual(repository.tasks.count, 2)
    }

    func testMonthlySecondaryDatesFailClosedForUnknownHistoricalClamping() throws {
        let engine = RecurrenceEngine(calendar: calendar)
        let anchor = calendar.date(from: DateComponents(year: 2027, month: 1, day: 30, hour: 9))!
        let start = calendar.date(from: DateComponents(year: 2027, month: 3, day: 30, hour: 9))!
        for day in [28, 29, 30] {
            let due = calendar.date(from: DateComponents(year: 2027, month: 3, day: day, hour: 17))!
            let historical = try LifeTask(draft: TaskDraft(title: "Historical secondary", dueDate: due, scheduledStart: start, recurrence: .init(frequency: .monthly, interval: 1)), recurrenceSeriesID: UUID(), recurrenceAnchorDate: anchor, recurrenceOccurrenceDate: start, isRecurrenceSeriesActive: true, hasAdvancedRecurrence: false)
            XCTAssertThrowsError(try engine.successor(for: historical, terminalDate: start)) {
                XCTAssertEqual($0 as? RecurrenceError, .ambiguousSecondaryMonthlyAnchor)
            }
        }
    }

    func testMonthlyConvergedDatesDoNotMasqueradeAsSharedPrimaryAnchor() throws {
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let start = calendar.date(from: DateComponents(year: 2027, month: 1, day: 30, hour: 9))!
        let due = calendar.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 9))!
        let source = try service.create(draft: TaskDraft(title: "Converged monthly dates", dueDate: due, scheduledStart: start, recurrence: .init(frequency: .monthly, interval: 1)), at: start)
        _ = try service.setStatus(.completed, for: source, at: start)
        let next = try XCTUnwrap(repository.tasks.first { $0.status.isOpen })
        XCTAssertEqual(next.dueDate, next.scheduledStart)
        let before = repository.tasks
        XCTAssertThrowsError(try service.setStatus(.completed, for: next, at: next.scheduledStart!)) {
            XCTAssertEqual($0 as? RecurrenceError, .ambiguousSecondaryMonthlyAnchor)
        }
        XCTAssertEqual(repository.tasks, before)
    }

    func testMonthlyUnambiguousSecondaryAndSingleDateAnchorsContinue() throws {
        let engine = RecurrenceEngine(calendar: calendar)
        for day in [27, 31] {
            let start = calendar.date(from: DateComponents(year: 2027, month: 3, day: 1, hour: 9))!
            let due = calendar.date(from: DateComponents(year: 2027, month: 3, day: day, hour: 17))!
            let occurrence = try LifeTask(draft: TaskDraft(title: "Unambiguous secondary", dueDate: due, scheduledStart: start, recurrence: .init(frequency: .monthly, interval: 1)), recurrenceSeriesID: UUID(), recurrenceAnchorDate: calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 9))!, recurrenceOccurrenceDate: start, isRecurrenceSeriesActive: true, hasAdvancedRecurrence: false)
            let successor = try XCTUnwrap(engine.successor(for: occurrence, terminalDate: start))
            XCTAssertEqual(calendar.component(.day, from: successor.dueDate!), min(day, 30))
        }
        let repository = RecurrenceTransactionRepository()
        let service = TaskService(repository: repository, recurrenceEngine: engine)
        let start = calendar.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 9))!
        var current = try service.create(draft: TaskDraft(title: "One date", scheduledStart: start, recurrence: .init(frequency: .monthly, interval: 1)), at: start)
        for day in [28, 31] {
            _ = try service.setStatus(.completed, for: current, at: current.scheduledStart!)
            current = try XCTUnwrap(repository.tasks.first { $0.status.isOpen })
            XCTAssertEqual(calendar.component(.day, from: current.scheduledStart!), day)
        }
    }

    private func legacyTask(status: TaskStatus) throws -> LifeTask {
        try LifeTask(draft: TaskDraft(title: "Legacy recurrence", status: status, scheduledStart: january1, recurrence: .init(frequency: .daily, interval: 1)), createdAt: january1, recurrenceSeriesID: UUID(), recurrenceAnchorDate: january1, recurrenceOccurrenceDate: january1, isRecurrenceSeriesActive: true)
    }
}

/// Stages both task and series replacements before injecting a failed commit.
/// Real SwiftData reopening is covered separately by the process-based gate.
@MainActor
private final class RecurrenceTransactionRepository: TaskRepository {
    var tasks: [LifeTask] = []
    var series: [UUID: RecurrenceSeriesState] = [:]
    var stagedTasks: [LifeTask] = []
    var failAfterStaging = false
    func fetchTasks() throws -> [LifeTask] { tasks }
    func fetchTask(id: UUID) throws -> LifeTask {
        try XCTUnwrap(tasks.first { $0.id == id })
    }
    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? { series[id] }
    func save(_ task: LifeTask) throws { try save([task]) }
    func save(_ tasks: [LifeTask]) throws { try saveBatch(tasks, recurrenceSeries: []) }
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }
    func saveBatch(_ replacements: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        stagedTasks = replacements
        var proposedTasks = tasks.filter { task in !replacements.contains { $0.id == task.id } }
        proposedTasks.append(contentsOf: replacements)
        var proposedSeries = series
        for state in recurrenceSeries { proposedSeries[state.id] = state }
        if failAfterStaging { throw TaskRepositoryError.storage("Synthetic staged failure") }
        tasks = proposedTasks
        series = proposedSeries
    }
    func delete(id: UUID) throws { tasks.removeAll { $0.id == id } }
}
