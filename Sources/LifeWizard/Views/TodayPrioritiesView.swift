#if os(iOS)
import SwiftUI
import UIKit

/// A compact, read-first priority surface. It never owns recommendation state;
/// the shared app-session loop keeps it consistent with conversation follow-ups.
struct TodayPrioritiesView: View {
    @Environment(\.dismiss) private var dismiss
    let actionLoop: OneActionLoop
    let taskService: TaskService
    let reminderService: ReminderService
    @State private var editor: TaskDetailsEditorCoordinator
    @State private var taskConversation: LifeTask?
    @State private var cardAction: TaskCardSelection?
    init(actionLoop: OneActionLoop, taskService: TaskService, reminderService: ReminderService) {
        self.actionLoop = actionLoop
        self.taskService = taskService
        self.reminderService = reminderService
        _editor = State(initialValue: TaskDetailsEditorCoordinator(taskService: taskService))
    }

    var body: some View {
        NavigationStack {
            List {
                if let snapshot = actionLoop.snapshot {
                    recommendation(snapshot)
                    taskSection("Overdue", tasks: snapshot.plan.overdue)
                    taskSection("Due today", tasks: snapshot.plan.dueToday)
                    taskSection("Urgent", tasks: snapshot.plan.urgentUndated)
                } else if let error = actionLoop.readError {
                    ContentUnavailableView("Priorities need refresh", systemImage: "exclamationmark.triangle", description: Text(error))
                } else {
                    ProgressView("Loading priorities")
                }
            }
            .navigationTitle("Today’s Priorities")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Refresh", systemImage: "arrow.clockwise") { reload() } }
            }
            .task { reload() }
            .sheet(item: $editor.details, onDismiss: editor.detailsDidDismiss) { detail in
                OneActionDetailsView(details: detail, onEdit: {
                    editor.requestEdit(for: detail.task.id)
                })
            }
            .sheet(item: $editor.taskToEdit) { task in
                TaskEditorView(task: task, reminderService: reminderService) { draft, confirmLegacyAdvancement in
                    try editor.save(draft, confirmLegacyAdvancement: confirmLegacyAdvancement)
                }
            }
            .alert("Priorities error", isPresented: Binding(
                get: { editor.errorMessage != nil },
                set: { if !$0 { editor.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { editor.errorMessage = nil }
            } message: { Text(editor.errorMessage ?? "Unknown error") }
            .sheet(item: $cardAction, onDismiss: reload) { selection in
                TaskCardActionSheet(selection: selection, service: taskService, reminders: reminderService,
                                    recommendationLoop: actionLoop)
            }
            .sheet(item: $taskConversation) { task in
                NavigationStack { TaskConversationView(task: task, taskService: taskService) }
            }
        }
    }

    @ViewBuilder
    private func recommendation(_ snapshot: OneActionLoopSnapshot) -> some View {
        Section("Recommended next action") {
            switch snapshot.recommendation {
            case let .task(task, explanation):
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.title).font(.headline)
                    Text(explanation).font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button("Details") { editor.showDetails(for: task, using: actionLoop) }
                        Button("Task conversation") { taskConversation = task }
                    }
                    .buttonStyle(.bordered)
                }
                .taskCardActions(task, selection: $cardAction, isRecommendation: true)
            case let .noAction(message): Text(message).foregroundStyle(.secondary)
            case .paused: Text("Recommendations are paused.").foregroundStyle(.secondary)
            case .skippedExhausted: Button("Reset skipped tasks") { _ = try? actionLoop.resetSkipped() }
            }
        }
    }

    @ViewBuilder
    private func taskSection(_ title: String, tasks: [LifeTask]) -> some View {
        if !tasks.isEmpty {
            Section(title) {
                ForEach(tasks) { task in
                    NavigationLink { TaskConversationView(task: task, taskService: taskService) } label: {
                        Text(task.title)
                    }
                    .taskCardActions(task, selection: $cardAction)
                }
            }
        }
    }

    private func reload() { _ = try? actionLoop.reload() }
}

enum TaskCardAction: String, CaseIterable {
    case priority = "Change priority"
    case rename = "Rename"
    case edit = "Edit details"
    case conversation = "Open task conversation"
    case complete = "Mark complete"

    func enabled(for task: LifeTask) -> Bool { self != .complete || task.isOpen }
}

struct TaskCardSelection: Identifiable {
    let id = UUID()
    let task: LifeTask
    let action: TaskCardAction
    let isRecommendation: Bool
}

extension View {
    func taskCardActions(_ task: LifeTask, selection: Binding<TaskCardSelection?>,
                         isRecommendation: Bool = false) -> some View {
        // Both presentations capture the displayed record, including its version.
        let choose: @MainActor (TaskCardAction) -> Void = { action in
            guard action.enabled(for: task) else { return }
            selection.wrappedValue = TaskCardSelection(task: task, action: action, isRecommendation: isRecommendation)
        }
        let actions = ForEach(TaskCardAction.allCases, id: \.self) { action in
            Button(action.rawValue) { choose(action) }
                .disabled(!action.enabled(for: task))
        }
        return HStack {
            self
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.contextMenuPreview, Rectangle())
                .contentShape(.interaction, Rectangle())
                .contextMenu { actions }
            Spacer(minLength: 4)
            TaskCardMenu(task: task, choose: choose)
                .frame(width: 44, height: 44)
        }
    }
}

/// Give the native menu its own presentation surface. On iOS 26.2 the
/// inline SwiftUI Menu reparents its transition view into the sheet's hosting view.
private struct TaskCardMenu: UIViewControllerRepresentable {
    let task: LifeTask
    let choose: @MainActor (TaskCardAction) -> Void

    final class Host: UIViewController {
        let button = UIButton(type: .system)
    }

    func makeUIViewController(context: Context) -> Host {
        let host = Host()
        let button = host.button
        button.frame = host.view.bounds
        button.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        button.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        button.setPreferredSymbolConfiguration(.init(textStyle: .body), forImageIn: .normal)
        button.imageView?.adjustsImageSizeForAccessibilityContentSizeCategory = true
        button.showsMenuAsPrimaryAction = true
        host.view.addSubview(button)
        return host
    }

    func updateUIViewController(_ host: Host, context: Context) {
        host.button.isEnabled = context.environment.isEnabled
        host.button.accessibilityLabel = "Actions for " + task.title
        host.button.menu = UIMenu(children: TaskCardAction.allCases.map { action in
            UIAction(title: action.rawValue, attributes: action.enabled(for: task) ? [] : .disabled) { _ in
                choose(action)
            }
        })
    }
}

struct TaskCardActionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let selection: TaskCardSelection
    let service: TaskService
    let reminders: ReminderService
    var recommendationLoop: OneActionLoop? = nil
    @State private var name: String
    @State private var priority: TaskPriority
    @State private var error: String?
    @State private var completed = false

    init(selection: TaskCardSelection, service: TaskService, reminders: ReminderService,
         recommendationLoop: OneActionLoop? = nil) {
        self.selection = selection
        self.service = service
        self.reminders = reminders
        self.recommendationLoop = recommendationLoop
        _name = State(initialValue: selection.task.title)
        _priority = State(initialValue: selection.task.priority)
    }

    var body: some View {
        switch selection.action {
        case .conversation:
            NavigationStack { TaskConversationView(task: selection.task, taskService: service) }
        case .edit:
            TaskEditorView(task: selection.task, reminderService: reminders) { draft, confirmed in
                try service.update(selection.task, from: draft, confirmLegacyAdvancement: confirmed)
            }
        default:
            NavigationStack {
                Form {
                    Section(selection.task.title) {
                        if selection.action == .rename {
                            TextField("Task name", text: $name)
                        } else if selection.action == .priority {
                            Picker("Priority", selection: $priority) {
                                ForEach(TaskPriority.allCases, id: \.self) { Text($0.displayName).tag($0) }
                            }
                        } else {
                            Text(selection.task.recurrence == nil ? "Complete this task?" : "Complete this occurrence of the recurring task?")
                        }
                    }
                    if let error { Text(error) }
                }
                .navigationTitle(selection.action.rawValue)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(selection.action == .complete ? "Complete" : "Save") { save() }
                            .disabled(completed)
                    }
                }
            }
        }
    }

    private func save() {
        guard !completed else { return }
        let task = selection.task
        do {
            switch selection.action {
            case .rename, .priority:
                var draft = task.draft
                if selection.action == .rename { draft.title = name } else { draft.priority = priority }
                _ = try service.update(task, from: draft)
            case .complete:
                if selection.isRecommendation {
                    guard let recommendationLoop else { throw OneActionLoopError.staleRecommendation }
                    if case let .needsReload(message) = try recommendationLoop.complete(displayed: task) {
                        completed = true
                        error = message
                        return
                    }
                } else {
                    _ = try service.setStatus(.completed, for: task)
                }
            default: return
            }
            completed = true
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
#endif