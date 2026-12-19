import Foundation
import XCTest
@testable import LifeWizard

extension ContextualPlanningTests {
    func testThousandNodeDependencyAndParentChainsStayReadOnlyAndChooseLeaf() throws {
        for parentChain in [false,true] {
            var tasks = try (1...1_000).map { try task($0) }
            if parentChain {
                for i in 1..<tasks.count { tasks[i].parentTaskID = tasks[i - 1].id }
            } else {
                for i in 0..<(tasks.count - 1) { tasks[i].dependencyIDs = [tasks[i + 1].id] }
            }
            let before = tasks, start = ProcessInfo.processInfo.systemUptime
            let projection = try ContextualStatusProjector().project(tasks: tasks, context: CapacityContext(), now: now, calendar: calendar("UTC"))
            print("LW027B_CHAIN parent=\(parentChain) tasks=1000 seconds=\(ProcessInfo.processInfo.systemUptime - start)")
            XCTAssertEqual(projection.priorities.map(\.id), [tasks.last!.id])
            XCTAssertEqual(tasks, before)
        }
    }
    func testStatusDisambiguatesDeadlineAndNextIdentityEvenOutsidePriorityWindow() throws {
        var a = try task(1, title: "Same"), b = try task(2, title: "Same")
        a.status = .waiting; a.dueDate = now
        b.estimatedDurationMinutes = 5
        let snapshot = try ContextualStatusProjector().project(tasks: [a,b], context: CapacityContext(), now: now, calendar: calendar("UTC"))
        XCTAssertEqual(snapshot.priorities.map(\.id), [b.id])
        let text = snapshot.render(calendar: calendar("UTC"))
        XCTAssertTrue(text.contains("Next: Same [\(b.id.uuidString)]"))
        XCTAssertTrue(text.contains("Same [\(a.id.uuidString)]:"))
        XCTAssertEqual(snapshot.ambiguousDisplayedIDs, [a.id,b.id])
    }
    func testOrderAllowsUnrelatedUpdatesButRejectsMissingAnchorAndCorruptGraph() throws {
        let a = try task(1), b = try task(2)
        var c = try task(3); c.notes = "Unrelated revision"
        let order = try PlanningOrder(scopeID: scope).placing(a.id, .after, anchor: b.id,
            expected: [a,b], current: [a,b,c], scope: scope)
        XCTAssertEqual(try order.project([c,b,a], context: CapacityContext(), now: now, scope: scope).map(\.id), [b.id,a.id,c.id])
        XCTAssertThrowsError(try order.project([a,c], context: CapacityContext(), now: now, scope: scope))
        var cycleA = a, cycleB = b; cycleA.dependencyIDs = [b.id]; cycleB.dependencyIDs = [a.id]
        XCTAssertThrowsError(try order.project([cycleA,cycleB,c], context: CapacityContext(), now: now, scope: scope))
    }

    func testIndependentOrderingProposalsArePureValuesNotConcurrentStoreCommits() throws {
        let tasks = try (1...3).map { try task($0) }, original = try PlanningOrder(scopeID: scope)
        let left = try original.placing(tasks[0].id, .after, anchor: tasks[1].id, expected: Array(tasks.prefix(2)), current: tasks, scope: scope)
        let right = try original.placing(tasks[0].id, .tied, anchor: tasks[1].id, expected: Array(tasks.prefix(2)), current: tasks, scope: scope)
        XCTAssertNotEqual(left, right)
        XCTAssertEqual(original.groups, [])
        var updated = tasks; updated[0].notes = "Same-time revision"
        XCTAssertThrowsError(try original.placing(tasks[0].id, .after, anchor: tasks[1].id, expected: Array(tasks.prefix(2)), current: updated, scope: scope))
    }

    func testCorruptTasksAndContextDoNotProduceAnEmptySuccessfulStatus() throws {
        let original = try task(1), projector = ContextualStatusProjector()
        for variant in 0..<4 {
            var changed = original
            if variant == 0 { changed.dueDate = Date(timeIntervalSinceReferenceDate: .infinity) }
            if variant == 1 { changed.title = " " }
            if variant == 2 { changed.estimatedDurationMinutes = -1 }
            if variant == 3 { changed.completedAt = Date(timeIntervalSinceReferenceDate: .nan) }
            XCTAssertThrowsError(try projector.project(tasks: [changed], context: CapacityContext(), now: now, calendar: calendar("UTC")))
        }
        XCTAssertThrowsError(try projector.project(tasks: [original], context: CapacityContext(availableMinutes: -1), now: now, calendar: calendar("UTC")))
        XCTAssertThrowsError(try projector.project(tasks: [original], context: CapacityContext(), now: Date(timeIntervalSinceReferenceDate: .nan), calendar: calendar("UTC")))
    }

    func testFocusCannotPromoteFutureLaterWaitingBlockedOrCompletedTargets() throws {
        let a = try task(1), baselineTarget = try task(2), c = calendar("UTC"), order = try PlanningOrder(scopeID: scope)
        for variant in 0..<5 {
            var target = baselineTarget
            if variant == 0 { target.scheduledStart = now.addingTimeInterval(60) }
            if variant == 1 { target.organization = .later }
            if variant == 2 { target.status = .waiting }
            if variant == 3 { target.dependencyIDs = [a.id] }
            if variant == 4 { target.status = .completed }
            if target.isOpen {
                let overlay = try DayPlanningOverlay(scopeID: scope, expected: target, current: [a,target], kind: .focus, now: now, calendar: c)
                XCTAssertEqual(try order.project([a,target], context: CapacityContext(), now: now, scope: scope, overlay: overlay, calendar: c).map(\.id), [a.id])
            } else {
                XCTAssertThrowsError(try DayPlanningOverlay(scopeID: scope, expected: target, current: [a,target], kind: .focus, now: now, calendar: c))
            }
        }
    }

    func testEveryProvenanceVariantRoundTripsAndUncertaintyNeverBecomesExact() throws {
        let day = try PlanningCivilDay(year: 2032, month: 4, day: 10, zoneID: "UTC")
        let forms: [DeadlineEvidence.Value] = [.absent, .legacyStored(now), .exact(now, zoneID: "UTC"),
            .estimated(day, anchor: now, phrase: "around Friday"), .relativeNeedsConfirmation(day, anchor: now, phrase: "tomorrow")]
        for form in forms {
            let value = try DeadlineEvidence(form)
            XCTAssertEqual(try DeadlineEvidence.decode(JSONEncoder().encode(value)), value)
            if case .exact = form {} else { XCTAssertNil(value.confirmedInstant) }
        }
        XCTAssertThrowsError(try PlanningCivilDay(year: 2011, month: 12, day: 30, zoneID: "Pacific/Apia"))
        XCTAssertThrowsError(try PlanningCivilDay(year: 2032, month: 4, day: 10, zoneID: "Not/AZone"))
        XCTAssertThrowsError(try DeadlineEvidence.decode(Data("{\"version\":1,\"value\":null}".utf8)))
    }

    func testSplitRejectsDanglingReminderAndApprovalIdentityReuse() throws {
        let a = try task(1), children = try [task(20).draft, task(21).draft]
        let planner = TaskSplitPlanner()
        XCTAssertThrowsError(try planner.preview(expected: a, current: [a], proposed: children, reminderTaskIDs: [children[0].id], pendingTaskIDs: [], at: now))
        XCTAssertThrowsError(try planner.preview(expected: a, current: [a], proposed: children, reminderTaskIDs: [], pendingTaskIDs: [children[0].id], at: now))
        let plan = try split(a)
        XCTAssertEqual(plan.observe([a,a]), .unknown)
    }

    @MainActor
    func testStatusReaderNeverLoadsHistoryOrWritesAndPropagatesEveryReadFailure() throws {
        let task = try task(1), tasks = PortableTaskRepository(tasks: [task]), conversation = PlanningContextOnlyRepository()
        let preferences = PlanningReadFault()
        let reader = ContextualStatusReader(tasks: tasks, conversation: conversation, preferences: preferences)
        let snapshot = try reader.read(scope: scope, now: now, calendar: calendar("UTC"))
        XCTAssertEqual(snapshot.priorities.map(\.id), [task.id])
        tasks.failReads = true
        XCTAssertThrowsError(try reader.read(scope: scope, now: now, calendar: calendar("UTC")))
        tasks.failReads = false; conversation.failSession = true
        XCTAssertThrowsError(try reader.read(scope: scope, now: now, calendar: calendar("UTC")))
        conversation.failSession = false; preferences.fail = true
        XCTAssertThrowsError(try reader.read(scope: scope, now: now, calendar: calendar("UTC")))
        XCTAssertEqual(conversation.historyReads, 0)
        XCTAssertEqual(conversation.writes, 0)
        XCTAssertEqual(tasks.tasks, [task])
    }
}

@MainActor
private final class PlanningReadFault: PlanningPreferencesReading {
    var fail = false
    func order(scopeID: UUID) throws -> PlanningOrder? {
        if fail { throw PlanningError.invalidRecord }; return nil
    }
}

@MainActor
private final class PlanningContextOnlyRepository: ConversationRepository {
    var failSession = false
    var writes = 0
    var historyReads = 0
    func fetchSession() throws -> CapacityContext {
        if failSession { throw PlanningError.invalidRecord }; return CapacityContext()
    }
    func fetchMessages() throws -> [ConversationMessage] { historyReads += 1; throw PlanningError.invalidRecord }
    func save(_ message: ConversationMessage) throws { writes += 1; throw PlanningError.invalidRecord }
    func save(_ message: ConversationMessage, session: CapacityContext) throws { writes += 1; throw PlanningError.invalidRecord }
    func saveSession(_ context: CapacityContext) throws { writes += 1; throw PlanningError.invalidRecord }
    func deleteAll() throws { writes += 1; throw PlanningError.invalidRecord }
    func deleteAll(session: CapacityContext) throws { writes += 1; throw PlanningError.invalidRecord }
}
