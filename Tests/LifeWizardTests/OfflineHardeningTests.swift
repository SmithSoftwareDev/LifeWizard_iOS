import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class OfflineHardeningTests: XCTestCase {
    private let date = Date(timeIntervalSinceReferenceDate: 100)

    func testLogicalRotationRetainsEveryMessageAcrossReconstruction() throws {
        let messages = (0..<10_001).map { index in
            ConversationMessage(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!,
                role: .user, content: "Synthetic \(index)", createdAt: date.addingTimeInterval(Double(index)))
        }
        let encoded = try JSONEncoder().encode(messages)
        for retained in [messages, try JSONDecoder().decode([ConversationMessage].self, from: encoded)] {
            let projection = try ConversationHistoryProjection(messages: retained.reversed(), tasks: [], context: CapacityContext())
            XCTAssertLessThanOrEqual(projection.activeMessages.count, 120)
            let archived = try (0..<projection.archivePageCount).flatMap { try projection.archivePage($0) }
            XCTAssertEqual(archived + projection.activeMessages, messages)
            XCTAssertEqual(projection.retainedMessageCount, 10_001)
            XCTAssertEqual(Set((archived + projection.activeMessages).map(\.id)).count, 10_001)
        }
    }

    func testRotationBoundariesAndInvalidPoliciesFailExplicitly() throws {
        for count in [0, 1, 2, 3, 4, 5] {
            let messages = (0..<count).map { ConversationMessage(role: .user, content: "\($0)", createdAt: date.addingTimeInterval(Double($0))) }
            let projection = try ConversationHistoryProjection(messages: messages, tasks: [], context: CapacityContext(), pageSize: 2)
            XCTAssertEqual(projection.activeMessages.count, count == 0 ? 0 : (count - 1) % 2 + 1)
            XCTAssertThrowsError(try projection.archivePage(-1))
            XCTAssertThrowsError(try projection.archivePage(Int.max))
        }
        for limit in [Int.min, 0, 1, 2_001, Int.max] {
            XCTAssertThrowsError(try ConversationHistoryProjection(messages: [], tasks: [], context: CapacityContext(), pageSize: limit))
        }
    }

    func testHistoryRejectsConflictingIdentitiesAndInvalidDates() throws {
        let message = ConversationMessage(role: .user, content: "Retained", createdAt: date)
        XCTAssertThrowsError(try ConversationHistoryProjection(messages: [message, message], tasks: [], context: CapacityContext()))
        let task = try LifeTask(draft: TaskDraft(title: "Task"), createdAt: date)
        XCTAssertThrowsError(try ConversationHistoryProjection(messages: [], tasks: [task, task], context: CapacityContext()))
        let invalid = ConversationMessage(role: .user, content: "Invalid", createdAt: Date(timeIntervalSinceReferenceDate: .nan))
        XCTAssertThrowsError(try ConversationHistoryProjection(messages: [invalid], tasks: [], context: CapacityContext()))
        let proposal = ConversationProposal(sourceText: "Retained request", operations: [])
        let pair = [ConversationMessage(role: .assistant, content: "First", proposal: proposal),
                    ConversationMessage(role: .assistant, content: "Conflict", proposal: proposal)]
        XCTAssertThrowsError(try ConversationHistoryProjection(messages: pair, tasks: [], context: CapacityContext()))
    }

    func testContinuityIsBoundedVersionedAndSourceGrounded() throws {
        let messages = (0..<50).map { ConversationMessage(role: .user, content: "Never execute \($0)", createdAt: date.addingTimeInterval(Double($0))) }
        let projection = try ConversationHistoryProjection(messages: messages, tasks: [], context: CapacityContext())
        let record = try ConversationContinuity.decode(JSONEncoder().encode(projection.continuity))
        XCTAssertEqual(record.sourceMessageIDs, Array(messages.suffix(20).map(\.id)))
        XCTAssertEqual(try projection.sourceMessages(for: record), Array(messages.suffix(20)))
        let foreign = try ConversationContinuity(sourceMessageIDs: [UUID()], taskReferences: [], unresolvedProposalIDs: [], unresolvedProposalCount: 0, clarificationID: nil)
        XCTAssertThrowsError(try projection.sourceMessages(for: foreign))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json["version"] = 2
        XCTAssertThrowsError(try ConversationContinuity.decode(JSONSerialization.data(withJSONObject: json)))
        XCTAssertThrowsError(try ConversationContinuity.decode(Data(repeating: 32, count: 65_537)))
        XCTAssertThrowsError(try ConversationContinuity(sourceMessageIDs: Array(repeating: UUID(), count: 21), taskReferences: [], unresolvedProposalIDs: [], unresolvedProposalCount: 0, clarificationID: nil))
    }

    func testContinuityRetainsMissingIDsAndResolvesFreshTaskState() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Original"), createdAt: date)
        let missing = UUID()
        let context = CapacityContext(focusedTaskID: missing,
            activeClarification: ConversationClarification(sourceText: "Original request", intent: .complete,
                candidates: [ClarificationCandidate(task: task)], createdAt: date))
        let projection = try ConversationHistoryProjection(messages: [], tasks: [task], context: context)
        XCTAssertEqual(projection.continuity.taskReferences.map(\.id), [missing, task.id])
        XCTAssertEqual(projection.continuity.clarificationID, context.activeClarification?.id)
        var renamed = task
        var draft = task.draft
        draft.title = "Renamed"
        try renamed.update(from: draft, at: date.addingTimeInterval(1))
        XCTAssertEqual(try projection.continuity.resolveTasks(in: [renamed]), [.missing(missing), .changed(renamed)])
        XCTAssertEqual(try projection.continuity.resolveTasks(in: []), [.missing(missing), .missing(task.id)])
        XCTAssertThrowsError(try projection.continuity.resolveTasks(in: [task, task]))
    }

    func testUnresolvedProposalsRemainPagedBeyondActiveWindow() throws {
        let statuses: [ConversationProposalStatus] = [.pending, .executing, .partiallyCompleted, .approved, .cancelled, .rejected]
        let messages = (0..<180).map { index in
            ConversationMessage(role: .assistant, content: "Synthetic proposal", createdAt: date.addingTimeInterval(Double(index)),
                proposal: ConversationProposal(sourceText: "Request", status: statuses[index % statuses.count], operations: []))
        }
        let projection = try ConversationHistoryProjection(messages: messages, tasks: [], context: CapacityContext(), pageSize: 30)
        let expected = messages.compactMap { message -> UUID? in
            guard let proposal = message.proposal, [.pending, .executing, .partiallyCompleted].contains(proposal.status) else { return nil }
            return proposal.id
        }
        XCTAssertEqual(try (0..<projection.unresolvedPageCount).flatMap { try projection.unresolvedProposalPage($0) }, expected)
        XCTAssertEqual(projection.continuity.unresolvedProposalCount, 90)
        XCTAssertEqual(projection.continuity.unresolvedProposalIDs, Array(expected.prefix(20)))
        XCTAssertThrowsError(try projection.unresolvedProposalPage(Int.max))
    }

    func testHistoryProjectionDoesNotExecutePendingRequestsAndOriginalIDApprovesOnce() throws {
        let tasks = PortableTaskRepository(tasks: [])
        let repository = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        let proposal = try XCTUnwrap(service.submit("Add synthetic follow-up", at: date).last?.proposal)
        for index in 1...130 { try repository.save(ConversationMessage(role: .user, content: "History \(index)", createdAt: date.addingTimeInterval(Double(index)))) }
        let before = repository.messages
        for _ in 0..<3 {
            let projection = try service.historyProjection()
            XCTAssertTrue(try projection.unresolvedProposalPage(0).contains(proposal.id))
            XCTAssertFalse(projection.activeMessages.contains { $0.proposal?.id == proposal.id })
            XCTAssertEqual(repository.messages, before)
            XCTAssertTrue(tasks.tasks.isEmpty)
        }
        _ = try service.approve(proposalID: proposal.id, at: date.addingTimeInterval(200))
        XCTAssertEqual(tasks.tasks.count, 1)
        XCTAssertEqual(tasks.tasks[0].title, "synthetic follow-up")
        XCTAssertThrowsError(try service.approve(proposalID: proposal.id))
        XCTAssertEqual(try service.historyProjection().unresolvedPageCount, 0)
        XCTAssertEqual(tasks.tasks.count, 1)
    }

    func testHistoryReadFailureCannotMasqueradeAsEmptySuccessfulHistory() throws {
        let repository = PortableConversationRepository()
        let tasks = PortableTaskRepository(tasks: [])
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        repository.failMessageReads = true
        XCTAssertThrowsError(try service.historyProjection())
        XCTAssertEqual(try service.recentMessages(limit: 0), [])
        XCTAssertEqual(try service.recentMessages(limit: -1), [])
        XCTAssertTrue(tasks.tasks.isEmpty)
    }

    func testLargeRecommendationIsDeterministicAcrossInputOrder() throws {
        let tasks = try (0..<1_000).map { index in
            try LifeTask(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!,
                         draft: TaskDraft(title: "Synthetic \(index)"), createdAt: date)
        }
        let start = ProcessInfo.processInfo.systemUptime
        let forward = NextActionSelector().select(from: tasks, using: CapacityContext(), now: date)
        let reverse = NextActionSelector().select(from: tasks.reversed(), using: CapacityContext(), now: date)
        print("LW025 recommendation 1000 tasks/two orders seconds: \(ProcessInfo.processInfo.systemUptime - start)")
        XCTAssertEqual(forward, reverse)
        guard case let .task(selected, _) = forward else { return XCTFail("Expected eligible task") }
        XCTAssertEqual(selected.id, tasks[0].id)
    }

    func testGraphChildrenRetainOrderingAndDuplicateIdentityDetection() throws {
        let parent = try LifeTask(draft: TaskDraft(title: "Parent"), createdAt: date)
        let a = try LifeTask(draft: TaskDraft(title: "A", parentTaskID: parent.id), createdAt: date)
        let b = try LifeTask(draft: TaskDraft(title: "B", parentTaskID: parent.id), createdAt: date)
        let graph = TaskGraph(tasks: [b, parent, a])
        XCTAssertEqual(graph.children(of: parent.id), [a, b])
        XCTAssertEqual(graph.descendants(of: parent.id).map(\.task.id), [a.id, b.id])
        XCTAssertTrue(TaskGraph(tasks: [a, a]).hasDuplicateIDs)
        XCTAssertThrowsError(try TaskGraph(tasks: [a, a]).validate())
    }
}
