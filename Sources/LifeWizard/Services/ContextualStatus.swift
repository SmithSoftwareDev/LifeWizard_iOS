import Foundation

struct ContextualStatus: Equatable {
    struct Deadline: Equatable {
        let taskID: UUID
        let title: String
        let date: Date
        let overdue: Bool
        // Legacy dueDate is authoritative as a stored date, but its origin is
        // not recorded. Do not relabel it as a user-confirmed exact commitment.
    }
    let openCount: Int
    let completedCount: Int
    let waitingCount: Int
    let eligibleCount: Int
    let priorities: [LifeTask]
    let deadlines: [Deadline]
    let nextAction: NextActionSelection
    let ambiguousDisplayedIDs: Set<UUID>

    func render(calendar: Calendar) -> String {
        var lines = ["\(openCount) open task\(openCount == 1 ? "" : "s"); \(waitingCount) waiting."]
        func label(_ id: UUID, _ title: String) -> String {
            ambiguousDisplayedIDs.contains(id) ? "\(title) [\(id.uuidString)]" : title
        }
        if !priorities.isEmpty {
            let names = priorities.map { label($0.id, $0.title) }
            lines.append("Priorities: " + names.joined(separator: "; ") + ".")
        }
        let formatter = ISO8601DateFormatter(); formatter.timeZone = calendar.timeZone
        if !deadlines.isEmpty {
            lines.append("Stored deadlines (provenance unrecorded): " + deadlines.map {
                "\(label($0.taskID, $0.title)): \(formatter.string(from: $0.date))\($0.overdue ? " (overdue)" : "")"
            }.joined(separator: "; ") + ".")
        }
        switch nextAction {
        case let .task(task, explanation): lines.append("Next: \(label(task.id, task.title)). \(explanation)")
        case let .noConfidentMatch(message): lines.append(message)
        }
        return lines.joined(separator: "\n")
    }
}

/// No repository or transcript dependency: a status query has no write path.
struct ContextualStatusProjector {
    static let defaultScope = UUID(uuidString: "270B0000-0000-4000-8000-00000000FFFF")!

    func project(tasks: [LifeTask], context: CapacityContext, now: Date, calendar: Calendar,
                 limit: Int = 5, scope: UUID = Self.defaultScope,
                 order: PlanningOrder? = nil, overlay: DayPlanningOverlay? = nil) throws -> ContextualStatus {
        guard (3...6).contains(limit), context.availableMinutes.map({ $0 >= 0 }) != false else {
            throw PlanningError.invalidRecord
        }
        let preferences = try order ?? PlanningOrder(scopeID: scope)
        let ranked = try preferences.project(tasks, context: context, now: now, scope: scope, overlay: overlay, calendar: calendar)
        let baseline = NextActionSelector().select(from: tasks, using: context, now: now)
        let next: NextActionSelection
        if order == nil && overlay == nil { next = baseline }
        else if let task = ranked.first {
            next = .task(task, explanation: "Suggested \(task.title) after eligibility and urgency checks; explicit planning preferences apply within its safety tier.")
        } else { next = baseline }
        let stored = tasks.filter { $0.isOpen && $0.dueDate != nil }.sorted {
            if $0.dueDate != $1.dueDate { return $0.dueDate! < $1.dueDate! }
            return TaskOrdering.titleThenID($0, $1)
        }.prefix(limit).map {
            ContextualStatus.Deadline(taskID: $0.id, title: $0.title, date: $0.dueDate!, overdue: $0.dueDate! <= now)
        }
        let names = Dictionary(grouping: tasks, by: \.normalizedTitle).mapValues(\.count)
        var displayed = Array(ranked.prefix(limit))
        let byID = try PlanningOrder.index(tasks)
        displayed += stored.compactMap { byID[$0.taskID] }
        if case let .task(task, _) = next { displayed.append(task) }
        let ambiguous = Set(displayed.filter { names[$0.normalizedTitle, default: 0] > 1 }.map(\.id))
        return ContextualStatus(openCount: tasks.filter(\.isOpen).count,
            completedCount: tasks.filter { $0.status == .completed }.count,
            waitingCount: tasks.filter { $0.status == .waiting }.count,
            eligibleCount: ranked.count, priorities: Array(ranked.prefix(limit)), deadlines: stored,
            nextAction: next, ambiguousDisplayedIDs: ambiguous)
    }
}

/// Explicit read-only UI/API seam. Uses current task and capacity repositories,
/// never fetchMessages/fetchRecentMessages and never catches errors as emptiness.
@MainActor
final class ContextualStatusReader {
    private let tasks: any TaskRepository
    private let conversation: any ConversationRepository
    private let preferences: (any PlanningPreferencesReading)?

    init(tasks: any TaskRepository, conversation: any ConversationRepository,
         preferences: (any PlanningPreferencesReading)? = nil) {
        self.tasks = tasks; self.conversation = conversation; self.preferences = preferences
    }
    func read(scope: UUID, now: Date, calendar: Calendar) throws -> ContextualStatus {
        let current = try tasks.fetchTasks()
        let context = try conversation.fetchSession()
        let order = try preferences?.order(scopeID: scope)
        return try ContextualStatusProjector().project(tasks: current, context: context, now: now,
            calendar: calendar, scope: scope, order: order)
    }
}
