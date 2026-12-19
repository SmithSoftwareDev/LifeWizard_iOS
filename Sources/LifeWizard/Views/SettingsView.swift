import SwiftUI

/// Keeps task-management utilities available without competing with the
/// everyday conversation and next-action loop for primary navigation space.
struct SettingsView: View {
    private enum Overview: Hashable { case inventory, quickAction }

    @State private var overview: Overview?
    @Environment(\.dismiss) private var dismiss
    let conversationModel: ConversationViewModel
    let taskService: TaskService
    let reminderService: ReminderService
    let openConversation: () -> Void
    let conversationRepository: any ConversationRepository

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { overview = .inventory } label: {
                        Label("Task status", systemImage: "list.bullet.clipboard")
                    }
                    Button { overview = .quickAction } label: {
                        Label("Quick action", systemImage: "bolt")
                    }
                }
                Section("Daily Scripture") {
                    NavigationLink {
                        DailyScriptureView()
                    } label: {
                        Label("Today’s KJV Scripture", systemImage: "book.closed")
                    }
                    NavigationLink {
                        ScriptureLibraryView()
                    } label: {
                        Label("Browse KJV Bible", systemImage: "books.vertical")
                    }
                }
                Section("Tasks") {
                    NavigationLink("Pending Requests") {
                        PendingProposalsView(review: conversationModel.makePendingProposalReview(), conversationModel: conversationModel)
                    }
                    #if os(iOS)
                    NavigationLink {
                        TaskConversationArchiveView(taskService: taskService)
                    } label: {
                        Label("Task Conversations", systemImage: "bubble.left.and.bubble.right")
                    }
                    NavigationLink {
                        ConversationArchiveView(repository: conversationRepository)
                    } label: {
                        Label("Conversation History", systemImage: "archivebox")
                    }
                    #endif
                    NavigationLink {
                        TaskListView(service: taskService, reminderService: reminderService)
                    } label: {
                        Label("All Tasks", systemImage: "checklist")
                    }
                    NavigationLink {
                        InboxReviewView(viewModel: conversationModel, taskService: taskService, openConversation: openConversation)
                    } label: {
                        Label("Inbox Review", systemImage: "tray")
                    }
                    NavigationLink {
                        OrganizeView(service: taskService)
                    } label: {
                        Label("Organize", systemImage: "square.grid.2x2")
                    }
                }

                Section("Preferences") {
                    NavigationLink {
                        ReminderSettingsView(reminderService: reminderService)
                    } label: {
                        Label("Reminders", systemImage: "bell")
                    }
                    NavigationLink {
                        ModelsView()
                    } label: {
                        Label("Models", systemImage: "cpu")
                    }
                }
                Section("Submission and privacy") {
                    NavigationLink {
                        SubmissionDetailsView(viewModel: conversationModel)
                    } label: {
                        Label("Submission Details", systemImage: "doc.text.magnifyingglass")
                    }
                    Label("LifeWizard sync is off. Device backups are managed in system settings.", systemImage: "lock")
                }
            }
            .navigationTitle("Settings")
            .navigationDestination(item: $overview) { selection in
                TaskOverviewView(inventory: selection == .inventory, conversationModel: conversationModel)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct TaskOverviewView: View {
    let inventory: Bool
    let conversationModel: ConversationViewModel
    @State private var taskInventory: TaskInventory?
    @State private var action: String?
    @State private var unavailable = false

    var body: some View {
        List {
            if unavailable {
                Text("Task information could not be read. Try again.")
            } else if let taskInventory {
                Section {
                    ForEach(taskInventory.rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.title).font(.headline)
                            Text(row.details.joined(separator: " · "))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(taskInventory.summary)
                }
            } else if let action {
                Text(action).textSelection(.enabled)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(inventory ? "Task Status" : "Quick Action")
        .task { load() }
        .refreshable { load() }
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { load() }
        }
    }

    private func load() {
        do {
            if inventory { taskInventory = try conversationModel.taskInventory() }
            else { action = try conversationModel.quickAction() }
            unavailable = false
        } catch {
            unavailable = true
        }
    }
}
