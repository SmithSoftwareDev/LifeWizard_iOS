import Foundation

enum TaskGraphError: Error, Equatable, LocalizedError {
    case missingParent(UUID)
    case missingDependency(UUID)
    case parentCycle
    case dependencyCycle
    case duplicateTaskID
    case duplicateOpenTitle
    case referencedByChildren(Int)
    case referencedByDependencies(Int)

    var errorDescription: String? {
        switch self {
        case .missingParent: "The selected parent task no longer exists."
        case .missingDependency: "A prerequisite task no longer exists."
        case .parentCycle: "A task cannot be placed inside its own project hierarchy."
        case .dependencyCycle: "That prerequisite would create a dependency cycle."
        case .duplicateTaskID: "A task identity conflict prevented this change."
        case .duplicateOpenTitle: "This linked project change contains a duplicate open task title."
        case let .referencedByChildren(count): "Detach the \(count) child task\(count == 1 ? "" : "s") before deleting this project."
        case let .referencedByDependencies(count): "Remove this task from \(count) dependency list\(count == 1 ? "" : "s") before deleting it."
        }
    }
}

struct ProjectProgress: Equatable {
    var total: Int
    var open: Int
    var completed: Int
    var cancelled: Int
}

/// An unsatisfied prerequisite is either a persisted task with a non-completed
/// status or a historical ID whose row no longer exists. Missing IDs are never
/// treated as completed.
enum TaskDependencyBlocker: Equatable {
    case prerequisite(LifeTask)
    case missing(UUID)

    var displayDescription: String {
        switch self {
        case let .prerequisite(task): task.title
        case let .missing(id): "a missing prerequisite (\(id.uuidString))"
        }
    }
}

/// Identifies corruption without mutating it. The service compares the issues
/// before and after an edit so unrelated historical records do not prevent a
/// safe change elsewhere.
enum TaskGraphIntegrityIssue: Hashable {
    case duplicateTaskID
    case missingParent(taskID: UUID, parentID: UUID)
    case missingDependency(taskID: UUID, dependencyID: UUID)
    case parentCycle(UUID)
    case dependencyCycle(UUID)

    var error: TaskGraphError {
        switch self {
        case .duplicateTaskID: .duplicateTaskID
        case let .missingParent(_, parentID): .missingParent(parentID)
        case let .missingDependency(_, dependencyID): .missingDependency(dependencyID)
        case .parentCycle: .parentCycle
        case .dependencyCycle: .dependencyCycle
        }
    }

    var taskID: UUID? {
        switch self {
        case let .missingParent(taskID, _), let .missingDependency(taskID, _), let .parentCycle(taskID), let .dependencyCycle(taskID): taskID
        case .duplicateTaskID: nil
        }
    }

    var sortKey: String {
        switch self {
        case .duplicateTaskID: "0"
        case let .missingParent(taskID, parentID): "1\(taskID.uuidString)\(parentID.uuidString)"
        case let .missingDependency(taskID, dependencyID): "2\(taskID.uuidString)\(dependencyID.uuidString)"
        case let .parentCycle(taskID): "3\(taskID.uuidString)"
        case let .dependencyCycle(taskID): "4\(taskID.uuidString)"
        }
    }
}

/// Pure, bounded validation and query layer for the persisted task graph.
struct TaskGraph {
    let tasksByID: [UUID: LifeTask]
    let hasDuplicateIDs: Bool
    private let childrenByParent: [UUID: [LifeTask]]

    init(tasks: [LifeTask]) {
        var values: [UUID: LifeTask] = [:]
        for task in tasks { values[task.id] = task }
        tasksByID = values
        hasDuplicateIDs = Set(tasks.map(\.id)).count != tasks.count
        childrenByParent = Dictionary(grouping: values.values.filter { $0.parentTaskID != nil }, by: { $0.parentTaskID! })
            .mapValues { children in
                children.sorted { lhs, rhs in
                    if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
                    return TaskOrdering.titleThenID(lhs, rhs)
                }
            }
    }

    func validate() throws {
        if let issue = integrityIssues().sorted(by: { $0.sortKey < $1.sortKey }).first {
            throw issue.error
        }
    }

    func integrityIssues() -> Set<TaskGraphIntegrityIssue> {
        var issues = Set<TaskGraphIntegrityIssue>()
        if hasDuplicateIDs { issues.insert(.duplicateTaskID) }
        for task in tasksByID.values {
            if let parent = task.parentTaskID, tasksByID[parent] == nil {
                issues.insert(.missingParent(taskID: task.id, parentID: parent))
            }
            for dependency in task.dependencyIDs where tasksByID[dependency] == nil {
                issues.insert(.missingDependency(taskID: task.id, dependencyID: dependency))
            }
        }
        let parents = tasksByID.mapValues { $0.parentTaskID.map { [$0] } ?? [] }
        let dependencies = tasksByID.mapValues(\.dependencyIDs)
        for id in startsReachingCycles(parents) { issues.insert(.parentCycle(id)) }
        for id in startsReachingCycles(dependencies) { issues.insert(.dependencyCycle(id)) }
        return issues
    }

    func children(of parentID: UUID) -> [LifeTask] {
        childrenByParent[parentID] ?? []
    }

    /// Returns each descendant once, in deterministic depth-first order. The
    /// visited set also keeps malformed legacy parent records from looping in
    /// presentation code.
    func descendants(of parentID: UUID) -> [(task: LifeTask, depth: Int)] {
        var values: [(task: LifeTask, depth: Int)] = []
        var visited = Set<UUID>([parentID])
        var stack = children(of: parentID).reversed().map { (task: $0, depth: 1) }
        while let entry = stack.popLast() {
            guard visited.insert(entry.task.id).inserted else { continue }
            values.append(entry)
            for child in children(of: entry.task.id).reversed() {
                stack.append((task: child, depth: entry.depth + 1))
            }
        }
        return values
    }

    func progress(for projectID: UUID) -> ProjectProgress {
        let children = children(of: projectID)
        return ProjectProgress(
            total: children.count,
            open: children.filter(\.isOpen).count,
            completed: children.filter { $0.status == .completed }.count,
            cancelled: children.filter { $0.status == .cancelled }.count
        )
    }

    func blockers(for task: LifeTask) -> [TaskDependencyBlocker] {
        task.dependencyIDs.compactMap { dependency -> TaskDependencyBlocker? in
            guard let prerequisite = tasksByID[dependency] else { return .missing(dependency) }
            return prerequisite.status == .completed ? nil : .prerequisite(prerequisite)
        }.compactMap { $0 }
    }

    func hasUnresolvedDependencies(_ task: LifeTask) -> Bool {
        // Unknown legacy references are deliberately blockers, not successes.
        !blockers(for: task).isEmpty
    }

    func incomingReferences(to taskID: UUID) -> (children: [LifeTask], dependents: [LifeTask]) {
        let children = tasksByID.values.filter { $0.parentTaskID == taskID }.sorted(by: taskOrder)
        let dependents = tasksByID.values.filter { $0.dependencyIDs.contains(taskID) }.sorted(by: taskOrder)
        return (children, dependents)
    }

    func isProjectContainer(_ task: LifeTask) -> Bool { !children(of: task.id).isEmpty }

    /// Remove sinks and then their newly acyclic predecessors. In a finite
    /// directed graph, precisely the remaining starts can reach a cycle (not
    /// just cycle members). Missing targets are ignored HERE, as in the old DFS;
    /// they still produce their independent missing-reference integrity issues.
    /// Duplicate edges count/decrement together. O(V+E), no recursive stack.
    private func startsReachingCycles(_ edges: [UUID: [UUID]]) -> Set<UUID> {
        var remaining: [UUID: Int] = [:]
        var predecessors: [UUID: [UUID]] = [:]
        var queue: [UUID] = []
        for (id, outgoing) in edges {
            let existing = outgoing.filter { tasksByID[$0] != nil }
            remaining[id] = existing.count
            if existing.isEmpty { queue.append(id) }
            for next in existing { predecessors[next, default: []].append(id) }
        }
        var index = 0
        while index < queue.count {
            let sink = queue[index]; index += 1
            for prior in predecessors[sink] ?? [] {
                remaining[prior, default: 0] -= 1
                if remaining[prior] == 0 { queue.append(prior) }
            }
        }
        return Set(remaining.compactMap { $0.value > 0 ? $0.key : nil })
    }

    private func taskOrder(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
        return TaskOrdering.titleThenID(lhs, rhs)
    }
}
