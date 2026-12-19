import Foundation

/// Pure read-only projection for the Inbox Review tab. This has no write access,
/// does not infer missing suitability values, and reuses the canonical policy.
enum InboxReviewPresentation {
    static func suitabilityLines(for task: LifeTask) -> [String] {
        var lines: [String] = []
        if let duration = task.estimatedDurationMinutes {
            lines.append("Estimated duration: \(duration) minutes")
        }
        if let physical = task.physicalEffort {
            lines.append("Physical effort: \(physical.displayName)")
        }
        if let mental = task.mentalEffort {
            lines.append("Mental effort: \(mental.displayName)")
        }
        if let leaving = task.requiresLeavingHome {
            lines.append("Requires leaving home: \(leaving ? "Yes" : "No")")
        }
        if let interaction = task.requiresInteraction {
            lines.append("Requires interaction: \(interaction ? "Yes" : "No")")
        }
        if let interruptible = task.isInterruptible {
            lines.append("Interruptible: \(interruptible ? "Yes" : "No")")
        }
        return lines
    }

    static func planningNotice(
        for task: LifeTask, tasks: [LifeTask], context: CapacityContext?, now: Date
    ) -> String? {
        guard let context else {
            return "Task readiness could not be verified. Reload before acting."
        }
        switch TaskEligibilityPolicy().assess(task, in: tasks, context: context, now: now) {
        case .notActionable:
            return "Planning check: This task is waiting; it remains available for Inbox review."
        case .blocked:
            return "Planning check: Unresolved prerequisites prevent this task from being ready to start."
        case .futureScheduled:
            return "Planning check: This task is scheduled for a future start."
        case .capacityIncompatible:
            return "Planning check: The task conflicts with saved capacity restrictions, or essential suitability information is missing. Readiness is not verified."
        case .eligible:
            return nil
        }
    }
}
