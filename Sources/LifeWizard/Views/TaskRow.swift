import SwiftUI

struct TaskRow: View {
    let task: LifeTask
    let onToggleCompletion: () -> Void
    /// Kept separate from the completion control. A parent tap gesture causes
    /// the editor and completion actions to compete for the same touch.
    var onSelect: (() -> Void)? = nil
    var projectProgress: ProjectProgress? = nil
    var isBlocked: Bool = false
    var projectDescendants: [(task: LifeTask, depth: Int)] = []

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onToggleCompletion) {
                Image(systemName: task.status == .completed ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(task.status == .completed ? .green : .secondary)
                    .imageScale(.large)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(task.status == .completed ? "Reopen task" : "Complete task")

            taskSummary
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var taskSummary: some View {
        let content = VStack(alignment: .leading, spacing: 5) {
                Text(task.title)
                    .strikethrough(task.status == .completed)
                    .foregroundStyle(task.status == .completed ? .secondary : .primary)
                if let taskDescription = task.taskDescription {
                    Text(taskDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 8) {
                    if task.priority == .urgent {
                        Label("Urgent", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    } else if task.priority == .high {
                        Label("High", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }

                    if let dueDate = task.dueDate {
                        Label {
                            Text(dueDate, format: .dateTime.month().day().hour().minute())
                        } icon: {
                            Image(systemName: "calendar")
                        }
                    } else {
                        Label("Unscheduled", systemImage: "calendar.badge.exclamationmark")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let projectProgress, projectProgress.total > 0 {
                    Label("\(projectProgress.completed) of \(projectProgress.total) subtasks completed", systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if task.parentTaskID != nil {
                    Label("Part of a project", systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if isBlocked {
                    Label("Blocked by a prerequisite", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if !projectDescendants.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(projectDescendants.prefix(5), id: \.task.id) { item in
                            Text("\(String(repeating: "  ", count: item.depth - 1))• \(item.task.title)")
                        }
                        if projectDescendants.count > 5 {
                            Text("…and \(projectDescendants.count - 5) more subtasks")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Project subtasks: \(projectDescendants.map { $0.task.title }.joined(separator: ", "))")
                }
        }

        if let onSelect {
            Button(action: onSelect) { content }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityLabel("Open \(task.title)")
        } else {
            content
        }
    }
}
