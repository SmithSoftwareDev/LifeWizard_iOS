import Foundation

/// Portable future preference record. No notification, task or session writer.
/// A timezone change invalidates the originating day instead of extending it.
struct DayPlanningOverlay: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case focus, lowest }
    let version: Int
    let scopeID: UUID
    let taskID: UUID
    let taskFingerprint: String
    let zoneID: String
    let startsAt: Date
    let expiresAt: Date
    let kind: Kind

    init(scopeID: UUID, expected: LifeTask, current: [LifeTask], kind: Kind,
         now: Date, calendar: Calendar) throws {
        let byID = try PlanningOrder.index(current)
        guard let task = byID[expected.id] else { throw PlanningError.missingTask }
        guard task == expected, task.isOpen else { throw PlanningError.staleTask }
        guard calendar.identifier == .gregorian, now.timeIntervalSinceReferenceDate.isFinite,
              let day = calendar.dateInterval(of: .day, for: now) else { throw PlanningError.unsupportedCalendar }
        version = 1
        self.scopeID = scopeID
        taskID = task.id
        taskFingerprint = try DeletionApprovalSnapshot(task: task).digest
        zoneID = calendar.timeZone.identifier
        startsAt = day.start
        expiresAt = day.end
        self.kind = kind
        try validate()
    }

    func validate() throws {
        guard version == 1, zoneID.utf8.count <= 128, let zone = TimeZone(identifier: zoneID),
              startsAt.timeIntervalSinceReferenceDate.isFinite, expiresAt.timeIntervalSinceReferenceDate.isFinite,
              taskFingerprint.count == 64, taskFingerprint.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
            throw PlanningError.invalidRecord
        }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        guard let day = calendar.dateInterval(of: .day, for: startsAt),
              day.start == startsAt, day.end == expiresAt else { throw PlanningError.invalidRecord }
    }

    private enum CodingKeys: String, CodingKey {
        case version, scopeID, taskID, taskFingerprint, zoneID, startsAt, expiresAt, kind
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        scopeID = try c.decode(UUID.self, forKey: .scopeID)
        taskID = try c.decode(UUID.self, forKey: .taskID)
        taskFingerprint = try c.decode(String.self, forKey: .taskFingerprint)
        zoneID = try c.decode(String.self, forKey: .zoneID)
        startsAt = try c.decode(Date.self, forKey: .startsAt)
        expiresAt = try c.decode(Date.self, forKey: .expiresAt)
        kind = try c.decode(Kind.self, forKey: .kind)
        try validate()
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 4096 else { throw PlanningError.invalidRecord }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func active(in tasks: [LifeTask], scope: UUID, now: Date, calendar: Calendar) throws -> Bool {
        try validate()
        guard scope == scopeID else { throw PlanningError.wrongScope }
        guard now.timeIntervalSinceReferenceDate.isFinite else { throw PlanningError.invalidRecord }
        guard calendar.identifier == .gregorian else { throw PlanningError.unsupportedCalendar }
        let byID = try PlanningOrder.index(tasks)
        guard calendar.timeZone.identifier == zoneID, now >= startsAt, now < expiresAt,
              let task = byID[taskID], task.isOpen, task.status != .waiting else { return false }
        return try DeletionApprovalSnapshot(task: task).digest == taskFingerprint
    }
}
