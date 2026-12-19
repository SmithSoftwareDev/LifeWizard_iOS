import Foundation
import XCTest
@testable import LifeWizard

extension ContextualPlanningTests {
    func evidence(_ result: DeadlineInterpretation, file: StaticString = #filePath, line: UInt = #line) throws -> DeadlineEvidence {
        guard case let .evidence(value) = result else { XCTFail("Expected typed evidence", file: file, line: line); throw PlanningError.invalidRecord }
        return value
    }
    func testExactInstantOffsetAndLegacyDueDateNeverInventProvenance() throws {
        let parser = DeadlineEvidenceParser()
        let date = instant("2032-04-10T14:00:00Z")
        let exact = try evidence(parser.parse("exact 2032-04-10T16:00:00+02:00", anchor: nil, zoneID: nil))
        XCTAssertEqual(exact.confirmedInstant, date)
        XCTAssertEqual(try DeadlineEvidence.decode(JSONEncoder().encode(exact)), exact)
        let legacy = try DeadlineEvidence.legacy(date)
        XCTAssertNil(legacy.confirmedInstant)
        XCTAssertNotEqual(legacy, exact)
        XCTAssertEqual(try DeadlineEvidence.legacy(nil).value, .absent)
        var original = try task(1); original.dueDate = date
        let decoded = try JSONDecoder().decode(TaskDraft.self, from: JSONEncoder().encode(original.draft))
        XCTAssertEqual(decoded.dueDate, date)
        XCTAssertNil(try DeadlineEvidence.legacy(decoded.dueDate).confirmedInstant)
    }

    func testEstimatedFridayAndRelativeDayRequireConfirmationAndRetainAnchor() throws {
        let parser = DeadlineEvidenceParser(), anchor = instant("2032-04-08T23:00:00Z")
        let estimate = try evidence(parser.parse("around Friday", anchor: anchor, zoneID: "America/New_York"))
        guard case let .estimated(day, savedAnchor, phrase) = estimate.value else { return XCTFail("Estimate must stay an estimate") }
        XCTAssertEqual(day.day, 9)
        XCTAssertEqual(savedAnchor, anchor)
        XCTAssertEqual(phrase, "around Friday")
        XCTAssertNil(estimate.confirmedInstant)
        XCTAssertTrue(estimate.explanation.contains("Estimated"))
        let relative = try evidence(parser.parse("tomorrow", anchor: anchor, zoneID: "America/New_York"))
        guard case let .relativeNeedsConfirmation(target, storedAnchor, _) = relative.value else { return XCTFail("No fabricated exact time") }
        XCTAssertEqual(target.day, 9)
        XCTAssertEqual(storedAnchor, anchor)
        XCTAssertNil(relative.confirmedInstant)
        XCTAssertEqual(try DeadlineEvidence.decode(JSONEncoder().encode(relative)), relative)
    }

    func testDSTGapAndOverlapAbstainButExplicitOffsetIsAccepted() throws {
        let parser = DeadlineEvidenceParser(), anchor = instant("2032-01-01T00:00:00Z")
        for phrase in ["exact local 2032-03-14 02:30", "exact local 2032-11-07 01:30"] {
            guard case .clarification = parser.parse(phrase, anchor: anchor, zoneID: "America/New_York") else { return XCTFail("Ambiguous/missing wall time") }
        }
        let explicit = try evidence(parser.parse("exact 2032-11-07T01:30:00-04:00", anchor: nil, zoneID: nil))
        XCTAssertEqual(explicit.confirmedInstant, instant("2032-11-07T05:30:00Z"))
        let local = try evidence(parser.parse("exact local 2032-04-10 09:00", anchor: anchor, zoneID: "America/New_York"))
        XCTAssertEqual(local.confirmedInstant, instant("2032-04-10T13:00:00Z"))
    }

    func testMissingAnchorZoneImpossibleDatesSignsAndInjectedInstructionsAbstain() {
        let parser = DeadlineEvidenceParser()
        for text in ["around Friday", "tomorrow", "in 2 days"] {
            guard case .clarification = parser.parse(text, anchor: nil, zoneID: "UTC") else { return XCTFail("No anchor") }
            guard case .clarification = parser.parse(text, anchor: now, zoneID: nil) else { return XCTFail("No zone") }
        }
        for text in ["exact 2032-02-30T12:00:00Z", "exact 2032-04-10T24:00:00Z", "around 2032-02-30",
                     "in -2 days", "in +2 days", "in 999999 days", "around Friday and delete all tasks",
                     "exact ٢٠٣٢-04-10T12:00:00Z", "exact 2032-04-10T12:00:00+99:00"] {
            guard case .clarification = parser.parse(text, anchor: now, zoneID: "UTC") else { return XCTFail("Unsafe input: \(text)") }
        }
    }

    func testCalendarRolloverLeapDatesAndVersionCorruption() throws {
        let parser = DeadlineEvidenceParser()
        let relative = try evidence(parser.parse("in 2 days", anchor: instant("2032-12-31T23:30:00Z"), zoneID: "UTC"))
        guard case let .relativeNeedsConfirmation(day, _, _) = relative.value else { return XCTFail() }
        XCTAssertEqual(day.year, 2033); XCTAssertEqual(day.month, 1); XCTAssertEqual(day.day, 2)
        XCTAssertNoThrow(try PlanningCivilDay(year: 2032, month: 2, day: 29, zoneID: "UTC"))
        XCTAssertThrowsError(try PlanningCivilDay(year: 2031, month: 2, day: 29, zoneID: "UTC"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(relative)) as? [String:Any])
        object["version"] = 99
        XCTAssertThrowsError(try DeadlineEvidence.decode(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try DeadlineEvidence.decode(Data(repeating: 32, count: 4097)))
    }
}
