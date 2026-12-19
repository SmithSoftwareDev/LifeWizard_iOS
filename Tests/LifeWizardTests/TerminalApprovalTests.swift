import XCTest
import SwiftData
@testable import LifeWizard

@MainActor
final class TerminalApprovalTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }
    private var start: Date { calendar.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 9))! }

    private func makeTask(_ fixture: TerminalFixture, recurring: Bool = true, title: String = "Review report") throws -> LifeTask {
        try fixture.tasks.create(draft: TaskDraft(title: title, dueDate: start.addingTimeInterval(8 * 3_600), scheduledStart: start, recurrence: recurring ? .init(frequency: .daily, interval: 1) : nil), at: start)
    }

    private func propose(_ fixture: TerminalFixture, _ command: String = "Mark Review report complete", at date: Date? = nil) throws -> ConversationProposal {
        let priorIDs = Set(try fixture.conversation.allMessages().compactMap { $0.proposal?.id })
        let result = try fixture.conversation.submit(command, at: date ?? start)
        return try XCTUnwrap(result.compactMap(\.proposal).first { !priorIDs.contains($0.id) })
    }

    private func assertRejected(_ fixture: TerminalFixture, _ proposal: ConversationProposal, at date: Date? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let tasksBefore = try fixture.tasks.allTasks()
        let seriesBefore = try fixture.series()
        let result = try fixture.conversation.approve(proposalID: proposal.id, at: date ?? start.addingTimeInterval(120))
        XCTAssertEqual(result.first { $0.proposal?.id == proposal.id }?.proposal?.status, .rejected, file: file, line: line)
        XCTAssertTrue(result.last?.content.contains("No task changes were made") == true, file: file, line: line)
        XCTAssertEqual(try fixture.tasks.allTasks(), tasksBefore, file: file, line: line)
        XCTAssertEqual(try fixture.series(), seriesBefore, file: file, line: line)
        XCTAssertThrowsError(try fixture.conversation.approve(proposalID: proposal.id), file: file, line: line)
    }

    func testT01T10FreshCompletionAndCancellationAdvanceOnlyAfterApprovalOnce() throws {
        for (command, expected) in [("Mark Review report complete", TaskStatus.completed), ("Cancel Review report", .cancelled)] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let pending = try propose(fixture, command)
            XCTAssertNotNil(pending.terminalEffect)
            XCTAssertEqual(try fixture.tasks.allTasks(), [source])
            _ = try fixture.conversation.approve(proposalID: pending.id, at: start)
            let saved = try fixture.repository.fetchTask(id: source.id)
            XCTAssertEqual(saved.status, expected)
            XCTAssertEqual(saved.hasAdvancedRecurrence, true)
            XCTAssertEqual(try fixture.tasks.allTasks().count, 2)
            XCTAssertThrowsError(try fixture.conversation.approve(proposalID: pending.id))
            XCTAssertEqual(try fixture.tasks.allTasks().count, 2)
        }
    }

    func testT02HarmlessEditsRetainApprovalAndArePreserved() throws {
        for command in ["Mark Review report complete", "Cancel Review report"] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let pending = try propose(fixture, command)
            var draft = source.draft
            draft.notes = "Keep these notes"
            draft.taskDescription = "Updated context"
            draft.priority = .high
            draft.estimatedDurationMinutes = 20
            let edited = try fixture.tasks.update(source, from: draft, at: start.addingTimeInterval(1))
            _ = try fixture.tasks.setOrganization(.later, for: edited, at: start.addingTimeInterval(2))
            let result = try fixture.conversation.approve(proposalID: pending.id, at: start.addingTimeInterval(3))
            XCTAssertEqual(result.first { $0.proposal?.id == pending.id }?.proposal?.status, .approved)
            for saved in try fixture.tasks.allTasks() {
                XCTAssertEqual(saved.notes, draft.notes)
                XCTAssertEqual(saved.taskDescription, draft.taskDescription)
                XCTAssertEqual(saved.priority, .high)
                XCTAssertEqual(saved.estimatedDurationMinutes, 20)
                XCTAssertEqual(saved.organization, .later)
            }
        }
    }

    func testT03T04T05T09RecurrenceAndScheduleChangesRejectBothTerminalActions() throws {
        for command in ["Mark Review report complete", "Cancel Review report"] {
            for change in ["add", "remove", "frequency", "interval", "start", "deadline"] {
                let fixture = try TerminalFixture(calendar: calendar)
                let source = try makeTask(fixture, recurring: change != "add")
                let pending = try propose(fixture, command)
                var draft = source.draft
                switch change {
                case "add": draft.recurrence = .init(frequency: .daily, interval: 1)
                case "remove": draft.recurrence = nil
                case "frequency": draft.recurrence = .init(frequency: .weekly, interval: 1)
                case "interval": draft.recurrence = .init(frequency: .daily, interval: 2)
                case "start": draft.scheduledStart = start.addingTimeInterval(60)
                default: draft.dueDate = start.addingTimeInterval(9 * 3_600)
                }
                _ = try fixture.tasks.update(source, from: draft, at: start.addingTimeInterval(1))
                try assertRejected(fixture, pending)
            }
        }
    }

    func testT06EveryRecurrenceMetadataChangeRejectsEvenWithoutTaskVersionChange() throws {
        for change in ["seriesID", "anchor", "occurrence", "active", "consumed", "unknown"] {
            let fixture = try TerminalFixture(calendar: calendar)
            var source = try makeTask(fixture)
            let pending = try propose(fixture)
            switch change {
            case "seriesID": source.recurrenceSeriesID = UUID()
            case "anchor": source.recurrenceAnchorDate = start.addingTimeInterval(60)
            case "occurrence": source.recurrenceOccurrenceDate = start.addingTimeInterval(60)
            case "active": source.isRecurrenceSeriesActive = false
            case "consumed": source.hasAdvancedRecurrence = true
            default: source.hasAdvancedRecurrence = nil
            }
            try fixture.repository.save(source)
            try assertRejected(fixture, pending)
        }
    }

    func testT07AuthoritativeSeriesRowChangesOrDisappearsWithoutTaskChanges() throws {
        for change in ["version", "active", "missing"] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let pending = try propose(fixture)
            var series = try XCTUnwrap(fixture.repository.fetchRecurrenceSeries(id: source.recurrenceSeriesID!))
            if change == "missing" {
                for record in try fixture.context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()) { fixture.context.delete(record) }
                try fixture.context.save()
            } else {
                if change == "version" { series.modifiedAt = series.modifiedAt.addingTimeInterval(1) }
                else { series.isActive = false }
                try fixture.repository.save([], recurrenceSeries: series)
            }
            XCTAssertEqual(try fixture.repository.fetchTask(id: source.id), source)
            try assertRejected(fixture, pending)
        }
    }

    func testT08IdentityStatusAndDeletionChangesReject() throws {
        for change in ["title", "completed", "cancelled", "deleted", "replacedID"] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let pending = try propose(fixture)
            switch change {
            case "title":
                var draft = source.draft
                draft.title = "REVIEW REPORT" // Normalized identity alone is insufficient.
                _ = try fixture.tasks.update(source, from: draft, at: start.addingTimeInterval(1))
            case "completed": _ = try fixture.tasks.setStatus(.completed, for: source, at: start)
            case "cancelled": _ = try fixture.tasks.setStatus(.cancelled, for: source, at: start)
            default:
                try fixture.tasks.delete(source)
                if change == "replacedID" { _ = try makeTask(fixture) }
            }
            try assertRejected(fixture, pending)
        }
    }

    func testT11DirectSetStatusCompletedGetsTheSameGuard() throws {
        for changed in [false, true] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let operation = TaskOperation.setStatus(taskID: source.id, title: source.title, status: .completed, expectedStatus: source.status, expectedModifiedAt: source.modifiedAt)
            let conversation = ConversationService(taskService: fixture.tasks, repository: fixture.messages, interpreter: TerminalFixtureInterpreter(operations: [operation]))
            let pending = try XCTUnwrap(conversation.submit("Explicit fixture request", at: start).last?.proposal)
            XCTAssertNotNil(pending.terminalEffect)
            if changed {
                _ = try fixture.tasks.endRecurrence(for: source, at: start.addingTimeInterval(1))
                try assertRejected(fixture, pending)
            } else {
                _ = try fixture.conversation.approve(proposalID: pending.id, at: start)
                XCTAssertEqual(try fixture.repository.fetchTask(id: source.id).status, .completed)
                XCTAssertEqual(try fixture.tasks.allTasks().count, 2)
            }
        }
    }

    func testT12BothClarificationSelectionPathsCaptureCurrentTerminalEffects() throws {
        for (command, typed) in [("Mark Review complete", false), ("Cancel Review", true)] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            _ = try makeTask(fixture, title: "Review receipts")
            _ = try fixture.conversation.submit(command, at: start)
            let clarification = try XCTUnwrap(fixture.conversation.currentCapacity().activeClarification)
            let result: [ConversationMessage]
            if typed {
                result = try fixture.conversation.submit(source.title, expectedClarification: clarification.typedResponseExpectation, at: start)
            } else {
                result = try fixture.conversation.selectClarification(clarificationID: clarification.id, candidateID: source.id, at: start)
            }
            let pending = try XCTUnwrap(result.compactMap(\.proposal).first { $0.status == .pending && $0.terminalEffect?.taskID == source.id })
            XCTAssertNotNil(pending.terminalEffect)
            var draft = source.draft
            draft.recurrence = .init(frequency: .weekly, interval: 1)
            _ = try fixture.tasks.update(source, from: draft, at: start.addingTimeInterval(1))
            try assertRejected(fixture, pending)
        }
    }

    func testT13FocusedCompletionHasGuardAndPreservesFocusOnRejection() throws {
        let fixture = try TerminalFixture(calendar: calendar)
        let source = try makeTask(fixture)
        let focus = try propose(fixture, "Start working on Review report")
        _ = try fixture.conversation.approve(proposalID: focus.id, at: start)
        let pending = try propose(fixture, "I finished that")
        XCTAssertNotNil(pending.terminalEffect)
        let current = try fixture.repository.fetchTask(id: source.id)
        _ = try fixture.tasks.endRecurrence(for: current, at: start.addingTimeInterval(1))
        try assertRejected(fixture, pending)
        XCTAssertEqual(try fixture.conversation.currentCapacity().focusedTaskID, source.id)
    }

    func testT14GuardedProposalsSurviveDiskReopenAndValidateFreshState() throws {
        for changed in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("tasks.store")
            let pending: ConversationProposal
            let taskID: UUID
            do {
                let fixture = try TerminalFixture(calendar: calendar, storeURL: url)
                taskID = try makeTask(fixture).id
                pending = try propose(fixture)
                XCTAssertEqual(try JSONDecoder().decode(ConversationProposal.self, from: JSONEncoder().encode(pending)), pending)
            }
            let fixture = try TerminalFixture(calendar: calendar, storeURL: url)
            let restored = try XCTUnwrap(fixture.conversation.allMessages().compactMap(\.proposal).first { $0.id == pending.id })
            XCTAssertEqual(restored, pending)
            if changed {
                let current = try fixture.repository.fetchTask(id: taskID)
                var draft = current.draft
                draft.dueDate = start.addingTimeInterval(10 * 3_600)
                _ = try fixture.tasks.update(current, from: draft, at: start.addingTimeInterval(1))
                try assertRejected(fixture, restored)
            } else {
                _ = try fixture.conversation.approve(proposalID: pending.id, at: start)
                XCTAssertEqual(try fixture.tasks.allTasks().count, 2)
                XCTAssertThrowsError(try fixture.conversation.approve(proposalID: pending.id))
            }
        }
    }

    func testT15HistoricalTerminalOperationJSONDecodesAndRequiresReentry() throws {
        let fixtures = [
            #"{"complete":{"taskID":"00000000-0000-0000-0000-000000000701","title":"Review report","expectedStatus":"pending","expectedModifiedAt":0}}"#,
            #"{"setStatus":{"taskID":"00000000-0000-0000-0000-000000000701","title":"Review report","status":"cancelled","expectedStatus":"pending","expectedModifiedAt":0}}"#,
            #"{"setStatus":{"taskID":"00000000-0000-0000-0000-000000000701","title":"Review report","status":"completed","expectedStatus":"pending","expectedModifiedAt":0}}"#
        ]
        for json in fixtures {
            let fixture = try TerminalFixture(calendar: calendar)
            _ = try fixture.tasks.create(draft: TaskDraft(id: UUID(uuidString: "00000000-0000-0000-0000-000000000701")!, title: "Review report"), at: Date(timeIntervalSinceReferenceDate: 0))
            let proposalJSON = #"{"id":"00000000-0000-0000-0000-000000000702","sourceText":"Historical request","createdAt":0,"status":"pending","operations":["# + json + "]}"
            let pending = try JSONDecoder().decode(ConversationProposal.self, from: Data(proposalJSON.utf8))
            XCTAssertNil(pending.terminalEffect)
            XCTAssertEqual(try JSONDecoder().decode(ConversationProposal.self, from: JSONEncoder().encode(pending)), pending)
            try fixture.messages.save(ConversationMessage(role: .assistant, content: "Historical preview", proposal: pending))
            try assertRejected(fixture, pending)
            XCTAssertTrue(try fixture.conversation.allMessages().last?.content.contains("resubmit") == true)
            let historicalOperation = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
            let encodedOperation = try JSONSerialization.jsonObject(with: JSONEncoder().encode(pending.operations[0])) as? NSDictionary
            XCTAssertEqual(encodedOperation, historicalOperation, "Historical operation representation must remain unchanged")
            for state in ["executing", "approved"] {
                let historyJSON = proposalJSON
                    .replacingOccurrences(of: "00000000-0000-0000-0000-000000000702", with: UUID().uuidString)
                    .replacingOccurrences(of: #""status":"pending","operations""#, with: "\"status\":\"\(state)\",\"operations\"")
                let history = try JSONDecoder().decode(ConversationProposal.self, from: Data(historyJSON.utf8))
                XCTAssertEqual(history.status.rawValue, state)
                XCTAssertNil(history.terminalEffect)
                try fixture.messages.save(ConversationMessage(role: .assistant, content: "Historical outcome", proposal: history))
                let before = try fixture.tasks.allTasks()
                XCTAssertThrowsError(try fixture.conversation.approve(proposalID: history.id)) {
                    XCTAssertEqual($0 as? ConversationError, .proposalNotPending)
                }
                XCTAssertEqual(try fixture.tasks.allTasks(), before)
            }
        }
    }

    func testT16EverySnapshotFieldIsRequiredEvenWhenNullAndVersionMustBeKnown() throws {
        let fixture = try TerminalFixture(calendar: calendar)
        _ = try makeTask(fixture, recurring: false)
        let pending = try propose(fixture)
        let snapshot = try XCTUnwrap(pending.terminalEffect)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        XCTAssertTrue(json["recurrence"] is NSNull)
        XCTAssertTrue(json["series"] is NSNull)
        for key in json.keys {
            var missing = json
            missing.removeValue(forKey: key)
            XCTAssertThrowsError(try JSONDecoder().decode(TerminalEffectSnapshot.self, from: JSONSerialization.data(withJSONObject: missing)), key)
        }
        var unsupported = json
        unsupported["version"] = 999
        XCTAssertThrowsError(try JSONDecoder().decode(TerminalEffectSnapshot.self, from: JSONSerialization.data(withJSONObject: unsupported)))
    }

    func testT16MixedOrMultipleTerminalOperationsRejectBeforeAnyTaskWrite() throws {
        let fixture = try TerminalFixture(calendar: calendar)
        _ = try makeTask(fixture)
        let captured = try propose(fixture)
        for operations in [[TaskOperation.create(draft: TaskDraft(title: "Must not be created"))] + captured.operations, captured.operations + captured.operations] {
            let malformed = ConversationProposal(sourceText: "Ambiguous saved approval", operations: operations, terminalEffect: captured.terminalEffect)
            try fixture.messages.save(ConversationMessage(role: .assistant, content: "Invalid proposal", proposal: malformed))
            try assertRejected(fixture, malformed)
            let interpreter = TerminalFixtureInterpreter(operations: operations)
            let service = ConversationService(taskService: fixture.tasks, repository: fixture.messages, interpreter: interpreter)
            XCTAssertThrowsError(try service.submit("New malformed request", at: start))
            XCTAssertFalse(try fixture.tasks.allTasks().contains { $0.title == "Must not be created" })
        }
    }

    func testT16GuardCannotBeReusedForAnotherTaskOrTerminalResult() throws {
        let fixture = try TerminalFixture(calendar: calendar)
        let source = try makeTask(fixture)
        let other = try makeTask(fixture, title: "Other report")
        let captured = try propose(fixture)
        for operation in [
            TaskOperation.complete(taskID: other.id, title: other.title, expectedStatus: other.status, expectedModifiedAt: other.modifiedAt),
            .setStatus(taskID: source.id, title: source.title, status: .cancelled, expectedStatus: source.status, expectedModifiedAt: source.modifiedAt)
        ] {
            let malformed = ConversationProposal(sourceText: "Mismatched saved approval", operations: [operation], terminalEffect: captured.terminalEffect)
            try fixture.messages.save(ConversationMessage(role: .assistant, content: "Mismatch", proposal: malformed))
            try assertRejected(fixture, malformed)
        }
    }

    func testT18SeriesReadFailureOrUnknownStateFailsClosedAtCaptureAndApproval() throws {
        let fixture = try TerminalFixture(calendar: calendar)
        let source = try makeTask(fixture)
        let captured = try propose(fixture)
        fixture.reads.failSeriesReads = true
        XCTAssertThrowsError(try fixture.conversation.submit("Cancel Review report", at: start))
        try assertRejected(fixture, captured)
        fixture.reads.failSeriesReads = false
        var unknown = source
        unknown.hasAdvancedRecurrence = nil
        try fixture.repository.save(unknown)
        XCTAssertThrowsError(try fixture.conversation.submit("Mark Review report complete", at: start))
        XCTAssertEqual(try fixture.repository.fetchTask(id: source.id), unknown)
    }

    func testT19MonthlySecondaryDateChangeAndExistingAmbiguityRemainFailClosed() throws {
        let fixture = try TerminalFixture(calendar: calendar)
        let january = calendar.date(from: DateComponents(year: 2027, month: 1, day: 30, hour: 9))!
        let deadline = calendar.date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 17))!
        let source = try fixture.tasks.create(draft: TaskDraft(title: "Review report", dueDate: deadline, scheduledStart: january, recurrence: .init(frequency: .monthly, interval: 1)), at: january)
        let originalProposal = try propose(fixture, at: january)
        var draft = source.draft
        draft.dueDate = deadline.addingTimeInterval(3_600)
        let edited = try fixture.tasks.update(source, from: draft, at: january)
        try assertRejected(fixture, originalProposal, at: january.addingTimeInterval(120))
        _ = try fixture.tasks.setStatus(.completed, for: edited, at: january)
        let february = try XCTUnwrap(fixture.tasks.allTasks().first { $0.status.isOpen })
        // The completed source intentionally keeps the same title. Select the
        // live February occurrence from the actual clarification by its ID.
        _ = try fixture.conversation.submit("Mark Review report complete", at: february.scheduledStart!)
        let clarification = try XCTUnwrap(fixture.conversation.currentCapacity().activeClarification)
        let selected = try fixture.conversation.selectClarification(clarificationID: clarification.id, candidateID: february.id, at: february.scheduledStart!)
        let pending = try XCTUnwrap(selected.compactMap(\.proposal).first { $0.status == .pending && $0.terminalEffect?.taskID == february.id })
        let before = try fixture.tasks.allTasks()
        _ = try fixture.conversation.approve(proposalID: pending.id, at: february.scheduledStart!)
        XCTAssertEqual(try fixture.tasks.allTasks(), before)
        XCTAssertEqual(try fixture.conversation.allMessages().compactMap(\.proposal).first { $0.id == pending.id }?.status, .rejected)
        XCTAssertEqual(try fixture.repository.fetchTask(id: february.id).hasAdvancedRecurrence, false)
    }

    func testT20LegacyNonterminalStatusChangesDoNotNeedTerminalAuthority() throws {
        for status in [TaskStatus.pending, .waiting, .inProgress] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let operation = TaskOperation.setStatus(taskID: source.id, title: source.title, status: status, expectedStatus: source.status, expectedModifiedAt: source.modifiedAt)
            let pending = ConversationProposal(sourceText: "Historical safe status update", operations: [operation])
            try fixture.messages.save(ConversationMessage(role: .assistant, content: operation.preview, proposal: pending))
            _ = try fixture.conversation.approve(proposalID: pending.id, at: start)
            XCTAssertEqual(try fixture.repository.fetchTask(id: source.id).status, status)
            XCTAssertEqual(try fixture.tasks.allTasks().count, 1)
        }
    }

    func testT21PreviewDisclosesPossibleSuccessorWithoutFreezingItsDate() throws {
        for command in ["Mark Review report complete", "Cancel Review report"] {
            let fixture = try TerminalFixture(calendar: calendar)
            let source = try makeTask(fixture)
            let pending = try propose(fixture, command)
            let preview = pending.preview(for: pending.operations[0])
            XCTAssertTrue(preview.contains("may create"))
            XCTAssertTrue(preview.contains("approval time"))
            XCTAssertFalse(preview.contains("2027"))
            let late = start.addingTimeInterval(9 * 86_400)
            _ = try fixture.conversation.approve(proposalID: pending.id, at: late)
            let child = try XCTUnwrap(fixture.tasks.allTasks().first { $0.id != source.id })
            XCTAssertEqual(child.scheduledStart, start.addingTimeInterval(10 * 86_400))
        }
    }
}

@MainActor
private final class TerminalFixture {
    let container: ModelContainer
    let context: ModelContext
    let repository: SwiftDataTaskRepository
    let reads: TerminalReadFaultRepository
    let tasks: TaskService
    let messages: SwiftDataConversationRepository
    let conversation: ConversationService

    init(calendar: Calendar, storeURL: URL? = nil) throws {
        let store = try TaskModelContainer.make(isStoredInMemory: storeURL == nil, storeURL: storeURL)
        let modelContext = ModelContext(store)
        let taskRepository = SwiftDataTaskRepository(context: modelContext)
        let faultRepository = TerminalReadFaultRepository(base: taskRepository)
        let service = TaskService(repository: faultRepository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let conversationRepository = SwiftDataConversationRepository(context: modelContext)
        container = store
        context = modelContext
        repository = taskRepository
        reads = faultRepository
        tasks = service
        messages = conversationRepository
        conversation = ConversationService(taskService: service, repository: conversationRepository)
    }

    func series() throws -> [RecurrenceSeriesState] {
        try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()).map { $0.state() }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}

/// Inject only a series-read failure; task reads and real SwiftData writes keep
/// their production behavior, so a failed validation cannot masquerade as absence.
@MainActor
private final class TerminalReadFaultRepository: TaskRepository {
    let base: SwiftDataTaskRepository
    var failSeriesReads = false
    init(base: SwiftDataTaskRepository) { self.base = base }
    func fetchTasks() throws -> [LifeTask] { try base.fetchTasks() }
    func fetchTask(id: UUID) throws -> LifeTask { try base.fetchTask(id: id) }
    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? {
        if failSeriesReads { throw TaskRepositoryError.storage("Synthetic series read failure") }
        return try base.fetchRecurrenceSeries(id: id)
    }
    func save(_ task: LifeTask) throws { try base.save(task) }
    func save(_ tasks: [LifeTask]) throws { try base.save(tasks) }
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws { try base.save(tasks, recurrenceSeries: recurrenceSeries) }
    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws { try base.saveBatch(tasks, recurrenceSeries: recurrenceSeries) }
    func delete(id: UUID) throws { try base.delete(id: id) }
}

private struct TerminalFixtureInterpreter: TaskRequestInterpreting {
    let operations: [TaskOperation]
    func interpret(_ input: String, tasks: [LifeTask]) -> ConversationInterpretation {
        .proposal(ConversationProposal(sourceText: input, operations: operations), introduction: "Review explicit fixture operation")
    }
}
