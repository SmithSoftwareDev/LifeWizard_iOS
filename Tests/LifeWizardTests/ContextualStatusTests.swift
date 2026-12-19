import Foundation
import XCTest
@testable import LifeWizard

extension ContextualPlanningTests {
    func testBoundedStatusZeroOneEightyThousandAndPermutations() throws {
        let projector = ContextualStatusProjector(), c = calendar("UTC")
        for count in [0,1,80,1_000] {
            let tasks = try (0..<count).map { try task($0 + 1, priority: $0 % 13 == 0 ? .urgent : .normal) }
            let before = tasks
            let start = ProcessInfo.processInfo.systemUptime
            let snapshot = try projector.project(tasks: tasks, context: CapacityContext(), now: now, calendar: c)
            let duration = ProcessInfo.processInfo.systemUptime - start
            print("LW027B_STATUS tasks=\(count) seconds=\(duration)")
            XCTAssertEqual(snapshot.openCount, count)
            XCTAssertEqual(snapshot.priorities.count, min(count,5))
            var rng = PlanningSeed()
            for _ in 0..<5 {
                XCTAssertEqual(try projector.project(tasks: tasks.shuffled(using: &rng), context: CapacityContext(), now: now, calendar: c), snapshot)
            }
            XCTAssertEqual(tasks, before)
            if count == 0 {
                guard case .noConfidentMatch = snapshot.nextAction else { return XCTFail("No invented action") }
            } else {
                guard case let .task(next, _) = snapshot.nextAction else { return XCTFail("Expected real action") }
                XCTAssertEqual(next.id, snapshot.priorities.first?.id)
            }
        }
    }

    func testStatusKnownConstraintsMissingMetadataAndPausedStayReadOnly() throws {
        var a = try task(1), b = try task(2), blocked = try task(3)
        a.estimatedDurationMinutes = 10; a.mentalEffort = .low; a.physicalEffort = .low
        a.requiresLeavingHome = false; a.requiresInteraction = false; a.isInterruptible = true
        b.notes = "Synthetic destination label Z; not a current position"
        blocked.dependencyIDs = [b.id]
        let context = CapacityContext(physicalEnergy: .low, mentalCapacity: .low, leavingHomePermitted: false,
                                      interactionPermitted: false, availableMinutes: 15, interruptionLikely: true)
        let projector = ContextualStatusProjector()
        let snapshot = try projector.project(tasks: [a,b,blocked], context: context, now: now, calendar: calendar("UTC"))
        XCTAssertEqual(snapshot.priorities.map(\.id), [a.id])
        XCTAssertEqual(snapshot.eligibleCount, 1)
        var paused = context; paused.isPaused = true
        XCTAssertTrue(try projector.project(tasks: [a,b,blocked], context: paused, now: now, calendar: calendar("UTC")).priorities.isEmpty)
        XCTAssertThrowsError(try projector.project(tasks: [a], context: context, now: now, calendar: calendar("UTC"), limit: 100))
    }

    func testLegacyDeadlinesAndDuplicateTitlesAreTruthfulBoundedAndDeterministic() throws {
        var tasks = try (1...20).map { try task($0, title: "Sample") }
        for i in tasks.indices { tasks[i].dueDate = now.addingTimeInterval(Double(i - 5) * 60) }
        let snapshot = try ContextualStatusProjector().project(tasks: tasks.reversed(), context: CapacityContext(), now: now, calendar: calendar("UTC"), limit: 6)
        XCTAssertEqual(snapshot.deadlines.count, 6)
        XCTAssertTrue(snapshot.deadlines.allSatisfy(\.overdue))
        let text = snapshot.render(calendar: calendar("UTC"))
        XCTAssertTrue(text.contains("provenance unrecorded"))
        XCTAssertTrue(text.contains(snapshot.priorities[0].id.uuidString))
        XCTAssertFalse(text.contains("confirmed"))
    }

    @MainActor
    func testProductionRepeatedStatusDoesNotMutateTasksOrCreateReminders() throws {
        let tasks = try (1...80).map { try task($0) }
        let repository = PortableTaskRepository(tasks: tasks), messages = PortableConversationRepository()
        let service = TaskService(repository: repository)
        var writes = 0; service.setMutationHandler { writes += 1 }
        let conversation = ConversationService(taskService: service, repository: messages, submissionPolicy: .routineOnSubmission)
        var replies: [String] = []
        for i in 0..<3 {
            let response = try conversation.submit("Status?", at: now.addingTimeInterval(Double(i)))
            replies.append(try XCTUnwrap(response.last).content)
        }
        XCTAssertEqual(Set(replies).count, 1)
        XCTAssertEqual(repository.tasks, tasks)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(messages.messages.count, 6) // Transcript writes are intentional; no task writes.
        XCTAssertTrue(messages.messages.allSatisfy { $0.proposal == nil })
    }
}
