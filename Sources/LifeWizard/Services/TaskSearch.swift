import Foundation

/// Bounded, local-only task search used for conversational read-only answers.
/// It deliberately operates on the caller's current authoritative snapshot and
/// never changes task metadata.
enum TaskSearchQuery: Equatable, Sendable {
    case details(String)
    case title(String)
    case titleWithStatus(String, TaskStatus)
    case openTitle(String)
    case openInProject(String)
    case completedInProject(String)
    case blockers(String)
    case blocked
    case available
    case priority(TaskPriority)
}

struct TaskSearchService {
    func response(
        to query: TaskSearchQuery,
        tasks: [LifeTask],
        context: CapacityContext = CapacityContext(),
        now: Date = Date()
    ) -> String {
        let graph = TaskGraph(tasks: tasks)
        switch query {
        case let .details(reference):
            switch resolve(reference, in: tasks) {
            case .missing: return "I couldn’t find a task named \(reference)."
            case let .ambiguous(matches): return ambiguity(matches)
            case let .matched(task):
                var lines = ["\(task.title) — \(task.status.displayName), \(task.priority.displayName) priority, \(task.organization.displayName)."]
                if let description = task.taskDescription { lines.append(description) }
                if let notes = task.notes { lines.append("Notes: \(notes)") }
                if let due = task.dueDate { lines.append("Deadline: \(due.formatted(date: .abbreviated, time: .shortened)).") }
                if let start = task.scheduledStart { lines.append("Scheduled start: \(start.formatted(date: .abbreviated, time: .shortened)).") }
                if let minutes = task.estimatedDurationMinutes { lines.append("Duration: \(minutes) minutes.") }
                if let effort = task.mentalEffort { lines.append("Mental effort: \(effort.rawValue).") }
                if let effort = task.physicalEffort { lines.append("Physical effort: \(effort.rawValue).") }
                if let parentID = task.parentTaskID {
                    lines.append("Project: \(tasks.first(where: { $0.id == parentID })?.title ?? "unavailable").")
                }
                let blockers = graph.blockers(for: task)
                if !blockers.isEmpty { lines.append("Blocked by: \(blockers.map(\.displayDescription).joined(separator: ", ")).") }
                return lines.joined(separator: "\n")
            }
        case let .title(reference):
            return summary("Matches", tasks: matching(reference, in: tasks))
        case let .titleWithStatus(reference, status):
            return summary(status.displayName, tasks: matching(reference, in: tasks).filter { $0.status == status })
        case let .openTitle(reference):
            return summary("Open", tasks: matching(reference, in: tasks).filter(\.isOpen))
        case let .openInProject(reference):
            return projectResponse(reference: reference, tasks: tasks, graph: graph, statuses: { $0.isOpen })
        case let .completedInProject(reference):
            return projectResponse(reference: reference, tasks: tasks, graph: graph, statuses: { $0.status == .completed })
        case let .blockers(reference):
            switch resolve(reference, in: tasks) {
            case .missing: return "I couldn’t find a task named \(reference)."
            case let .ambiguous(matches): return ambiguity(matches)
            case let .matched(task):
                let blockers = graph.blockers(for: task)
                return blockers.isEmpty
                    ? "\(task.title) has no unresolved prerequisites."
                    : "\(task.title) is blocked by: \(blockers.map(\.displayDescription).joined(separator: ", "))."
            }
        case .blocked:
            return summary("Blocked", tasks: tasks.filter { $0.isOpen && graph.hasUnresolvedDependencies($0) }.sorted(by: order))
        case .available:
            let policy = TaskEligibilityPolicy()
            return summary("Available", tasks: tasks.filter {
                $0.organization != .later &&
                    policy.assess($0, in: tasks, context: context, now: now) == .eligible
            }.sorted(by: order))
        case let .priority(priority):
            return summary(priority.displayName, tasks: tasks.filter { $0.priority == priority }.sorted(by: order))
        }
    }

    private func projectResponse(
        reference: String,
        tasks: [LifeTask],
        graph: TaskGraph,
        statuses: (LifeTask) -> Bool
    ) -> String {
        switch resolve(reference, in: tasks) {
        case .missing: return "I couldn’t find a project named \(reference)."
        case let .ambiguous(matches): return ambiguity(matches)
        case let .matched(project):
            let children = graph.children(of: project.id).filter(statuses)
            let progress = graph.progress(for: project.id)
            let label = children.isEmpty ? "no matching direct subtasks" : children.map(\.title).joined(separator: ", ")
            return "\(project.title): \(label). Progress: \(progress.completed) completed, \(progress.open) open, \(progress.cancelled) cancelled of \(progress.total) direct subtasks."
        }
    }

    private func matching(_ reference: String, in tasks: [LifeTask]) -> [LifeTask] {
        let normalized = normalize(reference)
        return tasks.filter { normalize($0.title).contains(normalized) }.sorted(by: order)
    }

    private enum Resolution { case matched(LifeTask), missing, ambiguous([LifeTask]) }

    private func resolve(_ reference: String, in tasks: [LifeTask]) -> Resolution {
        let matches = matching(reference, in: tasks)
        let exact = matches.filter { normalize($0.title) == normalize(reference) }
        if exact.count == 1 { return .matched(exact[0]) }
        if exact.count > 1 { return .ambiguous(exact) }
        if matches.count == 1 { return .matched(matches[0]) }
        return matches.isEmpty ? .missing : .ambiguous(matches)
    }

    private func summary(_ label: String, tasks: [LifeTask]) -> String {
        guard !tasks.isEmpty else { return "\(label): no matching tasks." }
        let names = tasks.prefix(5).map { "\($0.title) (\($0.status.displayName))" }.joined(separator: ", ")
        let suffix = tasks.count > 5 ? ", and \(tasks.count - 5) more" : ""
        return "\(label): \(names)\(suffix)."
    }

    private func ambiguity(_ tasks: [LifeTask]) -> String {
        "I found multiple matching tasks: \(tasks.map(\.title).joined(separator: ", ")). Please use a more specific title."
    }

    private func normalize(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func order(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
        let leftDue = lhs.dueDate ?? .distantFuture
        let rightDue = rhs.dueDate ?? .distantFuture
        if leftDue != rightDue { return leftDue < rightDue }
        return TaskOrdering.titleThenID(lhs, rhs)
    }
}
