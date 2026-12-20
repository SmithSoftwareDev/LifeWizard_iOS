import Foundation
import Observation

/// Created only when the user opens pending requests. Uses the existing
/// durable proposal executor and never authorizes work during loading.
@MainActor
@Observable
final class PendingProposalReview {
    private let service: ConversationService
    private let permitsWrite: () -> Bool
    private(set) var messages: [ConversationMessage] = []
    private(set) var isLoaded = false
    var errorMessage: String?

    init(service: ConversationService, permitsWrite: @escaping () -> Bool = { true }) {
        self.service = service
        self.permitsWrite = permitsWrite
    }

    func load() {
        do {
            messages = try service.pendingProposalMessages()
            isLoaded = true
            errorMessage = nil
        } catch {
            isLoaded = false
            errorMessage = error.localizedDescription
        }
    }

    func approve(_ id: UUID) {
        perform { _ = try service.approve(proposalID: id) }
    }

    func cancel(_ id: UUID) {
        perform { _ = try service.cancel(proposalID: id) }
    }

    private func perform(_ action: () throws -> Void) {
        guard isLoaded else { return }
        guard permitsWrite() else {
            errorMessage = "Check the outstanding conversation request before approving or cancelling another request."
            return
        }
        var actionError: String?
        do { try action() } catch { actionError = error.localizedDescription }
        load()
        if let actionError { errorMessage = actionError }
    }
}

/// The real priorities sheets use this transition: capture UUID, dismiss
/// details, then read current task state in the dismissal completion.
@MainActor
@Observable
final class TaskDetailsEditorCoordinator {
    private let taskService: TaskService
    var details: OneActionDetails?
    var taskToEdit: LifeTask?
    private(set) var pendingEditID: UUID?
    var errorMessage: String?

    init(taskService: TaskService) { self.taskService = taskService }

    func showDetails(for task: LifeTask, using loop: OneActionLoop) {
        guard details == nil, taskToEdit == nil, pendingEditID == nil else { return }
        do {
            details = try loop.details(for: task)
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    func requestEdit(for id: UUID) {
        guard details?.task.id == id, pendingEditID == nil, taskToEdit == nil else { return }
        pendingEditID = id
        details = nil
    }

    func detailsDidDismiss() {
        guard let id = pendingEditID else { return }
        pendingEditID = nil
        do {
            guard let task = try taskService.allTasks().first(where: { $0.id == id }) else {
                throw OneActionLoopError.taskMissing
            }
            taskToEdit = task
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    func save(_ draft: TaskDraft, confirmLegacyAdvancement: Bool = false) throws -> LifeTask {
        guard let task = taskToEdit else { throw OneActionLoopError.taskMissing }
        do {
            return try taskService.update(task, from: draft, confirmLegacyAdvancement: confirmLegacyAdvancement)
        } catch {
            errorMessage = error.localizedDescription
            throw error
        }
    }
}

/// Recovery always inspects receipts; loading never submits a message.
@MainActor
@Observable
final class TaskConversationSession {
    let taskID: UUID
    private let taskService: TaskService
    private let store: TaskConversationStore?
    private(set) var task: LifeTask?
    private(set) var thread: TaskConversationThread?
    private(set) var hasCurrentTaskState = false
    private(set) var recovery: TaskConversationRecovery?
    private(set) var conflictDrafts: [TaskConversationStore.ConflictDraft] = []
    var additionalRetainedDraft: String? { conflictDrafts.last?.text }
    private var fieldText = ""
    var draft: String {
        get { fieldText }
        set {
            guard !newValue.utf8.elementsEqual(fieldText.utf8) else { return }
            fieldText = newValue
            draftRevision = UUID()
            persistEdit()
        }
    }
    private var draftRevision = UUID()
    private var savedRevision: UUID?
    private var openedDrafts = false
    private(set) var fieldGeneration = UUID()
    private(set) var otherDrafts: [TaskConversationStore.ConflictDraft] = []
    private(set) var draftStorageIssue: String?

    #if os(iOS) && targetEnvironment(simulator)
    // Temporary synthetic test only. Empty flags, never editor data or IDs.
    private func signal(_ flag: StaticString) {
        guard ProcessInfo.processInfo.arguments.contains("-LWThreadObservation") else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LW-thread-" + flag.description)
        if !FileManager.default.fileExists(atPath: file.path) {
            _ = FileManager.default.createFile(atPath: file.path, contents: nil)
        }
    }
    #endif

    func editDraft(_ text: String, generation: UUID) {
        #if os(iOS) && targetEnvironment(simulator)
        signal("edit")
        if generation != fieldGeneration { signal("stale") }
        if !hasCurrentTaskState || task?.isOpen != true || recovery != nil || isAnswering { signal("blocked") }
        if text == "When did I finish it?" { signal("incomingExact") }
        #endif
        guard generation == fieldGeneration, hasCurrentTaskState, task?.isOpen == true, recovery == nil, !isAnswering else { return }
        draft = text
        #if os(iOS) && targetEnvironment(simulator)
        signal("accepted")
        if draftStorageIssue != nil { signal("writeIssue") }
        if draft == "When did I finish it?" { signal("acceptedExact") }
        #endif
    }

    func retryDraftSave() {
        guard recovery == nil, !isAnswering, draftStorageIssue != nil else { return }
        persistEdit()
    }

    private func persistEdit() {
        do {
            guard let store else { throw UnsubmittedDraftError.storage }
            let next: TaskConversationStore.ConflictDraft? = draft.isEmpty ? nil : .init(id: draftRevision, text: draft)
            let all = try store.replaceDraft(for: taskID, previous: savedRevision, with: next)
            savedRevision = next?.id
            openedDrafts = true
            otherDrafts = all.filter { $0.id != savedRevision }
            draftStorageIssue = nil
        } catch { draftStorageIssue = UnsubmittedDraftError.storage.localizedDescription }
    }

    private func displayDraft(_ saved: TaskConversationStore.ConflictDraft?) {
        #if os(iOS) && targetEnvironment(simulator)
        signal("generation")
        #endif
        fieldGeneration = UUID()
        fieldText = saved?.text ?? ""
        draftRevision = saved?.id ?? UUID()
        savedRevision = saved?.id
    }

    func selectDraft(_ id: UUID) {
        guard recovery == nil, !isAnswering, draftStorageIssue == nil, let store else { return }
        do {
            let all = try store.ordinaryDrafts(for: taskID)
            guard let selected = all.first(where: { $0.id == id }) else { throw UnsubmittedDraftError.conflict }
            displayDraft(selected)
            otherDrafts = all.filter { $0.id != id }
        } catch { errorMessage = error.localizedDescription }
    }

    private func reloadDrafts(from store: TaskConversationStore) throws {
        var all = try store.ordinaryDrafts(for: taskID)
        // A stop between retaining a conflict copy and retiring its ordinary
        // generation must never turn inspection-only text back into Send.
        for copy in conflictDrafts {
            if let saved = all.first(where: { $0.id == copy.id }) {
                guard saved.text.utf8.elementsEqual(copy.text.utf8) else { throw TaskConversationStoreError.invalidStoredData }
                all = try store.replaceDraft(for: taskID, previous: copy.id, with: nil)
            }
        }
        guard draftStorageIssue == nil else { return }
        if !openedDrafts && recovery == nil {
            displayDraft(all.last)
            openedDrafts = true
        } else if let savedRevision, !all.contains(where: { $0.id == savedRevision }) {
            displayDraft(nil)
        }
        otherDrafts = all.filter { $0.id != savedRevision && $0.id != recovery?.receipt.sourceDraftID }
    }

    private var replyID: UUID?
    private var replyTask: Task<Void, Never>?
    var isAnswering: Bool { replyTask != nil }
    var errorMessage: String?

    var canWrite: Bool { draftStorageIssue == nil && hasCurrentTaskState && task?.isOpen == true && store != nil && recovery == nil && !isAnswering }
    var canRetry: Bool { hasCurrentTaskState && task?.isOpen == true && recovery?.outcome == .uncommitted && !isAnswering }
    var taskAvailabilityText: String? {
        guard hasCurrentTaskState else { return nil }
        if task == nil { return "This task is unavailable or deleted. Retained history and unsaved text are read-only." }
        if task?.isOpen != true { return "This task is closed. Retained history and unsaved text are read-only." }
        return nil
    }
    private var missingObservedReceipt = false

    var statusText: String? {
        if let recovery {
            switch recovery.outcome {
            case .committed: return "Message saved. Check Again to finish recovery; do not send it again."
            case .uncommitted: return "Message was not saved. Its text is retained below. Retry is an explicit new attempt."
            case .unknown:
                if missingObservedReceipt {
                    return "This window cannot confirm what happened to the previous save. Copy the retained text, then close and reopen this task conversation to reload its saved state. Do not resend the retained request."
                }
                return "The save outcome is uncertain. Retained text is for inspection or copying. Check Again; do not resubmit it."
            }
        }
        if !hasCurrentTaskState { return "Task or conversation storage could not be checked. Reload before sending." }
        if task == nil { return "This task is unavailable or deleted. Retained history is read-only." }
        if task?.isOpen != true { return "This task is closed. Retained history is read-only." }
        return nil
    }

    init(taskID: UUID, taskService: TaskService, store: TaskConversationStore?) {
        self.taskID = taskID
        self.taskService = taskService
        self.store = store
    }

    private func accept(_ result: TaskConversationRecovery, consuming attempt: UUID? = nil, revision: UUID? = nil) throws {
        if let prior = recovery, prior.receipt.attemptID == result.receipt.attemptID,
           try store?.matchesReceipt(prior.receipt, result.receipt) != true {
            recovery = TaskConversationRecovery(receipt: prior.receipt, outcome: .unknown, thread: prior.thread)
            throw TaskConversationStoreError.storage("The recovery receipt changed. Copy the retained text for inspection. Do not resend it.")
        }
        recovery = result
        thread = result.thread ?? thread
        let receiptOwnsDraft = result.receipt.sourceDraftID == draftRevision &&
            result.receipt.user.content.utf8.elementsEqual(draft.utf8)
        if !draft.isEmpty, !receiptOwnsDraft && (result.receipt.attemptID != attempt || revision != draftRevision) {
            guard let store else { throw TaskConversationStoreError.invalidStoredData }
            conflictDrafts = try store.conflictDrafts(for: taskID, retaining: .init(id: draftRevision, text: draft))
        }
        // Once a receipt exists, its exact draft lives in recovery, not Send.
        if let savedRevision { try store?.replaceDraft(for: taskID, previous: savedRevision, with: nil) }
        displayDraft(nil)
        draftStorageIssue = nil
    }

    func load() {
        missingObservedReceipt = false
        hasCurrentTaskState = false
        guard let store else { errorMessage = "Task conversation storage is unavailable."; return }
        // Refresh authority even when storage recovery subsequently fails.
        // Defer reporting authority failure until a committed receipt has had
        // the chance to consume its draft.
        let authority = Result { try taskService.uniqueTask(id: taskID) }
        if case let .success(current) = authority { task = current }
        do {
            if let result = try store.recovery(taskID: taskID) {
                try accept(result)
                if result.outcome == .committed, case .success = authority {
                    // Consume the draft before cleanup or later UI reads can fail.
                    try store.acknowledgeInSession(result.receipt)
                    recovery = nil
                }
            } else if let prior = recovery {
                // Another session may have acknowledged or replaced the receipt.
                // Never turn lost recovery metadata into permission to replay.
                if try prior.outcome == .committed || store.hasAcknowledgedSuccessor(of: prior.receipt)
                    || store.hasVerifiedKeep(of: prior.receipt) {
                    recovery = nil
                } else {
                    missingObservedReceipt = true
                    recovery = TaskConversationRecovery(receipt: prior.receipt, outcome: .unknown, thread: prior.thread)
                }
            }
            conflictDrafts = try store.conflictDrafts(for: taskID)
            thread = try store.retainedThread(taskID: taskID)
            task = try authority.get()
            if let task, task.isOpen, recovery == nil { thread = try store.thread(for: task) }
            try reloadDrafts(from: store)
            hasCurrentTaskState = true
            errorMessage = nil
        } catch {
            // Keep a confirmed receipt confirmed despite a refresh/cleanup fault.
            if let prior = recovery, prior.outcome != .committed {
                recovery = TaskConversationRecovery(receipt: prior.receipt, outcome: .unknown, thread: prior.thread)
            }
            errorMessage = error.localizedDescription
        }
    }

    func sendDraft() {
        #if os(iOS) && targetEnvironment(simulator)
        signal("submission")
        if draft == "When did I finish it?" { signal("submittedExact") }
        #endif
        guard canWrite else { return }
        if handleLedgerQuery() { return }
        if TaskThreadInquiry.isInquiry(draft) {
            errorMessage = "Local conversation is disabled. Your question is still here. To save it without an answer, begin with ‘Note:’."
            return
        }
        _ = append(draft)
    }

    /// The thread has one authoritative UUID and no global capacity/session
    /// context. Never use a model or a one-record inventory to answer a global
    /// query. Leave the original text available to copy to the main conversation.
    private func handleLedgerQuery() -> Bool {
        guard canWrite, let task, let thread, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        do {
            guard try taskService.uniqueTask(id: taskID) == task else { throw IntentSubmissionError.stale }
            switch try TaskThreadResponse.resolve(draft, task: task, service: taskService) {
            case .discussion: return false
            case .note: _ = append(draft)
            case .guidance(let message): errorMessage = message
            case .ledger(let answer):
                _ = submit(draft, replacing: nil, expectedThread: thread, ledgerReply: answer, origin: .ledger)
            }
        } catch { errorMessage = error.localizedDescription }
        return true
    }

    var visibleMessages: [TaskConversationMessage] {
        thread?.messages.filter { !$0.isRoutineSaveAcknowledgment } ?? []
    }

    /// Read from the ledger even for a completed task, whose transcript and
    /// draft must remain read-only. An unavailable record has no live summary.
    func readCurrentTaskSummary() -> String? {
        do { return try taskService.uniqueTask(id: taskID)?.threadLedgerSummary }
        catch { return nil }
    }

    func updateProgressSummary(_ summary: String?) {
        hasCurrentTaskState = false
        do {
            guard let store, let current = try taskService.uniqueTask(id: taskID), current.isOpen else {
                throw TaskRepositoryError.taskNotFound
            }
            thread = try store.updateProgressSummary(summary, for: current)
            task = current
            hasCurrentTaskState = true
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    /// Generate from a snapshot of this task alone, then revalidate the task,
    /// draft and thread before writing the user/reply pair to the journal.
    @discardableResult
    func askLocalModel(_ responder: any LocalConversationResponding) -> Task<Void, Never>? {
        guard canWrite, let task, let thread,
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do { try LocalConversationPrompt.validate(draft) }
        catch { errorMessage = error.localizedDescription; return nil }
        if handleLedgerQuery() { return nil }
        do {
            guard try taskService.uniqueTask(id: taskID) == task else { throw IntentSubmissionError.stale }
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
        let id = UUID()
        replyID = id
        let revision = draftRevision
        let title = task.title.utf8.count <= 800 ? task.title : "[Task title omitted because of its size]"
        let prompt = LocalConversationPrompt(taskTitle: title,
            history: thread.messages.lazy.filter { !$0.isRoutineSaveAcknowledgment && $0.origin != .ledger }.suffix(6).map {
                .init(isUser: $0.role == .user, text: $0.origin == .retained || $0.originallyGeneratedAt != nil ? "[Historical prepared reply]" : $0.content)
            }, message: draft)
        let content = draft
        let work = Task { @MainActor [weak self] in
            defer {
                if self?.replyID == id {
                    self?.replyTask = nil
                    self?.replyID = nil
                }
            }
            do {
                try Task.checkCancellation()
                let reply = try LocalConversationError.checkedReply(await responder.reply(to: prompt))
                try Task.checkCancellation()
                guard let self, self.replyID == id, self.draftRevision == revision, self.recovery == nil,
                      try self.taskService.uniqueTask(id: self.taskID) == task else {
                    throw IntentSubmissionError.stale
                }
                self.submit(content, replacing: nil, generatedReply: reply, expectedThread: thread, origin: .localModel)
            } catch is CancellationError {
                // Keep the draft. No receipt was prepared for a cancelled answer.
            } catch {
                if self?.replyID == id, !Task.isCancelled { self?.errorMessage = error.localizedDescription }
            }
        }
        replyTask = work
        return work
    }

    func cancelReply() {
        replyID = nil
        replyTask?.cancel()
        replyTask = nil
    }

    func retryUncommitted(expecting attemptID: UUID? = nil) {
        guard canRetry, let old = recovery, old.receipt.taskID == taskID,
              attemptID == nil || attemptID == old.receipt.attemptID else { return }
        do {
            guard let current = try taskService.uniqueTask(id: taskID), current.isOpen else {
                load()
                return
            }
            let request = old.receipt.user.content
            let response = try TaskThreadResponse.resolve(request, task: current, service: taskService)
            switch response {
            case .guidance(let message): errorMessage = message
            case .ledger(let answer):
                if old.receipt.assistant.origin == .localModel {
                    errorMessage = "This is a task ledger inquiry. Keep the unsent copy and ask again for a current answer."
                    return
                }
                // Known ledger answers are refreshed. Untagged legacy replies
                // retain their historical presentation.
                let fresh = old.receipt.assistant.origin == .ledger ? answer : nil
                submit(request, replacing: old.receipt, ledgerReply: fresh)
            case .discussion, .note:
                guard old.receipt.assistant.origin != .ledger else {
                    errorMessage = "The original task reference is no longer clear. Keep the unsent copy and ask about this task."
                    return
                }
                submit(request, replacing: old.receipt)
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func keepUnsentCopy(expecting attemptID: UUID) {
        guard canRetry, let receipt = recovery?.receipt, receipt.attemptID == attemptID, let store else { return }
        do {
            try store.keepUnsentCopy(of: receipt)
            recovery = nil
            load()
        } catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    func append(_ content: String) -> Bool {
        guard recovery == nil, !isAnswering else { return false }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        draft = content
        return submit(content, replacing: nil)
    }

    @discardableResult
    private func submit(_ content: String, replacing receipt: TaskConversationReceipt?, generatedReply: String? = nil,
                        expectedThread: TaskConversationThread? = nil, ledgerReply: String? = nil, origin: TaskConversationMessage.Origin? = nil) -> Bool {
        guard receipt != nil || (draftStorageIssue == nil && savedRevision == draftRevision) else { return false }
        let newAttemptID = UUID()
        let revision = receipt == nil ? draftRevision : nil
        hasCurrentTaskState = false
        guard let store else { errorMessage = "Task conversation storage is unavailable."; return false }
        do {
            // No suspension between fresh authority and the synchronized write.
            task = try taskService.uniqueTask(id: taskID)
            guard let task, task.isOpen else {
                thread = try store.retainedThread(taskID: taskID)
                errorMessage = "This task is no longer open or available. Its retained conversation is read-only."
                return false
            }
            let result = try store.submit(content, to: task, replacingReceipt: receipt,
                                          generatedReply: generatedReply, ledgerReply: ledgerReply, origin: origin, expectedThread: expectedThread, newAttemptID: newAttemptID, sourceDraftID: revision)
            try accept(result, consuming: newAttemptID, revision: revision)
            if result.outcome == .committed {
                do {
                    try store.acknowledgeInSession(result.receipt)
                    recovery = nil
                    hasCurrentTaskState = true
                    errorMessage = nil
                } catch { errorMessage = error.localizedDescription }
                return true
            }
            // The task read and receipt inspection above were synchronous. A proven
            // unsaved pair can be retried here; submit reads the ledger again.
            hasCurrentTaskState = result.outcome == .uncommitted
            errorMessage = result.outcome == .uncommitted ? "Message was not saved. You can explicitly Retry." : "Save outcome is uncertain. Check Again before any further submission."
            return false
        } catch {
            // A journal preparation can itself commit and throw. No transcript
            // write follows it, but read the receipt before offering recovery.
            if let result = try? store.recovery(taskID: taskID) {
                // A competing submission may have its own recovery receipt.
                do { try accept(result, consuming: newAttemptID, revision: revision) }
                catch {
                    errorMessage = error.localizedDescription
                    return false
                }
            }
            errorMessage = error.localizedDescription
            return false
        }
    }
}

