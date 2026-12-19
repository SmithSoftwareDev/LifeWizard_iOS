import Foundation
import Observation

/// Read-only projection of a complete authoritative refresh, never a task target.
struct GuidedInboxControlsState: Equatable {
    let isValid: Bool
    let isPaused: Bool
    let session: InboxTriageSession?
    let hasDraft: Bool
    let isProcessing: Bool
    let isConfirmingRestart: Bool

    private var available: Bool { isValid && !hasDraft && !isProcessing && !isConfirmingRestart }
    var canStart: Bool { available && !isPaused && session == nil }
    var canRestart: Bool { available && !isPaused && session != nil }
    var canNext: Bool { canRestart }
    var canShow: Bool { canRestart }
    var canEnd: Bool { available && session != nil }
    var progress: String? { isValid ? session.map { "\($0.visitedTaskIDs.count) tasks reviewed this session" } : nil }
    var explanation: String? {
        if !isValid { return "Reload conversation to use Inbox review controls." }
        if hasDraft { return "Send or clear the draft to use Inbox review controls." }
        if isProcessing { return "Updating Inbox review controls." }
        if isPaused {
            return session == nil ? "Paused. Say Continue to start Inbox review."
                : "Paused. Say Continue to start, advance, or show Inbox review. End remains available."
        }
        if isConfirmingRestart { return "Confirm or cancel restarting Inbox review." }
        return session == nil ? "Start a guided review without changing tasks." : nil
    }

    func permits(_ command: GuidedInboxCommand) -> Bool {
        switch command {
        case .start: canStart
        case .next: canNext
        case .showCurrent: canShow
        case .end: canEnd
        }
    }
}

/// Scoped to the main conversation and separate from the submitted receipt.
struct UnsubmittedDraft: Codable, Equatable {
    let scopeID: UUID
    let id: UUID
    let text: String
    let focusedTaskID: UUID?
    let suggestedTaskID: UUID?
    let clarification: TypedClarificationExpectation?
    var namedCompletionTarget: NamedCompletionTarget?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scopeID == rhs.scopeID && lhs.id == rhs.id && lhs.text.utf8.elementsEqual(rhs.text.utf8)
            && lhs.focusedTaskID == rhs.focusedTaskID && lhs.suggestedTaskID == rhs.suggestedTaskID
            && lhs.clarification == rhs.clarification && lhs.namedCompletionTarget == rhs.namedCompletionTarget
    }
}

enum UnsubmittedDraftError: LocalizedError {
    case storage, conflict
    var errorDescription: String? {
        switch self {
        case .storage: "Draft storage is unavailable. Copy any unsaved text before leaving."
        case .conflict: "The saved draft changed in another conversation window. Copy your edits before clearing or reopening."
        }
    }
}

@MainActor
final class UnsubmittedDraftStore {
    private static let maximumBytes = 65_536
    let scopeID: UUID
    let url: URL
    private let io: MainSubmissionRecoveryIO

    init(receipts: MainSubmissionReceiptStore, io: MainSubmissionRecoveryIO = .disk) {
        self.scopeID = receipts.scopeID
        self.url = receipts.url.deletingLastPathComponent().appendingPathComponent("LifeWizardUnsubmittedDraft.json")
        self.io = io
    }

    func read() throws -> UnsubmittedDraft? {
        try validatePath()
        guard let data = try io.read(url) else { return nil }
        guard data.count <= Self.maximumBytes else { throw UnsubmittedDraftError.storage }
        let draft = try JSONDecoder().decode(UnsubmittedDraft.self, from: data)
        guard draft.scopeID == scopeID, !draft.text.isEmpty || draft.namedCompletionTarget != nil else { throw UnsubmittedDraftError.storage }
        return draft
    }

    func replace(_ draft: UnsubmittedDraft?, expecting prior: UnsubmittedDraft?) throws {
        let current = try read()
        guard current == prior else { throw UnsubmittedDraftError.conflict }
        if let draft {
            let data = try JSONEncoder().encode(draft)
            guard data.count <= Self.maximumBytes else { throw UnsubmittedDraftError.storage }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try validatePath()
            try io.replace(data, url)
        } else if current != nil {
            do { try io.remove(url) }
            catch {
                // A failed read is never evidence that removal succeeded.
                guard try read() == nil else { throw error }
            }
        }
        guard try read() == draft else { throw UnsubmittedDraftError.storage }
    }

    private func validatePath() throws {
        try MainSubmissionReceiptStore.validatePath(url.pathComponents,
            fromFilesystemRoot: URL(fileURLWithPath: "/", isDirectory: true))
    }

    static func applicationStore(receipts: MainSubmissionReceiptStore) -> UnsubmittedDraftStore {
        var io = MainSubmissionRecoveryIO.disk
        #if os(iOS)
        io.replace = { data, url in
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        #endif
        return UnsubmittedDraftStore(receipts: receipts, io: io)
    }
}

@MainActor
@Observable
final class ConversationViewModel {
    private let service: ConversationService
    let recovery: MainSubmissionRecoverySession
    private let draftStore: UnsubmittedDraftStore?
    private var savedDraft: UnsubmittedDraft?
    private var replacingFieldInput = false
    private(set) var draftStorageIssue: String?
    private(set) var hasInconsistentDraftSidecar = false
    private let submissionCoordinator: ConversationSubmissionCoordinator?
    private var inferenceTask: Task<Void, Never>?
    private var inferenceID: UUID?
    private(set) var isInferring = false
    var requestedTaskThread: LifeTask?
    private(set) var navigationNeedsReload = false
    private var typedRecommendationExpectation: RecommendationExpectation?
    private var inspectedDraftTarget = false
    private var permitsNewReminder = false
    private var namedCompletionTarget: NamedCompletionTarget?
    private var typedFocusedTaskID: UUID?

    var messages: [ConversationMessage] = []
    private var draftID = UUID()
    private(set) var inputFieldGeneration: UInt64 = 0
    private struct SubmittedDraft {
        let draftID: UUID
        let attemptID: UUID
        let messageID: UUID
    }
    private var submittedDraft: SubmittedDraft?
    var input = "" {
        didSet {
            guard !replacingFieldInput else { return }
            if hasInconsistentDraftSidecar || (input.isEmpty && !clearSavedDraft()) {
                replacingFieldInput = true
                input = oldValue
                replacingFieldInput = false
                return
            }
            recordInputChange()
            updateDraftTargetBinding()
            if !input.isEmpty { saveOrdinaryDraft() }
        }
    }

    private func updateDraftTargetBinding() {
        // Once a record has supplied authority, editing (including erase and
        // undo) cannot replace its UUID or advance its version. A new target
        // is resolved at Send only for presentation in a reviewable proposal.
        guard !inspectedDraftTarget, !restoredRecoveryDraft,
              OfflineTaskInterpreter().hasMutationReference(in: input) else { return }
        inspectedDraftTarget = true
        switch service.draftAuthority(for: input, focusedTaskID: typedFocusedTaskID, suggestion: typedRecommendationExpectation) {
        case let .draft(target): namedCompletionTarget = target
        case .newReminderDraft: permitsNewReminder = true
        case .direct: break
        }
    }

    private func recordInputChange() {
        // A new edit is a new identity even if it recreates identical text.
        draftID = UUID()
        submittedDraft = nil
        recoveryCopyFeedback = nil
        bindTypedResponseIfNeeded()
    }
    /// A field can emit an update after Send takes ownership or the model
    /// replaces its text. Only the current binding can record a user edit.
    func editInput(_ text: String, from generation: UInt64) {
        guard generation == inputFieldGeneration, !input.utf8.elementsEqual(text.utf8) else { return }
        input = text
    }

    private func replaceFieldInput(_ text: String) {
        inputFieldGeneration &+= 1
        replacingFieldInput = true
        permitsNewReminder = false
        input = text
        inspectedDraftTarget = !text.isEmpty
        namedCompletionTarget = nil
        replacingFieldInput = false
        recordInputChange()
    }

    private func restoreSavedDraft() {
        guard let draftStore, input.isEmpty else { return }
        do {
            savedDraft = try draftStore.read()
            draftStorageIssue = nil
        } catch {
            draftStorageIssue = UnsubmittedDraftError.storage.localizedDescription
            return
        }
        guard let draft = savedDraft else { return }
        let matchingReceipt = recovery.receipt.flatMap { $0.attemptID == draft.id ? $0 : nil }
        if let matchingReceipt, !draft.text.utf8.elementsEqual(matchingReceipt.originalText.utf8) {
            preserveInconsistentSidecar(draft)
            return
        }
        if draft.text.isEmpty {
            // Erasing a field discards its text. Preserve only its authority
            // boundary if the editor is reconstructed before the next edit.
            namedCompletionTarget = draft.namedCompletionTarget
            inspectedDraftTarget = true
            return
        }
        if matchingReceipt != nil, case .inputCommitted = recovery.evidence { return }

        replaceFieldInput(draft.text)
        draftID = draft.id
        namedCompletionTarget = draft.namedCompletionTarget
        restoredRecoveryDraft = true
        typedFocusedTaskID = draft.focusedTaskID
        typedRecommendationExpectation = draft.suggestedTaskID.map(RecommendationExpectation.restoredTaskID) ?? .missing
        typedClarificationExpectation = draft.clarification
        if matchingReceipt != nil { bindSubmittedDraft() }
    }

    private func preserveInconsistentSidecar(_ draft: UnsubmittedDraft) {
        hasInconsistentDraftSidecar = true
        draftStorageIssue = "The saved draft and submission receipt disagree. The draft is read-only. Copy it for inspection."
        replaceFieldInput(draft.text)
        draftID = draft.id
    }

    private func saveOrdinaryDraft() {
        guard let draftStore else { return }
        let draft = UnsubmittedDraft(scopeID: draftStore.scopeID, id: draftID, text: input,
            focusedTaskID: typedFocusedTaskID, suggestedTaskID: typedRecommendationExpectation?.taskID,
            clarification: typedClarificationExpectation, namedCompletionTarget: namedCompletionTarget)
        do {
            try draftStore.replace(draft, expecting: savedDraft)
            savedDraft = draft
            draftStorageIssue = nil
        } catch {
            // If replacement succeeded but its acknowledgment failed, only
            // the exact proposed record can resolve the ambiguous write.
            if (try? draftStore.read()) == draft { savedDraft = draft; draftStorageIssue = nil }
            else { showDraftStorageIssue(error) }
        }
    }

    private func clearSavedDraft() -> Bool {
        guard let draftStore, let savedDraft else { return true }
        let boundary = namedCompletionTarget.map {
            UnsubmittedDraft(scopeID: draftStore.scopeID, id: UUID(), text: "", focusedTaskID: nil,
                suggestedTaskID: nil, clarification: nil, namedCompletionTarget: $0)
        }
        do {
            try draftStore.replace(boundary, expecting: savedDraft)
            self.savedDraft = boundary
        } catch UnsubmittedDraftError.conflict {
            // A stale window may discard its own edit. It cannot erase the
            // newer version owned by another window.
            self.savedDraft = nil
        } catch {
            showDraftStorageIssue(error)
            return false
        }
        draftStorageIssue = nil
        return true
    }

    private func showDraftStorageIssue(_ error: any Error) {
        draftStorageIssue = ((error as? UnsubmittedDraftError) ?? .storage).localizedDescription
    }

    var errorMessage: String?
    var activeClarification: ConversationClarification?
    /// Interactive controls are hidden until messages and session state were
    /// fetched together after a write. This prevents an old choice list from
    /// being used after persistence has already moved to a newer one.
    private var hasAuthoritativePresentation = false
    /// Captures the list shown when composition first becomes non-empty. It is
    /// retained through a temporary refresh failure so stale text cannot be
    /// rebound to a newer list on a later Send.
    private var typedClarificationExpectation: TypedClarificationExpectation?
    private var restoredRecoveryDraft = false
    private var displayedGuidedSession: InboxTriageSession?
    private(set) var displayedCapacity: CapacityContext?
    private var displayedPause = false
    private var isProcessing = false
    private(set) var restartConfirmation: InboxTriageSession?
    private(set) var recoveryCheckFeedback: String?
    private(set) var recoveryCopyFeedback: String?
    private var recoveryCheckCount = 0

    func taskInventory() throws -> TaskInventory { try service.taskInventory() }
    func quickAction() throws -> String { try service.quickAction() }

    func checkRecovery() {
        guard !isProcessing, !isInferring else {
            recoveryCheckFeedback = "Recovery check not started while a submission is in progress. Wait, then check again."
            return
        }
        let before = recovery.evidence
        load(readOnlyRecovery: true)
        recoveryCheckCount += 1
        let outcome: String
        switch recovery.evidence {
        case .idle: outcome = "No outstanding recovery block."
        case .unknown: outcome = "Still unresolved. \(recovery.recoveryIssue?.explanation ?? "Saved evidence remains uncertain.")"
        case .definitelyUncommitted: outcome = "Confirmed unsent. Retry requires an explicit action."
        case .inputCommitted(processingReturned: false): outcome = "Input is saved; processing remains unconfirmed. Inspect history and tasks."
        case .inputCommitted(processingReturned: true): outcome = "Input is saved and processing returned. Review the response for the task outcome."
        }
        recoveryCheckFeedback = "Check \(recoveryCheckCount) completed. \(before == recovery.evidence ? "State unchanged. " : "")\(outcome)\(errorMessage == nil ? "" : " Conversation presentation could not be refreshed.")"
    }

    func copyRecoveryText(using write: (String) -> Bool) {
        if !input.isEmpty { copy(input, source: "Current draft", using: write) }
        else { copyRetainedRecoveryText(using: write) }
    }

    func copyRetainedRecoveryText(using write: (String) -> Bool) {
        copy(recovery.recoverableText, source: "Retained request", using: write)
    }

    private func copy(_ text: String, source: String, using write: (String) -> Bool) {
        guard !text.isEmpty else {
            recoveryCopyFeedback = "No \(source.lowercased()) text is available. Nothing was copied; existing clipboard contents were left unchanged."
            return
        }
        recoveryCopyFeedback = write(text) ? "\(source) copied." : "\(source) could not be copied. Your text has not been changed."
    }

    func copyRecoveryDetails(using write: (String) -> Bool) {
        recoveryCopyFeedback = write(recovery.supportSummary) ? "Recovery details copied. No message text, paths or task identifiers are included." : "Recovery details could not be copied."
    }

    var guidedControlsState: GuidedInboxControlsState {
        GuidedInboxControlsState(isValid: hasAuthoritativePresentation && !recovery.blocksOtherWrites, isPaused: displayedPause,
            session: displayedGuidedSession, hasDraft: !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            isProcessing: isProcessing, isConfirmingRestart: restartConfirmation != nil)
    }

    init(service: ConversationService, intentProvider: (any IntentProvider)? = nil,
         localResponder: (any LocalConversationResponding)? = nil,
         receiptStore: MainSubmissionReceiptStore? = nil, draftStore: UnsubmittedDraftStore? = nil) {
        self.service = service
        let receipts = receiptStore ?? MainSubmissionRecoverySession.applicationStore()
        recovery = MainSubmissionRecoverySession(service: service, receipts: receipts)
        self.draftStore = draftStore ?? (receiptStore == nil ? UnsubmittedDraftStore.applicationStore(receipts: receipts) : nil)
        submissionCoordinator = intentProvider == nil && localResponder == nil ? nil :
            ConversationSubmissionCoordinator(service: service, provider: intentProvider, localResponder: localResponder)
        recovery.reload()
    }

    func load(readOnlyRecovery: Bool = false) {
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }
        reconcileSubmission(readOnlyRecovery: readOnlyRecovery)
        restoreSavedDraft()
        if input.isEmpty, !recovery.recoverableText.isEmpty,
           recovery.evidence == .unknown || recovery.evidence == .definitelyUncommitted {
            // Restored receipts carry no draft-time authority over the
            // current clarification, suggestion or focus.
            restoredRecoveryDraft = true
            typedClarificationExpectation = nil
            typedRecommendationExpectation = .missing
            typedFocusedTaskID = nil
            replaceFieldInput(recovery.recoverableText)
            namedCompletionTarget = recovery.receipt?.draftTarget
            // Only text restored from this exact receipt inherits its origin.
            // Later user edits clear the binding, including equal-text edits.
            bindSubmittedDraft()
        }
        do {
            try refreshAuthoritativePresentation(readOnlyRecovery: readOnlyRecovery)
            navigationNeedsReload = false
            errorMessage = nil
        } catch {
            invalidatePresentation()
            errorMessage = readOnlyRecovery
                ? "Saved conversation presentation is unavailable. Recovery evidence has been preserved; no request was resubmitted."
                : error.localizedDescription
        }
    }

    var retryableReceipt: MainSubmissionReceipt? {
        guard !hasInconsistentDraftSidecar, !isProcessing, !navigationNeedsReload, recovery.draftForExplicitSubmission != nil else { return nil }
        return recovery.receipt
    }

    func keepUnsentAsNote(_ shown: MainSubmissionReceipt) {
        guard !hasInconsistentDraftSidecar, !isProcessing, !navigationNeedsReload else { return }
        isProcessing = true
        defer { isProcessing = false; reconcileSubmission(readOnlyRecovery: true) }
        do {
            try recovery.keepUnsentAsNote(shown)
            try retireHandedOffDraft(for: shown)
            try refreshAuthoritativePresentation(readOnlyRecovery: true)
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    @discardableResult
    func retryUnsentRequest(_ shownReceipt: MainSubmissionReceipt, aiEnabled: Bool, allowLocalConversation: Bool = true) -> Task<Void, Never>? {
        guard !navigationNeedsReload, !isProcessing else { return nil }
        do {
            recovery.reload(allowHistoryCleanup: false)
            consumeCommittedDraft()
            guard (shownReceipt.interpretationMode != .localConversation || allowLocalConversation),
                  retryableReceipt == shownReceipt,
                  recovery.receipt?.originalText.utf8.elementsEqual(shownReceipt.originalText.utf8) == true else {
                throw MainSubmissionRecoveryError.conflict
            }
            let ownsInput = submittedDraft?.draftID == draftID &&
                submittedDraft?.attemptID == shownReceipt.attemptID &&
                submittedDraft?.messageID == shownReceipt.messageID
            // In an interrupted handoff the receipt and its original sidecar
            // can coexist. Retire that sidecar before execution. Other drafts
            // remain untouched, including drafts with identical text.
            try retireHandedOffDraft(for: shownReceipt)
            if ownsInput { inputFieldGeneration &+= 1 }
            return executePrepared(shownReceipt, aiEnabled: aiEnabled, usingDraftAuthority: ownsInput)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func send() {
        guard !navigationNeedsReload, !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false; reconcileSubmission() }
        do {
            guard ensureAuthoritativePresentation() else { return }
            try prepareSubmission()
            let expectation = typedClarificationExpectation
            try recovery.send(expectedClarification: expectation,
                              expectedRecommendation: typedRecommendationExpectation,
                              expectedFocusedTaskID: typedFocusedTaskID, allowNewReminder: permitsNewReminder)
            try refreshAuthoritativePresentation()
            if case let .opened(task) = recovery.navigationResult { requestedTaskThread = task }
        } catch {
            invalidatePresentation()
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func sendWithOptionalInference(aiEnabled: Bool, useLocalConversation: Bool = false) -> Task<Void, Never>? {
        guard let submissionCoordinator else { send(); return nil }
        guard !navigationNeedsReload, !isProcessing else { return nil }
        guard ensureAuthoritativePresentation(readOnlyRecovery: true) else { return nil }
        do {
            if useLocalConversation {
                try submissionCoordinator.checkBeforeLocalPreparation(input, expectedClarification: typedClarificationExpectation)
            }
            try prepareSubmission(aiEnabled: aiEnabled, useLocalConversation: useLocalConversation)
        }
        catch { errorMessage = error.localizedDescription; return nil }
        guard let prepared = recovery.receipt else { return nil }
        return executePrepared(prepared, aiEnabled: aiEnabled, usingDraftAuthority: true)
    }

    private func executePrepared(_ prepared: MainSubmissionReceipt, aiEnabled: Bool,
                                 usingDraftAuthority: Bool) -> Task<Void, Never>? {
        let clarification = usingDraftAuthority ? typedClarificationExpectation : nil
        let recommendation = usingDraftAuthority ? typedRecommendationExpectation ?? .missing : .missing
        let focusedTaskID = usingDraftAuthority ? typedFocusedTaskID : nil
        let allowNewReminder = usingDraftAuthority && permitsNewReminder
        guard let submissionCoordinator else {
            isProcessing = true
            errorMessage = nil
            defer { reconcileSubmission(readOnlyRecovery: true); isProcessing = false }
            do {
                try recovery.send(expectedClarification: clarification, expectedRecommendation: recommendation,
                                  expectedFocusedTaskID: focusedTaskID, allowNewReminder: allowNewReminder)
                try refreshAuthoritativePresentation()
                if case let .opened(task) = recovery.navigationResult { requestedTaskThread = task }
            } catch {
                invalidatePresentation()
                errorMessage = error.localizedDescription
            }
            return nil
        }
        errorMessage = nil
        isProcessing = true
        isInferring = true
        let requestID = UUID()
        inferenceID = requestID
        inferenceTask = Task { @MainActor in
            defer {
                if inferenceID == requestID {
                    reconcileSubmission(readOnlyRecovery: true)
                    isProcessing = false
                    isInferring = false
                    inferenceTask = nil
                    inferenceID = nil
                }
            }
            do {
                try await recovery.sendWithOptionalInference(using: submissionCoordinator, aiEnabled: aiEnabled,
                    expectedReceipt: prepared, expectedClarification: clarification, expectedRecommendation: recommendation,
                    expectedFocusedTaskID: focusedTaskID, allowNewReminder: allowNewReminder)
                guard inferenceID == requestID else { return }
                try refreshAuthoritativePresentation()
                if case let .opened(task) = recovery.navigationResult { requestedTaskThread = task }
            } catch is CancellationError {
                guard inferenceID == requestID else { return }
                // Cancellation before result consumption never resubmits the
                // text. Keep the user's draft and reload only on request.
                invalidatePresentation()
                errorMessage = "Interpretation cancelled. Your draft is still here."
            } catch {
                guard inferenceID == requestID else { return }
                invalidatePresentation()
                errorMessage = error.localizedDescription
            }
        }
        return inferenceTask
    }

    private func prepareSubmission(aiEnabled: Bool = false, useLocalConversation: Bool = false) throws {
        guard !hasInconsistentDraftSidecar else { throw UnsubmittedDraftError.conflict }
        // Take ownership before receipt I/O, which can commit and then throw.
        // Keep the draft identity and text intact for exact reconciliation.
        inputFieldGeneration &+= 1
        // A bound draft is a continuation of this receipt, never implicit
        // authorization to allocate another attempt. Recheck at preparation,
        // even if a stale UI still offers Send after recovery changed.
        var origin = submittedDraft.flatMap { $0.draftID == draftID ? $0 : nil }
        let ordinaryDraftID: UUID?
        if let draftStore {
            let durable: UnsubmittedDraft?
            do { durable = try draftStore.read() }
            catch {
                showDraftStorageIssue(error)
                throw UnsubmittedDraftError.storage
            }
            if let savedDraft, savedDraft.id == draftID {
                guard durable == savedDraft else {
                    showDraftStorageIssue(UnsubmittedDraftError.conflict)
                    throw UnsubmittedDraftError.conflict
                }
                // An interrupted handoff can leave both files. Adopt only the
                // receipt carrying this draft's identity, never a text match.
                recovery.reload(allowHistoryCleanup: false)
                if let receipt = recovery.receipt, receipt.attemptID == draftID {
                    guard receipt.originalText.utf8.elementsEqual(input.utf8) else {
                        preserveInconsistentSidecar(savedDraft)
                        throw UnsubmittedDraftError.conflict
                    }
                    origin = SubmittedDraft(draftID: draftID, attemptID: receipt.attemptID, messageID: receipt.messageID)
                    submittedDraft = origin
                }
                ordinaryDraftID = draftID
            } else {
                guard origin != nil else { throw UnsubmittedDraftError.storage }
                ordinaryDraftID = nil
            }
        } else {
            ordinaryDraftID = nil
        }
        defer { consumeCommittedDraft() }
        do {
            try recovery.prepareForComposer(input, aiEnabled: aiEnabled,
                useLocalConversation: useLocalConversation,
                continuingSubmission: origin.map { ($0.attemptID, $0.messageID) },
                draftID: ordinaryDraftID, draftTarget: namedCompletionTarget,
                retainPreparationOrigin: { receipt in
                    self.submittedDraft = SubmittedDraft(draftID: self.draftID,
                        attemptID: receipt.attemptID, messageID: receipt.messageID)
                })
            if let receipt = recovery.receipt { try retireHandedOffDraft(for: receipt) }
        } catch {
            if error is UnsubmittedDraftError { showDraftStorageIssue(error) }
            throw error
        }
        bindSubmittedDraft()
    }

    private func retireHandedOffDraft(for receipt: MainSubmissionReceipt) throws {
        guard let draftStore else { return }
        do {
            guard let durable = try draftStore.read(), durable.id == receipt.attemptID else { return }
            guard durable.text.utf8.elementsEqual(receipt.originalText.utf8) else { throw UnsubmittedDraftError.conflict }
            try draftStore.replace(nil, expecting: durable)
            if savedDraft?.id == durable.id { savedDraft = nil }
            draftStorageIssue = nil
        } catch {
            showDraftStorageIssue(error)
            throw error
        }
    }

    private func bindSubmittedDraft() {
        guard let receipt = recovery.receipt, receipt.originalText.utf8.elementsEqual(input.utf8) else { return }
        submittedDraft = SubmittedDraft(draftID: draftID, attemptID: receipt.attemptID, messageID: receipt.messageID)
    }

    private func reconcileSubmission(readOnlyRecovery: Bool = false) {
        recovery.reload(allowHistoryCleanup: !readOnlyRecovery)
        consumeCommittedDraft()
    }

    /// Pure projection of the latest verified evidence; no additional I/O.
    private func consumeCommittedDraft() {
        if let submittedDraft, submittedDraft.draftID == draftID,
           submittedDraft.attemptID == recovery.receipt?.attemptID,
           submittedDraft.messageID == recovery.receipt?.messageID,
           case .inputCommitted = recovery.evidence {
            // Retained receipt remains copyable even if processing is uncertain.
            replaceFieldInput("")
            typedClarificationExpectation = nil
        }
    }

    func makePendingProposalReview() -> PendingProposalReview {
        PendingProposalReview(service: service, permitsWrite: { [weak self] in
            guard let self else { return false }
            self.recovery.reload()
            return !self.recovery.blocksOtherWrites
        })
    }

    func cancelInference() {
        guard let inferenceTask else { return }
        inferenceID = nil
        submissionCoordinator?.cancel()
        inferenceTask.cancel()
        self.inferenceTask = nil
        isProcessing = false
        isInferring = false
        invalidatePresentation()
        errorMessage = "Interpretation cancelled. Your draft is still here."
    }

    func approve(_ proposalID: UUID) {
        guard !isProcessing, permitsComposerMutation() else { return }
        isProcessing = true
        defer { isProcessing = false }
        do {
            guard ensureAuthoritativePresentation() else { return }
            _ = try service.approve(proposalID: proposalID)
            try refreshAuthoritativePresentation()
        } catch {
            invalidatePresentation()
            errorMessage = error.localizedDescription
        }
    }

    func cancel(_ proposalID: UUID) {
        guard !isProcessing, permitsComposerMutation() else { return }
        isProcessing = true
        defer { isProcessing = false }
        do {
            guard ensureAuthoritativePresentation() else { return }
            _ = try service.cancel(proposalID: proposalID)
            try refreshAuthoritativePresentation()
        } catch {
            invalidatePresentation()
            errorMessage = error.localizedDescription
        }
    }

    func clearHistory() {
        guard !isProcessing, !recovery.blocksOtherWrites else { return }
        isProcessing = true
        defer { isProcessing = false }
        do {
            try recovery.deleteHistory()
            messages = []
            activeClarification = nil
            invalidatePresentation()
            try refreshAuthoritativePresentation()
        } catch {
            invalidatePresentation()
            errorMessage = error.localizedDescription
        }
    }

    func selectClarification(_ clarificationID: UUID, candidateID: UUID) {
        guard !isProcessing, permitsComposerMutation() else { return }
        isProcessing = true
        defer { isProcessing = false }
        do {
            guard ensureAuthoritativePresentation() else { return }
            _ = try service.selectClarification(
                clarificationID: clarificationID,
                candidateID: candidateID
            )
            try refreshAuthoritativePresentation()
        } catch {
            invalidatePresentation()
            errorMessage = error.localizedDescription
        }
    }

    /// Notifications and scene activation only reload; own writes already have
    /// a final refresh. Ignore reentrant notifications while that work is active.
    func refreshForExternalChange() {
        guard !isProcessing else { return }
        load()
    }

    /// The view captures this projection when rendering each button. Reusing an
    /// old button after a first tap cannot advance a newer cursor a second time.
    func performGuided(_ command: GuidedInboxCommand, expecting offered: GuidedInboxControlsState) {
        guard offered.permits(command), canUseGuidedControls else { return }
        dispatchGuided(command, expecting: offered.session, paused: offered.isPaused)
    }

    func requestRestart(expecting offered: GuidedInboxControlsState) {
        guard offered.canRestart, canUseGuidedControls else { return }
        guard offered.session == displayedGuidedSession, offered.isPaused == displayedPause else {
            load()
            errorMessage = GuidedInboxPresentationError.stateChanged.localizedDescription
            return
        }
        restartConfirmation = offered.session
    }

    func cancelRestart() { restartConfirmation = nil }

    func confirmRestart() {
        guard let expected = restartConfirmation, !isProcessing else { return }
        restartConfirmation = nil
        guard canUseGuidedControls else {
            load()
            errorMessage = "Restart cancelled. Review the current state and send or clear any draft before trying again."
            return
        }
        dispatchGuided(.start, expecting: expected, paused: false)
    }

    private var canUseGuidedControls: Bool {
        !recovery.blocksOtherWrites && hasAuthoritativePresentation && !isProcessing && restartConfirmation == nil &&
            input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func dispatchGuided(_ command: GuidedInboxCommand, expecting expected: InboxTriageSession?, paused: Bool) {
        guard permitsComposerMutation() else { return }
        isProcessing = true
        defer { isProcessing = false }
        do {
            // Stage a fresh complete presentation before deciding whether the
            // action the user saw is still the action available now.
            try refreshAuthoritativePresentation()
            guard displayedGuidedSession == expected, displayedPause == paused else {
                errorMessage = GuidedInboxPresentationError.stateChanged.localizedDescription
                return // Fresh controls remain visible; no command was submitted.
            }
            guard input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorMessage = "Send or clear the draft to use Inbox review controls."
                return
            }
            _ = try service.submitGuidedInboxCommand(command, expecting: expected)
            try refreshAuthoritativePresentation()
            errorMessage = nil
        } catch {
            invalidatePresentation()
            errorMessage = "Inbox review may have changed. Reload conversation before trying again. \(error.localizedDescription)"
        }
    }

    /// A retained sheet/button can outlive another supported session preparing
    /// a receipt. Revalidate at the mutation boundary, not only at render time.
    /// This is a composer-surface guard, not a global lock on independent edits.
    private func permitsComposerMutation() -> Bool {
        recovery.reload()
        guard !recovery.blocksOtherWrites else {
            errorMessage = "Check the outstanding conversation request before another conversation change."
            return false
        }
        return true
    }

    private func ensureAuthoritativePresentation(readOnlyRecovery: Bool = false) -> Bool {
        guard !hasAuthoritativePresentation else { return true }
        do {
            try refreshAuthoritativePresentation(readOnlyRecovery: readOnlyRecovery)
            return true
        } catch {
            invalidatePresentation()
            errorMessage = "Conversation state could not be refreshed. Please try again before selecting a task."
            return false
        }
    }

    private func refreshAuthoritativePresentation(readOnlyRecovery: Bool = false) throws {
        // A second supported model may have prepared a receipt since our last
        // presentation (including before this model's first load).
        recovery.reload(allowHistoryCleanup: !readOnlyRecovery)
        consumeCommittedDraft()
        // Check Again must not invoke expiration resolution, even when recovery
        // becomes readable and the composer gate opens during this check.
        let clarification: ConversationClarification?
        if recovery.blocksOtherWrites {
            clarification = nil
        } else if readOnlyRecovery {
            // activeClarification() retires expired choices with a paired write.
            // Inspection projects unavailable choices without persisting changes.
            let candidate = try service.currentCapacity().activeClarification
            clarification = candidate.flatMap {
                !$0.isExpired(at: Date()) && $0.candidates.count <= ConversationClarification.maximumCandidateCount ? $0 : nil
            }
        } else {
            clarification = try service.activeClarification()
        }
        let currentMessages = try service.recentMessages(limit: 120)
        let context = try service.currentCapacity()
        messages = currentMessages
        activeClarification = clarification
        displayedGuidedSession = context.guidedInboxSession
        displayedPause = context.isPaused
        displayedCapacity = context
        hasAuthoritativePresentation = true
    }

    private func bindTypedResponseIfNeeded() {
        if restoredRecoveryDraft && !input.isEmpty { return }
        if input.isEmpty { restoredRecoveryDraft = false }
        if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            typedClarificationExpectation = nil
            typedRecommendationExpectation = nil
            typedFocusedTaskID = nil
        } else if typedClarificationExpectation == nil, let activeClarification {
            typedClarificationExpectation = activeClarification.typedResponseExpectation
        }
        if !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, typedRecommendationExpectation == nil {
            typedRecommendationExpectation = service.displayedRecommendation.map(RecommendationExpectation.task) ?? .missing
            // Capture once when the draft becomes nonempty. Refreshing the
            // presentation must never give the same draft a new focus.
            typedFocusedTaskID = displayedCapacity?.focusedTaskID
        }
    }

    private func invalidatePresentation() {
        hasAuthoritativePresentation = false
        activeClarification = nil
        displayedGuidedSession = nil
        displayedCapacity = nil
        displayedPause = false
        restartConfirmation = nil
    }
}
