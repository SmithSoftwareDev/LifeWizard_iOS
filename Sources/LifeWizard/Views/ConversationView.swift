import Observation
import SwiftUI
import Combine
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Display formatting only. Remove link attributes before SwiftUI receives the text.
func inertConversationMarkdown(_ text: String) -> AttributedString {
    guard let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return AttributedString(text) }
    var result = AttributedString()
    for run in parsed.runs {
        var fragment = AttributedString(String(parsed.characters[run.range]))
        fragment.inlinePresentationIntent = run.inlinePresentationIntent
        result += fragment
    }
    return result
}

private enum HistoryBottomAnchor: Hashable { case bottom }

private struct HistoryBottom: Equatable {
    let id: UUID
    let y: CGFloat
    let attachment: UInt64
    let requestToken: UInt64?
    let history: [ConversationScrollKey]
}

private struct HistoryBottomPreference: PreferenceKey {
    static var defaultValue: HistoryBottom? { nil }
    static func reduce(value: inout HistoryBottom?, nextValue: () -> HistoryBottom?) {
        value = nextValue() ?? value
    }
}

struct ConversationView: View {
    @AppStorage("LifeWizard.localConversationEnabled") private var localConversationEnabled = false
    @AppStorage("LifeWizard.onDeviceInterpretationEnabled") private var aiEnabled = false
    @Bindable var viewModel: ConversationViewModel
    private let taskService: TaskService
    private let conversationRepository: any ConversationRepository
    private let reminderService: ReminderService?
    private let recommendationLoop: OneActionLoop?
    private let showPriorities: () -> Void
    private let showTasks: () -> Void
    private let showSettings: () -> Void
    @FocusState private var composerFocused: Bool
    @State private var scrollState = ConversationScrollState()
    @State private var historyHeight: CGFloat = 0
    @State private var observedHistory: [ConversationScrollKey] = []
    @State private var latestActivity: UInt64 = 0
    @State private var latestCompact = false
    @State private var showsRecoveryDetails = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        viewModel: ConversationViewModel,
        taskService: TaskService,
        conversationRepository: any ConversationRepository,
        reminderService: ReminderService? = nil,
        recommendationLoop: OneActionLoop? = nil,
        showPriorities: @escaping () -> Void = {},
        showTasks: @escaping () -> Void = {},
        showSettings: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.taskService = taskService
        self.conversationRepository = conversationRepository
        self.reminderService = reminderService
        self.recommendationLoop = recommendationLoop
        self.showPriorities = showPriorities
        self.showTasks = showTasks
        self.showSettings = showSettings
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if viewModel.messages.isEmpty {
                    ContentUnavailableView(
                        "Tell LifeWizard what’s on your mind",
                        systemImage: "message",
                        description: Text("Try “Buy milk” or “What can I do now?” Routine changes save when you send. I’ll ask if a task is ambiguous or a change needs confirmation.")
                    )
                } else {
                    messageHistory
                }
                if let clarification = viewModel.activeClarification {
                    clarificationChoices(clarification)
                }
                Divider()
                composer
            }
            #if os(iOS)
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 30, coordinateSpace: .local).onEnded { drag in
                    guard !composerFocused, !viewModel.isInferring,
                          drag.startLocation.x >= 28, drag.translation.width >= 85,
                          drag.translation.width > 2 * abs(drag.translation.height) else { return }
                    showSettings()
                },
                including: composerFocused || viewModel.isInferring ? .none : .all
            )
            #endif
            .navigationTitle("Conversation")
            .toolbar {
                #if os(iOS)
                if composerFocused {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Dismiss keyboard", systemImage: "keyboard.chevron.compact.down") { composerFocused = false }
                    }
                }
                #endif
                ToolbarItemGroup(placement: .primaryAction) {
                    #if os(iOS)
                    Button("Today’s Priorities", systemImage: "checklist") { showPriorities() }
                        .accessibilityLabel("Today’s priorities")
                    #endif
                    Button("All Tasks", systemImage: "list.bullet") { showTasks() }
                    Button("More", systemImage: "ellipsis") { showSettings() }
                }
            }
        }
        .sheet(isPresented: $showsRecoveryDetails) {
            NavigationStack {
                SubmissionDetailsView(viewModel: viewModel)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showsRecoveryDetails = false }
                    }
                }
            }
        }
        .onChange(of: viewModel.messages.isEmpty) { _, empty in
            if empty {
                scrollState.reset()
            }
        }
        .onDisappear {
            composerFocused = false
            viewModel.cancelInference()
        }
        .onChange(of: localConversationEnabled) { _, enabled in
            if !enabled { viewModel.cancelInference() }
        }
        .onChange(of: aiEnabled) { _, enabled in
            if !enabled { viewModel.cancelInference() }
        }
        #if os(iOS)
        .sheet(item: $viewModel.requestedTaskThread) { task in
            NavigationStack { TaskConversationView(task: task, taskService: taskService) }
        }
        #endif
    }

    private var messageHistory: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                ScrollViewReader { proxy in
                    let history = viewModel.messages.map(ConversationScrollKey.init)
                    let request = historyHeight.isFinite && historyHeight > 0 ? scrollState.pending : nil
                    ScrollView {
                        let messages = viewModel.messages
                        if validHistoryTarget == nil {
                            Text("Conversation history contains ambiguous message identities.")
                                .padding()
                        } else {
                            VStack(spacing: 0) {
                                LazyVStack(spacing: 12) {
                                    ForEach(messages) { message in
                                        messageBubble(message)
                                            .id(message.id)
                                    }
                                }
                                .padding()
                                Color.clear.frame(height: 1)
                                    .id(HistoryBottomAnchor.bottom)
                                    .background {
                                        GeometryReader { geometry in
                                            Color.clear.preference(
                                                key: HistoryBottomPreference.self,
                                                value: validHistoryTarget.map {
                                                    HistoryBottom(id: $0,
                                                        y: geometry.frame(in: .named("conversationHistory")).maxY,
                                                        attachment: scrollState.attachment,
                                                        requestToken: scrollState.dispatched ? scrollState.pending?.token : nil,
                                                        history: history)
                                                })
                                        }
                                    }
                            }
                        }
                    }
                    .coordinateSpace(name: "conversationHistory")
                    .scrollDismissesKeyboard(.interactively)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { drag in
                                guard !scrollState.interacting,
                                      abs(drag.translation.height) >= abs(drag.translation.width) else { return }
                                scrollState.beginInteraction()
                                latestActivity &+= 1
                            }
                            .onEnded { _ in
                                guard scrollState.interacting else { return }
                                scrollState.endInteraction()
                                latestActivity &+= 1
                            }
                    )
                    .onPreferenceChange(HistoryBottomPreference.self) { bottom in
                        guard let bottom, bottom.id == validHistoryTarget,
                              bottom.attachment == scrollState.attachment,
                              bottom.history == viewModel.messages.map(ConversationScrollKey.init) else { return }
                        updateHistory(bottom.history)
                        let height = viewport.size.height
                        guard height.isFinite, height > 0, bottom.y.isFinite else { return }
                        scrollState.observe(distance: Double(bottom.y - height),
                                            attachment: bottom.attachment, target: bottom.id,
                                            requestToken: bottom.requestToken,
                                            currentHistory: bottom.history)
                    }
                    .onAppear {
                        _ = scrollState.attach()
                        observedHistory = viewModel.messages.map(ConversationScrollKey.init)
                        historyHeight = viewport.size.height
                        if let intent = scrollState.intent { requestLatest(intent: intent) }
                    }
                    .onDisappear {
                        scrollState.detach()
                        historyHeight = 0
                    }
                    .onChange(of: viewport.size.height) { _, height in
                        let oldHeight = historyHeight
                        historyHeight = height
                        guard height.isFinite, height > 0 else { return }
                        if oldHeight.isFinite, oldHeight > 0, abs(oldHeight - height) > 0.5,
                                  scrollState.pending == nil, scrollState.positioned,
                                  scrollState.followsLatest, !scrollState.interacting {
                            requestLatest(intent: .following)
                        }
                    }
                    .onChange(of: history) { _, current in updateHistory(current) }
                    .task(id: request) {
                        guard let request else { return }
                        await dispatch(request, with: proxy)
                    }
                }
            }
            if validHistoryTarget != nil && scrollState.pending == nil && !scrollState.followsLatest {
                HStack {
                    Spacer()
                    Button {
                        requestLatest(intent: .latest)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down")
                            if !latestCompact { Text("Latest") }
                        }
                        .opacity(latestCompact ? 0.7 : 1)
                        .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Jump to latest message")
                }
                .padding(.horizontal, 12)
                .background(.bar)
                .task(id: latestActivity) {
                    latestCompact = false
                    do { try await Task.sleep(for: .seconds(4)) }
                    catch { return }
                    guard !Task.isCancelled, !scrollState.interacting else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { latestCompact = true }
                }
            }
        }
    }

    private var validHistoryTarget: UUID? {
        ConversationScrollState.validTarget(viewModel.messages.map(ConversationScrollKey.init))
    }

    private func updateHistory(_ current: [ConversationScrollKey]) {
        guard current != observedHistory else { return }
        let previous = observedHistory
        observedHistory = current
        if let intent = scrollState.messagesChanged(previous: previous, current: current) {
            requestLatest(intent: intent)
        }
    }

    private func requestLatest(intent: ConversationScrollState.Intent) {
        let history = viewModel.messages.map(ConversationScrollKey.init)
        guard let target = ConversationScrollState.validTarget(history) else { return }
        _ = scrollState.request(target, intent: intent, history: history)
    }

    @MainActor
    private func dispatch(_ request: ConversationScrollState.Request, with proxy: ScrollViewProxy) async {
        // Give the scroll view a layout pass and retry only while this exact
        // request still owns the current attachment, target and ordered history.
        do {
            try await Task.sleep(for: .milliseconds(16))
            for _ in 0..<3 {
                guard !Task.isCancelled,
                      scrollState.permits(request, currentTarget: validHistoryTarget,
                                          usableLayout: historyHeight.isFinite && historyHeight > 0,
                                          currentHistory: viewModel.messages.map(ConversationScrollKey.init)) else { return }
                scrollState.didDispatch(request)
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { proxy.scrollTo(HistoryBottomAnchor.bottom, anchor: .bottom) }
                try await Task.sleep(for: .milliseconds(180))
            }
            guard !Task.isCancelled else { return }
            scrollState.expire(request)
        } catch { }
    }

    private var composerInput: Binding<String> {
        let generation = viewModel.inputFieldGeneration
        return Binding(
            get: { viewModel.input },
            set: { viewModel.editInput($0, from: generation) }
        )
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let issue = viewModel.draftStorageIssue {
                Text(issue).font(.caption)
                if viewModel.hasInconsistentDraftSidecar {
                    Text(viewModel.input).textSelection(.enabled)
                    Button("Copy saved draft") { copyMessage(viewModel.input) }
                }
            }
            if viewModel.isInferring {
                #if os(iOS)
                ProgressView(LocalModelTestController.shared.preparingConversation ? "Preparing local model…" : "Processing request").font(.caption)
                #else
                ProgressView("Processing request").font(.caption)
                #endif
            } else if viewModel.recovery.showsRecoveryWarning, let status = viewModel.recovery.statusText {
                Text(status).font(.caption)
                HStack {
                    Button("Recovery options") { showsRecoveryDetails = true }
                    if let receipt = viewModel.retryableReceipt {
                        Button("Retry unsent request") {
                            viewModel.retryUnsentRequest(receipt, aiEnabled: aiEnabled, allowLocalConversation: localConversationEnabled)
                        }
                        .accessibilityHint("Retries the retained request and keeps any newer draft.")
                        .disabled(receipt.interpretationMode == .localConversation && !localConversationEnabled)
                        if receipt.interpretationMode == .localConversation {
                            Button("Keep as note without executing") { viewModel.keepUnsentAsNote(receipt) }
                        }
                    }
                }
            }
            if viewModel.navigationNeedsReload || viewModel.isInferring {
                HStack {
                    if viewModel.navigationNeedsReload {
                        Button("Reload conversation") { viewModel.checkRecovery() }
                            .accessibilityHint("Reads saved history without resubmitting a request.")
                    }
                    if viewModel.isInferring {
                        Button("Cancel") { viewModel.cancelInference() }
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel("Cancel on-device interpretation")
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 4) {
                TextField("Message LifeWizard", text: composerInput, axis: .vertical)
                    .disabled(viewModel.hasInconsistentDraftSidecar || viewModel.isInferring || (viewModel.recovery.blocksOtherWrites && viewModel.recovery.evidence != .definitelyUncommitted))
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(.secondary.opacity(0.35))
                            .allowsHitTesting(false)
                    }
                    .focused($composerFocused)
                    .accessibilityLabel("Task request")
                    .accessibilityAction(named: Text("Dismiss keyboard")) { composerFocused = false }
                Button {
                    viewModel.sendWithOptionalInference(aiEnabled: aiEnabled, useLocalConversation: localConversationEnabled)
                } label: {
                    Label("Send", systemImage: "arrow.up.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.title2)
                }
                .disabled(viewModel.hasInconsistentDraftSidecar || viewModel.navigationNeedsReload || viewModel.isInferring || viewModel.recovery.blocksOtherWrites || viewModel.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send request")
                .frame(minWidth: 44, minHeight: 44)

            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }

    private func clarificationChoices(_ clarification: ConversationClarification) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Choose a task")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(clarification.candidates.enumerated()), id: \.element.id) { index, candidate in
                Button("\(index + 1). \(candidate.presentationText)") {
                    viewModel.selectClarification(clarification.id, candidateID: candidate.id)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Choose option \(index + 1), \(candidate.presentationText)")
                .accessibilityHint("Uses this exact task for your request. Routine changes save immediately.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func messageBubble(_ message: ConversationMessage) -> some View {
        HStack {
            if message.role == .assistant {
                messageContent(message)
                Spacer(minLength: 48)
            } else {
                Spacer(minLength: 48)
                messageContent(message)
            }
        }
    }

    @ViewBuilder
    private func messageContent(_ message: ConversationMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message.rendersMarkdown ? inertConversationMarkdown(message.content) : AttributedString(message.content))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { copyMessage(message.content) }
                }
                .accessibilityAction(named: Text("Copy message")) { copyMessage(message.content) }
            if let proposal = message.proposal, proposal.status != .approved {
                proposalPreview(proposal)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(message.role == .user ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
    }

    private func copyMessage(_ content: String) {
        #if os(iOS)
        UIPasteboard.general.string = content
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(content, forType: .string)
        #endif
    }

    @ViewBuilder
    private func proposalPreview(_ proposal: ConversationProposal) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(proposal.status.displayName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(proposal.status == .pending ? .orange : .secondary)
            ForEach(Array(proposal.operations.enumerated()), id: \.offset) { _, operation in
                Label(proposal.preview(for: operation), systemImage: operation.requiresDeletionConfirmation ? "trash" : "checklist")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
            }
            if proposal.status == .pending {
                HStack {
                    Button(proposal.requiresDeletionConfirmation ? "Delete task" : "Approve") {
                        viewModel.approve(proposal.id)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(proposal.requiresDeletionConfirmation ? .red : .accentColor)
                    .accessibilityLabel(proposal.requiresDeletionConfirmation ? "Confirm deletion" : "Approve task changes")
                    Button("Cancel", role: .cancel) {
                        viewModel.cancel(proposal.id)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(10)
        .background(.background.opacity(0.7))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// A compact, authoritative D1 presentation for the primary conversational
/// surface. It deliberately owns only local Skip state; all task mutations go
/// through OneActionLoop and TaskService.
private struct ConversationNextActionCard: View {
    @Environment(\.scenePhase) private var scenePhase
    private let taskService: TaskService
    private let conversationRepository: any ConversationRepository
    private let reminderService: ReminderService?
    @State private var actionLoop: OneActionLoop
    private var snapshot: OneActionLoopSnapshot? { actionLoop.snapshot }
    private var errorMessage: String? { actionLoop.readError }
    @State private var details: OneActionDetails?
    @State private var taskToEdit: LifeTask?
    @State private var pendingEditID: UUID?
    @State private var isPerformingAction = false
    @State private var refreshGeneration = UUID()

    init(
        taskService: TaskService,
        conversationRepository: any ConversationRepository,
        recommendationLoop: OneActionLoop? = nil,
        reminderService: ReminderService? = nil
    ) {
        self.taskService = taskService
        self.conversationRepository = conversationRepository
        self.reminderService = reminderService
        _actionLoop = State(initialValue: recommendationLoop ?? OneActionLoop(
            taskService: taskService,
            conversationRepository: conversationRepository
        ))
    }

    var body: some View {
        GroupBox("Next action") {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: refreshGeneration) {
            await loadAndWaitForNextBoundary()
        }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardTasksDidChange)) { _ in requestRefresh() }
        .onReceive(NotificationCenter.default.publisher(for: .lifeWizardSessionDidChange)) { _ in requestRefresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in requestRefresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in requestRefresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { requestRefresh() }
        }
        .sheet(item: $details, onDismiss: openRequestedEditor) { detail in
            OneActionDetailsView(details: detail, onEdit: reminderService == nil ? nil : {
                pendingEditID = detail.task.id
                details = nil
            })
        }
        .sheet(item: $taskToEdit) { task in
            if let reminderService {
                TaskEditorView(task: task, reminderService: reminderService) { draft, confirmLegacyAdvancement in
                    try taskService.update(task, from: draft, confirmLegacyAdvancement: confirmLegacyAdvancement)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let errorMessage {
            VStack(alignment: .leading, spacing: 8) {
                Text("Refresh needed")
                    .font(.subheadline.weight(.semibold))
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Reload") { requestRefresh() }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Loads the current task and context without repeating a task action.")
            }
        } else if let snapshot {
            switch snapshot.recommendation {
            case let .task(task, explanation):
                VStack(alignment: .leading, spacing: 8) {
                    Text(task.title).font(.headline)
                    Text(explanation).font(.footnote).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack { actionButtons(for: task) }
                        VStack(alignment: .leading) { actionButtons(for: task) }
                    }
                }
            case .paused:
                Text("Recommendations are paused.").foregroundStyle(.secondary)
            case .skippedExhausted:
                VStack(alignment: .leading, spacing: 8) {
                    Text("Every currently eligible task has been skipped for this conversation.")
                        .foregroundStyle(.secondary)
                    Button("Reset skipped tasks") { resetSkipped() }
                        .buttonStyle(.bordered)
                        .disabled(isPerformingAction)
                }
            case let .noAction(message):
                Text(message).foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                ProgressView()
                Text("Finding an appropriate task…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func actionButtons(for task: LifeTask) -> some View {
        Button("Complete") { complete(task) }
            .buttonStyle(.borderedProminent)
            .disabled(isPerformingAction)
        Button("Skip") { skip(task) }
            .buttonStyle(.bordered)
            .disabled(isPerformingAction)
        Button("Details") { showDetails(task) }
            .buttonStyle(.bordered)
            .disabled(isPerformingAction)
    }

    private func requestRefresh() {
        refreshGeneration = UUID()
    }

    private func loadAndWaitForNextBoundary() async {
        let activeGeneration = refreshGeneration
        guard reload(at: Date()) else { return }
        guard let snapshot,
              let boundary = TodayRefreshPlanner().nextRefresh(after: Date(), tasks: snapshot.tasks) else { return }
        let delay = boundary.timeIntervalSinceNow
        guard delay > 0 else { return }
        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        guard !Task.isCancelled, refreshGeneration == activeGeneration else { return }
        requestRefresh()
    }

    @discardableResult
    private func reload(at date: Date) -> Bool {
        guard !isPerformingAction else { return false }
        do {
            _ = try actionLoop.reload(at: date)
            return true
        } catch {
            details = nil
            actionLoop.invalidatePresentation(error.localizedDescription)
            return false
        }
    }

    private func complete(_ task: LifeTask) {
        guard !isPerformingAction else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            switch try actionLoop.complete(displayed: task) {
            case .reloaded:
                break
            case let .needsReload(message):
                details = nil
                actionLoop.invalidatePresentation("The task was completed. \(message)")
            }
        } catch {
            details = nil
            actionLoop.invalidatePresentation(error.localizedDescription)
        }
    }

    private func skip(_ task: LifeTask) {
        guard !isPerformingAction else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            _ = try actionLoop.skip(displayed: task)
        } catch {
            details = nil
            actionLoop.invalidatePresentation(error.localizedDescription)
        }
    }

    private func resetSkipped() {
        guard !isPerformingAction else { return }
        isPerformingAction = true
        defer { isPerformingAction = false }
        do {
            _ = try actionLoop.resetSkipped()
        } catch {
            details = nil
            actionLoop.invalidatePresentation(error.localizedDescription)
        }
    }

    private func showDetails(_ task: LifeTask) {
        guard !isPerformingAction else { return }
        do {
            details = try actionLoop.details(for: task)
        } catch {
            details = nil
            actionLoop.invalidatePresentation(error.localizedDescription)
        }
    }

    private func openRequestedEditor() {
        guard let id = pendingEditID else { return }
        pendingEditID = nil
        do {
            // Wait for the Details dismissal to finish, then read the same
            // stable ID again. The editor uses this version as its write guard.
            guard let task = try taskService.allTasks().first(where: { $0.id == id }) else {
                throw OneActionLoopError.taskMissing
            }
            taskToEdit = task
        } catch {
            actionLoop.invalidatePresentation(error.localizedDescription)
        }
    }
}


struct SubmissionDetailsView: View {
    @Bindable var viewModel: ConversationViewModel

    var body: some View {
        ScrollView { details.padding() }
            .navigationTitle("Submission Details")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let status = viewModel.recovery.statusText { Text(status) }
            Text(viewModel.recovery.supportSummary).font(.caption).textSelection(.enabled)
            Button("Check Again") {
                viewModel.checkRecovery()
                announceRecoveryFeedback(viewModel.recoveryCheckFeedback)
            }
            if !viewModel.input.isEmpty {
                Button("Copy draft") {
                    viewModel.copyRecoveryText(using: writeRecoveryClipboard)
                    announceRecoveryFeedback(viewModel.recoveryCopyFeedback)
                }
            }
            if !viewModel.recovery.recoverableText.isEmpty {
                Button("Copy retained request") {
                    viewModel.copyRetainedRecoveryText(using: writeRecoveryClipboard)
                    announceRecoveryFeedback(viewModel.recoveryCopyFeedback)
                }
            }
            Button("Copy recovery details") {
                viewModel.copyRecoveryDetails(using: writeRecoveryClipboard)
                announceRecoveryFeedback(viewModel.recoveryCopyFeedback)
            }
            recoveryFeedback
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var recoveryFeedback: some View {
        if let feedback = viewModel.recoveryCheckFeedback { Text(feedback).font(.caption) }
        if let feedback = viewModel.recoveryCopyFeedback { Text(feedback).font(.caption) }
    }

    private func writeRecoveryClipboard(_ text: String) -> Bool {
        #if os(iOS)
        UIPasteboard.general.string = text
        return UIPasteboard.general.string == text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
        #else
        return false
        #endif
    }

    private func announceRecoveryFeedback(_ text: String?) {
        #if os(iOS)
        if let text { UIAccessibility.post(notification: .announcement, argument: text) }
        #endif
    }

}
