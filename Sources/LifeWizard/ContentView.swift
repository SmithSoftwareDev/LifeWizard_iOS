import SwiftUI

struct TaskListView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: TaskListViewModel
    private let reminderService: ReminderService
    private let taskService: TaskService
    @State private var showingNewTask = false
    @State private var showingBulkEntry = false
    @State private var showingCompleted = false
    @State private var taskToEdit: LifeTask?
    @State private var taskConversation: LifeTask?
    #if os(iOS)
    @State private var cardAction: TaskCardSelection?
    #endif
    @State private var taskToDelete: LifeTask?
    @State private var showingReminderSettings = false

    init(service: TaskService, reminderService: ReminderService) {
        _viewModel = State(initialValue: TaskListViewModel(service: service))
        self.reminderService = reminderService
        taskService = service
    }

    var body: some View {
        NavigationStack {
            List {
                if !viewModel.hasAuthoritativeSnapshot {
                    Section("Task list needs refresh") {
                        Text("Tasks were saved, but the latest task list could not be loaded. Reload before editing or deleting a task.")
                        Button("Reload tasks") { viewModel.load() }
                            .accessibilityHint("Loads the current task list without repeating any task change.")
                    }
                }
                if showingCompleted {
                    if viewModel.completedTasks.isEmpty {
                        ContentUnavailableView("No completed tasks", systemImage: "checkmark.circle")
                    } else {
                        taskSection(viewModel.completedTasks)
                    }
                } else if viewModel.openTasks.isEmpty {
                    ContentUnavailableView(
                        "No pending tasks",
                        systemImage: "checklist",
                        description: Text("Add a task when something needs your attention.")
                    )
                } else {
                    taskSection(viewModel.openTasks)
                }
            }
            .navigationTitle(showingCompleted ? "Completed" : "Tasks")
            .toolbar {
                ToolbarItem {
                    Button(showingCompleted ? "Pending" : "Completed") {
                        showingCompleted.toggle()
                    }
                }
                ToolbarItemGroup {
                    Button {
                        showingReminderSettings = true
                    } label: {
                        Image(systemName: "bell")
                    }
                    .accessibilityLabel("Reminder settings")
                    Button {
                        showingBulkEntry = true
                    } label: {
                        Image(systemName: "text.badge.plus")
                    }
                    .accessibilityLabel("Add multiple tasks")

                    Button {
                        showingNewTask = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add task")
                }
            }
        }
        .task {
            viewModel.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in viewModel.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { viewModel.load() }
        }
        .sheet(isPresented: $showingNewTask) {
            TaskEditorView(task: nil, reminderService: reminderService, taskListNeedsRefresh: { !viewModel.hasAuthoritativeSnapshot }, reloadTaskList: {
                viewModel.load()
                return viewModel.hasAuthoritativeSnapshot
            }) { draft, _ in
                try viewModel.create(draft)
            }
        }
        .sheet(item: $taskToEdit) { task in
            TaskEditorView(task: task, reminderService: reminderService, taskListNeedsRefresh: { !viewModel.hasAuthoritativeSnapshot }, reloadTaskList: {
                viewModel.load()
                return viewModel.hasAuthoritativeSnapshot
            }) { draft, confirmLegacyAdvancement in
                try viewModel.update(task, from: draft, confirmLegacyAdvancement: confirmLegacyAdvancement)
            }
        }
        #if os(iOS)
        .sheet(item: $cardAction, onDismiss: { viewModel.load() }) { selection in
            TaskCardActionSheet(selection: selection, service: taskService, reminders: reminderService)
        }
        .sheet(item: $taskConversation) { task in
            NavigationStack { TaskConversationView(task: task, taskService: taskService) }
        }
        #endif
        .sheet(isPresented: $showingBulkEntry) {
            BulkTaskEntryView { drafts in
                viewModel.saveReviewedDrafts(drafts)
            }
        }
        .sheet(isPresented: $showingReminderSettings) {
            ReminderSettingsView(reminderService: reminderService)
        }
        .alert(
            "Delete task?",
            isPresented: Binding(
                get: { taskToDelete != nil },
                set: { if !$0 { taskToDelete = nil } }
            ),
            presenting: taskToDelete
        ) { task in
            Button("Delete", role: .destructive) {
                viewModel.delete(task)
                taskToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                taskToDelete = nil
            }
        } message: { task in
            Text("Delete \"\(task.title)\"? This cannot be undone.")
        }
        .alert(
            "Task error",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.errorMessage = nil
            }
        } message: {
            Text(viewModel.errorMessage ?? "Unknown error")
        }
    }

    @ViewBuilder
    private func taskSection(_ tasks: [LifeTask]) -> some View {
        let graph = TaskGraph(tasks: viewModel.tasks)
        ForEach(tasks) { task in
            TaskRow(
                task: task,
                onToggleCompletion: { viewModel.toggleCompletion(for: task) },
                onSelect: { taskToEdit = task },
                projectProgress: graph.progress(for: task.id),
                isBlocked: graph.hasUnresolvedDependencies(task),
                projectDescendants: graph.descendants(of: task.id)
            )
            #if os(iOS)
            .taskCardActions(task, selection: $cardAction)
            #endif
            .allowsHitTesting(viewModel.hasAuthoritativeSnapshot)
            .opacity(viewModel.hasAuthoritativeSnapshot ? 1 : 0.55)
            .disabled(!viewModel.hasAuthoritativeSnapshot)
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                    taskToDelete = task
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                Button {
                    taskToEdit = task
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .tint(.blue)
            }
            #if !os(iOS)
            .contextMenu {
                Button {
                    taskConversation = task
                } label: {
                    Label("Task conversation", systemImage: "bubble.left.and.bubble.right")
                }
            }
            #endif
        }
    }
}
