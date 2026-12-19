import Foundation

struct ReminderTime: Codable, Equatable, Hashable, Sendable {
    var hour: Int
    var minute: Int

    init(hour: Int, minute: Int) throws {
        guard (0...23).contains(hour), (0...59).contains(minute) else {
            throw ReminderValidationError.invalidTime
        }
        self.hour = hour
        self.minute = minute
    }
}

enum ReminderSchedule: Codable, Equatable, Sendable {
    case oneTime(fireDate: Date, timeZoneIdentifier: String)
    case daily(time: ReminderTime)
    case weekly(weekday: Int, time: ReminderTime)
    case weekdays(weekdays: [Int], time: ReminderTime)

    var isRepeating: Bool {
        if case .oneTime = self { return false }
        return true
    }
}

enum ReminderScheduleDraft: Codable, Equatable, Sendable {
    case relative(minutes: Int)
    case oneTime(fireDate: Date, timeZoneIdentifier: String)
    case daily(time: ReminderTime)
    case weekly(weekday: Int, time: ReminderTime)
    case weekdays(weekdays: [Int], time: ReminderTime)

    func resolve(at approvalDate: Date, calendar: Calendar = .current, timeZone: TimeZone = .current) throws -> ReminderSchedule {
        switch self {
        case let .relative(minutes):
            guard minutes > 0,
                  minutes <= Int.max / 60 else { throw ReminderValidationError.invalidRelativeDuration }
            return .oneTime(
                fireDate: approvalDate.addingTimeInterval(TimeInterval(minutes) * 60),
                timeZoneIdentifier: timeZone.identifier
            )
        case let .oneTime(fireDate, timeZoneIdentifier):
            guard fireDate > approvalDate else { throw ReminderValidationError.pastFireDate }
            return .oneTime(fireDate: fireDate, timeZoneIdentifier: timeZoneIdentifier)
        case let .daily(time): return .daily(time: time)
        case let .weekly(weekday, time):
            guard (1...7).contains(weekday) else { throw ReminderValidationError.invalidWeekday }
            return .weekly(weekday: weekday, time: time)
        case let .weekdays(weekdays, time):
            let unique = Array(Set(weekdays)).sorted()
            guard !unique.isEmpty, unique.allSatisfy({ (1...7).contains($0) }) else {
                throw ReminderValidationError.invalidWeekday
            }
            return .weekdays(weekdays: unique, time: time)
        }
    }
}

enum ReminderSchedulingStatus: String, Codable, Sendable {
    case requested
    case pendingPermission
    case scheduled
    case failed
    case expired
    case disabled
    case cancelled
}

struct LocalReminder: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var taskID: UUID
    var isEnabled: Bool
    var schedule: ReminderSchedule
    var status: ReminderSchedulingStatus
    var lastSchedulingError: String?
    /// Fingerprint of the exact request set last accepted by the notification
    /// center. `nil` forces a safe replacement after migration or failure.
    var scheduledFingerprint: String?
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        taskID: UUID,
        isEnabled: Bool = true,
        schedule: ReminderSchedule,
        status: ReminderSchedulingStatus = .requested,
        lastSchedulingError: String? = nil,
        scheduledFingerprint: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.isEnabled = isEnabled
        self.schedule = schedule
        self.status = status
        self.lastSchedulingError = lastSchedulingError
        self.scheduledFingerprint = scheduledFingerprint
        self.updatedAt = updatedAt
    }
}

struct ReminderDraft: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var schedule: ReminderScheduleDraft

    init(isEnabled: Bool = true, schedule: ReminderScheduleDraft) {
        self.isEnabled = isEnabled
        self.schedule = schedule
    }
}

struct DailyReviewSettings: Codable, Equatable, Sendable {
    var morningEnabled: Bool
    var morningTime: ReminderTime
    /// This is intentionally independent of the morning-review preference.
    /// Existing installations keep their saved morning setting while gaining
    /// offline scripture by default; turning this off restores the generic
    /// morning-review wording without disabling the review itself.
    var dailyScriptureEnabled: Bool
    var eveningEnabled: Bool
    var eveningTime: ReminderTime
    var includeTaskTitles: Bool

    init(
        morningEnabled: Bool = false,
        morningTime: ReminderTime = try! ReminderTime(hour: 9, minute: 0),
        dailyScriptureEnabled: Bool = true,
        eveningEnabled: Bool = false,
        eveningTime: ReminderTime = try! ReminderTime(hour: 18, minute: 0),
        includeTaskTitles: Bool = false
    ) {
        self.morningEnabled = morningEnabled
        self.morningTime = morningTime
        self.dailyScriptureEnabled = dailyScriptureEnabled
        self.eveningEnabled = eveningEnabled
        self.eveningTime = eveningTime
        self.includeTaskTitles = includeTaskTitles
    }

    private enum CodingKeys: String, CodingKey {
        case morningEnabled
        case morningTime
        case dailyScriptureEnabled
        case eveningEnabled
        case eveningTime
        case includeTaskTitles
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        morningEnabled = try values.decodeIfPresent(Bool.self, forKey: .morningEnabled) ?? false
        morningTime = try values.decodeIfPresent(ReminderTime.self, forKey: .morningTime) ?? ReminderTime(hour: 9, minute: 0)
        // Older persisted JSON has no scripture key. Its explicit morning
        // setting remains unchanged; new offline scripture defaults on.
        dailyScriptureEnabled = try values.decodeIfPresent(Bool.self, forKey: .dailyScriptureEnabled) ?? true
        eveningEnabled = try values.decodeIfPresent(Bool.self, forKey: .eveningEnabled) ?? false
        eveningTime = try values.decodeIfPresent(ReminderTime.self, forKey: .eveningTime) ?? ReminderTime(hour: 18, minute: 0)
        includeTaskTitles = try values.decodeIfPresent(Bool.self, forKey: .includeTaskTitles) ?? false
    }
}

enum NotificationAuthorization: String, Codable, Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral
    case unsupported

    var canSchedule: Bool { self == .authorized || self == .provisional || self == .ephemeral }
}

enum ReminderValidationError: Error, LocalizedError, Equatable {
    case invalidTime
    case invalidWeekday
    case invalidRelativeDuration
    case pastFireDate
    case staleIntent

    var errorDescription: String? {
        switch self {
        case .invalidTime: "Choose a valid time."
        case .invalidWeekday: "Choose at least one valid weekday."
        case .invalidRelativeDuration: "A relative reminder needs a positive number of minutes."
        case .pastFireDate: "Choose a reminder time in the future."
        case .staleIntent: "This reminder changed while the editor was open. The newer reminder was preserved. Close and reopen the editor to review it."
        }
    }
}
