import Foundation
import XCTest
@testable import LifeWizard

extension ContextualPlanningTests {
    @MainActor
    func testStatusEndToEndSizesPreserveAuthorityAndOnlyAppendTranscriptPairs() throws {
        for count in [0, 1, 80, 1_000] {
            var records = try (1...max(count, 1)).prefix(count).map { try task($0, title: "Synthetic \($0 % 3)") }
            if count > 5 {
                records[0].status = .waiting
                records[1].status = .completed
                records[2].organization = .later
                records[3].dueDate = now.addingTimeInterval(-10)
            }
            let tasks = PortableTaskRepository(tasks: records), conversation = PortableConversationRepository()
            let service = TaskService(repository: tasks)
            var mutations = 0
            service.setMutationHandler { mutations += 1 }
            let reminders = ReminderTestReminderRepository(reminders: [])
            let engine = ConversationService(taskService: service, repository: conversation,
                reminderService: ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: ReminderTestNotificationCenter()),
                submissionPolicy: .routineOnSubmission)
            var replies: [String] = []
            for _ in 0..<2 {
                replies.append(try XCTUnwrap(engine.submit("Status?", at: now).last).content)
            }
            XCTAssertEqual(replies[0], replies[1])
            XCTAssertEqual(tasks.tasks, records)
            XCTAssertEqual(mutations, 0)
            XCTAssertTrue(reminders.reminders.isEmpty)
            XCTAssertEqual(conversation.messages.count, 4)
            XCTAssertEqual(Set(conversation.messages.map(\.id)).count, 4)
            XCTAssertTrue(conversation.messages.allSatisfy { $0.proposal == nil })
            let status = try ContextualStatusProjector().project(tasks: records, context: CapacityContext(), now: now, calendar: calendar("UTC"))
            XCTAssertEqual(status.openCount, count > 5 ? count - 1 : count)
            XCTAssertEqual(status.waitingCount, count > 5 ? 1 : 0)
            XCTAssertLessThanOrEqual(status.priorities.count, 5)
            XCTAssertLessThanOrEqual(status.deadlines.count, 5)
            XCTAssertEqual(status.eligibleCount, count > 5 ? count - 3 : count)
        }
    }

    @MainActor
    func testStatusProductionReadFailureDoesNotClaimEmptySuccess() throws {
        let records = try [task(1)]
        let tasks = PortableTaskRepository(tasks: records), conversation = PortableConversationRepository()
        let engine = ConversationService(taskService: TaskService(repository: tasks), repository: conversation)
        tasks.failReads = true
        XCTAssertThrowsError(try engine.submit("Status?", at: now))
        XCTAssertFalse(conversation.messages.contains { $0.content.contains("0 open tasks") })
        XCTAssertEqual(tasks.tasks, records)
        tasks.failReads = false
        var corrupt = records[0]; corrupt.title = " "
        tasks.tasks = [corrupt]
        let messages = try engine.submit("Status?", at: now)
        XCTAssertTrue(messages.last?.content.contains("could not be verified") == true)
        XCTAssertFalse(messages.last?.content.contains("0 open tasks") == true)
        XCTAssertEqual(tasks.tasks, [corrupt])
    }

    func testBoundedFifteenHundredNodeStressAndTenThousandAdmission() throws {
        for parents in [false, true] {
            var records = try (1...1_500).map { try task($0) }
            if parents {
                for i in 1..<records.count { records[i].parentTaskID = records[i - 1].id }
            } else {
                for i in 0..<(records.count - 1) { records[i].dependencyIDs = [records[i + 1].id] }
            }
            let start = ProcessInfo.processInfo.systemUptime
            let status = try ContextualStatusProjector().project(tasks: records, context: CapacityContext(), now: now, calendar: calendar("UTC"))
            print("LW028_STRESS count=1500 parents=\(parents) seconds=\(ProcessInfo.processInfo.systemUptime - start)")
            XCTAssertEqual(status.priorities.map(\.id), [records.last!.id])
        }
        let independent = try (1...10_000).map { try task($0) }
        let start = ProcessInfo.processInfo.systemUptime
        let status = try ContextualStatusProjector().project(tasks: independent, context: CapacityContext(), now: now, calendar: calendar("UTC"))
        print("LW028_STRESS count=10000 independent=true seconds=\(ProcessInfo.processInfo.systemUptime - start)")
        XCTAssertEqual(status.eligibleCount, 10_000)
        XCTAssertEqual(status.priorities.count, 5)
        XCTAssertThrowsError(try ContextualStatusProjector().project(tasks: independent + [task(10_001)], context: CapacityContext(), now: now, calendar: calendar("UTC")))
    }
}
