import SwiftUI
import Combine

struct TodayView: View {
    @Environment(\.scenePhase) private var scenePhase
    private let service: TaskService
    private let conversationRepository: any ConversationRepository
    @State private var actionLoop: OneActionLoop
    @State private var snapshot: OneActionLoopSnapshot?
    @State private var details: OneActionDetails?
    @State private var isPerformingAction = false
    @State private var presentationState: TodayPresentationState = .loading
    @State private var alertFailure: TodayPresentationFailure?
    // Changing this identity cancels the prior bounded wait before scheduling
    // exactly one replacement from fresh persisted state.
    @State private var refreshGeneration = UUID()

    init(service: TaskService, conversationRepository: any ConversationRepository) {
        self.service = service
        self.conversationRepository = conversationRepository
        _actionLoop = State(initialValue: OneActionLoop(
            taskService: service,
            conversationRepository: conversationRepository
        ))
    }

    var body: some View {
        NavigationStack {
            List {
                recommendationSection
                if let snapshot {
                    taskSection("Overdue", tasks: snapshot.plan.overdue, detail: "Deadline passed")
                    taskSection("Due today", tasks: snapshot.plan.dueToday, detail: "Deadline today")
                    taskSection("Scheduled and available", tasks: snapshot.plan.scheduledNow, detail: "Scheduled start reached")
                    taskSection("Urgent without a deadline", tasks: snapshot.plan.urgentUndated, detail: "Urgent, unscheduled")
                    taskSection("Waiting / blocked", tasks: snapshot.plan.waiting, detail: "Waiting")
                }
                if snapshot?.showsNothingNeedsAttention == true {
                    ContentUnavailableView(
                        "Nothing needs attention today",
                        systemImage: "checkmark.circle",
                        description: Text("Future and completed tasks stay out of this view.")
                    )
                }
            }
            .navigationTitle("Today")
            .refreshable { requestRefresh() }
            .task(id: refreshGeneration) {
                await loadAndWaitForNextBoundary()
            }
            .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in
                requestRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .lifeWizardSessionDidChange)) { _ in
                requestRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
                requestRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                requestRefresh()
            }
            .onChange(of: scenePhase) { _, phase in
                // Moving away from active cancels the current wait. On return,
                // a fresh task/session read recalculates the local boundary.
                requestRefresh()
            }
            .alert(alertFailure?.title ?? "Today", isPresented: Binding(
                get: { alertFailure != nil }, set: { if !$0 { alertFailure = nil } }
            )) {
                Button("OK", role: .cancel) { alertFailure = nil }
            } message: {
                Text(alertFailure?.message ?? "Unknown error")
            }
            .sheet(item: $details) { detail in
                OneActionDetailsView(details: detail)
            }
        }
    }

    @ViewBuilder
    private var recommendationSection: some View {
        if snapshot == nil {
            Section("Suggested next action") {
                if presentationState.isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading your next action…")
                    }
                } else if presentationState.showsReload {
                    Text("Today needs a fresh task and context read before it can suggest an action.")
                        .foregroundStyle(.secondary)
                    Button("Reload Today") { requestRefresh() }
                } else {
                    Text("Today needs an authoritative reload before it can suggest an action.")
                        .foregroundStyle(.secondary)
                    Button("Reload Today") { requestRefresh() }
                }
            }
        } else if let snapshot {
            Section("Suggested next action") {
                switch snapshot.recommendation {
                case let .task(task, explanation):
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title).font(.headline)
                        Text(explanation).font(.footnote).foregroundStyle(.secondary)
                        ViewThatFits(in: .horizontal) {
                            HStack { taskActionButtons(for: task) }
                            VStack(alignment: .leading) { taskActionButtons(for: task) }
                        }
                    }
                case .paused:
                    Text("Recommendations are paused.")
                        .foregroundStyle(.secondary)
                case .skippedExhausted:
                    Text("Every currently eligible task has been skipped for this view.")
                        .foregroundStyle(.secondary)
                    Button("Reset skipped tasks") { resetSkipped() }
                        .disabled(isPerformingAction)
                case let .noAction(message):
                    Text(message).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func taskActionButtons(for task: LifeTask) -> some View {
        Button("Complete") { complete(task) }
            .buttonStyle(.borderedProminent)
            .disabled(isPerformingAction)
        Button("Skip") { skip(task) }
            .buttonStyle(.bordered)
            .disabled(isPerformingAction)
        Button("Details") { showDetails(for: task) }
            .buttonStyle(.bordered)
            .disabled(isPerformingAction)
    }

    @ViewBuilder
    private func taskSection(_ title: String, tasks: [LifeTask], detail: String) -> some View {
        if !tasks.isEmpty {
            Section(title) {
                ForEach(tasks) { task in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(task.title)
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(task.priority == .urgent ? .red : .secondary)
                    }
                    .accessibilityLabel("\(task.title), \(detail)")
                }
            }
        }
    }

    private func requestRefresh() {
        refreshGeneration = UUID()
    }

    private func loadAndWaitForNextBoundary() async {
        guard scenePhase == .active else { return }
        guard let snapshot = load() else { return }
        guard let boundary = TodayRefreshPlanner().nextRefresh(after: Date(), tasks: snapshot.tasks) else { return }
        let interval = max(1, boundary.timeIntervalSinceNow)
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        guard !Task.isCancelled, scenePhase == .active else { return }
        requestRefresh()
    }

    @discardableResult
    private func load() -> OneActionLoopSnapshot? {
        do {
            let loaded = try actionLoop.reload()
            snapshot = loaded
            presentationState = .ready
            alertFailure = nil
            return loaded
        } catch {
            // Never leave a prior plan or recommendation presented as current
            // when an authoritative task or context read has failed.
            snapshot = nil
            details = nil
            let failure = TodayPresentationFailure.loading(error.localizedDescription)
            presentationState = .failed(failure)
            alertFailure = failure
            return nil
        }
    }

    private func complete(_ task: LifeTask) {
        guard !isPerformingAction else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            switch try actionLoop.complete(displayed: task) {
            case let .reloaded(snapshot):
                self.snapshot = snapshot
                presentationState = .ready
                alertFailure = nil
            case let .needsReload(message):
                snapshot = nil
                details = nil
                let failure = TodayPresentationFailure.action(message)
                presentationState = .failed(failure)
                alertFailure = failure
            }
        } catch {
            snapshot = nil
            details = nil
            let failure = TodayPresentationFailure.action(error.localizedDescription)
            presentationState = .failed(failure)
            alertFailure = failure
        }
    }

    private func skip(_ task: LifeTask) {
        guard !isPerformingAction else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            snapshot = try actionLoop.skip(displayed: task)
            presentationState = .ready
            alertFailure = nil
        } catch {
            snapshot = nil
            details = nil
            let failure = TodayPresentationFailure.action(error.localizedDescription)
            presentationState = .failed(failure)
            alertFailure = failure
        }
    }

    private func resetSkipped() {
        guard !isPerformingAction else { return }
        do {
            snapshot = try actionLoop.resetSkipped()
            presentationState = .ready
            alertFailure = nil
        } catch {
            snapshot = nil
            details = nil
            let failure = TodayPresentationFailure.action(error.localizedDescription)
            presentationState = .failed(failure)
            alertFailure = failure
        }
    }

    private func showDetails(for task: LifeTask) {
        do {
            details = try actionLoop.details(for: task)
            alertFailure = nil
        } catch {
            snapshot = nil
            details = nil
            let failure = TodayPresentationFailure.action(error.localizedDescription)
            presentationState = .failed(failure)
            alertFailure = failure
        }
    }
}

/// Shared by the Today and Conversation next-action presentations. The data
/// was re-read by OneActionLoop immediately before this sheet is shown.
struct OneActionDetailsView: View {
    @Environment(\.dismiss) private var dismiss
    let details: OneActionDetails
    let onEdit: (() -> Void)?

    init(details: OneActionDetails, onEdit: (() -> Void)? = nil) {
        self.details = details
        self.onEdit = onEdit
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Task") {
                    Text(details.task.title).font(.headline)
                    Text("Status: \(details.task.status.displayName)")
                    Text("Organization: \(details.task.organization.displayName)")
                    Text("Priority: \(details.task.priority.displayName)")
                }
                if let description = details.task.taskDescription {
                    Section("Description") { Text(description) }
                }
                if let notes = details.task.notes {
                    Section("Notes") { Text(notes) }
                }
                if let duration = details.task.estimatedDurationMinutes {
                    Section("Estimate") { Text("\(duration) minutes") }
                }
                if details.task.physicalEffort != nil || details.task.mentalEffort != nil ||
                    details.task.requiresLeavingHome != nil || details.task.requiresInteraction != nil ||
                    details.task.isInterruptible != nil {
                    Section("Requirements") {
                        if let physical = details.task.physicalEffort { Text("Physical effort: \(physical.displayName)") }
                        if let mental = details.task.mentalEffort { Text("Mental effort: \(mental.displayName)") }
                        if let leaving = details.task.requiresLeavingHome { Text("Requires leaving home: \(leaving ? "Yes" : "No")") }
                        if let interaction = details.task.requiresInteraction { Text("Requires interaction: \(interaction ? "Yes" : "No")") }
                        if let interruptible = details.task.isInterruptible { Text("Interruptible: \(interruptible ? "Yes" : "No")") }
                    }
                }
                if details.task.dueDate != nil || details.task.scheduledStart != nil {
                    Section("Schedule") {
                        if let deadline = details.task.dueDate { Text("Deadline: \(deadline.formatted(date: .abbreviated, time: .shortened))") }
                        if let start = details.task.scheduledStart { Text("Scheduled start: \(start.formatted(date: .abbreviated, time: .shortened))") }
                    }
                }
                if let project = details.projectTitle {
                    Section("Project") { Text(project) }
                }
                if let progress = details.projectProgress {
                    Section("Project progress") { Text("\(progress.completed) completed, \(progress.open) open") }
                }
                if !details.blockers.isEmpty {
                    Section("Blockers") {
                        ForEach(Array(details.blockers.enumerated()), id: \.offset) { entry in
                            Text(entry.element.displayDescription)
                        }
                    }
                }
            }
            .navigationTitle("Task details")
            .toolbar {
                if let onEdit {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit") { onEdit() }
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}
