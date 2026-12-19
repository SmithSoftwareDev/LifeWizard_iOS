import Foundation
import XCTest
@testable import LifeWizard

final class PortableScriptureTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func testBundledKJVContainsEveryCanonicalBookAndRepresentativePassages() throws {
        let service = try KJVScriptureService()
        XCTAssertEqual(service.bookNames, KJVScriptureService.canonicalBookNames)
        XCTAssertEqual(service.selectionPool.count, 31_102)
        XCTAssertEqual(Set(service.selectionPool).count, 31_102)

        for book in service.bookNames {
            let chapter = try service.chapter(containing: ScriptureReference(book: book, chapter: 1, verse: 1))
            XCTAssertEqual(chapter.book, book)
            XCTAssertEqual(chapter.chapter, 1)
            XCTAssertEqual(chapter.verses.first?.reference.verse, 1)
        }
        XCTAssertEqual(try service.verse(at: ScriptureReference(book: "Genesis", chapter: 1, verse: 1)).text, "In the beginning God created the heaven and the earth.")
        XCTAssertEqual(try service.verse(at: ScriptureReference(book: "Psalms", chapter: 23, verse: 1)).text, "A Psalm of David. The Lord is my shepherd; I shall not want.")
        XCTAssertEqual(try service.verse(at: ScriptureReference(book: "John", chapter: 3, verse: 16)).text, "For God so loved the world, that he gave his only begotten Son, that whosoever believeth in him should not perish, but have everlasting life.")
        XCTAssertEqual(try service.verse(at: ScriptureReference(book: "Revelation of John", chapter: 22, verse: 21)).text, "The grace of our Lord Jesus Christ be with you all. Amen.")
    }

    func testDailySelectionHasNoEarlyRepeatsAcrossTwoYears() throws {
        let service = try KJVScriptureService()
        let start = date(2027, 1, 1, calendar: utc)
        let selections = try (0..<730).map { offset in
            try service.scripture(for: utc.date(byAdding: .day, value: offset, to: start)!, calendar: utc)
        }
        XCTAssertEqual(Set(selections.map(\.verse.reference)).count, 730)
        for index in selections.indices.dropFirst() {
            XCTAssertNotEqual(selections[index - 1].verse.reference, selections[index].verse.reference)
        }
        for startIndex in 0...(selections.count - 365) {
            XCTAssertEqual(Set(selections[startIndex..<(startIndex + 365)].map(\.verse.reference)).count, 365)
        }
    }

    func testSameLocalDateIsStableAcrossServiceReinitializationAndCalendarBoundaries() throws {
        let date = self.date(2028, 2, 29, calendar: utc)
        let first = try KJVScriptureService().scripture(for: date, calendar: utc)
        let second = try KJVScriptureService().scripture(for: date, calendar: utc)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.localDateKey, "2028-02-29")

        let newYearsEve = try KJVScriptureService().scripture(for: self.date(2027, 12, 31, calendar: utc), calendar: utc)
        let newYear = try KJVScriptureService().scripture(for: self.date(2028, 1, 1, calendar: utc), calendar: utc)
        XCTAssertNotEqual(newYearsEve.verse.reference, newYear.verse.reference)
    }

    func testLocalCalendarDateControlsSelectionAcrossTimeZonesAndDST() throws {
        let service = try KJVScriptureService()
        var losAngeles = Calendar(identifier: .gregorian)
        losAngeles.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let springForward = date(2027, 3, 14, calendar: losAngeles)
        let fallBack = date(2027, 11, 7, calendar: losAngeles)
        XCTAssertEqual(try service.scripture(for: springForward, calendar: losAngeles).localDateKey, "2027-03-14")
        XCTAssertEqual(try service.scripture(for: fallBack, calendar: losAngeles).localDateKey, "2027-11-07")

        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let sameTokyoDate = date(2027, 3, 14, calendar: tokyo)
        XCTAssertEqual(
            try service.scripture(for: springForward, calendar: losAngeles).verse.reference,
            try service.scripture(for: sameTokyoDate, calendar: tokyo).verse.reference
        )
    }

    func testExistingReviewPreferenceDecodesWithoutChangingMorningChoice() throws {
        let legacy = """
        {"morningEnabled":true,"morningTime":{"hour":7,"minute":15},"eveningEnabled":false,"eveningTime":{"hour":18,"minute":0},"includeTaskTitles":false}
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(DailyReviewSettings.self, from: legacy)

        XCTAssertTrue(decoded.morningEnabled)
        XCTAssertEqual(decoded.morningTime, try ReminderTime(hour: 7, minute: 15))
        XCTAssertTrue(decoded.dailyScriptureEnabled)
        XCTAssertFalse(decoded.eveningEnabled)
        XCTAssertFalse(decoded.includeTaskTitles)
    }

    func testDatedMorningPlannerKeepsVerseDateAcrossDSTTransition() throws {
        var losAngeles = Calendar(identifier: .gregorian)
        losAngeles.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let now = date(2027, 3, 13, calendar: losAngeles)
        let service = try KJVScriptureService()
        let requests = try ReminderSchedulePlanner().reviewRequests(
            settings: DailyReviewSettings(morningEnabled: true, morningTime: try ReminderTime(hour: 2, minute: 30)),
            scriptureProvider: service,
            now: now,
            calendar: losAngeles
        )
        let springForward = try XCTUnwrap(requests.first {
            $0.identifier == ReminderSchedulePlanner.morningScriptureIdentifierPrefix + "2027-03-14"
        })
        guard case let .calendar(components, repeats) = springForward.trigger else {
            return XCTFail("Expected a date-specific calendar trigger")
        }
        XCTAssertFalse(repeats)
        XCTAssertEqual([components.year, components.month, components.day], [2027, 3, 14])
        let expected = try service.scripture(for: date(2027, 3, 14, calendar: losAngeles), calendar: losAngeles)
        XCTAssertEqual(springForward.body, "“\(expected.verse.text)”\n\(expected.verse.reference.displayName) — KJV")
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }
}
