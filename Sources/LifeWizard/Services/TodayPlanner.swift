import Foundation

enum TodayQuery: Equatable, Sendable {
    case today
    case status
    case fullInventory
    case overdue
    case urgent
    case waiting
    case quick(minutes: Int)
}

struct TaskInventoryRow: Identifiable, Equatable {
    let id: UUID
    let title: String
    let details: [String]
}

struct TaskInventory {
    let rows: [TaskInventoryRow]

    init(tasks: [LifeTask]) throws {
        guard Set(tasks.map(\.id)).count == tasks.count else {
            throw ConversationRepositoryError.invalidStoredData
        }
        let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        let graph = TaskGraph(tasks: tasks)
        rows = tasks.sorted(by: TaskOrdering.titleThenID).map { task in
            var details = ["Status: \(task.status.displayName)",
                           "Organization: \(task.organization.displayName)",
                           "Priority: \(task.priority.displayName)"]
            if let start = task.scheduledStart {
                details.append("Scheduled: \(start.formatted(date: .abbreviated, time: .shortened))")
            }
            if let due = task.dueDate {
                details.append("Deadline: \(due.formatted(date: .abbreviated, time: .shortened))")
            }
            if !task.dependencyIDs.isEmpty {
                let names = task.dependencyIDs.map { tasksByID[$0]?.title ?? "Unavailable prerequisite" }
                details.append("Prerequisites: \(names.joined(separator: ", "))")
            }
            if task.status.isOpen && !graph.blockers(for: task).isEmpty {
                details.append("Blocked by unfinished or missing prerequisites")
            }
            return TaskInventoryRow(id: task.id, title: task.title, details: details)
        }
    }

    var summary: String {
        rows.isEmpty ? "Task inventory: no stored tasks." : "Task inventory (\(rows.count) stored tasks)"
    }

    func render() -> String {
        guard !rows.isEmpty else { return summary }
        let entries = rows.map { "\($0.title)\n\($0.details.joined(separator: " · "))" }
        return ([summary] + entries).joined(separator: "\n\n")
    }
}

struct TodayPlan: Equatable {
    var overdue: [LifeTask]
    var dueToday: [LifeTask]
    var scheduledNow: [LifeTask]
    var urgentUndated: [LifeTask]
    var waiting: [LifeTask]
}

/// Chooses one local-calendar boundary at which Today may materially change.
/// A caller creates at most one cancellable wait for this date, then computes a
/// fresh boundary after reloading authoritative state.
struct TodayRefreshPlanner {
    var calendar: Calendar

    init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    func nextRefresh(after now: Date, tasks: [LifeTask]) -> Date? {
        let nextDay = calendar.date(
            byAdding: .day,
            value: 1,
            to: calendar.startOfDay(for: now)
        )
        let nextScheduledStart = tasks
            .filter { $0.status.isOpen && $0.status != .waiting }
            .compactMap(\.scheduledStart)
            .filter { $0 > now }
            .min()
        // A deadline becomes rank-0 at its exact instant in
        // NextActionSelector. Re-read then rather than leaving an older
        // recommendation visible until midnight or another scheduled start.
        let nextDueDate = tasks
            .filter { $0.status.isOpen && $0.status != .waiting && $0.organization != .later }
            .compactMap(\.dueDate)
            .filter { $0 > now }
            .min()
        return [nextDay, nextScheduledStart, nextDueDate].compactMap { $0 }.min()
    }
}

enum TodayRecommendation: Equatable {
    case paused
    case selection(NextActionSelection)
}

/// Keeps the Today pause policy independent of presentation: pausing hides a
/// recommendation but never changes the task sections or task data.
struct TodayRecommendationPlanner {
    func recommendation(
        from tasks: [LifeTask],
        context: CapacityContext,
        now: Date = Date()
    ) -> TodayRecommendation {
        if context.isPaused { return .paused }
        return .selection(NextActionSelector().select(from: tasks, using: context, now: now))
    }
}

/// Uses the user's current calendar day. A task belongs to the first matching
/// unfinished section: overdue, due today, currently scheduled, then urgent
/// without a date. Waiting tasks are deliberately separate.
struct TodayPlanner {
    var calendar: Calendar

    init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    func plan(tasks: [LifeTask], now: Date = Date()) -> TodayPlan {
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? now
        let waiting = tasks.filter { $0.status == .waiting }.sorted(by: sort)
        let candidates = tasks.filter { $0.status.isOpen && $0.status != .waiting }
        var assigned = Set<UUID>()

        func claim(_ predicate: (LifeTask) -> Bool) -> [LifeTask] {
            let values = candidates.filter { task in
                guard !assigned.contains(task.id), predicate(task) else { return false }
                assigned.insert(task.id)
                return true
            }.sorted(by: sort)
            return values
        }

        let overdue = claim { $0.dueDate.map { $0 < start } ?? false }
        let dueToday = claim { $0.dueDate.map { $0 >= start && $0 < end } ?? false }
        let scheduledNow = claim { $0.scheduledStart.map { $0 <= now } ?? false }
        let urgentUndated = claim {
            $0.priority == .urgent && $0.dueDate == nil &&
                ($0.scheduledStart == nil || $0.scheduledStart! <= now)
        }
        return TodayPlan(
            overdue: overdue,
            dueToday: dueToday,
            scheduledNow: scheduledNow,
            urgentUndated: urgentUndated,
            waiting: waiting
        )
    }

    func response(
        to query: TodayQuery,
        tasks: [LifeTask],
        context: CapacityContext = CapacityContext(),
        now: Date = Date()
    ) -> String {
        switch query {
        case .today:
            let plan = plan(tasks: tasks, now: now)
            let active = plan.overdue + plan.dueToday + plan.scheduledNow + plan.urgentUndated
            return summary("Today", tasks: active)
        case .status:
            do {
                return try ContextualStatusProjector().project(tasks: tasks, context: context,
                    now: now, calendar: calendar).render(calendar: calendar)
            } catch {
                return "Task status could not be verified. Reload the current task state; no task changes were requested."
            }
        case .fullInventory:
            do { return try TaskInventory(tasks: tasks).render() }
            catch {
                return "Task inventory could not be verified because task identities are duplicated. No task changes were requested."
            }
        case .overdue:
            let plan = plan(tasks: tasks, now: now)
            return summary("Overdue", tasks: plan.overdue)
        case .urgent:
            let plan = plan(tasks: tasks, now: now)
            let urgent = (plan.overdue + plan.dueToday + plan.scheduledNow + plan.urgentUndated)
                .filter { $0.priority == .urgent }
            return summary("Urgent", tasks: urgent)
        case .waiting:
            let plan = plan(tasks: tasks, now: now)
            return summary("Waiting", tasks: plan.waiting)
        case let .quick(minutes):
            if context.isPaused {
                return "Recommendations are paused. Say Continue when you want a suggestion."
            }
            // This is an exploratory, read-only constraint. It deliberately
            // does not overwrite saved session availability.
            var temporaryContext = context
            temporaryContext.availableMinutes = minutes
            let graph = TaskGraph(tasks: tasks)
            let eligibility = TaskEligibilityPolicy()
            let eligibleIDs = Set(tasks.filter {
                $0.organization != .later && eligibility.assess($0, in: tasks, context: temporaryContext, now: now) == .eligible
            }.map(\.id))
            let quick = tasks.filter { task in
                guard eligibleIDs.contains(task.id), task.estimatedDurationMinutes != nil else { return false }
                // Prefer concrete eligible subtasks to a project container.
                return !(graph.isProjectContainer(task) && graph.children(of: task.id).contains { eligibleIDs.contains($0.id) })
            }.sorted { quickSort($0, $1, now: now) }
            return summary("Tasks that fit \(minutes) minutes", tasks: quick)
        }
    }

    private func summary(_ label: String, tasks: [LifeTask]) -> String {
        guard !tasks.isEmpty else { return "\(label): no matching tasks." }
        let names = tasks.prefix(5).map(\.title).joined(separator: ", ")
        let suffix = tasks.count > 5 ? ", and \(tasks.count - 5) more" : ""
        return "\(label): \(names)\(suffix)."
    }

    private func sort(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
        let leftDue = lhs.dueDate ?? .distantFuture
        let rightDue = rhs.dueDate ?? .distantFuture
        if leftDue != rightDue { return leftDue < rightDue }
        return TaskOrdering.titleThenID(lhs, rhs)
    }

    private func quickSort(_ lhs: LifeTask, _ rhs: LifeTask, now: Date) -> Bool {
        let leftUrgency = urgencyRank(lhs, now: now)
        let rightUrgency = urgencyRank(rhs, now: now)
        if leftUrgency != rightUrgency { return leftUrgency < rightUrgency }
        if lhs.organization != rhs.organization { return lhs.organization == .now }
        return sort(lhs, rhs)
    }

    private func urgencyRank(_ task: LifeTask, now: Date) -> Int {
        if let dueDate = task.dueDate, dueDate <= now { return 0 }
        if task.priority == .urgent { return 1 }
        if task.dueDate != nil { return 2 }
        return 3
    }
}
