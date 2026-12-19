import Foundation

enum OrganizationReviewGroup: String, CaseIterable, Identifiable {
    case unsorted = "Inbox"
    case blockedNow = "Blocked Now"
    case futureNow = "Scheduled Later"
    case waitingNow = "Waiting Now"
    case laterCommitments = "Later Commitments"
    case missingReferences = "Missing References"

    var id: String { rawValue }
}

struct OrganizationReviewPlanner {
    var calendar: Calendar = .current

    func groups(tasks: [LifeTask], now: Date = Date()) -> [(OrganizationReviewGroup, [LifeTask])] {
        let graph = TaskGraph(tasks: tasks)
        let start = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? now
        let open = tasks.filter(\.isOpen)
        let values: [(OrganizationReviewGroup, [LifeTask])] = [
            (.unsorted, open.filter { $0.organization == .inbox }),
            (.blockedNow, open.filter { $0.organization == .now && graph.hasUnresolvedDependencies($0) }),
            (.futureNow, open.filter { $0.organization == .now && ($0.scheduledStart ?? .distantPast) > now }),
            (.waitingNow, tasks.filter { $0.organization == .now && $0.status == .waiting }),
            (.laterCommitments, open.filter { task in
                guard task.organization == .later, let due = task.dueDate else { return false }
                return due < end
            }),
            (.missingReferences, open.filter { task in
                (task.parentTaskID.map { graph.tasksByID[$0] == nil } ?? false) || graph.blockers(for: task).contains { blocker in
                    if case .missing = blocker { return true }
                    return false
                }
            })
        ]
        return values.map { ($0.0, $0.1.sorted(by: organizationOrder)) }
    }

    private func organizationOrder(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
        let leftDue = lhs.dueDate ?? .distantFuture
        let rightDue = rhs.dueDate ?? .distantFuture
        if leftDue != rightDue { return leftDue < rightDue }
        return TaskOrdering.titleThenID(lhs, rhs)
    }
}

/// Shared by organization rows, details and accessibility. All context is a
/// read-only projection of the same authoritative task snapshot.
struct OrganizationTaskContext {
    var blockers: [String]
    var parent: String?
    var progress: ProjectProgress
    var availability: String?

    init(task: LifeTask, tasks: [LifeTask], now: Date = Date()) {
        let graph = TaskGraph(tasks: tasks)
        blockers = graph.blockers(for: task).map(\.displayDescription)
        parent = task.parentTaskID.map { graph.tasksByID[$0]?.title ?? "Missing project (\($0.uuidString))" }
        progress = graph.progress(for: task.id)
        if !blockers.isEmpty { availability = "Blocked by: \(blockers.joined(separator: ", "))" }
        else if task.status == .waiting { availability = "Waiting" }
        else if let start = task.scheduledStart, start > now { availability = "Scheduled for later" }
        else { availability = nil }
    }
}
