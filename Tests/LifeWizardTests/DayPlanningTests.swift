import Foundation
import XCTest
@testable import LifeWizard

extension ContextualPlanningTests {
    func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: zone)!; return c
    }
    func instant(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    func testFocusExpiresAtLocalMidnightAndDuplicateSettingIsIdempotent() throws {
        let a = try task(1), b = try task(2)
        let c = calendar("America/New_York"), late = instant("2032-04-11T03:59:00Z")
        let overlay = try DayPlanningOverlay(scopeID: scope, expected: b, current: [a,b], kind: .focus, now: late, calendar: c)
        XCTAssertTrue(try overlay.active(in: [a,b], scope: scope, now: late, calendar: c))
        XCTAssertFalse(try overlay.active(in: [a,b], scope: scope, now: overlay.expiresAt, calendar: c))
        XCTAssertEqual(try DayPlanningOverlay(scopeID: scope, expected: b, current: [a,b], kind: .focus, now: late.addingTimeInterval(-60), calendar: c), overlay)
        XCTAssertEqual(try DayPlanningOverlay.decode(JSONEncoder().encode(overlay)), overlay)
    }

    func testDSTDaysAreCalendarIntervalsNotTwentyFourHourTimers() throws {
        let a = try task(1), c = calendar("America/New_York")
        for (date, hours) in [("2032-03-14T16:00:00Z",23.0),("2032-11-07T17:00:00Z",25.0)] {
            let record = try DayPlanningOverlay(scopeID: scope, expected: a, current: [a], kind: .focus, now: instant(date), calendar: c)
            XCTAssertEqual(record.expiresAt.timeIntervalSince(record.startsAt), hours * 3600)
        }
    }

    func testTimezoneChangeStaleSnapshotCompletionDeletionAndPauseCannotPromote() throws {
        let a = try task(1), b = try task(2), c = calendar("UTC")
        let record = try DayPlanningOverlay(scopeID: scope, expected: b, current: [a,b], kind: .focus, now: now, calendar: c)
        XCTAssertFalse(try record.active(in: [a,b], scope: scope, now: now, calendar: calendar("Pacific/Auckland")))
        var changed = b; changed.priority = .urgent
        XCTAssertFalse(try record.active(in: [a,changed], scope: scope, now: now, calendar: c))
        changed = b; changed.status = .completed
        XCTAssertFalse(try record.active(in: [a,changed], scope: scope, now: now, calendar: c))
        XCTAssertFalse(try record.active(in: [a], scope: scope, now: now, calendar: c))
        XCTAssertThrowsError(try DayPlanningOverlay(scopeID: scope, expected: b, current: [a,changed], kind: .focus, now: now, calendar: c))
        let order = try PlanningOrder(scopeID: scope)
        XCTAssertTrue(try order.project([a,b], context: CapacityContext(isPaused: true), now: now, scope: scope, overlay: record, calendar: c).isEmpty)
    }

    func testFocusLowestAndExpiryOnlyOrderWithinSafetyTier() throws {
        let a = try task(1), b = try task(2), urgent = try task(3, priority: .urgent), c = calendar("UTC")
        let tasks = [a,b,urgent], order = try PlanningOrder(scopeID: scope)
        let focus = try DayPlanningOverlay(scopeID: scope, expected: b, current: tasks, kind: .focus, now: now, calendar: c)
        XCTAssertEqual(try order.project(tasks, context: CapacityContext(), now: now, scope: scope, overlay: focus, calendar: c).map(\.id), [urgent.id,b.id,a.id])
        let lowest = try DayPlanningOverlay(scopeID: scope, expected: a, current: tasks, kind: .lowest, now: now, calendar: c)
        XCTAssertEqual(try order.project(tasks, context: CapacityContext(), now: now, scope: scope, overlay: lowest, calendar: c).map(\.id), [urgent.id,b.id,a.id])
        XCTAssertEqual(try order.project(tasks, context: CapacityContext(), now: focus.expiresAt, scope: scope, overlay: focus, calendar: c).map(\.id), [urgent.id,a.id,b.id])
        XCTAssertTrue(try order.project(tasks, context: CapacityContext(availableMinutes: 5), now: now, scope: scope, overlay: focus, calendar: c).isEmpty)
    }

    func testOverlayRejectsCorruptExpiryScopeAndCalendar() throws {
        let a = try task(1), c = calendar("UTC")
        let record = try DayPlanningOverlay(scopeID: scope, expected: a, current: [a], kind: .focus, now: now, calendar: c)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String:Any])
        object["expiresAt"] = 12
        XCTAssertThrowsError(try DayPlanningOverlay.decode(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try record.active(in: [a], scope: UUID(), now: now, calendar: c))
        XCTAssertThrowsError(try DayPlanningOverlay(scopeID: scope, expected: a, current: [a], kind: .focus, now: now, calendar: Calendar(identifier: .hebrew)))
    }
}
