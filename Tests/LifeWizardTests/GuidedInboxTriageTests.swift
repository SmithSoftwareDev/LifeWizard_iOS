import Foundation
import SwiftData
import XCTest
@testable import LifeWizard

@MainActor
final class GuidedInboxTriageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    private func session(_ ids: [UUID], current: UUID? = nil) throws -> InboxTriageSession {
        try InboxTriageSession(currentTaskID: try XCTUnwrap(current ?? ids.last), visitedTaskIDs: ids)
    }

    func testG01EmptyStartClearsOldCursorAtomicallyButPausedStartDoesNot() throws {
        let control = ControllableConversationRepository()
        let f = try GuidedFixture(calendar: calendar, messages: control)
        let empty = try f.send("Start Inbox triage")
        XCTAssertTrue(empty.content.contains("no open Inbox tasks"))
        XCTAssertNil(empty.proposal)
        XCTAssertNil(control.session.guidedInboxSession)
        let source = try f.create(TaskDraft(title: "Former Inbox task"))
        let old = try session([source.id])
        _ = try f.tasks.setOrganization(.later, for: source, at: f.nextDate())
        let tasks = try f.tasks.allTasks()
        control.session = CapacityContext(availableMinutes: 15, guidedInboxSession: old)
        control.failPairedSaves = true
        XCTAssertThrowsError(try f.send("Start Inbox triage"))
        XCTAssertEqual(control.session.guidedInboxSession, old)
        control.failPairedSaves = false
        _ = try f.send("Start Inbox triage")
        XCTAssertNil(control.session.guidedInboxSession)
        XCTAssertEqual(control.session.availableMinutes, 15)
        XCTAssertEqual(control.pairedSaveCount, 1)
        control.session.guidedInboxSession = old
        control.session.isPaused = true
        let before = control.session
        XCTAssertTrue(try f.send("Start Inbox triage").content.contains("paused"))
        XCTAssertEqual(control.session, before)
        XCTAssertEqual(try f.tasks.allTasks(), tasks)
    }

    func testG02StartUsesSharedDeterministicRankingAcrossFetchPermutations() throws {
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let drafts = [TaskDraft(id: first, title: "alpha", dueDate: now, priority: .high),
            TaskDraft(id: second, title: "ALPHA", dueDate: now, priority: .high),
            TaskDraft(title: "Beta", dueDate: now, priority: .high),
            TaskDraft(title: "Undated", priority: .high),
            TaskDraft(title: "Earlier", dueDate: now.addingTimeInterval(-100), priority: .normal),
            TaskDraft(title: "Terminal", status: .completed, priority: .urgent),
            TaskDraft(title: "Now", priority: .urgent, organization: .now)]
        let tasks = try drafts.map { try LifeTask(id: $0.id, draft: $0, createdAt: now) }
        let planner = InboxTriagePlanner(calendar: calendar)
        for offset in tasks.indices {
            let rotated = Array(tasks[offset...]) + Array(tasks[..<offset])
            for permutation in [rotated, Array(rotated.reversed())] {
                let transition = try planner.guidedTransition(.start, tasks: permutation, context: .init(), now: now)
                XCTAssertEqual(transition.session?.currentTaskID, first)
                XCTAssertEqual(transition.session?.currentTaskID, planner.selectedTask(tasks: permutation, now: now)?.id)
                XCTAssertEqual(transition.session?.visitedTaskIDs, [first])
                XCTAssertTrue(transition.message.hasPrefix("Inbox review: alpha\n"))
            }
        }
    }

    func testG03NextVisitsDuplicateTitlesByUniqueIDAndExhaustionDoesNotWriteCursor() throws {
        let control = ControllableConversationRepository()
        let f = try GuidedFixture(calendar: calendar, messages: control)
        let a = try f.create(TaskDraft(title: "Same"))
        let b = try f.create(TaskDraft(title: "Same"))
        _ = try f.send("Start Inbox triage")
        let first = try f.current()
        _ = try f.send("Next Inbox task")
        let next = try f.current()
        XCTAssertEqual(Set(next.visitedTaskIDs), Set([a.id, b.id]))
        XCTAssertNotEqual(next.currentTaskID, first.currentTaskID)
        XCTAssertEqual(next.id, first.id)
        let writes = control.sessionSaveCount
        for _ in 0..<3 {
            XCTAssertTrue(try f.send("Next Inbox task").content.contains("All currently open Inbox tasks"))
            XCTAssertEqual(try f.current(), next)
        }
        XCTAssertEqual(control.sessionSaveCount, writes)
    }

    func testG04RestartUsesNewIdentityAndRankingWhileOneShotDoesNotConsumeSession() throws {
        let f = try GuidedFixture(calendar: calendar)
        let a = try f.create(TaskDraft(title: "Alpha"))
        let b = try f.create(TaskDraft(title: "Beta"))
        _ = try f.send("Start Inbox triage")
        _ = try f.send("Next Inbox task")
        let before = try f.current()
        for command in ["Review one Inbox task", "Triage my Inbox", "Help me triage Inbox"] {
            XCTAssertTrue(try f.send(command).content.hasPrefix("Inbox review: Alpha\n"))
            XCTAssertEqual(try f.current(), before)
        }
        var draft = b.draft
        draft.priority = .urgent
        _ = try f.tasks.update(b, from: draft, at: f.nextDate())
        _ = try f.send("Start Inbox triage")
        let restarted = try f.current()
        XCTAssertNotEqual(restarted.id, before.id)
        XCTAssertEqual(restarted.visitedTaskIDs, [b.id])
        XCTAssertFalse(restarted.visitedTaskIDs.contains(a.id))
    }

    func testG05ShowUsesAuthoritativeCurrentIDAndFreshContextWithoutAdvancement() throws {
        let f = try GuidedFixture(calendar: calendar)
        let prerequisite = try f.create(TaskDraft(title: "Permit", organization: .later))
        let a = try f.create(TaskDraft(title: "Alpha", estimatedDurationMinutes: 40))
        _ = try f.send("Start Inbox triage")
        let before = try f.current()
        var draft = a.draft
        draft.title = "Renamed current task"
        draft.dueDate = now.addingTimeInterval(100)
        draft.scheduledStart = now.addingTimeInterval(50)
        draft.dependencyIDs = [prerequisite.id]
        _ = try f.tasks.update(a, from: draft, at: f.nextDate())
        _ = try f.create(TaskDraft(title: "Higher ranked", priority: .urgent))
        var context = try f.messages.fetchSession()
        context.availableMinutes = 15
        try f.messages.saveSession(context)
        for _ in 0..<2 {
            let response = try f.send("Show current Inbox task", at: now.addingTimeInterval(200))
            XCTAssertTrue(response.content.hasPrefix("Inbox review: Renamed current task\n"))
            for phrase in ["Permit (Pending)", "overdue at this review", "start time reached", "15 available minutes", "Recorded duration: 40 minutes", "Guided review:"] {
                XCTAssertTrue(response.content.contains(phrase), phrase)
            }
            XCTAssertFalse(response.content.contains("Repeated reviews can show the same task"))
            XCTAssertEqual(try f.current(), before)
            XCTAssertNil(response.proposal)
        }
    }

    func testG06StaleCurrentNeverReassignsAndNextPreservesVisitedHistory() throws {
        for change in ["delete", "complete", "cancel", "move"] {
            let f = try GuidedFixture(calendar: calendar)
            let a = try f.create(TaskDraft(title: "Alpha"))
            let b = try f.create(TaskDraft(title: "Beta"))
            _ = try f.send("Start Inbox triage")
            let before = try f.current()
            switch change {
            case "delete": try f.tasks.delete(a)
            case "complete": _ = try f.tasks.setStatus(.completed, for: a, at: f.nextDate())
            case "cancel": _ = try f.tasks.setStatus(.cancelled, for: a, at: f.nextDate())
            default: _ = try f.tasks.setOrganization(.later, for: a, at: f.nextDate())
            }
            let stale = try f.send("Show current Inbox task")
            XCTAssertTrue(stale.content.contains(a.id.uuidString))
            XCTAssertTrue(stale.content.contains("no longer available"))
            XCTAssertFalse(stale.content.contains("Inbox review: Beta"))
            XCTAssertEqual(try f.current(), before)
            _ = try f.send("Next Inbox task")
            XCTAssertEqual(try f.current().visitedTaskIDs, [a.id, b.id])
        }
    }

    func testG07NewAndEditedUnvisitedTasksUseFreshRankingWithoutRevisitingIDs() throws {
        let f = try GuidedFixture(calendar: calendar)
        let a = try f.create(TaskDraft(title: "Alpha", priority: .urgent))
        let b = try f.create(TaskDraft(title: "Beta"))
        let c = try f.create(TaskDraft(title: "Charlie"))
        _ = try f.send("Start Inbox triage")
        var draft = c.draft
        draft.priority = .high
        draft.dueDate = now
        _ = try f.tasks.update(c, from: draft, at: f.nextDate())
        _ = try f.send("Next Inbox task")
        XCTAssertEqual(try f.current().currentTaskID, c.id)
        let inserted = try f.create(TaskDraft(title: "Inserted", priority: .urgent))
        _ = try f.send("Next Inbox task")
        XCTAssertEqual(try f.current().currentTaskID, inserted.id)
        _ = try f.send("Next Inbox task")
        XCTAssertEqual(try f.current().visitedTaskIDs, [a.id, c.id, inserted.id, b.id])
        XCTAssertTrue(try f.send("Next Inbox task").content.contains("All currently open"))
    }

    func testG08NavigationPreservesTasksSeriesReminderIntentAndNativeRequests() throws {
        let f = try GuidedFixture(calendar: calendar)
        let recurring = try f.create(TaskDraft(title: "Daily", scheduledStart: now, recurrence: .init(frequency: .daily, interval: 1)))
        _ = try f.create(TaskDraft(title: "Waiting", status: .waiting))
        try f.reminders.save(LocalReminder(taskID: recurring.id, schedule: .daily(time: try ReminderTime(hour: 9, minute: 0)), updatedAt: now))
        try f.reminders.saveSettings(DailyReviewSettings(morningEnabled: true, includeTaskTitles: false))
        f.center.pendingIdentifiers = ["existing-private-request"]
        f.center.authorization = .denied
        let context = CapacityContext(physicalEnergy: .low, mentalCapacity: .medium, leavingHomePermitted: false,
            interactionPermitted: false, availableMinutes: 15, interruptionLikely: true, focusedTaskID: UUID())
        try f.messages.saveSession(context)
        let tasks = try f.tasks.allTasks()
        let series = try f.series()
        let reminders = try f.reminders.fetchReminders()
        let settings = try f.reminders.fetchSettings()
        var mutations = 0
        f.tasks.setMutationHandler { mutations += 1 }
        for command in ["Start Inbox triage", "Show current Inbox task", "Next Inbox task", "Next Inbox task", "End Inbox triage"] {
            XCTAssertNil(try f.send(command).proposal)
            var actual = try f.messages.fetchSession()
            actual.guidedInboxSession = nil
            XCTAssertEqual(actual, context)
        }
        XCTAssertEqual(try f.tasks.allTasks(), tasks)
        XCTAssertEqual(try f.series(), series)
        XCTAssertEqual(try f.reminders.fetchReminders(), reminders)
        XCTAssertEqual(try f.reminders.fetchSettings(), settings)
        XCTAssertEqual(f.center.pendingIdentifiers, ["existing-private-request"])
        XCTAssertEqual(f.center.addAttemptCount, 0)
        XCTAssertEqual(f.center.addedRequests, [])
        XCTAssertEqual(f.center.authorization, .denied)
        XCTAssertEqual(mutations, 0)
    }

    func testG09PendingMovesRemainBoundAndNavigationDoesNotResolveThem() throws {
        for change in ["none", "rename", "delete", "organization", "terminal"] {
            let f = try GuidedFixture(calendar: calendar)
            let a = try f.create(TaskDraft(title: "Alpha"))
            _ = try f.create(TaskDraft(title: "Beta"))
            let pending = try XCTUnwrap(f.send("Put Alpha in Later").proposal)
            let before = try f.tasks.allTasks()
            for command in ["Start Inbox triage", "Next Inbox task", "End Inbox triage"] { _ = try f.send(command) }
            XCTAssertEqual(try f.tasks.allTasks(), before)
            XCTAssertEqual(try f.savedProposal(pending.id), pending)
            switch change {
            case "rename":
                var draft = a.draft
                draft.title = "Renamed"
                _ = try f.tasks.update(a, from: draft, at: f.nextDate())
            case "delete": try f.tasks.delete(a)
            case "organization": _ = try f.tasks.setOrganization(.now, for: a, at: f.nextDate())
            case "terminal": _ = try f.tasks.setStatus(.completed, for: a, at: f.nextDate())
            default: break
            }
            _ = try f.conversation.approve(proposalID: pending.id, at: f.nextDate())
            XCTAssertEqual(try f.savedProposal(pending.id).status, ["none", "terminal"].contains(change) ? .approved : .rejected)
            if change == "terminal" {
                let saved = try f.repository.fetchTask(id: a.id)
                XCTAssertEqual(saved.organization, .later)
                XCTAssertEqual(saved.status, .completed)
            }
        }
    }

    func testG10ExactClassifierPreservesAllExistingGrammarAndRejectsSuffixes() throws {
        let interpreter = OfflineTaskInterpreter(calendar: calendar)
        let commands: [(String, GuidedInboxCommand)] = [("Start Inbox triage", .start), ("Next Inbox task", .next), ("Show current Inbox task", .showCurrent), ("End Inbox triage", .end)]
        for (text, command) in commands {
            for input in [text, "  \(text.uppercased()).!?  "] {
                XCTAssertEqual(interpreter.interpret(input, tasks: []), .guidedInboxRequest(command))
                XCTAssertEqual(OfflineTaskInterpreter.inboxTriageRequest(from: input), .guidedInboxRequest(command))
            }
            for input in ["Please \(text)", "\(text) and move it", "\(text) next"] {
                XCTAssertNil(OfflineTaskInterpreter.inboxTriageRequest(from: input))
                if case .guidedInboxRequest = interpreter.interpret(input, tasks: []) { XCTFail(input) }
            }
        }
        for text in ["Review one Inbox task", "Triage my Inbox", "Help me triage Inbox"] {
            XCTAssertEqual(interpreter.interpret(text, tasks: []), .inboxTriageRequest)
        }
        XCTAssertEqual(interpreter.interpret("What's next?", tasks: []), .nextActionRequest)
        XCTAssertEqual(interpreter.interpret("Later", tasks: []), .pause)
        XCTAssertEqual(interpreter.interpret("Continue", tasks: []), .resume)
        guard case .response = interpreter.interpret("Show Inbox", tasks: []) else { return XCTFail("Show Inbox changed") }
        let f = try GuidedFixture(calendar: calendar)
        _ = try f.create(TaskDraft(title: "Inbox"))
        _ = try f.create(TaskDraft(title: "Project"))
        for text in ["Add \"Read in bed\" | priority: high", "Remind me in 10 minutes to Inbox", "Move Inbox under Project", "Put Inbox in Now"] {
            guard case .proposal = interpreter.interpret(text, tasks: try f.tasks.allTasks()) else { return XCTFail(text) }
        }
        for text in ["Skip", "move this", "do it"] { XCTAssertNil(OfflineTaskInterpreter.inboxTriageRequest(from: text)) }
    }

    func testG11ClarificationCommandCollisionsExpectationsAndExistingChoiceGuards() throws {
        for command in ["Start Inbox triage", "Next Inbox task", "Show current Inbox task", "End Inbox triage"] {
            for mode in ["noExpectation", "matching", "stale", "expired", "oversized"] {
                let f = try GuidedFixture(calendar: calendar)
                let source = try f.create(TaskDraft(title: command))
                _ = try f.send("Start Inbox triage")
                let cursor = try f.current()
                let count = mode == "oversized" ? ConversationClarification.maximumCandidateCount + 1 : 2
                var candidates = [ClarificationCandidate(task: source)]
                for index in 1..<count {
                    let value = try LifeTask(draft: TaskDraft(title: "Other \(index)"), createdAt: now)
                    candidates.append(ClarificationCandidate(task: value))
                }
                let clarification = ConversationClarification(sourceText: "Mark something complete", intent: .complete,
                    candidates: candidates, createdAt: mode == "expired" ? now.addingTimeInterval(-90_000) : now)
                var context = try f.messages.fetchSession()
                context.activeClarification = clarification
                try f.messages.saveSession(context)
                let expected: TypedClarificationExpectation?
                if mode == "matching" || mode == "expired" { expected = clarification.typedResponseExpectation }
                else if mode == "stale" {
                    expected = ConversationClarification(sourceText: "Old", intent: .complete, candidates: [candidates[0]], createdAt: now).typedResponseExpectation
                } else { expected = nil }
                let response = try f.send(command, expected: expected)
                XCTAssertNil(response.proposal)
                XCTAssertNil(try f.messages.fetchSession().activeClarification)
                if mode == "oversized" {
                    XCTAssertTrue(response.content.contains("too many matches"))
                    XCTAssertEqual(try f.current(), cursor)
                    _ = try f.send(command) // Existing oversized-list safeguard requires re-entry.
                }
                _ = try f.conversation.selectClarification(clarificationID: clarification.id, candidateID: source.id, at: f.nextDate())
                XCTAssertEqual(try f.repository.fetchTask(id: source.id).status, .pending)
                XCTAssertTrue(try f.messages.fetchMessages().allSatisfy { $0.proposal == nil })
            }
        }
        let f = try GuidedFixture(calendar: calendar)
        let a = try f.create(TaskDraft(title: "Report alpha"))
        let b = try f.create(TaskDraft(title: "Report beta"))
        _ = try f.send("Start Inbox triage")
        let cursor = try f.current()
        _ = try f.send("Put Report in Later")
        let clarification = try XCTUnwrap(f.messages.fetchSession().activeClarification)
        XCTAssertNil(try f.send("1").proposal) // No displayed-list identity.
        let selection = try f.send("1", expected: clarification.typedResponseExpectation)
        XCTAssertNotNil(selection.proposal)
        XCTAssertEqual(try f.current(), cursor)
        XCTAssertEqual(try f.repository.fetchTask(id: a.id).organization, .inbox)
        XCTAssertEqual(try f.repository.fetchTask(id: b.id).organization, .inbox)

        let duplicates = try GuidedFixture(calendar: calendar)
        let first = try duplicates.create(TaskDraft(title: "Same"))
        let second = try duplicates.create(TaskDraft(title: "Same"))
        _ = try duplicates.send("Start Inbox triage")
        let duplicateCursor = try duplicates.current()
        _ = try duplicates.send("Put Same in Later")
        let choices = try XCTUnwrap(duplicates.messages.fetchSession().activeClarification)
        let ambiguous = try duplicates.send("Same", expected: choices.typedResponseExpectation)
        XCTAssertNil(ambiguous.proposal)
        XCTAssertTrue(ambiguous.content.contains("Multiple tasks have that title"))
        let selected = try duplicates.conversation.selectClarification(clarificationID: choices.id, candidateID: second.id, at: duplicates.nextDate())
        let operation = try XCTUnwrap(selected.compactMap(\.proposal).last?.operations.first)
        guard case let .setOrganization(id, _, destination, _, _) = operation else { return XCTFail("Expected organization proposal") }
        XCTAssertEqual(id, second.id)
        XCTAssertEqual(destination, .later)
        XCTAssertEqual(try duplicates.current(), duplicateCursor)
        XCTAssertEqual(try duplicates.repository.fetchTask(id: first.id).organization, .inbox)
        XCTAssertEqual(try duplicates.repository.fetchTask(id: second.id).organization, .inbox)
    }

    func testG12PauseBlocksSelectionButEndClearsOnlyGuidedState() throws {
        let f = try GuidedFixture(calendar: calendar)
        _ = try f.create(TaskDraft(title: "Private title"))
        _ = try f.send("Start Inbox triage")
        var context = try f.messages.fetchSession()
        context.isPaused = true
        context.availableMinutes = 15
        context.focusedTaskID = UUID()
        try f.messages.saveSession(context)
        for command in ["Start Inbox triage", "Next Inbox task", "Show current Inbox task"] {
            let response = try f.send(command)
            XCTAssertTrue(response.content.contains("paused"))
            XCTAssertFalse(response.content.contains("Private title"))
            XCTAssertNil(response.proposal)
            XCTAssertEqual(try f.messages.fetchSession(), context)
        }
        _ = try f.send("End Inbox triage")
        context.guidedInboxSession = nil
        XCTAssertEqual(try f.messages.fetchSession(), context)
    }

    func testG13RealDiskReopenPreservesCursorOrderAndRevalidatesCurrentID() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let saved: CapacityContext
        let ids: [UUID]
        do {
            let f = try GuidedFixture(calendar: calendar, storeURL: url)
            ids = try [f.create(TaskDraft(title: "Alpha")).id, f.create(TaskDraft(title: "Beta")).id, f.create(TaskDraft(title: "Charlie")).id]
            _ = try f.send("Start Inbox triage")
            _ = try f.send("Next Inbox task")
            var context = try f.messages.fetchSession()
            context.physicalEnergy = .low
            context.isPaused = true
            context.focusedTaskID = ids[0]
            try f.messages.saveSession(context)
            saved = context
        }
        let f = try GuidedFixture(calendar: calendar, storeURL: url)
        XCTAssertEqual(try f.messages.fetchSession(), saved)
        XCTAssertEqual(try f.current().visitedTaskIDs, Array(ids.prefix(2)))
        _ = try f.send("Continue")
        let current = try f.repository.fetchTask(id: ids[1])
        _ = try f.tasks.setOrganization(.later, for: current, at: f.nextDate())
        XCTAssertTrue(try f.send("Show current Inbox task").content.contains("no longer available"))
        _ = try f.send("Next Inbox task")
        XCTAssertEqual(try f.current().visitedTaskIDs, ids)
        XCTAssertEqual(try f.current().id, saved.guidedInboxSession?.id)
        let third = try f.repository.fetchTask(id: ids[2])
        try f.tasks.delete(third)
        XCTAssertTrue(try f.send("Show current Inbox task").content.contains("no longer available"))
    }

    func testG14LiteralHistoricalJSONAndActualRepositoryDecodeErrorsFailClosed() throws {
        let legacy = #"{"physicalEnergy":"low","mentalCapacity":"medium","leavingHomePermitted":false,"interactionPermitted":true,"availableMinutes":15,"interruptionLikely":true,"isPaused":true,"focusedTaskID":"00000000-0000-0000-0000-000000000123","activeClarification":null}"#
        let expected = CapacityContext(physicalEnergy: .low, mentalCapacity: .medium, leavingHomePermitted: false,
            interactionPermitted: true, availableMinutes: 15, interruptionLikely: true, isPaused: true,
            focusedTaskID: UUID(uuidString: "00000000-0000-0000-0000-000000000123"))
        let withNull = String(legacy.dropLast()) + #", "guidedInboxSession": null}"#
        for json in [legacy, withNull] {
            XCTAssertEqual(try JSONDecoder().decode(CapacityContext.self, from: Data(json.utf8)), expected)
            let f = try GuidedFixture(calendar: calendar)
            let record = try PersistedConversationSession(context: .init())
            record.contextData = Data(json.utf8)
            f.context.insert(record)
            try f.context.save()
            XCTAssertEqual(try f.messages.fetchSession(), expected)
        }
        let malformedRecords = ["{}", #"{"version":2}"#, "[]", "true", #"{"version":"1"}"#]
        for malformed in malformedRecords {
            let f = try GuidedFixture(calendar: calendar)
            let record = try PersistedConversationSession(context: expected)
            let bytes = Data((String(legacy.dropLast()) + ",\"guidedInboxSession\":" + malformed + "}").utf8)
            record.contextData = bytes
            f.context.insert(record)
            try f.context.save()
            XCTAssertThrowsError(try f.messages.fetchSession()) { error in
                guard let storage = error as? ConversationRepositoryError, case .storage = storage else { return XCTFail("Expected repository storage error") }
            }
            XCTAssertThrowsError(try f.send("Start Inbox triage"))
            XCTAssertEqual(try f.context.fetch(FetchDescriptor<PersistedConversationSession>()).first?.contextData, bytes)
            XCTAssertFalse(try f.messages.fetchMessages().contains { $0.role == .assistant })
        }
    }

    func testG15StrictVersionedSessionDecodingAnd256Boundary() throws {
        let ids = (0..<257).map { _ in UUID() }
        for count in [1, 256] {
            let valid = try session(Array(ids.prefix(count)))
            XCTAssertEqual(try JSONDecoder().decode(InboxTriageSession.self, from: JSONEncoder().encode(valid)), valid)
        }
        let valid = try session([ids[0]])
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        var invalid: [[String: Any]] = []
        for key in record.keys {
            var missing = record
            missing.removeValue(forKey: key)
            invalid.append(missing)
            var null = record
            null[key] = NSNull()
            invalid.append(null)
        }
        for (key, value) in [("version", 2 as Any), ("version", "1" as Any), ("id", "invalid" as Any),
            ("currentTaskID", ids[1].uuidString as Any), ("currentTaskID", "bad" as Any),
            ("visitedTaskIDs", [] as [String] as Any), ("visitedTaskIDs", [ids[0].uuidString, ids[0].uuidString] as Any),
            ("visitedTaskIDs", ids.map(\.uuidString) as Any), ("visitedTaskIDs", ["bad"] as Any),
            ("visitedTaskIDs", "not an array" as Any), ("unknown", true as Any)] {
            var bad = record
            bad[key] = value
            invalid.append(bad)
        }
        for bad in invalid {
            XCTAssertThrowsError(try JSONDecoder().decode(InboxTriageSession.self, from: JSONSerialization.data(withJSONObject: bad)))
        }
        // Reach production empty-list validation, rather than the helper's
        // fixture-only unwrap of an absent last ID (which records a test failure).
        XCTAssertThrowsError(try session([], current: ids[0]))
        XCTAssertThrowsError(try session(ids))
        XCTAssertThrowsError(try session([ids[0], ids[0]]))
        let full = try session(Array(ids.prefix(256)))
        let planner = InboxTriagePlanner(calendar: calendar)
        let exhaustion = try planner.guidedTransition(.next, tasks: [], context: .init(guidedInboxSession: full), now: now)
        XCTAssertTrue(exhaustion.message.contains("All currently open"))
        XCTAssertFalse(exhaustion.message.contains("limit"))
        XCTAssertEqual(exhaustion.session, full)
        let unseen = try LifeTask(id: ids[256], draft: TaskDraft(title: "Unseen"), createdAt: now)
        let capped = try planner.guidedTransition(.next, tasks: [unseen], context: .init(guidedInboxSession: full), now: now)
        XCTAssertTrue(capped.message.contains("256-task limit"))
        XCTAssertEqual(capped.session, full)
    }

    func testG16FailedPairedStartNextAndEndDoNotCommitSelectionOrNotify() throws {
        for command in ["Start Inbox triage", "Next Inbox task", "End Inbox triage"] {
            for failure in ["pair", "message", "session"] {
                let control = ControllableConversationRepository()
                let f = try GuidedFixture(calendar: calendar, messages: control)
                _ = try f.create(TaskDraft(title: "Alpha"))
                _ = try f.create(TaskDraft(title: "Beta"))
                if command != "Start Inbox triage" { _ = try f.send("Start Inbox triage") }
                let before = control.session
                let ids = Set(control.messages.map(\.id))
                let counter = SessionNotificationCounter()
                let observer = NotificationCenter.default.addObserver(forName: .lifeWizardSessionDidChange, object: f.conversation, queue: nil) { _ in counter.count += 1 }
                defer { NotificationCenter.default.removeObserver(observer) }
                control.failPairedSaves = failure == "pair"
                control.failSessionSaves = failure == "session"
                if failure == "message" { control.failMessageSaveAt = control.messageSaveCount + 2 }
                XCTAssertThrowsError(try f.send(command))
                XCTAssertEqual(control.session, before)
                let committed = control.messages.filter { !ids.contains($0.id) }
                XCTAssertEqual(committed.map(\.role), [.user])
                XCTAssertEqual(counter.count, 0)
                control.failPairedSaves = false
                control.failSessionSaves = false
                control.failMessageSaveAt = nil
                _ = try f.send(command)
                XCTAssertEqual(counter.count, 1)
                if command == "End Inbox triage" { XCTAssertNil(control.session.guidedInboxSession) }
                else if command == "Start Inbox triage" { XCTAssertEqual(try f.current().visitedTaskIDs.count, 1) }
                else { XCTAssertEqual(try f.current().visitedTaskIDs.count, 2) }
            }
        }
    }

    func testG17EndIsExplicitIdempotentAndNextNeverStartsImplicitly() throws {
        let control = ControllableConversationRepository()
        let f = try GuidedFixture(calendar: calendar, messages: control)
        _ = try f.create(TaskDraft(title: "Alpha"))
        XCTAssertTrue(try f.send("Next Inbox task").content.contains("Say Start Inbox triage"))
        XCTAssertNil(control.session.guidedInboxSession)
        _ = try f.send("Start Inbox triage")
        _ = try f.send("End Inbox triage")
        let writes = control.sessionSaveCount
        for command in ["End Inbox triage", "End Inbox triage", "Next Inbox task", "Show current Inbox task"] {
            XCTAssertTrue(try f.send(command).content.contains("No guided Inbox session is active"))
        }
        XCTAssertEqual(control.sessionSaveCount, writes)
        XCTAssertNil(control.session.guidedInboxSession)
        XCTAssertEqual(try f.tasks.allTasks().count, 1)
    }

    func testG18HistoricalProposalBlobsAreUnchangedByNavigationState() throws {
        let json = #"{"id":"00000000-0000-0000-0000-000000000701","sourceText":"Put Alpha in Later","createdAt":0,"status":"pending","operations":[{"setOrganization":{"taskID":"00000000-0000-0000-0000-000000000702","title":"Alpha","organization":"later","expectedOrganization":"inbox","expectedModifiedAt":0}}]}"#
        let proposal = try JSONDecoder().decode(ConversationProposal.self, from: Data(json.utf8))
        XCTAssertNil(proposal.terminalEffect)
        XCTAssertEqual(proposal.status, .pending)
        XCTAssertEqual(try JSONDecoder().decode(ConversationProposal.self, from: JSONEncoder().encode(proposal)), proposal)
        let f = try GuidedFixture(calendar: calendar)
        try f.messages.save(ConversationMessage(role: .assistant, content: "Historical preview", proposal: proposal))
        _ = try f.create(TaskDraft(title: "New task"))
        _ = try f.send("Start Inbox triage")
        XCTAssertEqual(try f.savedProposal(proposal.id), proposal)
        // The automatic full-suite gate also runs all original M9/M10-A/B,
        // PR #19 recurrence and PR #20 terminal-approval tests unchanged.
    }

    func testG19HistoryDeletionPairsCursorAndClarificationClearWithTranscript() throws {
        for failure in ["none", "delete", "session"] {
            let control = ControllableConversationRepository()
            let f = try GuidedFixture(calendar: calendar, messages: control)
            let source = try f.create(TaskDraft(title: "Alpha"))
            _ = try f.send("Start Inbox triage")
            control.session.physicalEnergy = .low
            control.session.isPaused = true
            control.session.focusedTaskID = source.id
            control.session.activeClarification = ConversationClarification(sourceText: "Old", intent: .complete, candidates: [ClarificationCandidate(task: source)], createdAt: now)
            let before = control.session
            let messages = control.messages
            let tasks = try f.tasks.allTasks()
            let series = try f.series()
            let reminders = try f.reminders.fetchReminders()
            control.failDeletes = failure == "delete"
            control.failSessionSaves = failure == "session"
            if failure != "none" {
                XCTAssertThrowsError(try f.conversation.deleteHistory())
                XCTAssertEqual(control.session, before)
                XCTAssertEqual(control.messages, messages)
            }
            control.failDeletes = false
            control.failSessionSaves = false
            try f.conversation.deleteHistory()
            var expected = before
            expected.guidedInboxSession = nil
            expected.activeClarification = nil
            XCTAssertEqual(control.session, expected)
            XCTAssertEqual(control.messages, [])
            XCTAssertEqual(try f.tasks.allTasks(), tasks)
            XCTAssertEqual(try f.series(), series)
            XCTAssertEqual(try f.reminders.fetchReminders(), reminders)
            _ = try f.send("Continue")
            XCTAssertTrue(try f.send("Next Inbox task").content.contains("Say Start Inbox triage"))
        }
        let real = try GuidedFixture(calendar: calendar)
        _ = try real.create(TaskDraft(title: "Actual store"))
        _ = try real.send("Start Inbox triage")
        try real.conversation.deleteHistory()
        XCTAssertEqual(try real.messages.fetchMessages(), [])
        XCTAssertNil(try real.messages.fetchSession().guidedInboxSession)
    }

    func testG20CapacityPauseFocusAndClarificationOperationsPreserveCursor() throws {
        let f = try GuidedFixture(calendar: calendar)
        let a = try f.create(TaskDraft(title: "Report alpha"))
        _ = try f.create(TaskDraft(title: "Report beta"))
        _ = try f.send("Start Inbox triage")
        let cursor = try f.current()
        for command in ["I have 15 minutes, low mental capacity, and high physical energy.", "I need to stay home and I don't want to deal with people.", "Interruptions are likely.", "Clear available time", "Clear physical energy", "Clear mental capacity", "Clear leaving home restriction", "Clear interaction restriction", "Clear interruption restriction", "Clear capacity restrictions", "Pause", "Continue"] {
            _ = try f.send(command)
            XCTAssertEqual(try f.current(), cursor, command)
        }
        let focus = try XCTUnwrap(f.send("Start working on Report alpha").proposal)
        _ = try f.conversation.approve(proposalID: focus.id, at: f.nextDate())
        XCTAssertEqual(try f.messages.fetchSession().focusedTaskID, a.id)
        XCTAssertEqual(try f.current(), cursor)
        let completion = try XCTUnwrap(f.send("I finished that").proposal)
        _ = try f.conversation.approve(proposalID: completion.id, at: f.nextDate())
        XCTAssertNil(try f.messages.fetchSession().focusedTaskID)
        XCTAssertEqual(try f.current(), cursor)
        _ = try f.send("Put Report in Later")
        let clarification = try XCTUnwrap(f.messages.fetchSession().activeClarification)
        XCTAssertEqual(try f.current(), cursor)
        let selected = try f.conversation.selectClarification(clarificationID: clarification.id, candidateID: a.id, at: f.nextDate())
        XCTAssertTrue(selected.contains { $0.proposal?.status == .pending })
        XCTAssertEqual(try f.current(), cursor)
        let roundTrip = try JSONDecoder().decode(CapacityContext.self, from: JSONEncoder().encode(f.messages.fetchSession()))
        XCTAssertEqual(roundTrip.guidedInboxSession, cursor)
    }

    func testG21EarlierClarificationClearMayCommitButFailedNextDoesNotAdvance() throws {
        let control = ControllableConversationRepository()
        let f = try GuidedFixture(calendar: calendar, messages: control)
        let a = try f.create(TaskDraft(title: "Alpha"))
        let b = try f.create(TaskDraft(title: "Next Inbox task"))
        _ = try f.send("Start Inbox triage")
        let cursor = try f.current()
        let clarification = ConversationClarification(sourceText: "Mark something complete", intent: .complete,
            candidates: [ClarificationCandidate(task: a), ClarificationCandidate(task: b)], createdAt: now)
        control.session.activeClarification = clarification
        let oldIDs = Set(control.messages.map(\.id))
        control.failPairedSaves = true
        let counter = SessionNotificationCounter()
        let observer = NotificationCenter.default.addObserver(forName: .lifeWizardSessionDidChange, object: f.conversation, queue: nil) { _ in counter.count += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertThrowsError(try f.send("Next Inbox task", expected: clarification.typedResponseExpectation))
        XCTAssertNil(control.session.activeClarification)
        XCTAssertEqual(control.session.guidedInboxSession, cursor)
        XCTAssertEqual(control.messages.filter { !oldIDs.contains($0.id) }.map(\.role), [.user])
        XCTAssertEqual(counter.count, 1, "Only the earlier successful clarification clear notifies")
        let beforeTasks = try f.tasks.allTasks()
        _ = try f.conversation.selectClarification(clarificationID: clarification.id, candidateID: b.id, at: f.nextDate())
        XCTAssertEqual(try f.tasks.allTasks(), beforeTasks)
        XCTAssertTrue(control.messages.allSatisfy { $0.proposal == nil })
        control.failPairedSaves = false
        _ = try f.send("Next Inbox task")
        XCTAssertEqual(try f.current().visitedTaskIDs, [a.id, b.id])
        XCTAssertEqual(counter.count, 2)
    }

    func testG22LargeInboxCapIsStableAndExhaustionCanAcceptLaterInsertions() throws {
        let tasks = try (0..<300).map { index in
            try LifeTask(draft: TaskDraft(title: String(format: "Task %03d", index)), createdAt: now)
        }
        let repository = ControllableTaskRepository(tasks: tasks)
        let control = ControllableConversationRepository()
        let f = try GuidedFixture(calendar: calendar, messages: control, taskRepository: repository)
        let full = try session(tasks.prefix(256).map(\.id))
        control.session.guidedInboxSession = full
        let writes = control.sessionSaveCount
        for _ in 0..<3 {
            XCTAssertTrue(try f.send("Next Inbox task").content.contains("256-task limit"))
            XCTAssertEqual(try f.current(), full)
        }
        XCTAssertEqual(control.sessionSaveCount, writes)
        repository.tasks.removeAll { $0.id == full.currentTaskID }
        XCTAssertTrue(try f.send("Show current Inbox task").content.contains("no longer available"))
        XCTAssertEqual(try f.current(), full)
        _ = try f.send("End Inbox triage")
        _ = try f.send("Start Inbox triage")
        XCTAssertEqual(try f.current().visitedTaskIDs, [tasks[0].id])
        repository.tasks = [tasks[0]]
        XCTAssertTrue(try f.send("Next Inbox task").content.contains("All currently open"))
        repository.tasks.append(tasks[1])
        _ = try f.send("Next Inbox task")
        XCTAssertEqual(try f.current().visitedTaskIDs, [tasks[0].id, tasks[1].id])
    }
}

@MainActor
private final class GuidedFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var tick: TimeInterval = 0
    let container: ModelContainer
    let context: ModelContext
    let repository: SwiftDataTaskRepository
    let tasks: TaskService
    let messages: any ConversationRepository
    let reminders: SwiftDataReminderRepository
    let center: MockNotificationCenter
    let conversation: ConversationService

    init(calendar: Calendar, storeURL: URL? = nil, messages: (any ConversationRepository)? = nil,
         taskRepository: (any TaskRepository)? = nil) throws {
        let store = try TaskModelContainer.make(isStoredInMemory: storeURL == nil, storeURL: storeURL)
        let context = ModelContext(store)
        let repository = SwiftDataTaskRepository(context: context)
        let authoritativeTasks = taskRepository ?? repository
        let tasks = TaskService(repository: authoritativeTasks, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let messages = messages ?? SwiftDataConversationRepository(context: context)
        let reminders = SwiftDataReminderRepository(context: context)
        let center = MockNotificationCenter()
        let reminderService = ReminderService(repository: reminders, taskRepository: authoritativeTasks, notificationCenter: center)
        self.container = store
        self.context = context
        self.repository = repository
        self.tasks = tasks
        self.messages = messages
        self.reminders = reminders
        self.center = center
        conversation = ConversationService(taskService: tasks, repository: messages,
            interpreter: OfflineTaskInterpreter(calendar: calendar), reminderService: reminderService)
    }

    func nextDate() -> Date {
        tick += 1
        return now.addingTimeInterval(tick)
    }

    func create(_ draft: TaskDraft) throws -> LifeTask { try tasks.create(draft: draft, at: now) }

    func send(_ command: String, expected: TypedClarificationExpectation? = nil, at date: Date? = nil) throws -> ConversationMessage {
        let oldIDs = Set(try messages.fetchMessages().map(\.id))
        let result = try conversation.submit(command, expectedClarification: expected, at: date ?? nextDate())
        let responses = result.filter { !oldIDs.contains($0.id) && $0.role == .assistant }
        return try XCTUnwrap(responses.first { $0.content.hasPrefix("Inbox review:") } ?? responses.last)
    }

    func current() throws -> InboxTriageSession { try XCTUnwrap(messages.fetchSession().guidedInboxSession) }
    func savedProposal(_ id: UUID) throws -> ConversationProposal {
        try XCTUnwrap(messages.fetchMessages().compactMap(\.proposal).first { $0.id == id })
    }
    func series() throws -> [RecurrenceSeriesState] {
        try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()).map { $0.state() }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}
