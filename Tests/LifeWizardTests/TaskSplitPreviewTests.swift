import Foundation
import XCTest
@testable import LifeWizard

extension ContextualPlanningTests {
    func split(_ source: LifeTask, current: [LifeTask]? = nil) throws -> TaskSplitPreview {
        try TaskSplitPlanner().preview(expected: source, current: current ?? [source],
            proposed: [task(20, title: "Prepare sample").draft, task(21, title: "Label sample").draft],
            reminderTaskIDs: [], pendingTaskIDs: [], at: now)
    }
    func testSplitPreviewPreservesSourceIdentityAndNeverGrantsExecution() throws {
        var source = try task(1, title: "Prepare and label sample"); source.notes = "Synthetic source-only notes"
        let plan = try split(source)
        XCTAssertEqual(plan.source, source)
        XCTAssertEqual(plan.children.map(\.parentTaskID), [source.id,source.id])
        XCTAssertEqual(Set(plan.children.map(\.id)).count, 2)
        XCTAssertTrue(plan.children.allSatisfy { $0.notes == nil && $0.status == .pending })
        XCTAssertFalse(plan.productionExecutionEnabled)
        XCTAssertEqual(plan.observe([source]), .noMaterializationObserved)
        XCTAssertEqual(plan.observe(nil), .unknown)
        var raw = try task(20).draft; raw.title = "  Prepare sample  "
        let canonical = try TaskSplitPlanner().preview(expected: source, current: [source],
            proposed: [raw, task(21, title: "Label sample").draft], reminderTaskIDs: [], pendingTaskIDs: [], at: now)
        XCTAssertEqual(canonical.children[0].title, "Prepare sample")
        let observed = try canonical.children.map { try LifeTask(id: $0.id, draft: $0, createdAt: now) }
        XCTAssertEqual(canonical.observe([source] + observed), .materializationObserved)
    }

    func testSplitRejectsDuplicateTitlesIDsExistingRecordAndInvalidDraft() throws {
        let source = try task(1), a = try task(20)
        let planner = TaskSplitPlanner()
        for proposed in [[a.draft,a.draft], [a.draft,try task(21,title:a.title).draft], [source.draft,a.draft], [a.draft]] {
            XCTAssertThrowsError(try planner.preview(expected: source, current: [source], proposed: proposed, reminderTaskIDs: [], pendingTaskIDs: [], at: now))
        }
        var invalid = try task(21).draft; invalid.title = "  "
        XCTAssertThrowsError(try planner.preview(expected: source, current: [source], proposed: [a.draft,invalid], reminderTaskIDs: [], pendingTaskIDs: [], at: now))
    }

    func testSplitRejectsStaleSourceCompletionDeletionRecurrenceRemindersAndApprovals() throws {
        let original = try task(1), planner = TaskSplitPlanner()
        for mode in 0..<6 {
            var fresh = original
            if mode == 0 { fresh.notes = "Changed at identical timestamp" }
            if mode == 1 { fresh.status = .completed }
            if mode == 3 { fresh.recurrence = TaskRecurrence(frequency: .daily, interval: 1) }
            let expected = mode == 3 ? fresh : original
            XCTAssertThrowsError(try planner.preview(expected: expected, current: mode == 2 ? [] : [fresh],
                proposed: [task(20).draft, task(21).draft], reminderTaskIDs: mode == 4 ? [original.id] : [],
                pendingTaskIDs: mode == 5 ? [original.id] : [], at: now))
        }
    }

    func testSplitRejectsChildDependentAndExistingParentRelationships() throws {
        var source = try task(1), other = try task(2)
        for variant in 0..<3 {
            source.parentTaskID = nil; other.parentTaskID = nil; other.dependencyIDs = []
            if variant == 0 { other.parentTaskID = source.id }
            if variant == 1 { other.dependencyIDs = [source.id] }
            if variant == 2 { source.parentTaskID = other.id }
            XCTAssertThrowsError(try split(source, current: [source,other]))
        }
    }

    @MainActor
    func testPartialCommitThenThrowAndReconstructedObservationCannotAuthorizeRetry() throws {
        let source = try task(1), plan = try split(source)
        let repository = PortableTaskRepository(tasks: [source])
        let materialized = try plan.children.map { try LifeTask(id: $0.id, draft: $0, createdAt: now) }
        // Controlled synthetic repository writes, not an enabled split executor.
        try repository.save(materialized[0])
        XCTAssertEqual(plan.observe(repository.tasks), .unknown)
        XCTAssertFalse(plan.productionExecutionEnabled)
        repository.failAfterBatchCommit = true
        XCTAssertThrowsError(try repository.save(materialized))
        let restartedObserver = plan
        XCTAssertEqual(restartedObserver.observe(repository.tasks), .materializationObserved)
        XCTAssertFalse(restartedObserver.productionExecutionEnabled)
        XCTAssertThrowsError(try plan.revalidate(current: repository.tasks, reminderTaskIDs: [], pendingTaskIDs: []))
        XCTAssertEqual(repository.tasks.count, 3)
        XCTAssertEqual(repository.tasks.first, source)
        var mismatched = repository.tasks; mismatched[1].title = "Conflicting child"
        XCTAssertEqual(plan.observe(mismatched), .unknown)
        XCTAssertEqual(plan.observe(materialized), .unknown) // Source deleted.
    }

    @MainActor
    func testBeforeCommitFaultAndReadUnavailabilityAreNotProofOfRollback() throws {
        let source = try task(1), plan = try split(source)
        let repository = PortableTaskRepository(tasks: [source])
        repository.failBatchAfterStaging = true
        let records = try plan.children.map { try LifeTask(id: $0.id, draft: $0, createdAt: now) }
        XCTAssertThrowsError(try repository.save(records))
        XCTAssertEqual(plan.observe(repository.tasks), .noMaterializationObserved)
        XCTAssertFalse(plan.productionExecutionEnabled)
        repository.failReads = true
        XCTAssertThrowsError(try repository.fetchTasks())
        XCTAssertEqual(plan.observe(nil), .unknown)
        XCTAssertEqual(repository.tasks, [source])
    }
}
