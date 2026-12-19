import Foundation
import Observation

/// Shared portable contract used by the main composer. This
/// receipt proves ordering of calls made here, NOT a transaction across stores.
struct MainSubmissionReceipt: Codable, Equatable, Sendable {
    enum Phase: String, Codable { case prepared, started, returned, deletingHistory }
    enum InterpretationMode: String, Codable { case deterministic, onDevice, localConversation }
    let version: Int
    let scopeID: UUID
    let attemptID: UUID
    let messageID: UUID
    let originalText: String
    let createdAt: Date
    var phase: Phase
    var interpretationMode: InterpretationMode? = nil
    var draftTarget: NamedCompletionTarget? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.version == rhs.version && lhs.scopeID == rhs.scopeID && lhs.attemptID == rhs.attemptID
            && lhs.messageID == rhs.messageID && lhs.createdAt == rhs.createdAt && lhs.phase == rhs.phase
            && lhs.interpretationMode == rhs.interpretationMode && lhs.draftTarget == rhs.draftTarget
            && lhs.originalText.utf8.elementsEqual(rhs.originalText.utf8)
    }

    func matchesStoredInput(_ stored: ConversationMessage?) -> Bool {
        let expected = message
        return stored == expected && stored?.content.utf8.elementsEqual(expected.content.utf8) == true
    }

    func mutationAuthority(allowNewReminder: Bool) -> NamedCompletionAuthority {
        if let draftTarget { return .draft(draftTarget) }
        return allowNewReminder ? .newReminderDraft : .draft(nil)
    }

    var message: ConversationMessage {
        ConversationMessage(id: messageID, role: .user,
                            content: originalText.trimmingCharacters(in: .whitespacesAndNewlines), createdAt: createdAt)
    }

    init(scopeID: UUID, attemptID: UUID = UUID(), messageID: UUID = UUID(),
         originalText: String, createdAt: Date) {
        version = 1
        self.scopeID = scopeID
        self.attemptID = attemptID
        self.messageID = messageID
        self.originalText = originalText
        self.createdAt = createdAt
        phase = .prepared
    }

    func validate(scope: UUID) throws {
        guard version == 1, scopeID == scope, attemptID != messageID,
              createdAt.timeIntervalSinceReferenceDate.isFinite,
              !message.content.isEmpty, originalText.utf8.count <= 16_384 else {
            throw MainSubmissionRecoveryError.invalidReceipt
        }
    }
}

enum MainSubmissionRecoveryError: Error { case invalidReceipt, conflict, noPreparedAttempt, unsafePath }

/// There is deliberately no generic `completed task` state. A verified input
/// and a successfully returned service invocation are different evidence.
enum MainSubmissionEvidence: Equatable {
    case idle
    case definitelyUncommitted
    case inputCommitted(processingReturned: Bool)
    case unknown
}

/// Fixed categories only. Never surface raw framework errors, paths, IDs or text.
enum MainSubmissionRecoveryIssue: String {
    case receiptReadFailed, invalidReceipt, unsafePath, missingReceipt, changedReceipt
    case transcriptReadFailed, messageMismatch, startedWithoutMessage, preparedWithMessage
    case historyCleanupFailed, historyCleanupPending

    var explanation: String {
        switch self {
        case .receiptReadFailed: "The recovery receipt could not be read."
        case .invalidReceipt: "The recovery receipt is invalid, unsupported, or belongs to another conversation scope."
        case .unsafePath: "The receipt location failed its path-safety check."
        case .missingReceipt: "A previously observed receipt is now missing."
        case .changedReceipt: "The receipt conflicts with previously observed input."
        case .transcriptReadFailed: "The saved conversation could not be checked."
        case .messageMismatch: "The saved input does not match the receipt."
        case .startedWithoutMessage: "Processing started, but its exact saved input could not be found. Absence does not prove no task change occurred."
        case .preparedWithMessage: "A prepared receipt unexpectedly has saved input."
        case .historyCleanupFailed: "Previously authorized history cleanup could not be reconciled."
        case .historyCleanupPending: "Previously authorized history cleanup needs reconciliation. Check Again leaves its evidence unchanged."
        }
    }
}

struct MainSubmissionRecoveryIO {
    var read: (URL) throws -> Data?
    var replace: (Data, URL) throws -> Void
    var remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    static var disk: Self {
        Self(read: { url in
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 65_536 else {
                    throw MainSubmissionRecoveryError.invalidReceipt
                }
                return try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }, replace: { data, url in try data.write(to: url, options: .atomic) })
    }
}

/// Single bounded outstanding/last acknowledged receipt. Caller supplies an
/// owned directory and stable conversation scope. No app storage path is changed.
/// All supported instances and CAS transitions share MainActor, without await.
/// External writers, file deletion and inconsistent backups are NOT covered.
@MainActor
final class MainSubmissionReceiptStore {
    let scopeID: UUID
    let url: URL
    private let io: MainSubmissionRecoveryIO

    init(directory: URL, scopeID: UUID, io: MainSubmissionRecoveryIO = .disk) {
        self.scopeID = scopeID
        url = directory.appendingPathComponent("LifeWizardMainSubmissionReceipt.json")
        self.io = io
    }

    func read() throws -> MainSubmissionReceipt? {
        try validatePath()
        guard let data = try io.read(url) else { return nil }
        guard data.count <= 65_536 else { throw MainSubmissionRecoveryError.invalidReceipt }
        let receipt = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data)
        try receipt.validate(scope: scopeID)
        return receipt
    }

    func replace(_ receipt: MainSubmissionReceipt, expecting prior: MainSubmissionReceipt?) throws {
        try receipt.validate(scope: scopeID)
        guard try read() == prior else { throw MainSubmissionRecoveryError.conflict }
        let data = try JSONEncoder().encode(receipt)
        guard data.count <= 65_536 else { throw MainSubmissionRecoveryError.invalidReceipt }
        try io.replace(data, url)
        // Even a nonthrowing custom storage adapter must prove the exact record.
        guard try read() == receipt else { throw MainSubmissionRecoveryError.conflict }
    }

    func removeReturned(_ receipt: MainSubmissionReceipt) throws {
        guard [.returned, .deletingHistory].contains(receipt.phase), try read() == receipt else { throw MainSubmissionRecoveryError.conflict }
        try io.remove(url)
    }

    private func validatePath() throws {
        try Self.validatePath(url.pathComponents, fromFilesystemRoot: URL(fileURLWithPath: "/", isDirectory: true))
    }

    // Production always starts at /. A synthetic filesystem root lets tests exercise
    // the exact system-link spelling without trusting an app-supplied directory.
    nonisolated static func validatePath(_ components: [String], fromFilesystemRoot root: URL) throws {
        guard components.first == "/", !components.contains(".."), !components.contains(".") else {
            throw MainSubmissionRecoveryError.unsafePath
        }
        let fm = FileManager.default
        var path = root
        for index in components.indices.dropFirst() {
            path.appendPathComponent(components[index], isDirectory: false)
            let type: FileAttributeType?
            do {
                type = try fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // Every existing ancestor has already been checked. The factory
                // can create missing directories; the reader still checks the receipt.
                return
            }
            if index == 1, components[index] == "var", type == .typeSymbolicLink {
                let destination = try fm.destinationOfSymbolicLink(atPath: path.path)
                guard destination == "private/var" || destination == "/private/var" else {
                    throw MainSubmissionRecoveryError.unsafePath
                }
                // Check both components of the fixed target without resolving
                // any links beneath it. Keep the original URL for receipt I/O.
                path = root
                for name in ["private", "var"] {
                    path.appendPathComponent(name, isDirectory: false)
                    guard try fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType == .typeDirectory else {
                        throw MainSubmissionRecoveryError.unsafePath
                    }
                }
            } else {
                let expected: FileAttributeType = index == components.count - 1 ? .typeRegular : .typeDirectory
                guard type == expected else { throw MainSubmissionRecoveryError.unsafePath }
            }
        }
    }
}

/// Only explicit send calls execute production services. Inspection, relaunch
/// and history projection never call an interpreter, approval or TaskService.
/// Apple integration must also cover navigation/native controls and verify its
/// real repository semantics before replacing the existing composer behavior.
@MainActor
@Observable
final class MainSubmissionRecoverySession {
    private let service: ConversationService
    private let receipts: MainSubmissionReceiptStore
    private(set) var receipt: MainSubmissionReceipt?
    private(set) var evidence: MainSubmissionEvidence = .idle
    private(set) var recoverableText = ""
    // All supported composers share MainActor. A second composer can inspect
    // a prepared receipt, but cannot race an explicit retry against its owner.
    // Process termination releases only this in-memory reservation.
    private static var interpretingAttempts = Set<UUID>()
    private(set) var isSending = false
    private(set) var navigationResult: TaskThreadNavigationResult = .notRequested
    private(set) var recoveryIssue: MainSubmissionRecoveryIssue?

    var supportSummary: String {
        let state: String
        switch evidence {
        case .idle: state = "idle"
        case .unknown: state = "unknown"
        case .definitelyUncommitted: state = "prepared-unsent"
        case .inputCommitted(let returned): state = returned ? "input-saved-processing-returned" : "input-saved-processing-unconfirmed"
        }
        return "Recovery v1; state=\(state); phase=\(receipt?.phase.rawValue ?? "unavailable"); issue=\(recoveryIssue?.rawValue ?? "none"); retained-text=\(recoverableText.isEmpty ? "unavailable" : "available"). No task outcome is inferred. Preserve app data; do not delete receipts or reinstall to clear recovery."
    }

    var blocksOtherWrites: Bool {
        if isSending { return true }
        switch evidence {
        case .idle, .inputCommitted(processingReturned: true): return false
        default: return true
        }
    }

    var showsRecoveryWarning: Bool {
        switch evidence {
        case .idle, .inputCommitted(processingReturned: true): false
        case .unknown, .definitelyUncommitted, .inputCommitted(processingReturned: false): true
        }
    }

    var statusText: String? {
        switch evidence {
        case .idle: return nil
        case .definitelyUncommitted:
            return receipt?.interpretationMode == nil
                ? "Your request is unsent. Its original interpretation mode was not recorded; Retry uses the current on-device interpretation setting."
                : "Your request is prepared but unsent. Retry explicitly when ready; the original interpretation mode is preserved."
        case .unknown:
            let reason = recoveryIssue.map { " \($0.explanation)" } ?? ""
            let text = recoverableText.isEmpty ? " No verified retained request text is available." : " Retained request text is available to copy."
            return "The save outcome is unknown.\(reason)\(text) Check Again only inspects evidence. Do not resubmit. Copy recovery details for support if this persists; preserve this installation and its data."
        case .inputCommitted(processingReturned: false): return "Your input is saved. Processing needs review; check history and task state before another change."
        case .inputCommitted(processingReturned: true): return "Your input is saved and processing returned. Review the response for the task outcome."
        }
    }

    /// Stable main-store namespace. Retain backup eligibility: this may be the
    /// only durable unsent text. Apple protection/restore require runtime tests.
    static func applicationStore(applicationSupport: URL? = nil) -> MainSubmissionReceiptStore {
        let root = (applicationSupport ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("LifeWizard", isDirectory: true)
        // Reads need no directory creation. Only a validated explicit receipt
        // write needs the directory, and a creation error must reach the caller.
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
        }
        return MainSubmissionReceiptStore(directory: root,
            scopeID: UUID(uuidString: "A2700000-0000-4000-8000-000000000001")!, io: io)
    }

    func prepareForComposer(_ text: String, aiEnabled: Bool = false, at date: Date = Date(),
                            useLocalConversation: Bool = false,
                            continuingSubmission: (attemptID: UUID, messageID: UUID)? = nil,
                            draftID: UUID? = nil, draftTarget: NamedCompletionTarget? = nil,
                            retainPreparationOrigin: ((MainSubmissionReceipt) -> Void)? = nil) throws {
        reload(allowHistoryCleanup: false)
        if let continuingSubmission {
            // Restored/submitted input retains its original authority. Only an
            // unsent matching attempt may continue; committed/unknown/changed
            // evidence must never turn that input into a fresh operation.
            guard evidence == .definitelyUncommitted,
                  receipt?.attemptID == continuingSubmission.attemptID,
                  receipt?.messageID == continuingSubmission.messageID,
                  draftForExplicitSubmission?.utf8.elementsEqual(text.utf8) == true else {
                throw MainSubmissionRecoveryError.conflict
            }
            return
        }
        if draftID == nil, evidence == .definitelyUncommitted, draftForExplicitSubmission?.utf8.elementsEqual(text.utf8) == true { return }
        guard !blocksOtherWrites else { throw MainSubmissionRecoveryError.conflict }
        try prepare(text, attemptID: draftID ?? UUID(), interpretationMode: useLocalConversation ? .localConversation : (aiEnabled ? .onDevice : .deterministic), at: date, draftTarget: draftTarget,
                    retainPreparationOrigin: retainPreparationOrigin)
    }

    func composerInput(afterSubmitting original: String, currentDraft: String) -> String {
        guard currentDraft.utf8.elementsEqual(original.utf8), receipt?.originalText.utf8.elementsEqual(original.utf8) == true,
              case .inputCommitted = evidence else { return currentDraft }
        return ""
    }

    /// Called only after explicit history deletion succeeds. Unresolved attempts
    /// are never eligible for this cleanup.
    func didDeleteHistory() throws {
        // The legacy post-delete-only API cannot establish durable ordering.
        // Only finalize a deletion already authorized through deleteHistory().
        guard receipt?.phase == .deletingHistory else { throw MainSubmissionRecoveryError.conflict }
        try reconcileHistoryCleanup()
    }

    /// Durable authorization is written BEFORE destructive transcript deletion.
    /// This is permitted only for an already-returned attempt, never unsent text.
    func deleteHistory() throws {
        reload()
        guard !blocksOtherWrites else { throw MainSubmissionRecoveryError.conflict }
        if var prior = receipt {
            let expected = prior
            prior.phase = .deletingHistory
            try receipts.replace(prior, expecting: expected)
            receipt = prior
            evidence = .unknown
        }
        try service.deleteHistory()
        if receipt == nil { return }
        try reconcileHistoryCleanup()
    }

    /// Read/metadata cleanup only. Never retries history deletion or submission.
    func reconcileHistoryCleanup() throws {
        guard var durable = try receipts.read() else {
            guard receipt?.phase == .deletingHistory, try service.allMessages().isEmpty else {
                throw MainSubmissionRecoveryError.conflict
            }
            receipt = nil; evidence = .idle; recoverableText = ""; return
        }
        guard durable.phase == .deletingHistory else { throw MainSubmissionRecoveryError.conflict }
        let messages = try service.allMessages()
        if messages.isEmpty {
            try receipts.removeReturned(durable)
            receipt = nil; evidence = .idle; recoverableText = ""
        } else if messages.filter({ $0.id == durable.messageID }).count == 1,
                  durable.matchesStoredInput(messages.first { $0.id == durable.messageID }) {
            // Deletion was not completed. Restore the prior returned metadata;
            // do not delete remaining messages or infer that history was cleared.
            let expected = durable
            durable.phase = .returned
            try receipts.replace(durable, expecting: expected)
            receipt = durable
        } else { throw MainSubmissionRecoveryError.conflict }
    }

    /// Copy/inspection text is deliberately separate from an enabled composer.
    /// UI integration must use this gate, not merely `recoverableText != ""`.
    var draftForExplicitSubmission: String? {
        evidence == .definitelyUncommitted && !isSending ? recoverableText : nil
    }

    init(service: ConversationService, receipts: MainSubmissionReceiptStore) {
        self.service = service
        self.receipts = receipts
    }

    /// Failure retains the in-memory draft even if preparation could not write.
    /// No production submission is allowed until the exact receipt reads back.
    func prepare(_ text: String, attemptID: UUID = UUID(), messageID: UUID = UUID(),
                 interpretationMode: MainSubmissionReceipt.InterpretationMode? = nil, at date: Date, draftTarget: NamedCompletionTarget? = nil,
                 retainPreparationOrigin: ((MainSubmissionReceipt) -> Void)? = nil) throws {
        guard !isSending else { throw MainSubmissionRecoveryError.conflict }
        let prior = try receipts.read()
        if let prior {
            receipt = prior
            reload(allowHistoryCleanup: false)
            guard evidence == .inputCommitted(processingReturned: true) else {
                throw MainSubmissionRecoveryError.conflict
            }
            guard prior.attemptID != attemptID, prior.messageID != messageID else {
                throw MainSubmissionRecoveryError.conflict
            }
        }
        var next = MainSubmissionReceipt(scopeID: receipts.scopeID, attemptID: attemptID,
                                         messageID: messageID, originalText: text, createdAt: date)
        next.interpretationMode = interpretationMode
        next.draftTarget = draftTarget
        try next.validate(scope: receipts.scopeID)
        recoverableText = text
        evidence = .unknown
        receipt = next
        do {
            try receipts.replace(next, expecting: prior)
        } catch {
            // Replacement may have committed before reporting failure. This
            // synchronous MainActor section cannot interleave supported writers.
            // Only an exact authoritative read of the unchanged prior record
            // proves rejection. An unavailable read is NOT proof of rollback.
            let unchanged: Bool
            do { unchanged = try receipts.read() == prior }
            catch { unchanged = false }
            if unchanged {
                // Discard only the tentative in-memory allocation, never a
                // durable record. Otherwise a rejected first write would look
                // like a previously acknowledged receipt had disappeared.
                receipt = prior
            } else {
                retainPreparationOrigin?(next)
            }
            throw error
        }
        // Preserve the allocated origin before any further throwing checks,
        // including the post-write reload. Never infer origin from equal text.
        retainPreparationOrigin?(next)
        reload(allowHistoryCleanup: false)
        guard evidence == .definitelyUncommitted else { throw MainSubmissionRecoveryError.conflict }
    }

    /// Exact record comparisons: not similarity, timestamps alone, or aggregate
    /// transcript counts. Absence after `started` is ALWAYS uncertain here.
    func reload(allowHistoryCleanup: Bool = true) {
        recoveryIssue = nil
        var failure: MainSubmissionRecoveryIssue = .receiptReadFailed
        do {
            guard let durable = try receipts.read() else {
                if receipt?.phase == .deletingHistory {
                    guard allowHistoryCleanup else {
                        evidence = .unknown; recoveryIssue = .historyCleanupPending; return
                    }
                    failure = .historyCleanupFailed
                    try reconcileHistoryCleanup()
                    return
                }
                evidence = receipt == nil ? .idle : .unknown
                if receipt != nil { recoveryIssue = .missingReceipt }
                return
            }
            if let receipt, receipt.attemptID == durable.attemptID,
               (receipt.message != durable.message || !receipt.originalText.utf8.elementsEqual(durable.originalText.utf8) ||
                receipt.interpretationMode != durable.interpretationMode || receipt.draftTarget != durable.draftTarget) {
                evidence = .unknown
                recoveryIssue = .changedReceipt
                return
            }
            receipt = durable
            recoverableText = durable.originalText
            if durable.phase == .deletingHistory {
                guard allowHistoryCleanup else {
                    evidence = .unknown; recoveryIssue = .historyCleanupPending; return
                }
                failure = .historyCleanupFailed
                try reconcileHistoryCleanup()
                if receipt == nil { return }
                reload()
                return
            }
            failure = .transcriptReadFailed
            let match = try service.exactMessage(id: durable.messageID)
            if durable.matchesStoredInput(match), durable.phase != .prepared {
                evidence = .inputCommitted(processingReturned: durable.phase == .returned)
            } else if match == nil, durable.phase == .prepared {
                evidence = .definitelyUncommitted
            } else {
                evidence = .unknown
                recoveryIssue = match == nil ? .startedWithoutMessage : (durable.phase == .prepared ? .preparedWithMessage : .messageMismatch)
            }
        } catch {
            if error as? MainSubmissionRecoveryError == .unsafePath { recoveryIssue = .unsafePath }
            else if failure == .receiptReadFailed && (error is DecodingError || error as? MainSubmissionRecoveryError == .invalidReceipt) { recoveryIssue = .invalidReceipt }
            else { recoveryIssue = failure }
            evidence = .unknown
        }
    }

    func send(expectedClarification: TypedClarificationExpectation? = nil,
              expectedRecommendation: RecommendationExpectation? = nil,
              expectedFocusedTaskID: UUID? = nil, allowNewReminder: Bool = false) throws {
        guard receipt?.interpretationMode != .onDevice, receipt?.interpretationMode != .localConversation else { throw MainSubmissionRecoveryError.conflict }
        guard !isSending, let prepared = receipt,
              !Self.interpretingAttempts.contains(prepared.attemptID) else { throw MainSubmissionRecoveryError.conflict }
        let started = try begin(expecting: prepared)
        defer { isSending = false; reload() }
        if try navigate(started) { try finish(started); return }
        _ = try service.submit(started.message.content, expectedClarification: expectedClarification,
                               expectedRecommendation: expectedRecommendation,
                               expectedFocusedTaskID: expectedFocusedTaskID, namedCompletion: prepared.mutationAuthority(allowNewReminder: allowNewReminder),
                               userMessageID: started.messageID, userMessageCreatedAt: started.createdAt)
        try finish(started)
    }

    func keepUnsentAsNote(_ shown: MainSubmissionReceipt) throws {
        guard !isSending, shown.interpretationMode == .localConversation,
              !Self.interpretingAttempts.contains(shown.attemptID) else { throw MainSubmissionRecoveryError.conflict }
        // begin checks the exact prepared receipt and fresh full-history absence.
        let started = try begin(expecting: shown)
        defer { isSending = false; reload(allowHistoryCleanup: false) }
        try service.saveWithoutExecution(started)
        try finish(started)
    }

    func sendWithOptionalInference(using coordinator: ConversationSubmissionCoordinator,
                                   aiEnabled: Bool = true, expectedReceipt: MainSubmissionReceipt? = nil,
                                   expectedClarification: TypedClarificationExpectation? = nil,
                                   expectedRecommendation: RecommendationExpectation? = nil,
                                   expectedFocusedTaskID: UUID? = nil, allowNewReminder: Bool = false) async throws {
        try Task.checkCancellation()
        guard !isSending, coordinator.isBound(to: service), let prepared = expectedReceipt ?? receipt,
              prepared.phase == .prepared else { throw MainSubmissionRecoveryError.noPreparedAttempt }
        reload(allowHistoryCleanup: false)
        guard receipt == prepared, evidence == .definitelyUncommitted else {
            throw MainSubmissionRecoveryError.conflict
        }
        guard Self.interpretingAttempts.insert(prepared.attemptID).inserted else { throw IntentSubmissionError.busy }
        isSending = true
        defer {
            Self.interpretingAttempts.remove(prepared.attemptID)
            isSending = false
            reload(allowHistoryCleanup: false)
        }
        // No suspension from the final ownership check through the first
        // service write. Once started, every error follows ordinary recovery.
        var started: MainSubmissionReceipt?
        func beginExecution() throws {
            started = try begin(expecting: prepared)
        }

        navigationResult = try service.submitTaskThreadNavigation(prepared.message.content,
            userMessageID: prepared.messageID, at: prepared.createdAt, beforeWrite: beginExecution)
        if navigationResult == .notRequested {
            let enabled = prepared.interpretationMode.map { $0 == .onDevice } ?? aiEnabled
            _ = try await coordinator.submit(prepared.message.content, aiEnabled: enabled,
                                             useLocalConversation: prepared.interpretationMode == .localConversation,
                                             expectedClarification: expectedClarification,
                                             expectedRecommendation: expectedRecommendation,
                                             expectedFocusedTaskID: expectedFocusedTaskID, namedCompletion: prepared.mutationAuthority(allowNewReminder: allowNewReminder),
                                             userMessageID: prepared.messageID, submittedAt: prepared.createdAt,
                                             beforeWrite: beginExecution)
        }
        guard let started else { throw MainSubmissionRecoveryError.conflict }
        try finish(started)
    }

    private func begin(expecting prepared: MainSubmissionReceipt) throws -> MainSubmissionReceipt {
        reload(allowHistoryCleanup: false)
        guard evidence == .definitelyUncommitted, var next = receipt, next == prepared else {
            throw MainSubmissionRecoveryError.noPreparedAttempt
        }
        try Task.checkCancellation()
        let prior = next
        next.phase = .started
        do { try receipts.replace(next, expecting: prior) }
        catch { reload(allowHistoryCleanup: false); throw error }
        receipt = next
        evidence = .unknown
        isSending = true
        navigationResult = .notRequested
        return next
    }

    private func navigate(_ started: MainSubmissionReceipt) throws -> Bool {
        navigationResult = try service.submitTaskThreadNavigation(started.message.content,
            userMessageID: started.messageID, at: started.createdAt)
        return navigationResult != .notRequested
    }

    private func finish(_ started: MainSubmissionReceipt) throws {
        guard try started.matchesStoredInput(service.exactMessage(id: started.messageID)) else {
            throw MainSubmissionRecoveryError.conflict
        }
        var returned = started
        returned.phase = .returned
        try receipts.replace(returned, expecting: started)
        receipt = returned
    }
}
