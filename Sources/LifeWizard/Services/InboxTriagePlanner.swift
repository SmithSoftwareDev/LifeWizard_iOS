import Foundation

/// Pure descriptions and navigation transitions. Persistence belongs to the
/// conversation service; this planner has no task-mutation authority.
struct InboxTriagePlanner {
    var calendar: Calendar = .current

    func selectedTask(tasks: [LifeTask], now: Date) -> LifeTask? {
        orderedInbox(tasks: tasks, now: now).first
    }

    func orderedInbox(tasks: [LifeTask], now: Date) -> [LifeTask] {
        OrganizationReviewPlanner(calendar: calendar).groups(tasks: tasks, now: now)
            .first { $0.0 == .unsorted }?.1 ?? []
    }

    func response(tasks: [LifeTask], context: CapacityContext, now: Date) -> String {
        guard !context.isPaused else {
            return "Conversation is paused. Say Continue, then Review one Inbox task when you’re ready. No tasks were changed."
        }
        guard let task = selectedTask(tasks: tasks, now: now) else {
            return "There are no open Inbox tasks to review. No tasks were changed."
        }
        return describe(task: task, tasks: tasks, context: context, now: now)
    }

    func describe(task: LifeTask, tasks: [LifeTask], context: CapacityContext, now: Date, guided: Bool = false) -> String {
        let organization = OrganizationTaskContext(task: task, tasks: tasks, now: now)
        let blockers = TaskGraph(tasks: tasks).blockers(for: task)
        var lines = [
            "Inbox review: \(task.title)",
            "Organization: Inbox. Status: \(task.status.displayName). Priority: \(task.priority.displayName).",
            "Review order: priority first, then deadline (undated last), then title and ID."
        ]
        if let due = task.dueDate {
            let relation = due < now ? "overdue at this review" : (due == now ? "due now" : "upcoming")
            lines.append("Deadline: \(dateDescription(due)) (\(relation)).")
        } else { lines.append("Deadline: Not recorded.") }
        if let start = task.scheduledStart {
            lines.append("Scheduled start: \(dateDescription(start)) (\(start > now ? "future start" : "start time reached")).")
        } else { lines.append("Scheduled start: Not recorded.") }
        lines.append("Project: \(organization.parent ?? "None recorded").")
        if organization.progress.total > 0 {
            lines.append("Subtasks: \(organization.progress.completed) completed, \(organization.progress.open) open, \(organization.progress.cancelled) cancelled.")
        }
        if blockers.isEmpty {
            lines.append("Prerequisites: No unresolved references recorded.")
        } else {
            let details = blockers.prefix(3).map { blocker in
                switch blocker {
                case let .prerequisite(prerequisite): "\(prerequisite.title) (\(prerequisite.status.displayName))"
                case .missing: blocker.displayDescription
                }
            }
            let remaining = blockers.count > 3 ? "; and \(blockers.count - 3) more unresolved prerequisites" : ""
            lines.append("Blocked by: \(details.joined(separator: "; "))\(remaining).")
        }
        lines.append(contentsOf: capacityDescription(task: task, context: context))
        let eligibility = TaskEligibilityPolicy().assess(task, in: tasks, context: context, now: now)
        switch eligibility {
        case .notActionable:
            lines.append("Planning check: This task is waiting; it remains available for Inbox review.")
        case .blocked:
            lines.append("Planning check: Unresolved prerequisites prevent treating this task as ready to start.")
        case .futureScheduled:
            lines.append("Planning check: Its scheduled start is still in the future.")
        case .capacityIncompatible:
            if missingRequiredMetadata(task: task, context: context).isEmpty {
                lines.append("Planning check: Recorded requirements conflict with at least one saved capacity restriction.")
            } else {
                lines.append("Planning check: Capacity fit is unverified under saved restrictions; missing task metadata can exclude it.")
            }
        case .eligible:
            lines.append("Planning check: No recorded restriction excludes this task. Unrecorded demands and current capacity may still be unknown.")
        }
        lines.append(contentsOf: moveGuidance(task: task, tasks: tasks))
        lines.append(guided
            ? "Guided review: Say Next Inbox task to review an unvisited item, Show current Inbox task to refresh this item, or End Inbox triage to end the session. Reviewing does not move tasks or change focus."
            : "Repeated reviews can show the same task until the Inbox changes. Reviewing does not move tasks or change focus.")
        return lines.joined(separator: "\n")
    }

    /// Computes a candidate transition from one authoritative snapshot. No
    /// speculative cursor is retained if the controller's paired save fails.
    func guidedTransition(_ command: GuidedInboxCommand, tasks: [LifeTask], context: CapacityContext, now: Date) throws
        -> (message: String, session: InboxTriageSession?) {
        let current = context.guidedInboxSession
        if command == .end {
            return (current == nil ? "No guided Inbox session is active. No tasks were changed."
                    : "Ended guided Inbox triage. No tasks were changed.", nil)
        }
        guard !context.isPaused else {
            return ("Conversation is paused. Say Continue before starting, advancing, or showing guided Inbox triage. No tasks were changed.", current)
        }
        if command == .start {
            guard let task = selectedTask(tasks: tasks, now: now) else {
                return ("There are no open Inbox tasks to review. No guided session is active. No tasks were changed.", nil)
            }
            return (describe(task: task, tasks: tasks, context: context, now: now, guided: true),
                    try InboxTriageSession(currentTaskID: task.id, visitedTaskIDs: [task.id]))
        }
        guard let current else {
            return ("No guided Inbox session is active. Say Start Inbox triage to begin. No tasks were changed.", nil)
        }
        if command == .showCurrent {
            guard let task = tasks.first(where: { $0.id == current.currentTaskID && $0.isOpen && $0.organization == .inbox }) else {
                return ("The current Inbox task (\(current.currentTaskID.uuidString)) is no longer available as an open Inbox task. Say Next Inbox task to review an unvisited item. No tasks were changed.", current)
            }
            return (describe(task: task, tasks: tasks, context: context, now: now, guided: true), current)
        }
        let visited = Set(current.visitedTaskIDs)
        guard let task = orderedInbox(tasks: tasks, now: now).first(where: { !visited.contains($0.id) }) else {
            return ("All currently open Inbox tasks have been reviewed in this session. Next Inbox task can review newly added items; Start Inbox triage explicitly restarts review. No tasks were changed.", current)
        }
        guard current.visitedTaskIDs.count < InboxTriageSession.maximumVisitedCount else {
            return ("This guided session has reached its 256-task limit. Say End Inbox triage or Start Inbox triage explicitly; no navigation or tasks were changed.", current)
        }
        return (describe(task: task, tasks: tasks, context: context, now: now, guided: true),
                try InboxTriageSession(id: current.id, currentTaskID: task.id, visitedTaskIDs: current.visitedTaskIDs + [task.id]))
    }

    private func dateDescription(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private func missingRequiredMetadata(task: LifeTask, context: CapacityContext) -> [String] {
        var missing: [String] = []
        if context.availableMinutes != nil, task.estimatedDurationMinutes == nil { missing.append("estimated duration") }
        if context.physicalEnergy != nil, task.physicalEffort == nil { missing.append("physical effort") }
        if context.mentalCapacity != nil, task.mentalEffort == nil { missing.append("mental effort") }
        if context.leavingHomePermitted == false, task.requiresLeavingHome == nil { missing.append("leaving-home requirement") }
        if context.interactionPermitted == false, task.requiresInteraction == nil { missing.append("interaction requirement") }
        if context.interruptionLikely == true, task.isInterruptible == nil { missing.append("interruptibility") }
        return missing
    }

    private func capacityDescription(task: LifeTask, context: CapacityContext) -> [String] {
        var restrictions: [String] = []
        if let minutes = context.availableMinutes { restrictions.append("\(minutes) available minutes") }
        if let physical = context.physicalEnergy { restrictions.append("\(physical.displayName.lowercased()) physical energy") }
        if let mental = context.mentalCapacity { restrictions.append("\(mental.displayName.lowercased()) mental capacity") }
        if context.leavingHomePermitted == false { restrictions.append("stay home") }
        if context.interactionPermitted == false { restrictions.append("no interaction") }
        if context.interruptionLikely == true { restrictions.append("interruptions likely") }
        var lines = [restrictions.isEmpty ? "Capacity: No restrictions saved; current capacity is unknown." : "Saved capacity restrictions: \(restrictions.joined(separator: ", "))."]
        lines.append("Recorded duration: \(task.estimatedDurationMinutes.map { "\($0) minutes" } ?? "Unknown"). Physical effort: \(task.physicalEffort?.displayName ?? "Unknown"). Mental effort: \(task.mentalEffort?.displayName ?? "Unknown").")
        let missing = missingRequiredMetadata(task: task, context: context)
        if !missing.isEmpty { lines.append("Missing task metadata for saved restrictions: \(missing.joined(separator: ", ")). No estimates were inferred.") }
        return lines
    }

    private func moveGuidance(task: LifeTask, tasks: [LifeTask]) -> [String] {
        var commands: [String] = []
        var requiresSelection = false
        // Check examples with the real literal parser. Do not invent quoting
        // syntax, pronoun targeting, or a workaround for its ambiguity bound.
        for destination in [TaskOrganization.now, .later] {
            let command = "Put \(task.title) in \(destination.displayName)"
            switch OfflineTaskInterpreter(calendar: calendar).interpret(command, tasks: tasks) {
            case let .proposal(proposal, _):
                if proposal.operations.count == 1,
                   case let .setOrganization(id, _, value, _, _) = proposal.operations[0],
                   id == task.id, value == destination { commands.append(command) }
            case let .clarification(clarification):
                if case let .setOrganization(value) = clarification.intent,
                   value == destination, clarification.candidates.contains(where: { $0.id == task.id }) {
                    commands.append(command)
                    requiresSelection = true
                }
            default: break
            }
        }
        guard !commands.isEmpty else {
            return ["This title cannot be targeted safely by a conversational move. Use Organize to select the task explicitly."]
        }
        var lines = ["To request a move, enter one command, then review and approve its proposal:"] + commands
        if requiresSelection {
            lines.append("This title matches multiple tasks. Select from the displayed clarification before approving; this review does not uniquely target a move.")
        }
        return lines
    }
}
