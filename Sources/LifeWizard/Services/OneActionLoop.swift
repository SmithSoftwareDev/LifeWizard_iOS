import Foundation
import Observation

enum OneActionLoopRecommendation: Equatable {
    case task(LifeTask, explanation: String)
    case paused
    case noAction(String)
    case skippedExhausted
}

/// Captured when composition begins, so a later read-only refresh cannot
/// silently change the target of a typed follow-up. Never persisted.
enum RecommendationExpectation: Equatable {
    case missing
    case task(LifeTask)
    case restoredTaskID(UUID)

    var taskID: UUID? {
        switch self {
        case .missing: nil
        case let .task(task): task.id
        case let .restoredTaskID(id): id
        }
    }
}

/// Keeps Today from treating a completed load as an active spinner after an
/// error alert is dismissed. The failure state retains the explicit Reload
/// path until an authoritative read succeeds.
enum TodayPresentationState: Equatable {
    case loading
    case ready
    case failed(TodayPresentationFailure)

    var showsReload: Bool {
        if case .failed = self { return true }
        return false
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

enum TodayPresentationFailure: Equatable {
    case loading(String)
    case action(String)

    var title: String {
        switch self {
        case .loading: "Couldn’t Load Today"
        case .action: "Couldn’t Update Task"
        }
    }

    var message: String {
        switch self {
        case let .loading(message), let .action(message): message
        }
    }
}

struct OneActionLoopSnapshot: Equatable {
    let tasks: [LifeTask]
    let plan: TodayPlan
    let context: CapacityContext
    let recommendation: OneActionLoopRecommendation
    let skippedTaskCount: Int

    /// The Today sections represent only a subset of open tasks; do not
    /// show an all-clear message when an unscheduled Inbox task is actionable
    /// or when a different open task could not fit current capacity.
    var showsNothingNeedsAttention: Bool {
        guard case .noAction = recommendation else { return false }
        return plan.overdue.isEmpty && plan.dueToday.isEmpty &&
            plan.scheduledNow.isEmpty && plan.urgentUndated.isEmpty &&
            plan.waiting.isEmpty &&
            !tasks.contains { $0.status.isOpen && $0.organization != .later }
    }
}

struct OneActionDetails: Identifiable, Equatable {
    let task: LifeTask
    let projectTitle: String?
    let blockers: [TaskDependencyBlocker]
    let projectProgress: ProjectProgress?

    var id: UUID { task.id }
}

enum OneActionLoopCompletion: Equatable {
    case reloaded(OneActionLoopSnapshot)
    /// The task write completed, but a fresh authoritative read failed. The
    /// caller must reload instead of replaying the user's completion action.
    case needsReload(String)
}

private struct RecommendationContext: Equatable {
    let physicalEnergy: CapacityLevel?
    let mentalCapacity: CapacityLevel?
    let leavingHomePermitted: Bool?
    let interactionPermitted: Bool?
    let availableMinutes: Int?
    let interruptionLikely: Bool?
    let isPaused: Bool
    let focusedTaskID: UUID?

    init(_ context: CapacityContext) {
        physicalEnergy = context.physicalEnergy
        mentalCapacity = context.mentalCapacity
        leavingHomePermitted = context.leavingHomePermitted
        interactionPermitted = context.interactionPermitted
        availableMinutes = context.availableMinutes
        interruptionLikely = context.interruptionLikely
        isPaused = context.isPaused
        focusedTaskID = context.focusedTaskID
    }
}

enum OneActionLoopError: Error, LocalizedError, Equatable {
    case staleRecommendation
    case taskMissing
    case noDisplayedRecommendation

    var errorDescription: String? {
        switch self {
        case .staleRecommendation:
            "That suggested task changed. Reload Today before taking action."
        case .taskMissing:
            "That task is no longer available. Reload Today before taking action."
        case .noDisplayedRecommendation:
            "There is no current suggestion to use. Ask for another suggestion first."
        }
    }
}

/// Coordinates one app-session recommendation cycle without owning task or
/// context storage. The same instance is shared by the Next Action card and
/// conversational follow-ups. Skips are intentionally local and never mutate
/// a task, focus, priority, schedule, recurrence, or durable context.
@MainActor
@Observable
final class OneActionLoop {
    private let taskService: TaskService
    private let conversationRepository: any ConversationRepository
    private let selector: NextActionSelector
    private var skippedTaskIDs = Set<UUID>()
    private var contextForCurrentCycle: RecommendationContext?
    private var displayedRecommendation: LifeTask?
    private(set) var snapshot: OneActionLoopSnapshot?
    private(set) var readError: String?

    func invalidatePresentation(_ message: String) {
        snapshot = nil
        displayedRecommendation = nil
        readError = message
    }

    init(
        taskService: TaskService,
        conversationRepository: any ConversationRepository,
        selector: NextActionSelector = NextActionSelector()
    ) {
        self.taskService = taskService
        self.conversationRepository = conversationRepository
        self.selector = selector
    }

    func reload(at date: Date = Date()) throws -> OneActionLoopSnapshot {
        do {
            let loaded = try readSnapshot(at: date)
            snapshot = loaded
            readError = nil
            return loaded
        } catch {
            snapshot = nil
            displayedRecommendation = nil
            readError = error.localizedDescription
            throw error
        }
    }

    private func readSnapshot(at date: Date) throws -> OneActionLoopSnapshot {
        let tasks = try taskService.allTasks()
        let context = try conversationRepository.fetchSession()
        let recommendationContext = RecommendationContext(context)
        if let contextForCurrentCycle, contextForCurrentCycle != recommendationContext {
            skippedTaskIDs.removeAll()
        }
        contextForCurrentCycle = recommendationContext
        let snapshot = makeSnapshot(tasks: tasks, context: context, at: date)
        if case let .task(task, _) = snapshot.recommendation {
            displayedRecommendation = task
        } else {
            displayedRecommendation = nil
        }
        return snapshot
    }

    func skip(displayed task: LifeTask, at date: Date = Date()) throws -> OneActionLoopSnapshot {
        let current = try reload(at: date)
        guard case let .task(recommended, _) = current.recommendation,
              recommended.id == task.id,
              recommended.modifiedAt == task.modifiedAt else {
            throw OneActionLoopError.staleRecommendation
        }
        skippedTaskIDs.insert(task.id)
        return try reload(at: date)
    }

    func resetSkipped(at date: Date = Date()) throws -> OneActionLoopSnapshot {
        skippedTaskIDs.removeAll()
        return try reload(at: date)
    }

    /// A conversational follow-up may use only the exact task that was
    /// presented by this app-session loop. A fresh reload must still select
    /// that same ID and version before it becomes an operation target.
    func currentDisplayedRecommendation(expecting expected: LifeTask? = nil, at date: Date = Date()) throws -> LifeTask {
        guard let displayed = expected ?? displayedRecommendation else {
            throw OneActionLoopError.noDisplayedRecommendation
        }
        let current = try reload(at: date)
        guard case let .task(recommended, _) = current.recommendation,
              recommended.id == displayed.id,
              recommended.modifiedAt == displayed.modifiedAt else {
            // Keep the previous display token invalid. A failed follow-up must
            // not quietly retarget a second attempt to this freshly selected
            // recommendation before the interface presents it.
            displayedRecommendation = displayed
            throw OneActionLoopError.staleRecommendation
        }
        return displayed
    }

    func skipCurrentRecommendation(expecting expected: LifeTask? = nil, at date: Date = Date()) throws -> OneActionLoopSnapshot {
        try skip(displayed: currentDisplayedRecommendation(expecting: expected, at: date), at: date)
    }

    func detailsForCurrentRecommendation(expecting expected: LifeTask? = nil, at date: Date = Date()) throws -> OneActionDetails {
        try details(for: currentDisplayedRecommendation(expecting: expected, at: date))
    }

    func complete(displayed task: LifeTask, at date: Date = Date()) throws -> OneActionLoopCompletion {
        let currentSnapshot = try reload(at: date)
        // A deleted display target must be reported as missing, rather than
        // misleadingly reporting that a new recommendation displaced it.
        guard currentSnapshot.tasks.contains(where: { $0.id == task.id }) else {
            throw OneActionLoopError.taskMissing
        }
        guard case let .task(recommended, _) = currentSnapshot.recommendation,
              recommended == task else {
            throw OneActionLoopError.staleRecommendation
        }
        let tasks = try taskService.allTasks()
        guard let current = tasks.first(where: { $0.id == task.id }) else {
            throw OneActionLoopError.taskMissing
        }
        guard current == task else {
            throw OneActionLoopError.staleRecommendation
        }
        _ = try taskService.setStatus(.completed, for: task, at: date)
        do {
            try clearFocusIfNeeded(taskID: current.id)
        } catch {
            return .needsReload("The task completion was saved, but the focused-task state could not be updated. Reload Today before taking another action. \(error.localizedDescription)")
        }
        do {
            return .reloaded(try reload(at: date))
        } catch {
            return .needsReload(error.localizedDescription)
        }
    }

    private func clearFocusIfNeeded(taskID: UUID) throws {
        var context = try conversationRepository.fetchSession()
        guard context.focusedTaskID == taskID else { return }
        context.focusedTaskID = nil
        try conversationRepository.saveSession(context)
        NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
    }

    func details(for displayedTask: LifeTask) throws -> OneActionDetails {
        let tasks = try taskService.allTasks()
        guard let task = tasks.first(where: { $0.id == displayedTask.id }) else {
            throw OneActionLoopError.taskMissing
        }
        let graph = TaskGraph(tasks: tasks)
        let projectTitle = task.parentTaskID.flatMap { parentID in
            tasks.first(where: { $0.id == parentID })?.title
        }
        let progress = graph.isProjectContainer(task) ? graph.progress(for: task.id) : nil
        return OneActionDetails(
            task: task,
            projectTitle: projectTitle,
            blockers: graph.blockers(for: task),
            projectProgress: progress
        )
    }

    private func makeSnapshot(
        tasks: [LifeTask],
        context: CapacityContext,
        at date: Date
    ) -> OneActionLoopSnapshot {
        let plan = TodayPlanner().plan(tasks: tasks, now: date)
        let baseline = selector.select(from: tasks, using: context, now: date)
        let recommendation: OneActionLoopRecommendation
        if context.isPaused {
            recommendation = .paused
        } else {
            switch selector.select(from: tasks, using: context, now: date, excluding: skippedTaskIDs) {
            case let .task(task, explanation):
                recommendation = .task(task, explanation: explanation)
            case let .noConfidentMatch(message):
                if !skippedTaskIDs.isEmpty, case .task = baseline {
                    recommendation = .skippedExhausted
                } else {
                    recommendation = .noAction(message)
                }
            }
        }
        return OneActionLoopSnapshot(
            tasks: tasks,
            plan: plan,
            context: context,
            recommendation: recommendation,
            skippedTaskCount: skippedTaskIDs.count
        )
    }
}
