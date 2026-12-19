// Frozen verbatim graph implementation from LW02998a5e91. Only type renamed.
// Oracle for per-start cycle, duplicate last-wins and DFS ordering semantics.
import Foundation
@testable import LifeWizard

struct FrozenTaskEligibilityPolicy {
    func assess(_ task: LifeTask, in tasks: [LifeTask], context: CapacityContext, now: Date) -> TaskEligibility {
        assess(task, in: FrozenTaskGraph(tasks: tasks), context: context, now: now)
    }

    func assess(_ task: LifeTask, in graph: FrozenTaskGraph, context: CapacityContext, now: Date) -> TaskEligibility {
        if !task.status.isOpen || task.status == .waiting { return .notActionable(task.status) }
        let blockers = graph.blockers(for: task)
        if !blockers.isEmpty { return .blocked(blockers) }
        if let scheduledStart = task.scheduledStart, scheduledStart > now { return .futureScheduled(scheduledStart) }
        if context.leavingHomePermitted == false, task.requiresLeavingHome != false { return .capacityIncompatible }
        if context.interactionPermitted == false, task.requiresInteraction != false { return .capacityIncompatible }
        if let availableMinutes = context.availableMinutes,
           task.estimatedDurationMinutes == nil || task.estimatedDurationMinutes! > availableMinutes { return .capacityIncompatible }
        if let physicalEnergy = context.physicalEnergy,
           task.physicalEffort == nil || task.physicalEffort!.rank > physicalEnergy.rank { return .capacityIncompatible }
        if let mentalCapacity = context.mentalCapacity,
           task.mentalEffort == nil || task.mentalEffort!.rank > mentalCapacity.rank { return .capacityIncompatible }
        if context.interruptionLikely == true, task.isInterruptible != true { return .capacityIncompatible }
        return .eligible
    }
}

struct FrozenNextActionSelector {
    func select(
        from tasks: [LifeTask],
        using context: CapacityContext,
        now: Date = Date(),
        excluding excludedTaskIDs: Set<UUID> = []
    ) -> NextActionSelection {
        if context.isPaused {
            return .noConfidentMatch("Recommendations are paused. Say Continue when you want a suggestion.")
        }
        let graph = FrozenTaskGraph(tasks: tasks)
        let actionable = tasks.filter { task in
            task.status != .completed && task.status != .cancelled && task.status != .waiting
        }
        guard !actionable.isEmpty else {
            return .noConfidentMatch("There are no actionable open tasks to suggest.")
        }

        let policy = FrozenTaskEligibilityPolicy()
        let dependencyEligible = actionable.filter { !graph.hasUnresolvedDependencies($0) }
        // Keep the pre-Skip eligibility set separate from the replacement
        // pool. A skipped child is still an eligible child of its project, so
        // skipping it must not promote the project container as a substitute.
        let eligibleBeforeExclusion = actionable.filter {
            $0.organization != .later &&
                policy.assess($0, in: graph, context: context, now: now) == .eligible
        }
        let eligible = eligibleBeforeExclusion.filter { !excludedTaskIDs.contains($0.id) }
        guard !eligible.isEmpty else {
            if !actionable.isEmpty, dependencyEligible.isEmpty {
                return .noConfidentMatch("Open tasks are blocked by incomplete or missing prerequisites.")
            }
            return .noConfidentMatch(noMatchMessage(for: context))
        }

        let eligibleChildIDs = Set(eligibleBeforeExclusion.map(\.id))
        let candidates = eligible.filter { task in
            !(graph.isProjectContainer(task) && graph.children(of: task.id).contains { eligibleChildIDs.contains($0.id) })
        }
        guard !candidates.isEmpty else {
            return .noConfidentMatch(noMatchMessage(for: context))
        }

        let selected = candidates.sorted { precedes($0, $1, using: context, now: now) }.first!

        return .task(selected, explanation: explanation(for: selected, context: context, now: now, graph: graph))
    }

    /// Read-only planning seam. Shares the production eligibility policy and
    /// suppresses project containers using the complete pre-exclusion pool.
    func planningCandidates(from tasks: [LifeTask], using context: CapacityContext, now: Date) -> [LifeTask] {
        guard !context.isPaused else { return [] }
        let graph = FrozenTaskGraph(tasks: tasks)
        let policy = FrozenTaskEligibilityPolicy()
        let eligible = tasks.filter {
            $0.organization != .later && policy.assess($0, in: graph, context: context, now: now) == .eligible
        }
        let ids = Set(eligible.map(\.id))
        return eligible.filter {
            !(graph.isProjectContainer($0) && graph.children(of: $0.id).contains { ids.contains($0.id) })
        }
    }

    func precedes(_ lhs: LifeTask, _ rhs: LifeTask, using context: CapacityContext, now: Date) -> Bool {
            guard lhs.id != rhs.id else { return false }
            let leftUrgency = urgencyRank(for: lhs, now: now)
            let rightUrgency = urgencyRank(for: rhs, now: now)
            if leftUrgency != rightUrgency { return leftUrgency < rightUrgency }
            if lhs.organization != rhs.organization {
                return lhs.organization == .now
            }
            if lhs.priority.sortOrder != rhs.priority.sortOrder {
                return lhs.priority.sortOrder < rhs.priority.sortOrder
            }
            let leftDue = lhs.dueDate ?? .distantFuture
            let rightDue = rhs.dueDate ?? .distantFuture
            if leftDue != rightDue { return leftDue < rightDue }
            if context.focusedTaskID != nil, lhs.id == context.focusedTaskID || rhs.id == context.focusedTaskID {
                return lhs.id == context.focusedTaskID
            }
            if context.interruptionLikely == true, lhs.isInterruptible != rhs.isInterruptible {
                return lhs.isInterruptible == true
            }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return TaskOrdering.titleThenID(lhs, rhs)
    }

    private func urgencyRank(for task: LifeTask, now: Date) -> Int {
        if let dueDate = task.dueDate, dueDate <= now { return 0 }
        if task.priority == .urgent { return 1 }
        if task.dueDate != nil { return 2 }
        return 3
    }

    private func noMatchMessage(for context: CapacityContext) -> String {
        var missing: [String] = []
        if context.availableMinutes != nil { missing.append("estimated duration") }
        if context.physicalEnergy != nil { missing.append("physical effort") }
        if context.mentalCapacity != nil { missing.append("mental effort") }
        if context.leavingHomePermitted == false { missing.append("whether a task can be done at home") }
        if context.interactionPermitted == false { missing.append("whether a task requires interaction") }
        if context.interruptionLikely == true { missing.append("whether a task is interruptible") }
        if missing.isEmpty {
            return "I couldn’t identify a confident next task from the current task state."
        }
        return "I couldn’t verify a task that fits the current constraints. Add \(missing.joined(separator: ", ")) to a task, or relax a constraint."
    }

    private func explanation(for task: LifeTask, context: CapacityContext, now: Date, graph: FrozenTaskGraph) -> String {
        var reasons: [String] = []
        if task.priority == .urgent { reasons.append("it is urgent") }
        else if let dueDate = task.dueDate, dueDate <= now { reasons.append("its deadline has passed") }
        else if task.dueDate != nil { reasons.append("it has a deadline") }
        if task.organization == .now { reasons.append("it is in Now") }
        if task.priority == .high { reasons.append("it has high priority") }
        if context.interruptionLikely == true, task.isInterruptible == true { reasons.append("it is interruptible") }
        if context.focusedTaskID == task.id { reasons.append("you explicitly focused it") }
        if graph.children(of: task.id).isEmpty == false { reasons.append("its subtasks are not currently eligible") }
        if reasons.isEmpty { reasons.append("it is an eligible open task") }
        return "Suggested \(task.title) because \(reasons.joined(separator: " and "))."
    }
}

/// Pure, bounded validation and query layer for the persisted task graph.
struct FrozenTaskGraph {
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
        for id in tasksByID.keys {
            if hasParentCycle(startingAt: id) { issues.insert(.parentCycle(id)) }
            if hasDependencyCycle(startingAt: id) { issues.insert(.dependencyCycle(id)) }
        }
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
        func appendChildren(of id: UUID, depth: Int) {
            for child in children(of: id) where visited.insert(child.id).inserted {
                values.append((child, depth))
                appendChildren(of: child.id, depth: depth + 1)
            }
        }
        appendChildren(of: parentID, depth: 1)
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

    private func hasParentCycle(startingAt start: UUID) -> Bool {
        var seen = Set<UUID>()
        var current = start
        while let parent = tasksByID[current]?.parentTaskID {
            if parent == start { return true }
            guard seen.insert(parent).inserted else { return true }
            guard tasksByID[parent] != nil else { return false }
            current = parent
        }
        return false
    }

    private func hasDependencyCycle(startingAt start: UUID) -> Bool {
        var visiting = Set<UUID>()
        var visited = Set<UUID>()
        func visit(_ id: UUID) -> Bool {
            if visiting.contains(id) { return true }
            if visited.contains(id) { return false }
            visiting.insert(id)
            for next in tasksByID[id]?.dependencyIDs ?? [] where tasksByID[next] != nil {
                if visit(next) { return true }
            }
            visiting.remove(id)
            visited.insert(id)
            return false
        }
        return visit(start)
    }

    private func taskOrder(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
        return TaskOrdering.titleThenID(lhs, rhs)
    }
}
