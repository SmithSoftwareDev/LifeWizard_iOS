import Foundation
import XCTest
@testable import LifeWizard

/// Real Foundation-only LifeWizard code, no mock implementation of the planner.
final class LinuxCoreTests: XCTestCase {
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 9))!
    }

    func testUnscheduledTaskDoesNotInventDates() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Pay bill"))
        XCTAssertNil(task.dueDate)
        XCTAssertNil(task.scheduledStart)
        XCTAssertEqual(task.organization, .inbox)
        XCTAssertEqual(task.priority, .normal)
    }

    func testBatchParserDeDuplicatesAndDoesNotInferScheduling() throws {
        let drafts = try TaskInputParser().parse("Wash dishes; wash dishes, Fold towels\nand Box books")
        XCTAssertEqual(drafts.map(\.title), ["Wash dishes", "Fold towels", "Box books"])
        XCTAssertTrue(drafts.allSatisfy { $0.dueDate == nil && $0.scheduledStart == nil })
        XCTAssertTrue(drafts.allSatisfy { $0.organization == .inbox })
    }

    func testParserRejectsOnlyWhitespaceAndSeparators() {
        XCTAssertThrowsError(try TaskInputParser().parse(" , ;\n  "))
    }

    func testTaskValidationPreventsZeroDurationAndSelfDependency() {
        XCTAssertThrowsError(try LifeTask(draft: TaskDraft(title: "Invalid", estimatedDurationMinutes: 0)))
        let id = UUID()
        XCTAssertThrowsError(try LifeTask(
            id: id, draft: TaskDraft(id: id, title: "Self-dependency", dependencyIDs: [id])
        ))
    }

    func testDependencyIsBlockedUntilPrerequisiteCompleted() throws {
        let prerequisite = try LifeTask(draft: TaskDraft(title: "Prepare documents"))
        let dependent = try LifeTask(draft: TaskDraft(
            title: "Submit application", dependencyIDs: [prerequisite.id]
        ))
        XCTAssertTrue(TaskGraph(tasks: [prerequisite, dependent]).hasUnresolvedDependencies(dependent))
        var finished = prerequisite
        finished.setStatus(.completed)
        XCTAssertFalse(TaskGraph(tasks: [finished, dependent]).hasUnresolvedDependencies(dependent))
    }

    func testMissingDependencyNeverLooksReady() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Dependent", dependencyIDs: [UUID()]))
        XCTAssertTrue(TaskGraph(tasks: [task]).hasUnresolvedDependencies(task))
    }

    func testUnsuitableCapacityIsNotEligible() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Needs metadata"))
        let policy = TaskEligibilityPolicy()
        let now = date(2026, 10, 17)
        XCTAssertEqual(policy.assess(
            task, in: [task], context: CapacityContext(availableMinutes: 15), now: now
        ), .capacityIncompatible)
        XCTAssertEqual(policy.assess(
            task, in: [task], context: CapacityContext(), now: now
        ), .eligible)
    }

    func testMonthlyRecurrenceClampsLeapFebruary() throws {
        let result = try RecurrenceEngine(calendar: calendar).advance(
            date(2024, 1, 31),
            recurrence: TaskRecurrence(frequency: .monthly, interval: 1),
            intervals: 1
        )
        let parts = calendar.dateComponents([.year, .month, .day], from: result)
        XCTAssertEqual(parts.year, 2024)
        XCTAssertEqual(parts.month, 2)
        XCTAssertEqual(parts.day, 29)
    }

    func testDailySuccessorDoesNotMutateOccurrenceOnRead() throws {
        let anchor = date(2026, 10, 17)
        var task = try LifeTask(draft: TaskDraft(
            title: "Walk", scheduledStart: anchor,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)
        ), createdAt: anchor)
        var engine = RecurrenceEngine(calendar: calendar)
        try engine.establishSeries(for: &task)
        XCTAssertNotNil(task.recurrenceSeriesID)
        XCTAssertEqual(task.recurrenceOccurrenceDate, anchor)
        let successor = try XCTUnwrap(engine.successor(
            for: task, terminalDate: anchor.addingTimeInterval(60)
        ))
        XCTAssertEqual(successor.scheduledStart, date(2026, 10, 18))
        XCTAssertEqual(task.status, .pending)
        XCTAssertEqual(task.recurrenceOccurrenceDate, anchor)
    }

    func testWaitingTasksAreNeverEligible() throws {
        let task = try LifeTask(draft: TaskDraft(title: "Waiting", status: .waiting))
        XCTAssertNotEqual(TaskEligibilityPolicy().assess(
            task, in: [task], context: CapacityContext(), now: date(2026, 10, 17)
        ), .eligible)
    }
}
