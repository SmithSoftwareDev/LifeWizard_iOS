import Foundation

struct PlanningCivilDay: Codable, Equatable, Sendable {
    let year: Int
    let month: Int
    let day: Int
    let zoneID: String

    init(year: Int, month: Int, day: Int, zoneID: String) throws {
        self.year = year; self.month = month; self.day = day; self.zoneID = zoneID
        _ = try interval()
    }
    func interval() throws -> DateInterval {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
              zoneID.utf8.count <= 128, let zone = TimeZone(identifier: zoneID) else { throw PlanningError.invalidRecord }
        var c = Calendar(identifier: .gregorian); c.timeZone = zone
        guard let date = c.date(from: DateComponents(year: year, month: month, day: day, hour: 12)),
              c.component(.year, from: date) == year, c.component(.month, from: date) == month,
              c.component(.day, from: date) == day, let interval = c.dateInterval(of: .day, for: date) else {
            throw PlanningError.invalidRecord
        }
        return interval
    }
    private enum CodingKeys: String, CodingKey { case year, month, day, zoneID }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(year: c.decode(Int.self, forKey: .year), month: c.decode(Int.self, forKey: .month),
                      day: c.decode(Int.self, forKey: .day), zoneID: c.decode(String.self, forKey: .zoneID))
    }
    var label: String { String(format: "%04d-%02d-%02d", year, month, day) + " (\(zoneID))" }
}

/// Isolated proposal/presentation format. No TaskDraft/SwiftData field changes.
/// In particular a relative/estimated local day is NOT an exact due instant.
struct DeadlineEvidence: Codable, Equatable, Sendable {
    enum Value: Codable, Equatable, Sendable {
        case absent
        case legacyStored(Date)
        case exact(Date, zoneID: String)
        case estimated(PlanningCivilDay, anchor: Date, phrase: String)
        case relativeNeedsConfirmation(PlanningCivilDay, anchor: Date, phrase: String)
    }
    let version: Int
    let value: Value
    init(_ value: Value) throws { version = 1; self.value = value; try validate() }
    func validate() throws {
        guard version == 1 else { throw PlanningError.invalidRecord }
        switch value {
        case .absent: break
        case let .legacyStored(date):
            guard date.timeIntervalSinceReferenceDate.isFinite else { throw PlanningError.invalidRecord }
        case let .exact(date, zone):
            guard date.timeIntervalSinceReferenceDate.isFinite, zone.utf8.count <= 128,
                  TimeZone(identifier: zone) != nil else { throw PlanningError.invalidRecord }
        case let .estimated(day, anchor, phrase), let .relativeNeedsConfirmation(day, anchor, phrase):
            _ = try day.interval()
            guard anchor.timeIntervalSinceReferenceDate.isFinite, !phrase.isEmpty,
                  phrase.utf8.count <= 256 else { throw PlanningError.invalidRecord }
        }
    }
    private enum CodingKeys: String, CodingKey { case version, value }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        value = try c.decode(Value.self, forKey: .value)
        try validate()
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 4096 else { throw PlanningError.invalidRecord }
        return try JSONDecoder().decode(Self.self, from: data)
    }
    static func legacy(_ dueDate: Date?) throws -> Self {
        try Self(dueDate.map(Value.legacyStored) ?? .absent)
    }
    var confirmedInstant: Date? { if case let .exact(date, _) = value { return date }; return nil }
    var explanation: String {
        switch value {
        case .absent: "No deadline recorded."
        case .legacyStored: "Stored deadline; original provenance was not recorded."
        case .exact: "Explicit exact instant; scheduling or reminders require separate authority."
        case let .estimated(day, _, _): "Estimated date near \(day.label); not an exact commitment."
        case let .relativeNeedsConfirmation(day, _, _): "Anchored proposal for \(day.label); confirm before setting an exact deadline."
        }
    }
}

enum DeadlineInterpretation: Equatable {
    case evidence(DeadlineEvidence)
    case clarification(String)
}

/// Deliberately narrow grammar. Unsupported language abstains; no model output
/// can cause a task save, focus change, reminder or inferred current location.
struct DeadlineEvidenceParser {
    func parse(_ text: String, anchor: Date?, zoneID: String?) -> DeadlineInterpretation {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phrase.utf8.count <= 256, !phrase.isEmpty, phrase.utf8.allSatisfy({ $0 < 128 }) else {
            return .clarification("Specify an unambiguous supported deadline.")
        }
        do {
            if phrase.lowercased() == "none" { return .evidence(try DeadlineEvidence(.absent)) }
            if phrase.hasPrefix("exact "), !phrase.hasPrefix("exact local ") {
                let raw = String(phrase.dropFirst(6))
                guard raw.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(Z|[+-]\d{2}:\d{2})$"#, options: .regularExpression) != nil,
                      let date = ISO8601DateFormatter().date(from: raw) else { throw PlanningError.invalidRecord }
                let chars = Array(raw)
                let numbers = [0..<4,5..<7,8..<10,11..<13,14..<16,17..<19].map { Int(String(chars[$0]))! }
                let offset: Int
                if raw.hasSuffix("Z") { offset = 0 }
                else {
                    let hours = Int(String(chars[20..<22]))!, minutes = Int(String(chars[23..<25]))!
                    guard hours <= 14, minutes < 60, hours < 14 || minutes == 0 else { throw PlanningError.invalidRecord }
                    offset = (hours * 3600 + minutes * 60) * (chars[19] == "-" ? -1 : 1)
                }
                guard numbers[3] < 24, numbers[4] < 60, numbers[5] < 60, let zone = TimeZone(secondsFromGMT: offset) else { throw PlanningError.invalidRecord }
                let day = try PlanningCivilDay(year: numbers[0], month: numbers[1], day: numbers[2], zoneID: zone.identifier)
                guard try day.interval().contains(date) else { throw PlanningError.invalidRecord }
                return .evidence(try DeadlineEvidence(.exact(date, zoneID: zone.identifier)))
            }
            guard let anchor, anchor.timeIntervalSinceReferenceDate.isFinite,
                  (-62_135_596_800...253_402_300_799).contains(anchor.timeIntervalSince1970),
                  let zoneID, let zone = TimeZone(identifier: zoneID) else {
                return .clarification("Confirm the local timezone and reference date.")
            }
            var c = Calendar(identifier: .gregorian); c.timeZone = zone
            if phrase.hasPrefix("exact local ") {
                let raw = String(phrase.dropFirst(12))
                guard raw.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$"#, options: .regularExpression) != nil else { throw PlanningError.invalidRecord }
                let parts = raw.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                let day = try PlanningCivilDay(year: parts[0], month: parts[1], day: parts[2], zoneID: zoneID)
                guard parts[3] < 24, parts[4] < 60 else { throw PlanningError.invalidRecord }
                let matching = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4], second: 0)
                let start = try day.interval().start.addingTimeInterval(-1)
                guard let first = c.nextDate(after: start, matching: matching, matchingPolicy: .strict, repeatedTimePolicy: .first),
                      let last = c.nextDate(after: start, matching: matching, matchingPolicy: .strict, repeatedTimePolicy: .last),
                      first == last else { return .clarification("That local time is missing or ambiguous. Specify an explicit UTC offset.") }
                return .evidence(try DeadlineEvidence(.exact(first, zoneID: zoneID)))
            }
            let lower = phrase.lowercased()
            let target: Date
            let estimated: Bool
            if lower.hasPrefix("around ") {
                estimated = true
                let subject = String(lower.dropFirst(7))
                let weekdays = ["sunday","monday","tuesday","wednesday","thursday","friday","saturday"]
                if let weekday = weekdays.firstIndex(of: subject) {
                    let delta = (weekday + 1 - c.component(.weekday, from: anchor) + 7) % 7
                    guard let result = c.date(byAdding: .day, value: delta, to: anchor) else { throw PlanningError.invalidRecord }
                    target = result
                } else {
                    guard subject.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { throw PlanningError.invalidRecord }
                    let parts = subject.split(separator: "-").compactMap { Int($0) }
                    target = try PlanningCivilDay(year: parts[0], month: parts[1], day: parts[2], zoneID: zoneID).interval().start
                }
            } else {
                estimated = false
                let days: Int
                if lower == "tomorrow" { days = 1 }
                else {
                    let parts = lower.split(separator: " ")
                    guard parts.count == 3, parts[0] == "in", parts[2] == "days", let amount = Int(parts[1]),
                          (1...366).contains(amount), parts[1].allSatisfy(\.isNumber) else { throw PlanningError.invalidRecord }
                    days = amount
                }
                guard let result = c.date(byAdding: .day, value: days, to: anchor) else { throw PlanningError.invalidRecord }
                target = result
            }
            let day = try PlanningCivilDay(year: c.component(.year, from: target), month: c.component(.month, from: target),
                                          day: c.component(.day, from: target), zoneID: zoneID)
            return .evidence(try DeadlineEvidence(estimated ? .estimated(day, anchor: anchor, phrase: phrase)
                                                  : .relativeNeedsConfirmation(day, anchor: anchor, phrase: phrase)))
        } catch { return .clarification("Confirm an unambiguous date and time; no deadline was set.") }
    }
}
