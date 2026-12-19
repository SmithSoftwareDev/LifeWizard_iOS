import SwiftUI

struct OrganizeView: View {
    private enum OrganizationSection: String, CaseIterable, Identifiable { case inbox = "Inbox", now = "Now", later = "Later", review = "Review"; var id: String { rawValue } }
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: TaskListViewModel
    @State private var section: OrganizationSection = .inbox

    init(service: TaskService) { _viewModel = State(initialValue: TaskListViewModel(service: service)) }

    var body: some View {
        NavigationStack {
            List {
                Picker("Organization", selection: $section) {
                    ForEach(OrganizationSection.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if !viewModel.hasAuthoritativeSnapshot {
                    ContentUnavailableView("Task list needs reloading", systemImage: "arrow.clockwise", description: Text("Reload before moving tasks."))
                    Button("Reload tasks") { viewModel.load() }
                        .accessibilityHint("Loads the current task list before organization actions are available")
                } else if section == .review { reviewRows }
                else { organizationRows(TaskOrganization(rawValue: section.rawValue.lowercased())!) }
            }
            .navigationTitle("Organize")
        }
        .task { viewModel.load() }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in viewModel.load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { viewModel.load() }
        }
        .alert("Organization error", isPresented: Binding(get: { viewModel.errorMessage != nil }, set: { if !$0 { viewModel.errorMessage = nil } })) {
            Button("OK", role: .cancel) { viewModel.errorMessage = nil }
        } message: { Text(viewModel.errorMessage ?? "Unknown error") }
    }

    @ViewBuilder private func organizationRows(_ organization: TaskOrganization) -> some View {
        let tasks = viewModel.openTasks.filter { $0.organization == organization }
        if tasks.isEmpty { ContentUnavailableView("No \(organization.displayName) tasks", systemImage: "tray") }
        else { ForEach(tasks) { task in taskRow(task) } }
    }

    @ViewBuilder private var reviewRows: some View {
        let groups = OrganizationReviewPlanner().groups(tasks: viewModel.tasks)
        ForEach(groups, id: \.0.id) { group, tasks in
            if !tasks.isEmpty { Section(group.rawValue) { ForEach(tasks) { task in taskRow(task) } } }
        }
    }

    private func taskRow(_ task: LifeTask) -> some View {
        let context = OrganizationTaskContext(task: task, tasks: viewModel.tasks)
        return NavigationLink {
            OrganizationTaskDetail(task: task, context: context)
        } label: {
            VStack(alignment: .leading) {
                Text(task.title)
                Text("\(task.organization.displayName) · \(task.status.displayName)").font(.caption).foregroundStyle(.secondary)
                if let availability = context.availability {
                    Label(availability, systemImage: context.blockers.isEmpty ? "clock" : "lock.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let parent = context.parent {
                    Label(parent, systemImage: "folder").font(.caption).foregroundStyle(.secondary)
                }
                if context.progress.total > 0 {
                    Text("\(context.progress.completed) of \(context.progress.total) subtasks completed")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel([task.title, task.organization.displayName, task.status.displayName, context.availability, context.parent].compactMap { $0 }.joined(separator: ", "))
        .swipeActions(allowsFullSwipe: false) { ForEach(TaskOrganization.allCases.filter { $0 != task.organization }, id: \.self) { target in
            Button("Move to \(target.displayName)") { viewModel.move(task, to: target) }.tint(.accentColor)
        } }
        .disabled(!viewModel.hasAuthoritativeSnapshot)
    }
}

private struct OrganizationTaskDetail: View {
    let task: LifeTask
    let context: OrganizationTaskContext

    var body: some View {
        List {
            Section("Organization") {
                LabeledContent("Location", value: task.organization.displayName)
                LabeledContent("Status", value: task.status.displayName)
                LabeledContent("Priority", value: task.priority.displayName)
            }
            if let availability = context.availability { Text(availability) }
            if let parent = context.parent { LabeledContent("Project", value: parent) }
            if context.progress.total > 0 {
                LabeledContent("Subtasks", value: "\(context.progress.completed) completed of \(context.progress.total)")
            }
            if let dueDate = task.dueDate {
                LabeledContent("Deadline", value: dueDate.formatted(date: .abbreviated, time: .shortened))
            }
            if let scheduledStart = task.scheduledStart {
                LabeledContent("Scheduled start", value: scheduledStart.formatted(date: .abbreviated, time: .shortened))
            }
        }
        .navigationTitle(task.title)
    }
}
