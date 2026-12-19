import SwiftUI

/// The guided review shares the Conversation model and its guarded service adapter.
/// It must never interpret a task title as mutation authority or advance a cursor locally.
struct InboxReviewView: View {
    let viewModel: ConversationViewModel
    let taskService: TaskService
    let openConversation: () -> Void

    @State private var availableTasks: [LifeTask]?
    @State private var tasksError: String?
    @State private var showingRestartConfirmation = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Review Inbox tasks one at a time. Reviewing never changes, completes or moves a task.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if let error = tasksError {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Inbox tasks could not be loaded", systemImage: "exclamationmark.triangle")
                                .font(.headline)
                            Text(error).font(.footnote)
                            Button("Reload tasks") {
                                viewModel.load()
                                reloadTasks()
                            }
                            .buttonStyle(.bordered)
                        }
                    } else if viewModel.guidedControlsState.isValid,
                              !viewModel.guidedControlsState.isPaused,
                              let session = viewModel.guidedControlsState.session {
                        currentTaskSummary(session.currentTaskID)
                    } else if viewModel.guidedControlsState.session == nil {
                        ContentUnavailableView(
                            "Ready to review",
                            systemImage: "tray",
                            description: Text("Start a review to display the first open Inbox task.")
                        )
                    }

                    if viewModel.activeClarification != nil {
                        Label(
                            "A task selection is pending in Conversation. Finish or cancel it before continuing Inbox review.",
                            systemImage: "exclamationmark.circle"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }

                    guidedControls

                    Button("Open Conversation for task changes") {
                        openConversation()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Switches tabs without creating or approving a task change.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("Inbox Review")
        }
        .task {
            viewModel.load()
            reloadTasks()
        }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in
            reloadTasks()
        }
        .onChange(of: viewModel.guidedControlsState.session) { _, _ in
            reloadTasks()
        }
        .onDisappear {
            viewModel.cancelRestart()
            showingRestartConfirmation = false
        }
        .onChange(of: viewModel.restartConfirmation) { _, token in
            if token == nil { showingRestartConfirmation = false }
        }
        .alert("Restart Inbox review?", isPresented: $showingRestartConfirmation, presenting: viewModel.restartConfirmation) { _ in
            Button("Restart Inbox review") { viewModel.confirmRestart() }
            Button("Cancel", role: .cancel) { viewModel.cancelRestart() }
        } message: { _ in
            Text("This resets visited review history. Your tasks remain unchanged.")
        }
    }

    @ViewBuilder
    private func currentTaskSummary(_ taskID: UUID) -> some View {
        if let tasks = availableTasks {
            if let task = tasks.first(where: { $0.id == taskID && $0.isOpen && $0.organization == .inbox }) {
                GroupBox("Current Inbox task") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(task.title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        Text("\(task.status.displayName) · \(task.priority.displayName) priority")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        if let due = task.dueDate {
                            Label("Deadline: \(due.formatted(date: .abbreviated, time: .shortened))", systemImage: "calendar")
                        }
                        if let start = task.scheduledStart {
                            Label("Scheduled start: \(start.formatted(date: .abbreviated, time: .shortened))", systemImage: "clock")
                        }
                        ForEach(InboxReviewPresentation.suitabilityLines(for: task), id: \.self) { detail in
                            Text(detail)
                        }

                        if let warning = InboxReviewPresentation.planningNotice(
                            for: task, tasks: tasks, context: viewModel.displayedCapacity, now: Date()
                        ) {
                            Text(warning)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView(
                    "Current Inbox task unavailable",
                    systemImage: "tray",
                    description: Text("This task was moved, completed or deleted. Choose Next to review another task; the review cursor will not change automatically.")
                )
            }
        }
    }

    private var guidedControls: some View {
        let controls = viewModel.guidedControlsState
        let tasksLoaded = availableTasks != nil
        // A native command would supersede a pending conversational clarification.
        // The Inbox tab does not display its candidates, so do not do that silently.
        let noPendingClarification = viewModel.activeClarification == nil
        return GroupBox("Review controls") {
            VStack(alignment: .leading, spacing: 10) {
                if controls.isValid && controls.isPaused {
                    Text("Paused").font(.subheadline)
                }
                if let progress = controls.progress {
                    Text(progress).font(.subheadline)
                }
                if let explanation = controls.explanation {
                    Text(explanation)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !controls.isValid {
                    guidedButton("Reload conversation", hint: "Reloads stored messages and review state; never replays a command", enabled: !controls.isProcessing) {
                        viewModel.load()
                        reloadTasks()
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 8)], spacing: 8) {
                        if controls.session == nil {
                            guidedButton("Start Inbox review", hint: "Starts review navigation without changing tasks", enabled: controls.canStart && tasksLoaded && noPendingClarification) {
                                viewModel.performGuided(.start, expecting: controls)
                            }
                        } else {
                            guidedButton("Restart Inbox review", hint: "Requests confirmation before resetting reviewed progress", enabled: controls.canRestart && tasksLoaded && noPendingClarification) {
                                viewModel.requestRestart(expecting: controls)
                                showingRestartConfirmation = viewModel.restartConfirmation != nil
                            }
                            guidedButton("Next Inbox task", hint: "Reviews a new task without changing it", enabled: controls.canNext && tasksLoaded && noPendingClarification) {
                                viewModel.performGuided(.next, expecting: controls)
                            }
                            guidedButton("Show current Inbox task", hint: "Refreshes the current task without advancing", enabled: controls.canShow && tasksLoaded && noPendingClarification) {
                                viewModel.performGuided(.showCurrent, expecting: controls)
                                reloadTasks()
                            }
                            guidedButton("End Inbox review", hint: "Ends navigation without changing tasks", enabled: controls.canEnd && noPendingClarification) {
                                viewModel.performGuided(.end, expecting: controls)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    private func guidedButton(_ title: String, hint: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }

    private func reloadTasks() {
        do {
            let tasks = try taskService.allTasks()
            availableTasks = tasks
            tasksError = nil
        } catch {
            availableTasks = nil
            tasksError = error.localizedDescription
        }
    }
}
