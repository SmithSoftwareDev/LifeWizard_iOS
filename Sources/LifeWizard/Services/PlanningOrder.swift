import Foundation

enum PlanningError: Error, Equatable {
    case invalidRecord, wrongScope, missingTask, staleTask, invalidPlacement, unsupportedCalendar
}

/// No task fields or mutation authority are stored here. This is a draft rank
/// document, not an enabled production store. Stable groups cannot contain cycles.
struct PlanningOrder: Codable, Equatable, Sendable {
    let version: Int
    let scopeID: UUID
    private(set) var groups: [[UUID]]

    enum Placement { case before, after, tied }

    init(scopeID: UUID, groups: [[UUID]] = []) throws {
        version = 1
        self.scopeID = scopeID
        self.groups = groups
        try validate()
    }

    func validate() throws {
        let ids = groups.flatMap { $0 }
        guard version == 1, groups.allSatisfy({ !$0.isEmpty }), ids.count <= 10_000,
              Set(ids).count == ids.count else { throw PlanningError.invalidRecord }
    }

    private enum CodingKeys: String, CodingKey { case version, scopeID, groups }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        scopeID = try c.decode(UUID.self, forKey: .scopeID)
        groups = try c.decode([[UUID]].self, forKey: .groups)
        try validate()
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 1_048_576 else { throw PlanningError.invalidRecord }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func placing(_ subject: UUID, _ placement: Placement, anchor: UUID,
                 expected: [LifeTask], current: [LifeTask], scope: UUID) throws -> Self {
        try validate()
        guard scope == scopeID else { throw PlanningError.wrongScope }
        guard subject != anchor else { throw PlanningError.invalidPlacement }
        let byID = try Self.index(current)
        guard Set(expected.map(\.id)) == Set([subject, anchor]), expected.count == 2 else {
            throw PlanningError.invalidPlacement
        }
        for snapshot in expected {
            guard let fresh = byID[snapshot.id] else { throw PlanningError.missingTask }
            guard fresh == snapshot else { throw PlanningError.staleTask }
        }
        guard groups.flatMap({ $0 }).allSatisfy({ byID[$0] != nil }) else { throw PlanningError.missingTask }
        var result = self
        let covered = Set(groups.flatMap { $0 })
        let fallback = current.sorted {
            $0.createdAt == $1.createdAt ? TaskOrdering.titleThenID($0, $1) : $0.createdAt < $1.createdAt
        }
        result.groups += fallback.filter { !covered.contains($0.id) }.map { [$0.id] }
        result.groups = result.groups.map { $0.filter { $0 != subject } }.filter { !$0.isEmpty }
        guard let index = result.groups.firstIndex(where: { $0.contains(anchor) }) else { throw PlanningError.missingTask }
        switch placement {
        case .before: result.groups.insert([subject], at: index)
        case .after: result.groups.insert([subject], at: index + 1)
        case .tied: result.groups[index].append(subject)
        }
        try result.validate()
        return result
    }

    static func index(_ tasks: [LifeTask]) throws -> [UUID: LifeTask] {
        guard tasks.count <= 10_000, Set(tasks.map(\.id)).count == tasks.count,
              tasks.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite &&
                  $0.modifiedAt.timeIntervalSinceReferenceDate.isFinite &&
                  !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.estimatedDurationMinutes.map({ $0 > 0 }) != false &&
                  $0.completedAt?.timeIntervalSinceReferenceDate.isFinite != false &&
                  $0.dueDate?.timeIntervalSinceReferenceDate.isFinite != false &&
                  $0.scheduledStart?.timeIntervalSinceReferenceDate.isFinite != false }) else {
            throw PlanningError.invalidRecord
        }
        return Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
    }

    /// A total order: immutable safety tuple first, explicit rank second, then
    /// the exact production comparator. Ties never change dependency eligibility.
    func project(_ tasks: [LifeTask], context: CapacityContext, now: Date, scope: UUID,
                 overlay: DayPlanningOverlay? = nil, calendar: Calendar = .current) throws -> [LifeTask] {
        try validate()
        guard scopeID == scope else { throw PlanningError.wrongScope }
        guard now.timeIntervalSinceReferenceDate.isFinite,
              context.availableMinutes.map({ $0 >= 0 }) != false else { throw PlanningError.invalidRecord }
        let byID = try Self.index(tasks)
        try TaskGraph(tasks: tasks).validate()
        guard groups.flatMap({ $0 }).allSatisfy({ byID[$0] != nil }) else { throw PlanningError.missingTask }
        var ranks: [UUID: Int] = [:]
        for (rank, group) in groups.enumerated() { for id in group { ranks[id] = rank } }
        let selector = NextActionSelector()
        let active = try overlay?.active(in: tasks, scope: scope, now: now, calendar: calendar) == true
        func dayRank(_ task: LifeTask) -> Int {
            guard active, overlay?.taskID == task.id else { return 0 }
            return overlay?.kind == .focus ? -1 : 1
        }
        return selector.planningCandidates(from: tasks, using: context, now: now).sorted {
            let a = Self.safetyTier($0, now: now), b = Self.safetyTier($1, now: now)
            if a != b { return a.lexicographicallyPrecedes(b) }
            if dayRank($0) != dayRank($1) { return dayRank($0) < dayRank($1) }
            let left = ranks[$0.id] ?? Int.max, right = ranks[$1.id] ?? Int.max
            if left != right { return left < right }
            return selector.precedes($0, $1, using: context, now: now)
        }
    }

    static func safetyTier(_ task: LifeTask, now: Date) -> [Double] {
        let urgency = task.dueDate.map { $0 <= now ? 0.0 : (task.priority == .urgent ? 1 : 2) }
            ?? (task.priority == .urgent ? 1 : 3)
        return [urgency, task.organization == .now ? 0 : 1, Double(task.priority.sortOrder),
                task.dueDate?.timeIntervalSinceReferenceDate ?? Double.greatestFiniteMagnitude]
    }
}

/// Future opt-in storage seam. Read errors must propagate; no default empty
/// fallback or production writer/approval bypass is supplied.
@MainActor
protocol PlanningPreferencesReading {
    func order(scopeID: UUID) throws -> PlanningOrder?
}
