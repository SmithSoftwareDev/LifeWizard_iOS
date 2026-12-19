#if os(iOS)
import SwiftUI

/// Retained task conversations remain available after a task is deleted.
/// Orphaned threads are deliberately read-only: a deleted task must never be
/// recreated or mutated merely by opening its history.
struct TaskConversationArchiveView: View {
    @Environment(\.scenePhase) private var scenePhase
    let taskService: TaskService
    @State private var threads: [TaskConversationThread] = []
    @State private var tasksByID: [UUID: LifeTask] = [:]
    @State private var error: String?

    private var store: TaskConversationStore? {
        guard let url = try? TaskConversationStore.applicationSupportURL() else { return nil }
        return TaskConversationStore(fileURL: url)
    }

    var body: some View {
        Group {
            if let error {
                ContentUnavailableView("Task conversations unavailable", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if threads.isEmpty {
                ContentUnavailableView("No task conversations", systemImage: "bubble.left.and.bubble.right")
            } else {
                List(threads) { thread in
                    if let task = tasksByID[thread.taskID] {
                        NavigationLink {
                            TaskConversationView(task: task, taskService: taskService)
                        } label: {
                            row(thread, archived: false)
                        }
                    } else {
                        NavigationLink {
                            TaskConversationArchiveDetailView(thread: thread)
                        } label: {
                            row(thread, archived: true)
                        }
                    }
                }
            }
        }
        .navigationTitle("Task Conversations")
        .task { load() }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in load() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { load() } }
    }

    @ViewBuilder
    private func row(_ thread: TaskConversationThread, archived: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(thread.taskTitleAtLastUpdate)
            if archived {
                Text("Archived task")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let summary = thread.progressSummary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func load() {
        guard let store else {
            error = "Task conversation storage is unavailable."
            return
        }
        do {
            threads = try store.allThreads()
            tasksByID = try taskService.unambiguousTasksByID()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct TaskConversationArchiveDetailView: View {
    let thread: TaskConversationThread

    var body: some View {
        List(thread.messages.filter { !$0.isRoutineSaveAcknowledgment }) { message in
            VStack(alignment: .leading, spacing: 4) {
                Text(message.role == .user ? "You" : "LifeWizard")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TaskReplyText(message: message)
            }
        }
        .navigationTitle(thread.taskTitleAtLastUpdate)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Text("Archived because its task is no longer available. This history is read-only.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.bar)
        }
    }
}
#endif
