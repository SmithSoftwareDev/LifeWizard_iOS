import Foundation
import SwiftData
import XCTest
@testable import LifeWizard

@MainActor
final class InboxTriageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }
    private var planner: InboxTriagePlanner { InboxTriagePlanner(calendar: calendar) }

    private func task(_ title: String, id: UUID = UUID(), status: TaskStatus = .pending,
                      due: Date? = nil, priority: TaskPriority = .normal,
                      organization: TaskOrganization = .inbox) throws -> LifeTask {
        try LifeTask(id: id, draft: TaskDraft(title: title, status: status, dueDate: due,
                                             priority: priority, organization: organization), createdAt: now)
    }

    private func submit(_ fixture: TriageFixture, _ command: String = "Review one Inbox task",
                        at date: Date? = nil,
                        expected: TypedClarificationExpectation? = nil) throws -> ConversationMessage {
        let oldIDs = Set(try fixture.messages.fetchMessages().map(\.id))
        let result = try fixture.conversation.submit(command, expectedClarification: expected, at: date ?? now)
        let responses = result.filter { !oldIDs.contains($0.id) && $0.role == .assistant }
        // Expiry can also emit a notice at the same injected timestamp. IDs,
        // rather than a timestamp tie's incidental fetch order, identify new replies.
        return try XCTUnwrap(responses.first { $0.content.hasPrefix("Inbox review:") } ?? responses.last)
    }

    private func proposal(_ fixture: TriageFixture, _ command: String, at date: Date? = nil) throws -> ConversationProposal {
        try XCTUnwrap(submit(fixture, command, at: date).proposal)
    }

    private func assertMove(_ proposal: ConversationProposal, task: LifeTask,
                            destination: TaskOrganization, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(proposal.status, .pending, file: file, line: line)
        XCTAssertEqual(proposal.operations, [.setOrganization(taskID: task.id, title: task.title,
            organization: destination, expectedOrganization: task.organization, expectedModifiedAt: task.modifiedAt)], file: file, line: line)
    }

    func testB01EmptyInboxIsPlainReadOnlyResponse() throws {
        let fixture = try TriageFixture(calendar: calendar)
        let before = try fixture.messages.fetchSession()
        let response = try submit(fixture)
        XCTAssertEqual(response.content, "There are no open Inbox tasks to review. No tasks were changed.")
        XCTAssertNil(response.proposal)
        XCTAssertEqual(try fixture.tasks.allTasks(), [])
        XCTAssertEqual(try fixture.messages.fetchSession(), before)
    }

    func testB02OnlyOpenInboxIncludingWaitingIsReviewed() throws {
        let candidates = try [task("Now", priority: .urgent, organization: .now),
                              task("Later", priority: .urgent, organization: .later),
                              task("Closed", status: .completed, priority: .urgent),
                              task("Cancelled", status: .cancelled, priority: .urgent),
                              task("Waiting", status: .waiting, priority: .high), task("Pending")]
        XCTAssertEqual(planner.selectedTask(tasks: candidates, now: now)?.title, "Waiting")
        XCTAssertTrue(planner.response(tasks: candidates, context: .init(), now: now).contains("Status: Waiting"))
        XCTAssertNil(planner.selectedTask(tasks: Array(candidates.prefix(4)), now: now))
    }

    func testB03PriorityDeadlineTitleAndIDOrderIsPermutationInvariant() throws {
        let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let deadline = now.addingTimeInterval(3_600)
        let winner = try task("alpha", id: firstID, due: deadline, priority: .high)
        let candidates = try [winner, task("ALPHA", id: secondID, due: deadline, priority: .high),
            task("Beta", due: deadline, priority: .high), task("Earlier", due: now, priority: .normal),
            task("Undated", priority: .high), task("Later due", due: deadline.addingTimeInterval(1), priority: .high)]
        for offset in candidates.indices {
            let rotated = Array(candidates[offset...]) + Array(candidates[..<offset])
            XCTAssertEqual(planner.selectedTask(tasks: rotated, now: now)?.id, winner.id)
            XCTAssertEqual(planner.selectedTask(tasks: Array(rotated.reversed()), now: now)?.id, winner.id)
        }
        XCTAssertEqual(planner.selectedTask(tasks: Array(candidates.dropFirst(4)), now: now)?.title, "Later due")
    }

    func testB04UnresolvedAndMissingReferencesAreGroundedAndBounded() throws {
        let fixture = try TriageFixture(calendar: calendar)
        let prerequisite = try fixture.tasks.create(draft: TaskDraft(title: "Await permit", status: .cancelled, organization: .later), at: now)
        let missing = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let missingParent = UUID()
        let draft = TaskDraft(title: "Build", parentTaskID: missingParent,
                              dependencyIDs: [prerequisite.id, missing])
        let source = try LifeTask(id: draft.id, draft: draft, createdAt: now)
        // Historical broken references are read, never repaired by triage.
        try fixture.repository.save(source)
        let before = try fixture.tasks.allTasks()
        let response = try submit(fixture)
        XCTAssertTrue(response.content.contains("Await permit (Cancelled)"))
        XCTAssertTrue(response.content.contains("a missing prerequisite (\(missing.uuidString))"))
        XCTAssertTrue(response.content.contains("Missing project (\(missingParent.uuidString))"))
        XCTAssertTrue(response.content.contains("prevent treating this task as ready"))
        XCTAssertEqual(try fixture.tasks.allTasks(), before)
        var expanded = source
        expanded.dependencyIDs += [UUID(), UUID()]
        XCTAssertTrue(planner.response(tasks: [expanded, prerequisite], context: .init(), now: now)
            .contains("and 1 more unresolved prerequisites"))
        let project = try task("Actual project", organization: .later)
        var child = source
        child.parentTaskID = project.id
        let grounded = planner.response(tasks: [child, prerequisite, project], context: .init(), now: now)
        XCTAssertTrue(grounded.contains("Project: Actual project."))
    }

    func testB05WaitingAndFutureStartUseInjectedSubmissionTime() throws {
        let fixture = try TriageFixture(calendar: calendar)
        let due = now.addingTimeInterval(200)
        let start = now.addingTimeInterval(100)
        let source = try fixture.tasks.create(draft: TaskDraft(title: "Future", dueDate: due, scheduledStart: start), at: now)
        let early = try submit(fixture)
        XCTAssertTrue(early.content.contains("future start"))
        XCTAssertTrue(early.content.contains("upcoming"))
        XCTAssertTrue(early.content.contains(due.formatted(date: .abbreviated, time: .shortened)))
        XCTAssertTrue(try submit(fixture, at: due).content.contains("due now"))
        let late = try submit(fixture, at: due.addingTimeInterval(1))
        XCTAssertTrue(late.content.contains("start time reached"))
        XCTAssertTrue(late.content.contains("overdue at this review"))
        _ = try fixture.tasks.setStatus(.waiting, for: source, at: due.addingTimeInterval(2))
        let waiting = try submit(fixture, at: due.addingTimeInterval(3))
        XCTAssertTrue(waiting.content.contains("Status: Waiting"))
        XCTAssertTrue(waiting.content.contains("remains available for Inbox review"))
    }

    func testB06KnownCapacityConflictAndUnknownRequirementsAreDistinct() throws {
        let fixture = try TriageFixture(calendar: calendar)
        let source = try fixture.tasks.create(draft: TaskDraft(title: "Long work", estimatedDurationMinutes: 60), at: now)
        try fixture.messages.saveSession(CapacityContext(availableMinutes: 15))
        let conflict = try submit(fixture)
        XCTAssertTrue(conflict.content.contains("Recorded requirements conflict"))
        XCTAssertTrue(conflict.content.contains("Recorded duration: 60 minutes"))
        var draft = source.draft
        draft.estimatedDurationMinutes = nil
        _ = try fixture.tasks.update(source, from: draft, at: now.addingTimeInterval(1))
        try fixture.messages.saveSession(CapacityContext(physicalEnergy: .low, mentalCapacity: .low,
            leavingHomePermitted: false, interactionPermitted: false, availableMinutes: 15, interruptionLikely: true))
        let unknown = try submit(fixture, at: now.addingTimeInterval(2))
        for value in ["Capacity fit is unverified", "estimated duration", "physical effort", "mental effort",
                      "leaving-home requirement", "interaction requirement", "interruptibility", "No estimates were inferred"] {
            XCTAssertTrue(unknown.content.contains(value), value)
        }
        XCTAssertFalse(unknown.content.contains("Recorded requirements conflict"))
        try fixture.messages.saveSession(.init())
        XCTAssertTrue(try submit(fixture).content.contains("No restrictions saved; current capacity is unknown"))
    }

    func testB07RationaleDescribesReviewPolicyRatherThanEarliestDeadline() throws {
        let tasks = try [task("High priority", due: now.addingTimeInterval(86_400), priority: .high),
                         task("Due first", due: now, priority: .normal)]
        let text = planner.response(tasks: tasks, context: .init(), now: now)
        XCTAssertTrue(text.hasPrefix("Inbox review: High priority\n"))
        XCTAssertTrue(text.contains("priority first, then deadline (undated last), then title and ID"))
        XCTAssertFalse(text.lowercased().contains("earliest"))
        XCTAssertFalse(text.lowercased().contains("nearest"))
    }

    func testB08RepeatedReviewPreservesTasksRecurrenceRemindersAndSession() throws {
        let fixture = try TriageFixture(calendar: calendar)
        let source = try fixture.tasks.create(draft: TaskDraft(title: "Daily", scheduledStart: now,
            recurrence: .init(frequency: .daily, interval: 1)), at: now)
        try fixture.reminders.save(LocalReminder(taskID: source.id,
            schedule: .oneTime(fireDate: now.addingTimeInterval(300), timeZoneIdentifier: "UTC"), updatedAt: now))
        let capacity = CapacityContext(physicalEnergy: .low, mentalCapacity: .medium, leavingHomePermitted: false,
            interactionPermitted: false, availableMinutes: 15, interruptionLikely: true, focusedTaskID: UUID())
        try fixture.messages.saveSession(capacity)
        let beforeTasks = try fixture.tasks.allTasks()
        let beforeSeries = try fixture.series()
        let beforeReminders = try fixture.reminders.fetchReminders()
        let beforeSettings = try fixture.reminders.fetchSettings()
        var mutations = 0
        fixture.tasks.setMutationHandler { mutations += 1 }
        let first = try submit(fixture)
        for _ in 0..<2 { XCTAssertEqual(try submit(fixture).content, first.content) }
        XCTAssertNil(first.proposal)
        XCTAssertEqual(try fixture.tasks.allTasks(), beforeTasks)
        XCTAssertEqual(try fixture.series(), beforeSeries)
        XCTAssertEqual(try fixture.reminders.fetchReminders(), beforeReminders)
        XCTAssertEqual(try fixture.reminders.fetchSettings(), beforeSettings)
        XCTAssertEqual(try fixture.messages.fetchSession(), capacity)
        XCTAssertEqual(try fixture.messages.fetchMessages().count, 6)
        XCTAssertEqual(mutations, 0)
    }

    func testB09MovesRequireApprovalAndRejectStaleIdentityDeletionOrOrganization() throws {
        for destination in [TaskOrganization.now, .later] {
            for change in ["none", "rename", "delete", "organization"] {
                let fixture = try TriageFixture(calendar: calendar)
                let source = try fixture.tasks.create(draft: TaskDraft(title: "Release!"), at: now)
                let pending = try proposal(fixture, "Put Release! in \(destination.displayName)")
                assertMove(pending, task: source, destination: destination)
                XCTAssertEqual(try fixture.repository.fetchTask(id: source.id), source)
                switch change {
                case "rename":
                    var draft = source.draft
                    draft.title = "Renamed"
                    _ = try fixture.tasks.update(source, from: draft, at: now.addingTimeInterval(1))
                case "delete": try fixture.tasks.delete(source)
                case "organization":
                    _ = try fixture.tasks.setOrganization(.now, for: source, at: now.addingTimeInterval(1))
                default: break
                }
                let before = try fixture.tasks.allTasks()
                _ = try fixture.conversation.approve(proposalID: pending.id, at: now.addingTimeInterval(10))
                let outcome = try XCTUnwrap(fixture.messages.fetchMessages().compactMap(\.proposal).first { $0.id == pending.id })
                XCTAssertEqual(outcome.status, change == "none" ? .approved : .rejected)
                if change != "none" { XCTAssertEqual(try fixture.tasks.allTasks(), before) }
            }
        }
    }

    func testB10ApprovedMovePreservesAllFieldsAndHistoricalTerminalCorrectionPolicy() throws {
        for completeBeforeApproval in [false, true] {
            let fixture = try TriageFixture(calendar: calendar)
            let parent = try fixture.tasks.create(draft: TaskDraft(title: "Project", organization: .later), at: now)
            let prerequisite = try fixture.tasks.create(draft: TaskDraft(title: "Prerequisite", status: .completed, organization: .later), at: now)
            let source = try fixture.tasks.create(draft: TaskDraft(title: "Daily", taskDescription: "Private description",
                dueDate: now.addingTimeInterval(3_600), scheduledStart: now, priority: .high,
                recurrence: .init(frequency: .daily, interval: 1), notes: "Private notes", parentTaskID: parent.id,
                dependencyIDs: [prerequisite.id], estimatedDurationMinutes: 10, physicalEffort: .low,
                mentalEffort: .medium, requiresLeavingHome: false, requiresInteraction: false, isInterruptible: true), at: now)
            try fixture.reminders.save(LocalReminder(taskID: source.id, schedule: .daily(time: try ReminderTime(hour: 9, minute: 0)), updatedAt: now))
            let pending = try proposal(fixture, "Put Daily in Later")
            if completeBeforeApproval {
                _ = try fixture.tasks.setStatus(.completed, for: source, at: now.addingTimeInterval(5))
            }
            let before = try fixture.tasks.allTasks()
            let series = try fixture.series()
            let reminders = try fixture.reminders.fetchReminders()
            _ = try fixture.conversation.approve(proposalID: pending.id, at: now.addingTimeInterval(10))
            var expected = try XCTUnwrap(before.first { $0.id == source.id })
            expected.organization = .later
            expected.modifiedAt = now.addingTimeInterval(10)
            XCTAssertEqual(try fixture.repository.fetchTask(id: source.id), expected)
            XCTAssertEqual(try fixture.tasks.allTasks().filter { $0.id != source.id }, before.filter { $0.id != source.id })
            XCTAssertEqual(try fixture.series(), series)
            XCTAssertEqual(try fixture.reminders.fetchReminders(), reminders)
            XCTAssertThrowsError(try fixture.conversation.approve(proposalID: pending.id))
        }
    }

    func testB11DiskReopenReadsLatestTasksAndCapacityWithoutCursor() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let selectedID: UUID
        do {
            let fixture = try TriageFixture(calendar: calendar, storeURL: url)
            selectedID = try fixture.tasks.create(draft: TaskDraft(title: "First", priority: .high), at: now).id
            _ = try fixture.tasks.create(draft: TaskDraft(title: "Second", estimatedDurationMinutes: 40), at: now)
            XCTAssertTrue(try submit(fixture).content.hasPrefix("Inbox review: First\n"))
        }
        let reopened = try TriageFixture(calendar: calendar, storeURL: url)
        XCTAssertTrue(try submit(reopened).content.hasPrefix("Inbox review: First\n"))
        let first = try reopened.repository.fetchTask(id: selectedID)
        _ = try reopened.tasks.setOrganization(.now, for: first, at: now.addingTimeInterval(1))
        try reopened.messages.saveSession(CapacityContext(availableMinutes: 15))
        let fresh = try submit(reopened, at: now.addingTimeInterval(2))
        XCTAssertTrue(fresh.content.hasPrefix("Inbox review: Second\n"))
        XCTAssertTrue(fresh.content.contains("Recorded requirements conflict"))
        XCTAssertTrue(try reopened.messages.fetchMessages().allSatisfy { $0.proposal == nil })
    }

    func testB12NarrowGrammarAndExistingCommandPrecedence() throws {
        let interpreter = OfflineTaskInterpreter(calendar: calendar)
        for command in ["Review one Inbox task", "Triage my Inbox", "Help me triage Inbox", "  TRIAGE MY INBOX!  "] {
            guard case .inboxTriageRequest = interpreter.interpret(command, tasks: []) else { return XCTFail(command) }
        }
        for command in ["Review Inbox", "Review one Inbox task next", "Triage my Inbox and move it", "Next", "Skip"] {
            if case .inboxTriageRequest = interpreter.interpret(command, tasks: []) { XCTFail(command) }
        }
        let tasks = try [task("Inbox"), task("Now"), task("Later"), task("Project")]
        for command in ["Show Inbox", "Show Review", "Show Later"] {
            guard case .response = interpreter.interpret(command, tasks: tasks) else { return XCTFail(command) }
        }
        guard case .pause = interpreter.interpret("Later", tasks: tasks) else { return XCTFail("Later must pause") }
        for command in ["Put Inbox in Now", "Put Now in Later", "Put Later in Now",
                        "Add \"Read in bed\" | priority: high", "Remind me in 10 minutes to Inbox",
                        "Move Inbox under Project"] {
            guard case .proposal = interpreter.interpret(command, tasks: tasks) else { return XCTFail(command) }
        }
    }

    func testB13PausedTriageDoesNotResumeAndShowInboxRemainsIndependent() throws {
        let fixture = try TriageFixture(calendar: calendar)
        _ = try fixture.tasks.create(draft: TaskDraft(title: "Private task"), at: now)
        let context = CapacityContext(availableMinutes: 15, isPaused: true, focusedTaskID: UUID())
        try fixture.messages.saveSession(context)
        let response = try submit(fixture)
        XCTAssertTrue(response.content.contains("Conversation is paused. Say Continue"))
        XCTAssertFalse(response.content.contains("Private task"))
        XCTAssertNil(response.proposal)
        let listing = try submit(fixture, "Show Inbox", at: now.addingTimeInterval(1))
        XCTAssertTrue(listing.content.contains("Private task"))
        XCTAssertEqual(try fixture.messages.fetchSession(), context)
    }

    func testB14DuplicateTitlesRequireBoundedIDAndVersionCheckedClarification() throws {
        for stale in [false, true] {
            let fixture = try TriageFixture(calendar: calendar)
            let first = try fixture.tasks.create(draft: TaskDraft(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, title: "Release!"), at: now)
            let second = try fixture.tasks.create(draft: TaskDraft(title: "Release!"), at: now)
            let review = try submit(fixture)
            XCTAssertTrue(review.content.contains("matches multiple tasks"))
            XCTAssertTrue(review.content.contains("does not uniquely target a move"))
            XCTAssertNil(try submit(fixture, "Put Release! in Now", at: now.addingTimeInterval(1)).proposal)
            let clarification = try XCTUnwrap(fixture.messages.fetchSession().activeClarification)
            XCTAssertEqual(Set(clarification.candidates.map(\.id)), Set([first.id, second.id]))
            XCTAssertEqual(clarification.intent, .setOrganization(.now))
            if stale {
                var draft = first.draft
                draft.title = "Changed"
                _ = try fixture.tasks.update(first, from: draft, at: now.addingTimeInterval(2))
            }
            let before = try fixture.tasks.allTasks()
            let selected = try fixture.conversation.selectClarification(clarificationID: clarification.id, candidateID: first.id, at: now.addingTimeInterval(3))
            let pending = selected.compactMap(\.proposal).first { $0.status == .pending }
            if stale { XCTAssertNil(pending) }
            else { assertMove(try XCTUnwrap(pending), task: first, destination: .now) }
            XCTAssertEqual(try fixture.tasks.allTasks(), before)
        }
    }

    func testB15RepeatedReviewDoesNotRotateButApprovedMoveChangesFreshSelection() throws {
        let fixture = try TriageFixture(calendar: calendar)
        _ = try fixture.tasks.create(draft: TaskDraft(title: "Alpha"), at: now)
        _ = try fixture.tasks.create(draft: TaskDraft(title: "Beta"), at: now)
        for index in 0..<2 {
            XCTAssertTrue(try submit(fixture, at: now.addingTimeInterval(Double(index))).content.hasPrefix("Inbox review: Alpha\n"))
        }
        let pending = try proposal(fixture, "Put Alpha in Now", at: now.addingTimeInterval(3))
        _ = try fixture.conversation.approve(proposalID: pending.id, at: now.addingTimeInterval(4))
        XCTAssertTrue(try submit(fixture, at: now.addingTimeInterval(5)).content.hasPrefix("Inbox review: Beta\n"))
    }

    func testB16TriageSupersedesClarificationEvenWhenPhraseIsACandidateTitle() throws {
        for mode in ["noExpectation", "matching", "staleExpectation", "expired"] {
            let fixture = try TriageFixture(calendar: calendar)
            let source = try fixture.tasks.create(draft: TaskDraft(title: "Review one Inbox task"), at: now)
            let other = try fixture.tasks.create(draft: TaskDraft(title: "Review another task"), at: now)
            let clarification = ConversationClarification(sourceText: "Mark Review complete", intent: .complete,
                candidates: [ClarificationCandidate(task: source), ClarificationCandidate(task: other)],
                createdAt: mode == "expired" ? now.addingTimeInterval(-90_000) : now)
            let context = CapacityContext(mentalCapacity: .low, availableMinutes: 15, focusedTaskID: other.id, activeClarification: clarification)
            try fixture.messages.saveSession(context)
            let expected: TypedClarificationExpectation?
            if mode == "matching" || mode == "expired" { expected = clarification.typedResponseExpectation }
            else if mode == "staleExpectation" {
                expected = ConversationClarification(sourceText: "Old", intent: .complete, candidates: [ClarificationCandidate(task: source)], createdAt: now).typedResponseExpectation
            } else { expected = nil }
            let before = try fixture.tasks.allTasks()
            let response = try submit(fixture, expected: expected)
            XCTAssertTrue(response.content.hasPrefix("Inbox review:"), mode)
            XCTAssertNil(response.proposal)
            var wanted = context
            wanted.activeClarification = nil
            XCTAssertEqual(try fixture.messages.fetchSession(), wanted)
            _ = try fixture.conversation.selectClarification(clarificationID: clarification.id, candidateID: source.id, at: now.addingTimeInterval(10))
            XCTAssertEqual(try fixture.tasks.allTasks(), before)
            XCTAssertTrue(try fixture.messages.fetchMessages().allSatisfy { $0.proposal == nil })
        }
    }

    func testB17GuidanceUsesActualLiteralParserWithoutInventedQuotationSupport() throws {
        for title in ["Release!", "Release", "\"Quoted\"", "Box under bed", "Put in Later", "Inbox", "Now", "Later", "Don’t forget"] {
            let fixture = try TriageFixture(calendar: calendar)
            let source = try fixture.tasks.create(draft: TaskDraft(title: title), at: now)
            if title == "Release!" { _ = try fixture.tasks.create(draft: TaskDraft(title: "Release", organization: .later), at: now) }
            let review = try submit(fixture)
            for destination in [TaskOrganization.now, .later] {
                let command = "Put \(title) in \(destination.displayName)"
                XCTAssertTrue(review.content.components(separatedBy: "\n").contains(command), title)
                assertMove(try proposal(fixture, command, at: now.addingTimeInterval(1)), task: source, destination: destination)
            }
            if title == "Release!" {
                XCTAssertFalse(review.content.contains("Put \"Release!\""))
                let gratuitous = try submit(fixture, "Put \"Release!\" in Now", at: now.addingTimeInterval(2))
                XCTAssertNil(gratuitous.proposal)
            }
        }
        for title in ["it", "Line\nbreak"] {
            let fixture = try TriageFixture(calendar: calendar)
            _ = try fixture.tasks.create(draft: TaskDraft(title: title), at: now)
            let review = try submit(fixture)
            XCTAssertTrue(review.content.contains("Use Organize to select the task explicitly"))
            XCTAssertFalse(review.content.contains("To request a move"))
        }
        let crowded = try TriageFixture(calendar: calendar)
        for _ in 0...ConversationClarification.maximumCandidateCount {
            _ = try crowded.tasks.create(draft: TaskDraft(title: "Duplicate"), at: now)
        }
        XCTAssertTrue(try submit(crowded).content.contains("Use Organize to select the task explicitly"))
    }
}

@MainActor
private final class TriageFixture {
    let container: ModelContainer
    let context: ModelContext
    let repository: SwiftDataTaskRepository
    let tasks: TaskService
    let messages: SwiftDataConversationRepository
    let reminders: SwiftDataReminderRepository
    let conversation: ConversationService

    init(calendar: Calendar, storeURL: URL? = nil) throws {
        let store = try TaskModelContainer.make(isStoredInMemory: storeURL == nil, storeURL: storeURL)
        let modelContext = ModelContext(store)
        let taskRepository = SwiftDataTaskRepository(context: modelContext)
        let service = TaskService(repository: taskRepository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let conversationRepository = SwiftDataConversationRepository(context: modelContext)
        container = store
        context = modelContext
        repository = taskRepository
        tasks = service
        messages = conversationRepository
        reminders = SwiftDataReminderRepository(context: modelContext)
        conversation = ConversationService(taskService: service, repository: conversationRepository,
            interpreter: OfflineTaskInterpreter(calendar: calendar))
    }

    func series() throws -> [RecurrenceSeriesState] {
        try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()).map { $0.state() }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }
}
