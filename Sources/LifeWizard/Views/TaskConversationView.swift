#if os(iOS)
import SwiftUI
import UIKit

/// A durable task-specific conversation. Messages here do not enter the
/// task mutation or interpretation pipeline.
struct TaskConversationView: View {
    @AppStorage("LifeWizard.localConversationEnabled") private var localConversationEnabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: TaskConversationSession
    @FocusState private var composerFocused: Bool
    @State private var visibleMessageID: UUID?
    @State private var showsTaskRecord = false
    @State private var taskRecord: String?

    init(task: LifeTask, taskService: TaskService) {
        let store = (try? TaskConversationStore.applicationSupportURL()).map { TaskConversationStore(fileURL: $0) }
        _session = State(initialValue: TaskConversationSession(taskID: task.id, taskService: taskService, store: store))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let status = session.statusText {
                VStack(alignment: .leading, spacing: 8) {
                    Text(status).font(.footnote)
                    if session.recovery != nil, let availability = session.taskAvailabilityText {
                        Text(availability).font(.footnote)
                    }
                    if let recovery = session.recovery, recovery.outcome != .committed {
                        TaskConversationCopyText(content: recovery.receipt.user.content)
                        Button("Copy retained message") { UIPasteboard.general.string = recovery.receipt.user.content }
                    }
                    if session.recovery != nil, !session.draft.isEmpty {
                        // The conflict copy could not be saved. The editor is
                        // locked for recovery, so keep the live draft copyable.
                        TaskConversationCopyText(content: session.draft)
                        Button("Copy unsaved draft") { UIPasteboard.general.string = session.draft }
                    }
                    Button("Reload / Check Again") { session.load() }
                    if session.canRetry, let attemptID = session.recovery?.receipt.attemptID {
                        Button("Retry unsaved message") { session.retryUncommitted(expecting: attemptID) }
                        Button("Keep unsent copy without sending") { session.keepUnsentCopy(expecting: attemptID) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            ForEach(session.conflictDrafts) { retainedDraft in
                VStack(alignment: .leading) {
                    Text("Draft retained for inspection; it was not automatically submitted.").font(.footnote)
                    TaskConversationCopyText(content: retainedDraft.text)
                    Button("Copy draft") { UIPasteboard.general.string = retainedDraft.text }
                }.padding(.horizontal)
            }
            let messages = session.visibleMessages
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(messages) { message in
                        TaskReplyText(message: message)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(message.role == .user ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                            .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
                            .id(message.id)
                    }
                }
                .scrollTargetLayout()
                .padding(12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollPosition(id: $visibleMessageID, anchor: .bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.last?.id) { previous, latest in
                if previous == nil || previous == visibleMessageID { visibleMessageID = latest }
            }
            .overlay {
                if messages.isEmpty, session.hasCurrentTaskState {
                    ContentUnavailableView("No messages yet", systemImage: "bubble.left.and.bubble.right")
                }
            }
            Divider()
            if let issue = session.draftStorageIssue {
                Text(issue).font(.footnote)
                Button("Retry draft save") { session.retryDraftSave() }
                    .disabled(session.recovery != nil || session.isAnswering)
                Button("Copy unsaved text") { UIPasteboard.general.string = session.draft }
            }
            if !session.otherDrafts.isEmpty && session.recovery == nil {
                Menu("Other saved drafts") {
                    ForEach(session.otherDrafts) { saved in
                        Button(String(saved.text.prefix(80))) { session.selectDraft(saved.id) }
                    }
                }
                .disabled(session.isAnswering)
            }
            if session.isAnswering {
                HStack {
                    ProgressView(LocalModelTestController.shared.preparingConversation ? "Preparing local model…" : "Local model is answering")
                    Button("Cancel") { session.cancelReply() }
                }
                .padding(.horizontal)
                .padding(.top, 8)
            }
            HStack(alignment: .bottom, spacing: 4) {
                let generation = session.fieldGeneration
                TextField("Message about this task", text: Binding(get: { session.draft },
                    set: { session.editDraft($0, generation: generation) }), axis: .vertical)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                    .lineLimit(1...4)
                    .focused($composerFocused)
                    .accessibilityIdentifier("task.thread.composer")
                    .accessibilityAction(named: Text("Dismiss keyboard")) { composerFocused = false }
                    .disabled(session.recovery != nil || session.isAnswering || !session.hasCurrentTaskState || session.task?.isOpen != true)
                Button("Send", systemImage: "arrow.up.circle.fill") { send() }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !session.canWrite)

            }
            .padding()
        }
        .navigationTitle(session.task?.title ?? session.thread?.taskTitleAtLastUpdate ?? "Task conversation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if composerFocused {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Dismiss keyboard", systemImage: "keyboard.chevron.compact.down") { composerFocused = false }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if let latest = session.visibleMessages.last?.id, latest != visibleMessageID {
                    Button("Latest message", systemImage: "arrow.down.to.line") { visibleMessageID = latest }
                }
                Button("Current task details", systemImage: "info.circle") {
                    taskRecord = session.readCurrentTaskSummary()
                    showsTaskRecord = true
                }
            }
        }
        .sheet(isPresented: $showsTaskRecord) {
            NavigationStack {
                ScrollView {
                    TaskConversationCopyText(content: taskRecord ?? "This task is unavailable.")
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .navigationTitle("Current task")
                .toolbar { Button("Done") { showsTaskRecord = false } }
            }
        }
        .task { session.load() }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in refreshLedger() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshLedger() }
            else { session.cancelReply() }
        }
        .onDisappear { session.cancelReply() }
        .onChange(of: localConversationEnabled) { _, enabled in
            if !enabled { session.cancelReply() }
        }
        .alert("Task conversation error", isPresented: Binding(get: { session.errorMessage != nil }, set: { if !$0 { session.errorMessage = nil } })) {
            Button("OK", role: .cancel) { session.errorMessage = nil }
        } message: { Text(session.errorMessage ?? "Unknown error") }
    }

    private func refreshLedger() {
        session.load()
        if showsTaskRecord { taskRecord = session.readCurrentTaskSummary() }
    }

    private func send() {
        if localConversationEnabled {
            session.askLocalModel(LocalModelTestController.shared)
        } else {
            session.sendDraft()
        }
    }


}

struct TaskReplyText: View {
    let message: TaskConversationMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let generated = message.originallyGeneratedAt {
                Text("Earlier model reply · generated \(generated.formatted())").font(.caption)
            } else if message.origin == .retained {
                Text("Historical reply · Ask again for current facts").font(.caption)
            }
            TaskConversationCopyText(content: message.content,
                                     rendersMarkdown: message.role == .assistant && message.origin == .localModel)
        }
    }
}

struct TaskConversationCopyText: View {
    let content: String
    var rendersMarkdown = false

    var body: some View {
        Text(rendersMarkdown ? inertConversationMarkdown(content) : AttributedString(content))
            .textSelection(.enabled)
            .contextMenu { Button("Copy", systemImage: "doc.on.doc") { copy() } }
            .accessibilityAction(named: Text("Copy")) { copy() }
    }

    private func copy() { UIPasteboard.general.string = content }
}
#endif
