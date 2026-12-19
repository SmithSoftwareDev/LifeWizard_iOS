import Foundation

enum SplitPlanningError: Error, Equatable {
    case staleSource, unsafeRelationships, recurrenceOrReminder, pendingAuthority, invalidChildren
}

/// An inert proposal preview. There is intentionally no executor, persistence
/// method or approval flag. Atomicity and original-container semantics are gated.
struct TaskSplitPreview: Equatable {
    let source: LifeTask
    let children: [TaskDraft]
    let capturedAt: Date
    var productionExecutionEnabled: Bool { false }

    enum Observation: Equatable { case noMaterializationObserved, materializationObserved, unknown }

    /// Absence does not establish rollback. Even complete observed rows do not
    /// establish an accepted transaction, reminder reconciliation or authority.
    func observe(_ current: [LifeTask]?) -> Observation {
        guard let current, let indexed = try? PlanningOrder.index(current), indexed[source.id] == source else { return .unknown }
        let found = children.compactMap { indexed[$0.id] }
        if found.isEmpty { return .noMaterializationObserved }
        guard found.count == children.count else { return .unknown }
        for draft in children {
            guard let record = indexed[draft.id], record.draft == draft,
                  record.createdAt == capturedAt, record.modifiedAt == capturedAt else { return .unknown }
        }
        return .materializationObserved
    }

    func revalidate(current: [LifeTask], reminderTaskIDs: Set<UUID>, pendingTaskIDs: Set<UUID>) throws {
        _ = try TaskSplitPlanner().preview(expected: source, current: current, proposed: children.map {
            var original = $0; original.parentTaskID = nil; return original
        }, reminderTaskIDs: reminderTaskIDs, pendingTaskIDs: pendingTaskIDs, at: capturedAt)
    }
}

struct TaskSplitPlanner {
    func preview(expected: LifeTask, current: [LifeTask], proposed: [TaskDraft],
                 reminderTaskIDs: Set<UUID>, pendingTaskIDs: Set<UUID>, at date: Date) throws -> TaskSplitPreview {
        let byID = try PlanningOrder.index(current)
        guard byID[expected.id] == expected, expected.status == .pending,
              date.timeIntervalSinceReferenceDate.isFinite else { throw SplitPlanningError.staleSource }
        let graph = TaskGraph(tasks: current)
        try graph.validate()
        let incoming = graph.incomingReferences(to: expected.id)
        guard expected.parentTaskID == nil, expected.dependencyIDs.isEmpty,
              incoming.children.isEmpty, incoming.dependents.isEmpty else { throw SplitPlanningError.unsafeRelationships }
        guard expected.recurrence == nil, expected.recurrenceSeriesID == nil,
              expected.hasAdvancedRecurrence == nil, !reminderTaskIDs.contains(expected.id) else {
            throw SplitPlanningError.recurrenceOrReminder
        }
        guard !pendingTaskIDs.contains(expected.id) else { throw SplitPlanningError.pendingAuthority }
        guard (2...8).contains(proposed.count), Set(proposed.map(\.id)).count == proposed.count else {
            throw SplitPlanningError.invalidChildren
        }
        var names = Set(current.filter(\.isOpen).map(\.normalizedTitle))
        var children: [TaskDraft] = []
        for draft in proposed {
            // Validate using the real domain constructor but do not persist or
            // represent these candidates as existing tasks.
            let candidate = try LifeTask(id: draft.id, draft: draft, createdAt: date)
            guard byID[draft.id] == nil, names.insert(candidate.normalizedTitle).inserted,
                  !reminderTaskIDs.contains(draft.id), !pendingTaskIDs.contains(draft.id),
                  draft.status == .pending, draft.parentTaskID == nil, draft.dependencyIDs.isEmpty,
                  draft.recurrence == nil, draft.recurrenceSeriesID == nil,
                  draft.recurrenceAnchorDate == nil, draft.recurrenceOccurrenceDate == nil,
                  draft.isRecurrenceSeriesActive == nil else { throw SplitPlanningError.invalidChildren }
            var child = candidate.draft
            child.parentTaskID = expected.id
            children.append(child)
        }
        return TaskSplitPreview(source: expected, children: children, capturedAt: date)
    }
}
