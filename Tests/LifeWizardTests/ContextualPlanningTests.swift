import Foundation
import XCTest
@testable import LifeWizard

final class ContextualPlanningTests: XCTestCase {
    let scope = UUID(uuidString: "270B0000-0000-4000-8000-000000000001")!
    let now = Date(timeIntervalSince1970: 1_965_254_400)
    func task(_ n: Int, title: String? = nil, priority: TaskPriority = .normal) throws -> LifeTask {
        let id = UUID(uuidString: String(format: "270B0000-0000-4000-8000-%012x", n))!
        return try LifeTask(id: id, draft: TaskDraft(id: id, title: title ?? "Sample \(n)", priority: priority), createdAt: now)
    }

    func testBeforeAfterTiesAndAnchorMovePreserveUnrelatedOrder() throws {
        let tasks = try (1...5).map { try task($0) }
        var order = try PlanningOrder(scopeID: scope, groups: tasks.map { [$0.id] })
        order = try order.placing(tasks[4].id, .before, anchor: tasks[1].id, expected: [tasks[4],tasks[1]], current: tasks, scope: scope)
        XCTAssertEqual(order.groups.flatMap { $0 }, [tasks[0],tasks[4],tasks[1],tasks[2],tasks[3]].map(\.id))
        order = try order.placing(tasks[2].id, .tied, anchor: tasks[1].id, expected: [tasks[2],tasks[1]], current: tasks, scope: scope)
        order = try order.placing(tasks[3].id, .tied, anchor: tasks[1].id, expected: [tasks[3],tasks[1]], current: tasks, scope: scope)
        XCTAssertEqual(Set(order.groups.last!), Set(tasks[1...3].map(\.id)))
        order = try order.placing(tasks[1].id, .after, anchor: tasks[0].id, expected: [tasks[1],tasks[0]], current: tasks, scope: scope)
        XCTAssertEqual(order.groups[1], [tasks[1].id])
        XCTAssertEqual(try order.project(tasks, context: CapacityContext(), now: now, scope: scope).count, 5)
    }

    func testSelfMissingDuplicateCrossScopeAndTimestampCollisionReject() throws {
        let a = try task(1), b = try task(2)
        let order = try PlanningOrder(scopeID: scope)
        XCTAssertThrowsError(try order.placing(a.id, .before, anchor: a.id, expected: [a], current: [a,b], scope: scope))
        XCTAssertThrowsError(try order.placing(a.id, .before, anchor: b.id, expected: [a,b], current: [a], scope: scope))
        var changed = b; changed.notes = "Concurrent synthetic change"
        XCTAssertThrowsError(try order.placing(a.id, .before, anchor: b.id, expected: [a,b], current: [a,changed], scope: scope))
        XCTAssertThrowsError(try order.project([a,a], context: CapacityContext(), now: now, scope: scope))
        XCTAssertThrowsError(try order.project([a,b], context: CapacityContext(), now: now, scope: b.id))
        XCTAssertThrowsError(try PlanningOrder(scopeID: scope, groups: [[a.id],[a.id]]))
        XCTAssertThrowsError(try PlanningOrder(scopeID: scope, groups: [[]]))
    }

    func testImperativePlacementReplacesRelationsWithoutCycle() throws {
        let a = try task(1), b = try task(2)
        var order = try PlanningOrder(scopeID: scope)
        order = try order.placing(a.id, .before, anchor: b.id, expected: [a,b], current: [a,b], scope: scope)
        order = try order.placing(b.id, .before, anchor: a.id, expected: [a,b], current: [a,b], scope: scope)
        XCTAssertEqual(order.groups, [[b.id],[a.id]])
        XCTAssertThrowsError(try order.project([a], context: CapacityContext(), now: now, scope: scope))
    }

    func testSafetyAndProjectSuppressionOverridePreferences() throws {
        var a = try task(1), urgent = try task(2, priority: .urgent), blocked = try task(3)
        a.organization = .now
        blocked.dependencyIDs = [a.id]
        var child = try task(4); child.parentTaskID = a.id
        let tasks = [a,urgent,blocked,child]
        let order = try PlanningOrder(scopeID: scope, groups: [[blocked.id],[child.id],[a.id],[urgent.id]])
        XCTAssertEqual(try order.project(tasks, context: CapacityContext(), now: now, scope: scope).map(\.id), [urgent.id,child.id])
        XCTAssertTrue(try order.project(tasks, context: CapacityContext(availableMinutes: 10), now: now, scope: scope).isEmpty)
        XCTAssertTrue(try order.project(tasks, context: CapacityContext(isPaused: true), now: now, scope: scope).isEmpty)
    }

    func testPermutationTotalOrderAndLegacySelectorAgreement() throws {
        let tasks = try (1...120).map { try task($0, title: "Same", priority: $0 % 9 == 0 ? .urgent : .normal) }
        let empty = try PlanningOrder(scopeID: scope)
        let baseline = try empty.project(tasks, context: CapacityContext(), now: now, scope: scope)
        if case let .task(selected, _) = NextActionSelector().select(from: tasks, using: CapacityContext(), now: now) {
            XCTAssertEqual(selected.id, baseline.first?.id)
        } else { XCTFail("Expected real candidate") }
        let tied = try PlanningOrder(scopeID: scope, groups: [tasks.map(\.id)])
        var generator = PlanningSeed()
        for shift in 0..<30 {
            let permuted = Array(tasks.dropFirst(shift)) + Array(tasks.prefix(shift))
            XCTAssertEqual(try tied.project(permuted.shuffled(using: &generator), context: CapacityContext(), now: now, scope: scope), baseline)
        }
        let selector = NextActionSelector()
        for a in baseline.prefix(10) {
            XCTAssertFalse(selector.precedes(a,a,using: CapacityContext(),now: now))
            XCTAssertFalse(selector.precedes(a,a,using: CapacityContext(focusedTaskID: a.id),now: now))
            for b in baseline.prefix(10) where selector.precedes(a,b,using: CapacityContext(),now: now) {
                XCTAssertFalse(selector.precedes(b,a,using: CapacityContext(),now: now))
                for c in baseline.prefix(10) where selector.precedes(b,c,using: CapacityContext(),now: now) {
                    XCTAssertTrue(selector.precedes(a,c,using: CapacityContext(),now: now))
                }
            }
        }
    }

    func testOrderRoundTripAndCorruptVersionReject() throws {
        let order = try PlanningOrder(scopeID: scope, groups: [[task(1).id]])
        let data = try JSONEncoder().encode(order)
        XCTAssertEqual(try PlanningOrder.decode(data), order)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
        object["version"] = 99
        XCTAssertThrowsError(try PlanningOrder.decode(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try PlanningOrder.decode(Data(repeating: 32, count: 1_048_577)))
    }
}

struct PlanningSeed: RandomNumberGenerator {
    var value: UInt64 = 27_027
    mutating func next() -> UInt64 { value = value &* 6_364_136_223_846_793_005 &+ 1; return value }
}
