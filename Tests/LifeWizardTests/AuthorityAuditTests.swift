import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class AuthorityAuditTests: XCTestCase {
    private func records(id: UUID) -> [ConversationMessage] {
        ["Synthetic Alpha", "Synthetic Beta"].map { title in
            ConversationMessage(role: .assistant, content: "Review \(title)",
                proposal: ConversationProposal(id: id, sourceText: "Add \(title)",
                    operations: [.create(draft: TaskDraft(title: title))]))
        }
    }

    func testDuplicateProposalIdentityCannotSelectAnArbitraryApprovalTarget() throws {
        for reversed in [false, true] {
            let tasks = PortableTaskRepository(tasks: []), repository = PortableConversationRepository()
            let id = UUID(), messages = records(id: id)
            repository.messages = reversed ? Array(messages.reversed()) : messages
            let before = repository.messages, session = repository.session
            let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
            XCTAssertThrowsError(try service.approve(proposalID: id))
            XCTAssertEqual(repository.messages, before)
            XCTAssertEqual(repository.session, session)
            XCTAssertTrue(tasks.tasks.isEmpty)
            XCTAssertEqual(repository.messageSaveAttempts, 0)
        }
    }

    func testDuplicateProposalIdentityCannotCancelAnUnrelatedRecord() throws {
        for resolved in [false, true] {
            let tasks = PortableTaskRepository(tasks: []), repository = PortableConversationRepository()
            let id = UUID()
            var messages = records(id: id)
            if resolved { messages[0].proposal?.status = .approved }
            repository.messages = messages
            let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
            XCTAssertThrowsError(try service.cancel(proposalID: id))
            XCTAssertEqual(repository.messages, messages)
            XCTAssertTrue(tasks.tasks.isEmpty)
            XCTAssertEqual(repository.messageSaveAttempts, 0)
        }
    }

    func testDuplicateMessageIdentityCannotAuthorizeProposalExecution() throws {
        let tasks = PortableTaskRepository(tasks: []), repository = PortableConversationRepository()
        let messages = records(id: UUID())
        repository.messages = [messages[0], ConversationMessage(id: messages[0].id,
            role: .assistant, content: messages[1].content,
            proposal: ConversationProposal(sourceText: "Add other", operations: [.create(draft: TaskDraft(title: "Other"))]))]
        let before = repository.messages
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        XCTAssertThrowsError(try service.approve(proposalID: messages[0].proposal!.id))
        XCTAssertEqual(repository.messages, before)
        XCTAssertEqual(repository.messageSaveAttempts, 0)
        XCTAssertTrue(tasks.tasks.isEmpty)
    }
}

/// Production approval paths, with synthetic durable proposals and controlled clocks.
@MainActor
final class SchedulingApprovalTests: XCTestCase {
    private let clock = Date(timeIntervalSince1970: 1_000)
    private var firstDate: Date { clock.addingTimeInterval(100) }
    private var requestedDate: Date { clock.addingTimeInterval(200) }
    private var newerDate: Date { clock.addingTimeInterval(300) }

    private func id(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "03210000-0000-4000-8000-%012x", value))!
    }

    private func setDate(_ value: Date?, start: Bool, in draft: inout TaskDraft) {
        if start { draft.scheduledStart = value } else { draft.dueDate = value }
    }

    private func exercise(start: Bool, initial: Date?, requested: Date?, intervening: Date?,
                          edit: Bool, sameClock: Bool, stale: Bool,
                          taskFault: Int = 0, outcomeSaveFailure: Bool = false) throws {
        let tasks = PortableTaskRepository(tasks: []), history = PortableConversationRepository()
        let authority = TaskService(repository: tasks)
        var draft = TaskDraft(id: id(1), title: "Synthetic scheduling target")
        setDate(initial, start: start, in: &draft)
        let original = try authority.create(draft: draft, at: clock)
        let unrelated = try authority.create(draft: TaskDraft(id: id(2), title: "Synthetic unrelated task"), at: clock)
        let operation: TaskOperation = start
            ? .setScheduledStart(taskID: original.id, title: original.title, scheduledStart: requested,
                                 expectedScheduledStart: initial, expectedModifiedAt: clock)
            : .setDeadline(taskID: original.id, title: original.title, deadline: requested,
                           expectedDeadline: initial, expectedModifiedAt: clock)
        // A stale first operation must stop the later, otherwise valid operation too.
        let operations = stale ? [operation, .updatePriority(taskID: unrelated.id, title: unrelated.title,
            priority: .urgent, expectedPriority: unrelated.priority, expectedModifiedAt: clock)] : [operation]
        let proposal = ConversationProposal(id: id(3), sourceText: "Synthetic scheduling request", operations: operations)
        let source = ConversationMessage(id: id(4), role: .assistant, content: "Review synthetic scheduling", proposal: proposal)
        let retained = ConversationMessage(id: id(5), role: .user, content: "Synthetic retained history")
        try history.save(retained)
        try history.save(source)
        var current = original
        if edit {
            var changed = original.draft
            setDate(intervening, start: start, in: &changed)
            changed.taskDescription = "Synthetic intervening description"
            current = try authority.update(original, from: changed, at: sameClock ? clock : clock.addingTimeInterval(1))
        }
        let priorSession = history.session
        tasks.failWrites = taskFault == 1
        tasks.failAfterBatchCommit = taskFault == 2
        if outcomeSaveFailure { history.failMessageSaveAt = history.messageSaveAttempts + 2 }
        let service = ConversationService(taskService: authority, repository: history)
        let approvalTime = clock.addingTimeInterval(2)
        if taskFault != 0 || outcomeSaveFailure {
            XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: approvalTime))
        } else {
            _ = try service.approve(proposalID: proposal.id, at: approvalTime)
        }
        var expected = current
        if !stale && taskFault != 1 {
            var changed = current.draft
            setDate(requested, start: start, in: &changed)
            try expected.update(from: changed, at: approvalTime)
        }
        XCTAssertEqual(tasks.tasks, [expected, unrelated], "start=\(start), sameClock=\(sameClock), stale=\(stale)")
        XCTAssertEqual(tasks.series, [:])
        XCTAssertEqual(history.session, priorSession)
        XCTAssertEqual(history.messages.first, retained)
        let durable = try XCTUnwrap(history.messages.first { $0.id == source.id }?.proposal)
        let expectedStatus: ConversationProposalStatus = taskFault != 0 || outcomeSaveFailure ? .executing : (stale ? .rejected : .approved)
        XCTAssertEqual(durable.status, expectedStatus)
        XCTAssertEqual(durable.id, proposal.id)
        XCTAssertEqual(durable.operations, proposal.operations)
        XCTAssertEqual(Set(history.messages.map(\.id)).count, history.messages.count)
        let savedTasks = tasks.tasks, savedMessages = history.messages
        let saveAttempts = history.messageSaveAttempts
        tasks.failWrites = false; tasks.failAfterBatchCommit = false; history.failMessageSaveAt = nil
        let reconstructed = ConversationService(taskService: TaskService(repository: tasks), repository: history)
        for _ in 0..<2 { XCTAssertThrowsError(try reconstructed.approve(proposalID: proposal.id, at: approvalTime)) }
        XCTAssertEqual(tasks.tasks, savedTasks)
        XCTAssertEqual(history.messages, savedMessages)
        XCTAssertEqual(history.messageSaveAttempts, saveAttempts)
    }

    func testSameClockDeadlineApprovalMustRejectChangedField() throws {
        try exercise(start: false, initial: firstDate, requested: requestedDate, intervening: newerDate,
                     edit: true, sameClock: true, stale: true)
    }

    func testSameClockScheduledStartApprovalMustRejectChangedField() throws {
        try exercise(start: true, initial: firstDate, requested: requestedDate, intervening: newerDate,
                     edit: true, sameClock: true, stale: true)
    }

    private func staleTransitions(start: Bool) throws {
        let transitions: [(Date?, Date?, Date?)] = [
            (nil, requestedDate, newerDate), (firstDate, requestedDate, newerDate),
            (firstDate, nil, newerDate), (firstDate, requestedDate, nil)
        ]
        for sameClock in [true, false] {
            for (initial, requested, current) in transitions {
                try exercise(start: start, initial: initial, requested: requested, intervening: current,
                             edit: true, sameClock: sameClock, stale: true)
            }
        }
    }

    func testDeadlineStaleCreationReplacementRemovalAndNilTransitions() throws { try staleTransitions(start: false) }
    func testScheduledStartStaleCreationRescheduleRemovalAndNilTransitions() throws { try staleTransitions(start: true) }

    private func legitimateTransitions(start: Bool) throws {
        let transitions: [(Date?, Date?)] = [(nil, requestedDate), (firstDate, requestedDate), (firstDate, nil)]
        for (initial, requested) in transitions {
            try exercise(start: start, initial: initial, requested: requested, intervening: initial,
                         edit: false, sameClock: true, stale: false)
            for sameClock in [true, false] {
                try exercise(start: start, initial: initial, requested: requested, intervening: initial,
                             edit: true, sameClock: sameClock, stale: false)
            }
        }
    }

    func testDeadlineFreshAndUnrelatedEditsAllowCreationReplacementRemoval() throws { try legitimateTransitions(start: false) }
    func testScheduledStartFreshAndUnrelatedEditsAllowCreationRescheduleRemoval() throws { try legitimateTransitions(start: true) }

    func testSchedulingWriteFailuresPreserveActualOutcomeAndCannotReplay() throws {
        for start in [true, false] {
            for fault in [1, 2] {
                try exercise(start: start, initial: firstDate, requested: requestedDate, intervening: firstDate,
                             edit: false, sameClock: true, stale: false, taskFault: fault)
            }
        }
    }

    func testSchedulingOutcomeSaveFailureCannotReplayCommittedTaskChange() throws {
        for start in [true, false] {
            try exercise(start: start, initial: firstDate, requested: requestedDate, intervening: firstDate,
                         edit: false, sameClock: true, stale: false, outcomeSaveFailure: true)
        }
    }
}
