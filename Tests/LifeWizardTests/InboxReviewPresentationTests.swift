import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class InboxReviewPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeTask(
        _ title: String = "Review task", status: TaskStatus = .pending,
        scheduledStart: Date? = nil, dependencyIDs: [UUID] = [],
        duration: Int? = nil, physical: CapacityLevel? = nil,
        mental: CapacityLevel? = nil, leaving: Bool? = nil,
        interaction: Bool? = nil, interruptible: Bool? = nil
    ) throws -> LifeTask {
        try LifeTask(draft: TaskDraft(
            title: title, status: status, scheduledStart: scheduledStart,
            dependencyIDs: dependencyIDs, estimatedDurationMinutes: duration,
            physicalEffort: physical, mentalEffort: mental,
            requiresLeavingHome: leaving, requiresInteraction: interaction,
            isInterruptible: interruptible
        ), createdAt: now)
    }

    func testUnconfiguredSuitabilityFieldsAreAbsent() throws {
        let task = try makeTask()
        XCTAssertEqual(InboxReviewPresentation.suitabilityLines(for: task), [])
        XCTAssertNil(InboxReviewPresentation.planningNotice(
            for: task, tasks: [task], context: CapacityContext(), now: now
        ))
    }

    func testExplicitFalseValuesAreNotTreatedAsMissing() throws {
        let task = try makeTask(duration: 1, physical: .low, mental: .high,
                                leaving: false, interaction: false, interruptible: false)
        XCTAssertEqual(InboxReviewPresentation.suitabilityLines(for: task), [
            "Estimated duration: 1 minutes", "Physical effort: Low",
            "Mental effort: High", "Requires leaving home: No",
            "Requires interaction: No", "Interruptible: No"
        ])
    }

    func testExplicitTrueValuesAreVisible() throws {
        let task = try makeTask(leaving: true, interaction: true, interruptible: true)
        XCTAssertEqual(InboxReviewPresentation.suitabilityLines(for: task), [
            "Requires leaving home: Yes", "Requires interaction: Yes", "Interruptible: Yes"
        ])
    }

    func testWaitingAndFutureScheduledWarningsAreRetained() throws {
        let waiting = try makeTask(status: .waiting)
        let future = try makeTask(scheduledStart: now.addingTimeInterval(3600))
        XCTAssertTrue(InboxReviewPresentation.planningNotice(
            for: waiting, tasks: [waiting], context: CapacityContext(), now: now
        )?.contains("waiting") == true)
        XCTAssertTrue(InboxReviewPresentation.planningNotice(
            for: future, tasks: [future], context: CapacityContext(), now: now
        )?.contains("future") == true)
    }

    func testMissingCapacityMetadataIsNotSilentlyApproved() throws {
        let task = try makeTask()
        let restricted = CapacityContext(availableMinutes: 15)
        XCTAssertTrue(InboxReviewPresentation.planningNotice(
            for: task, tasks: [task], context: restricted, now: now
        )?.contains("not verified") == true)
        XCTAssertTrue(InboxReviewPresentation.planningNotice(
            for: task, tasks: [task], context: nil, now: now
        )?.contains("could not be verified") == true)
    }

    func testUnresolvedDependencyKeepsWarning() throws {
        let task = try makeTask(dependencyIDs: [UUID()])
        XCTAssertTrue(InboxReviewPresentation.planningNotice(
            for: task, tasks: [task], context: CapacityContext(), now: now
        )?.contains("prerequisites") == true)
    }
}
