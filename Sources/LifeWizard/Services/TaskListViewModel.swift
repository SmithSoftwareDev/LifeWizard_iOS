import Foundation
import Observation

@MainActor
@Observable
final class TaskListViewModel {
    private let service: TaskService

    private(set) var tasks: [LifeTask] = []
    var errorMessage: String?
    private(set) var hasAuthoritativeSnapshot = false

    init(service: TaskService) {
        self.service = service
    }

    var openTasks: [LifeTask] {
        tasks
            .filter(\.isOpen)
            .sorted(by: Self.taskOrder)
    }

    var completedTasks: [LifeTask] {
        tasks
            .filter { $0.status == .completed }
            .sorted {
                let left = $0.completedAt ?? .distantPast
                let right = $1.completedAt ?? .distantPast
                if left != right { return left > right }
                return Self.taskOrder($0, $1)
            }
    }

    func load() {
        do {
            tasks = try service.allTasks()
            hasAuthoritativeSnapshot = true
            errorMessage = nil
        } catch {
            hasAuthoritativeSnapshot = false
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func create(_ draft: TaskDraft) throws -> LifeTask {
        let saved = try service.create(draft: draft)
        refreshAfterCommittedMutation(saved)
        return saved
    }

    @discardableResult
    func update(_ task: LifeTask, from draft: TaskDraft, confirmLegacyAdvancement: Bool = false) throws -> LifeTask {
        guard hasAuthoritativeSnapshot else { throw TaskListRecoveryError.reloadRequired }
        let saved = try service.update(task, from: draft, confirmLegacyAdvancement: confirmLegacyAdvancement)
        refreshAfterCommittedMutation(saved)
        return saved
    }

    /// Moves a task only after an authoritative snapshot is available. A failed
    /// reload after a committed write leaves the list non-authoritative and
    /// never retries the move.
    func move(_ task: LifeTask, to organization: TaskOrganization) {
        guard hasAuthoritativeSnapshot else {
            errorMessage = "Reload tasks before moving an item."
            return
        }
        do {
            let saved = try service.setOrganization(organization, for: task)
            refreshAfterCommittedMutation(saved)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleCompletion(for task: LifeTask) {
        guard hasAuthoritativeSnapshot else { errorMessage = TaskListRecoveryError.reloadRequired.localizedDescription; return }
        do {
            let status: TaskStatus = task.status == .completed ? .pending : .completed
            _ = try service.setStatus(status, for: task)
            load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func delete(_ task: LifeTask) {
        guard hasAuthoritativeSnapshot else { errorMessage = TaskListRecoveryError.reloadRequired.localizedDescription; return }
        do {
            try service.delete(task)
            load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveReviewedDrafts(_ drafts: [TaskDraft]) -> TaskBatchSaveResult? {
        do {
            let result = try service.saveReviewedDrafts(drafts)
            load()
            return result
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    private static func taskOrder(_ lhs: LifeTask, _ rhs: LifeTask) -> Bool {
        if lhs.priority.sortOrder != rhs.priority.sortOrder {
            return lhs.priority.sortOrder < rhs.priority.sortOrder
        }
        let leftDue = lhs.dueDate ?? .distantFuture
        let rightDue = rhs.dueDate ?? .distantFuture
        if leftDue != rightDue { return leftDue < rightDue }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return TaskOrdering.titleThenID(lhs, rhs)
    }

    private func refreshAfterCommittedMutation(_ saved: LifeTask) {
        do {
            tasks = try service.allTasks()
            hasAuthoritativeSnapshot = true
            errorMessage = nil
        } catch {
            hasAuthoritativeSnapshot = false
            errorMessage = "Task \(saved.title) was saved, but the task list could not be refreshed. Reload before editing another task."
        }
    }
}

enum TaskListRecoveryError: LocalizedError {
    case reloadRequired
    var errorDescription: String? { "Reload the task list before editing. Your draft has not been saved." }
}
