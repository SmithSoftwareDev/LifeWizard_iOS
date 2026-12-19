import XCTest
import SwiftData
@testable import LifeWizard

@MainActor
final class PostAstraIntegrityTests: XCTestCase {
    private func calendar(_ zone: String = "UTC") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func proposal(_ input: String, tasks: [LifeTask], interpreter: OfflineTaskInterpreter = OfflineTaskInterpreter()) throws -> ConversationProposal {
        guard case let .proposal(value, _) = interpreter.interpret(input, tasks: tasks) else {
            XCTFail("Expected proposal: \(input)")
            throw TaskRepositoryError.invalidStoredData
        }
        return value
    }

    private func services(storeURL: URL? = nil) throws -> (ModelContainer, SwiftDataTaskRepository, TaskService, SwiftDataConversationRepository, ConversationService) {
        let container = try TaskModelContainer.make(isStoredInMemory: storeURL == nil, storeURL: storeURL)
        let context = ModelContext(container)
        let repository = SwiftDataTaskRepository(context: context)
        let tasks = TaskService(repository: repository)
        let messages = SwiftDataConversationRepository(context: context)
        return (container, repository, tasks, messages, ConversationService(taskService: tasks, repository: messages))
    }

    func testPunctuationSensitiveIdentityPrecedesFriendlyAndMorphologicalMatches() throws {
        let plain = try LifeTask(draft: TaskDraft(title: "Release"))
        let punctuated = try LifeTask(draft: TaskDraft(title: "Release!"))
        let leading = try LifeTask(draft: TaskDraft(title: "!Release"))
        let tasks = [plain, punctuated, leading]
        for (input, expectedID) in [("Delete Release!", punctuated.id), ("Delete Release", plain.id), ("Delete !Release", leading.id)] {
            guard case let .delete(id, _, _) = try XCTUnwrap(proposal(input, tasks: tasks).operations.first) else { return XCTFail("Missing delete") }
            XCTAssertEqual(id, expectedID)
        }
        for (input, expectedID) in [("Mark Release! complete.", punctuated.id), ("I finished Release!", punctuated.id), ("Mark !Release complete", leading.id)] {
            guard case let .complete(id, _, _, _) = try XCTUnwrap(proposal(input, tasks: tasks).operations.first) else { return XCTFail("Missing completion") }
            XCTAssertEqual(id, expectedID)
        }
        guard case let .updatePriority(id, _, _, _, _) = try XCTUnwrap(proposal("Make !Release urgent.", tasks: tasks).operations.first) else { return XCTFail("Missing priority") }
        XCTAssertEqual(id, leading.id)
        guard case let .delete(fallbackID, _, _) = try XCTUnwrap(proposal("Delete Release.", tasks: [plain]).operations.first) else { return XCTFail("Missing sentence fallback") }
        XCTAssertEqual(fallbackID, plain.id)
        let duplicate = try LifeTask(draft: TaskDraft(title: "Release!"))
        guard case .response = OfflineTaskInterpreter().interpret("Delete Release!", tasks: tasks + [duplicate]) else { return XCTFail("Duplicate exact identities must not select a task") }
    }

    func testStrictCapturedPunctuationTitleRoundTripsThroughApprovedDeletion() throws {
        let (_, _, tasks, _, conversation) = try services()
        for input in [#"Add "Release""#, #"Add "Release!""#] {
            let pending = try XCTUnwrap(conversation.submit(input).last?.proposal)
            _ = try conversation.approve(proposalID: pending.id)
        }
        let before = try tasks.allTasks()
        let pending = try XCTUnwrap(conversation.submit("Delete Release!").last?.proposal)
        XCTAssertEqual(try tasks.allTasks(), before)
        _ = try conversation.approve(proposalID: pending.id)
        XCTAssertEqual(try tasks.allTasks().map(\.title), ["Release"])
    }

    func testOneFreshTimezoneSnapshotPerCommandAndNoReparseAtApproval() throws {
        let container = try TaskModelContainer.make(isStoredInMemory: true)
        let context = ModelContext(container)
        let tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
        let messages = SwiftDataConversationRepository(context: context)
        let now = calendar().date(from: DateComponents(year: 2026, month: 10, day: 16, hour: 5))!
        var current = calendar("America/Chicago")
        var snapshots = 0
        let interpreter = OfflineTaskInterpreter(now: { now }, calendarProvider: { snapshots += 1; return current })
        let conversation = ConversationService(taskService: tasks, repository: messages, interpreter: interpreter)
        let first = try XCTUnwrap(conversation.submit(#"Add "Chicago call" | start: tomorrow at 9 AM"#).last?.proposal)
        guard case let .create(firstDraft) = first.operations[0] else { return XCTFail("Missing create") }
        XCTAssertEqual(firstDraft.scheduledStart, current.date(from: DateComponents(year: 2026, month: 10, day: 17, hour: 9)))
        current = calendar("America/Los_Angeles") // Still October 15 locally.
        let second = try XCTUnwrap(conversation.submit(#"Add "LA call" | start: tomorrow at 9 AM"#).last?.proposal)
        guard case let .create(secondDraft) = second.operations[0] else { return XCTFail("Missing create") }
        XCTAssertEqual(secondDraft.scheduledStart, current.date(from: DateComponents(year: 2026, month: 10, day: 16, hour: 9)))
        XCTAssertEqual(snapshots, 2)
        XCTAssertTrue(try tasks.allTasks().isEmpty)
        _ = try conversation.approve(proposalID: first.id)
        XCTAssertEqual(try XCTUnwrap(tasks.allTasks().first).scheduledStart, firstDraft.scheduledStart)
        XCTAssertEqual(snapshots, 2, "Approval must not consult a new calendar or reparse")
        let legacy = try proposal("Set Chicago call deadline to tomorrow at 9 AM", tasks: tasks.allTasks(), interpreter: interpreter)
        guard case let .setDeadline(_, _, due, _, _) = legacy.operations[0] else { return XCTFail("Missing legacy date operation") }
        XCTAssertEqual(due, secondDraft.scheduledStart)
        XCTAssertEqual(snapshots, 3)
    }

    func testEachCapacityClearCommandChangesOnlyItsRequestedRestriction() throws {
        let focus = UUID()
        let original = CapacityContext(physicalEnergy: .low, mentalCapacity: .medium, leavingHomePermitted: false, interactionPermitted: false, availableMinutes: 15, interruptionLikely: true, isPaused: true, focusedTaskID: focus)
        let fixtures: [(String, CapacityRestriction)] = [
            ("Clear physical energy", .physicalEnergy), ("Clear mental capacity", .mentalCapacity),
            ("Clear leaving home restriction", .leavingHome), ("Clear interaction restriction", .interaction),
            ("Clear available time", .availableMinutes), ("Clear interruption restriction", .interruptions)
        ]
        for (input, restriction) in fixtures {
            guard case let .capacityUpdate(update, _) = OfflineTaskInterpreter().interpret(input, tasks: []) else { return XCTFail("Missing clear: \(input)") }
            var expected = original
            switch restriction {
            case .physicalEnergy: expected.physicalEnergy = nil
            case .mentalCapacity: expected.mentalCapacity = nil
            case .leavingHome: expected.leavingHomePermitted = nil
            case .interaction: expected.interactionPermitted = nil
            case .availableMinutes: expected.availableMinutes = nil
            case .interruptions: expected.interruptionLikely = nil
            }
            XCTAssertEqual(update.applying(to: original), expected, input)
        }
        for input in ["Clear capacity restrictions except time", "Clear available time and do something unsupported"] {
            if case .capacityUpdate = OfflineTaskInterpreter().interpret(input, tasks: []) { XCTFail("Partial reset: \(input)") }
        }
    }

    func testCapacityResetPersistsWithoutChangingTasksFocusOrPause() throws {
        let (_, _, tasks, messages, conversation) = try services()
        let task = try tasks.create(draft: TaskDraft(title: "Unknown interruptibility"))
        try messages.saveSession(CapacityContext(physicalEnergy: .low, mentalCapacity: .low, leavingHomePermitted: false, interactionPermitted: false, availableMinutes: 10, interruptionLikely: true, isPaused: true, focusedTaskID: task.id))
        _ = try conversation.submit("Clear capacity restrictions")
        let restarted = ConversationService(taskService: tasks, repository: messages)
        XCTAssertEqual(try restarted.currentCapacity(), CapacityContext(isPaused: true, focusedTaskID: task.id))
        XCTAssertEqual(try tasks.allTasks(), [task])
        _ = try restarted.submit("Continue")
        guard case let .task(selected, _) = NextActionSelector().select(from: [task], using: try restarted.currentCapacity()) else { return XCTFail("Reset must restore unrestricted eligibility") }
        XCTAssertEqual(selected.id, task.id)
    }

    func testRecommendationKeepsNowAndPriorityRankingWithoutFalseNearestClaim() throws {
        let now = Date(timeIntervalSinceReferenceDate: 100_000)
        let soon = try LifeTask(draft: TaskDraft(title: "Soon", dueDate: now.addingTimeInterval(86_400)))
        let preferred = try LifeTask(draft: TaskDraft(title: "Now task", dueDate: now.addingTimeInterval(30 * 86_400), organization: .now))
        for input in [[soon, preferred], [preferred, soon]] {
            guard case let .task(selected, explanation) = NextActionSelector().select(from: input, using: CapacityContext(), now: now) else { return XCTFail("Missing suggestion") }
            XCTAssertEqual(selected.id, preferred.id)
            XCTAssertTrue(explanation.contains("it is in Now"))
            XCTAssertFalse(explanation.contains("nearest"))
        }
        let high = try LifeTask(draft: TaskDraft(title: "High", dueDate: now.addingTimeInterval(30 * 86_400), priority: .high))
        guard case let .task(selected, explanation) = NextActionSelector().select(from: [soon, high], using: CapacityContext(), now: now) else { return XCTFail("Missing high-priority suggestion") }
        XCTAssertEqual(selected.id, high.id)
        XCTAssertTrue(explanation.contains("has a deadline"))
        XCTAssertTrue(explanation.contains("has high priority"))
        XCTAssertFalse(explanation.contains("nearest"))
    }

    func testDependencyApprovalRejectsRenamedOrDeletedReferencesWithoutMutation() throws {
        for scenario in ["renameAdded", "deleteAdded", "renameExisting", "renameRemoved", "deleteRemoved"] {
            let (_, repository, tasks, _, conversation) = try services()
            let existing = try tasks.create(draft: TaskDraft(title: "Existing approval"))
            let added = try tasks.create(draft: TaskDraft(title: "Legal approval"))
            let target = try tasks.create(draft: TaskDraft(title: "Submit report", dependencyIDs: [existing.id]))
            let removing = scenario.hasSuffix("Removed")
            let input = removing ? "Remove dependency on Existing approval from Submit report" : "Make Submit report depend on Legal approval"
            let pending = try XCTUnwrap(conversation.submit(input).last?.proposal)
            XCTAssertEqual(try repository.fetchTask(id: target.id), target)
            let changed = scenario.hasSuffix("Added") ? added : existing
            if scenario.hasPrefix("delete") {
                // Model an independently removed stored reference, including
                // historical graph damage the normal delete service forbids.
                try repository.delete(id: changed.id)
            } else {
                var draft = changed.draft
                draft.title = "Changed prerequisite meaning"
                _ = try tasks.update(changed, from: draft, at: changed.modifiedAt.addingTimeInterval(1))
            }
            let before = try tasks.allTasks()
            let result = try conversation.approve(proposalID: pending.id)
            XCTAssertEqual(result.first { $0.proposal?.id == pending.id }?.proposal?.status, .rejected, scenario)
            XCTAssertEqual(try tasks.allTasks(), before, scenario)
            XCTAssertThrowsError(try conversation.approve(proposalID: pending.id))
        }
    }

    func testGuardedDependenciesPersistAcrossDiskRelaunchAndExecuteOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let pendingID: UUID
        let targetID: UUID
        let prerequisiteID: UUID
        do {
            let (_, _, tasks, _, conversation) = try services(storeURL: url)
            let prerequisite = try tasks.create(draft: TaskDraft(title: "Legal approval"))
            let target = try tasks.create(draft: TaskDraft(title: "Submit report"))
            let pending = try XCTUnwrap(conversation.submit("Make Submit report depend on Legal approval").last?.proposal)
            XCTAssertEqual(try tasks.allTasks().first { $0.id == target.id }?.dependencyIDs, [])
            XCTAssertEqual(try JSONDecoder().decode(ConversationProposal.self, from: JSONEncoder().encode(pending)), pending)
            pendingID = pending.id
            targetID = target.id
            prerequisiteID = prerequisite.id
        }
        let (_, repository, _, _, conversation) = try services(storeURL: url)
        _ = try conversation.approve(proposalID: pendingID)
        XCTAssertEqual(try repository.fetchTask(id: targetID).dependencyIDs, [prerequisiteID])
        XCTAssertThrowsError(try conversation.approve(proposalID: pendingID))
    }

    func testHistoricalDependencyProposalDecodesButRequiresReentry() throws {
        let data = Data(#"{"setDependencies":{"taskID":"00000000-0000-0000-0000-000000000901","title":"Historical report","dependencyIDs":[],"dependencyTitles":[],"expectedModifiedAt":0}}"#.utf8)
        let operation = try JSONDecoder().decode(TaskOperation.self, from: data)
        XCTAssertEqual(try JSONDecoder().decode(TaskOperation.self, from: JSONEncoder().encode(operation)), operation)
        let (_, _, tasks, messages, conversation) = try services()
        let task = try tasks.create(draft: TaskDraft(id: UUID(uuidString: "00000000-0000-0000-0000-000000000901")!, title: "Historical report"), at: Date(timeIntervalSinceReferenceDate: 0))
        let pending = ConversationProposal(sourceText: "Historical command", operations: [operation])
        try messages.save(ConversationMessage(role: .assistant, content: operation.preview, proposal: pending))
        let result = try conversation.approve(proposalID: pending.id)
        XCTAssertEqual(result.first { $0.proposal?.id == pending.id }?.proposal?.status, .rejected)
        XCTAssertTrue(result.last?.content.contains("resubmit") == true)
        XCTAssertEqual(try tasks.allTasks(), [task])
    }

    func testGuardedDependencyMissingSnapshotFailsDecoding() throws {
        let data = Data(#"{"setDependenciesGuarded":{"taskID":"00000000-0000-0000-0000-000000000901","title":"Report","dependencyIDs":[],"expectedModifiedAt":0}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(TaskOperation.self, from: data))
    }

    func testAmbiguousMonthlyDeadlineRemainsUnchangedAcrossDiskRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let februaryID: UUID
        let before: [LifeTask]
        do {
            let (_, repository, _, _, _) = try services(storeURL: url)
            let tasks = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar()))
            let start = calendar().date(from: DateComponents(year: 2027, month: 1, day: 30, hour: 9))!
            let due = calendar().date(from: DateComponents(year: 2027, month: 1, day: 31, hour: 17))!
            let source = try tasks.create(draft: TaskDraft(title: "Persistent monthly anchors", dueDate: due, scheduledStart: start, recurrence: .init(frequency: .monthly, interval: 1)), at: start)
            _ = try tasks.setStatus(.completed, for: source, at: start)
            februaryID = try XCTUnwrap(tasks.allTasks().first { $0.status.isOpen }).id
            before = try tasks.allTasks()
        }
        let (_, repository, _, _, _) = try services(storeURL: url)
        let tasks = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar()))
        let february = try repository.fetchTask(id: februaryID)
        XCTAssertThrowsError(try tasks.setStatus(.completed, for: february, at: february.scheduledStart!)) {
            XCTAssertEqual($0 as? RecurrenceError, .ambiguousSecondaryMonthlyAnchor)
        }
        XCTAssertEqual(try tasks.allTasks(), before)
        XCTAssertEqual(try repository.fetchTask(id: februaryID).hasAdvancedRecurrence, false)
    }
}
