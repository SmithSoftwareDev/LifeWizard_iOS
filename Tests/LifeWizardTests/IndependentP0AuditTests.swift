import Foundation
import XCTest
@testable import LifeWizard

private enum PortableStorageError: Error { case unavailable }

// Independent audit probes. Production files are unchanged.
@MainActor
final class IndependentP0AuditTests: XCTestCase {
    private func fixture(provider: (any IntentProvider)? = nil) throws -> AuditFixture {
        let directory = try canonicalTestTemporaryDirectory().appendingPathComponent("Independent-P0-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return AuditFixture(directory: directory, provider: provider)
    }

    func testRecoveredWithinOneCheckMustNotOfferCommittedTextAsNewSubmission() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic audit Alpha"; f.model.send()
        let old = try XCTUnwrap(f.store.read())
        let restarted = f.reopen()
        f.repository.failNextExact = true // First reconciliation fails, presentation read succeeds.
        restarted.checkRecovery()
        XCTAssertEqual(f.repository.exactFailures, 1)
        XCTAssertEqual(restarted.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertTrue(restarted.input.isEmpty || restarted.recovery.blocksOtherWrites,
                      "No new edit: restored committed text must not be offered to Send")
        restarted.send() // Exactly the enabled native Send path; no new typing.
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [old.messageID],
                       "Old restored input must not acquire a fresh submission UUID")
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testReceiptReadRecoversWithinCheckWithoutOfferingOldInputToSend() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic audit Beta"; f.model.send()
        let old = try XCTUnwrap(f.store.read())
        let restarted = f.reopen() // Learns retained text during construction.
        f.io.failNextRead = true
        restarted.checkRecovery()
        XCTAssertEqual(f.io.readFailures, 1)
        XCTAssertEqual(restarted.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertTrue(restarted.input.isEmpty || restarted.recovery.blocksOtherWrites)
        restarted.send()
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [old.messageID])
    }

    func testExplicitEqualTextEditsStayDistinctAfterRestoration() throws {
        for replacement in ["Add synthetic audit Gamma", "  Add synthetic audit Gamma\n"] {
            let f = try fixture()
            f.model.load(); f.model.input = "Add synthetic audit Gamma"; f.model.send()
            let restarted = f.reopen()
            f.repository.failExact = true
            restarted.checkRecovery()
            XCTAssertEqual(restarted.input, "Add synthetic audit Gamma")
            restarted.input = ""; restarted.input = replacement
            f.repository.failExact = false
            let bytes = try Data(contentsOf: f.store.url), messages = f.repository.base.messages
            for _ in 0..<5 { restarted.checkRecovery() }
            XCTAssertEqual(restarted.input, replacement)
            XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
            XCTAssertEqual(f.repository.base.messages, messages)
        }
    }

    func testRestoredCommittedInboxNextMustNotAdvanceSessionAgain() throws {
        let f = try fixture()
        for title in ["Synthetic first", "Synthetic second", "Synthetic third"] {
            _ = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: title))
        }
        f.model.load(); f.model.input = "Start Inbox triage"; f.model.send()
        f.model.input = "Next Inbox task"; f.model.send()
        let session = try XCTUnwrap(f.repository.base.session.guidedInboxSession)
        XCTAssertEqual(session.visitedTaskIDs.count, 2)
        let tasks = f.tasks.tasks, messages = f.repository.base.messages, bytes = try Data(contentsOf: f.store.url)
        let restarted = f.reopen()
        f.repository.failNextExact = true
        restarted.checkRecovery()
        // Inspection itself is read-only; the unsafe state is offered by its result.
        XCTAssertEqual(f.repository.base.session.guidedInboxSession, session)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertFalse(restarted.recovery.blocksOtherWrites)
        XCTAssertFalse(restarted.navigationNeedsReload)
        XCTAssertEqual(restarted.input, "") // Final evidence consumes this origin, not a new edit.
        restarted.send() // User presses the enabled Send, without typing a new request.
        XCTAssertEqual(f.repository.base.session.guidedInboxSession, session,
                       "An old restored Next command must not advance the current cursor")
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.tasks.tasks, tasks) // No task-table mutation in this specific example.
    }

    func testRecoveryAcrossSeparateChecksConsumesOnlyRestoredOrigin() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic origin control"; f.model.send()
        let restarted = f.reopen(), messages = f.repository.base.messages
        f.repository.failExact = true
        restarted.checkRecovery()
        XCTAssertEqual(restarted.input, "Add synthetic origin control")
        XCTAssertTrue(restarted.recovery.blocksOtherWrites)
        f.repository.failExact = false
        restarted.checkRecovery()
        XCTAssertEqual(restarted.input, "")
        XCTAssertFalse(restarted.recovery.blocksOtherWrites)
        XCTAssertEqual(f.repository.base.messages, messages)
    }

    func testNativeInferenceEntryReplaysOldCaptureAfterLegitimateRename() async throws {
        let provider = QueuedIntentTestProvider(), f = try fixture(provider: provider)
        f.model.load(); f.model.input = "Add synthetic original capture"
        let first = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await first.value // Deterministic capture takes the normal non-inference route.
        let original = try XCTUnwrap(f.tasks.tasks.first)
        var editedDraft = original.draft
        editedDraft.title = "Synthetic renamed by editor"
        let edited = try TaskService(repository: f.tasks).update(original, from: editedDraft)
        XCTAssertEqual(f.tasks.tasks, [edited])
        let old = try XCTUnwrap(f.store.read())
        let restarted = ConversationViewModel(service: f.service, intentProvider: provider, receiptStore: f.store)
        f.repository.failNextExact = true
        restarted.checkRecovery()
        XCTAssertEqual(f.tasks.tasks, [edited]) // Check itself did not write.
        XCTAssertFalse(restarted.recovery.blocksOtherWrites)
        XCTAssertEqual(restarted.input, "")
        let replay = restarted.sendWithOptionalInference(aiEnabled: true)
        await replay?.value // Rejection before starting a Task is also a safe outcome.
        XCTAssertEqual(f.tasks.tasks, [edited], "Restored old capture must not create another task after an editor rename")
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [old.messageID])
    }

    func testMutationBoundaryRejectsUnchangedOriginWithoutPresentationRefresh() async throws {
        for optional in [false, true] {
            let f = try fixture(provider: QueuedIntentTestProvider())
            f.model.load()
            try f.model.recovery.prepareForComposer("Add synthetic shared origin")
            f.model.checkRecovery() // Restore/bind prepared origin.
            let other = f.reopen(); other.checkRecovery(); other.send()
            f.model.recovery.reload() // Updates evidence but deliberately bypasses composer projection.
            XCTAssertEqual(f.model.input, "Add synthetic shared origin")
            XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
            let rows = f.repository.base.messages, tasks = f.tasks.tasks, bytes = try Data(contentsOf: f.store.url)
            for _ in 0..<3 {
                if optional { await f.model.sendWithOptionalInference(aiEnabled: true)?.value }
                else { f.model.send() }
            }
            XCTAssertEqual(f.repository.base.messages, rows)
            XCTAssertEqual(f.tasks.tasks, tasks)
            XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
            XCTAssertEqual(f.model.input, "")
        }
    }

    func testNewEqualTextEditAfterRecoveryRemainsIndependentlySendable() async throws {
        let f = try fixture(provider: QueuedIntentTestProvider())
        f.model.load(); f.model.input = "Add synthetic intentional repeat"; f.model.send()
        let task = try XCTUnwrap(f.tasks.tasks.first), old = try XCTUnwrap(f.store.read())
        var draft = task.draft; draft.title = "Synthetic edited original"
        _ = try TaskService(repository: f.tasks).update(task, from: draft)
        let restarted = ConversationViewModel(service: f.service, intentProvider: QueuedIntentTestProvider(), receiptStore: f.store)
        f.repository.failNextExact = true; restarted.checkRecovery()
        XCTAssertEqual(restarted.input, "")
        restarted.input = old.originalText // Genuine new editor identity, equal bytes.
        restarted.checkRecovery()
        XCTAssertEqual(restarted.input, old.originalText)
        await restarted.sendWithOptionalInference(aiEnabled: true)?.value
        XCTAssertEqual(f.tasks.tasks.count, 2)
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.count, 2)
        XCTAssertNotEqual(try f.store.read()?.attemptID, old.attemptID)
        XCTAssertEqual(restarted.input, "")
    }

    func testFinalReadFailureAfterCommittedObservationKeepsGateClosed() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic failure reversal"; f.model.send()
        let restarted = f.reopen()
        f.repository.failExact = true; restarted.checkRecovery()
        XCTAssertFalse(restarted.input.isEmpty)
        f.repository.failExact = false
        f.repository.failExactAt = f.repository.exactReads + 2
        let messages = f.repository.base.messages, tasks = f.tasks.tasks, bytes = try Data(contentsOf: f.store.url)
        restarted.checkRecovery() // First read committed; final read fails.
        XCTAssertEqual(restarted.recovery.evidence, .unknown)
        XCTAssertTrue(restarted.recovery.blocksOtherWrites)
        XCTAssertEqual(restarted.recovery.recoverableText, "Add synthetic failure reversal")
        restarted.send()
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }

    func testFinalCommittedObservationConsumesOriginEvenIfPresentationFails() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic presentation fault"; f.model.send()
        let restarted = f.reopen(), bytes = try Data(contentsOf: f.store.url)
        f.repository.failNextExact = true; f.repository.failRecent = true
        restarted.checkRecovery()
        XCTAssertNotNil(restarted.errorMessage)
        XCTAssertEqual(restarted.input, "")
        XCTAssertEqual(restarted.recovery.recoverableText, "Add synthetic presentation fault")
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testOrdinaryLoadAlsoConsumesFinalCommittedOrigin() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic ordinary reload"; f.model.send()
        let restarted = f.reopen(), messages = f.repository.base.messages
        f.repository.failNextExact = true
        restarted.load()
        XCTAssertEqual(restarted.input, "")
        for _ in 0..<3 { restarted.load(); restarted.send() }
        XCTAssertEqual(f.repository.base.messages, messages)
    }

    func testContinuingPreparationRequiresBothExactIdentityFields() throws {
        let f = try fixture(), text = "Synthetic prepared identity"
        try f.model.recovery.prepareForComposer(text)
        let r = try XCTUnwrap(f.store.read()), bytes = try Data(contentsOf: f.store.url)
        XCTAssertThrowsError(try f.model.recovery.prepareForComposer(text,
            continuingSubmission: (r.attemptID, UUID())))
        XCTAssertThrowsError(try f.model.recovery.prepareForComposer(text,
            continuingSubmission: (UUID(), r.messageID)))
        try f.model.recovery.prepareForComposer(text, continuingSubmission: (r.attemptID, r.messageID))
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
    }

    func testBoundDraftSurvivesUnavailablePreparationReadWithoutNewAttempt() throws {
        let f = try fixture(), text = "  Add synthetic prepared input\n"
        f.model.load(); try f.model.recovery.prepareForComposer(text); f.model.checkRecovery()
        let r = try f.store.read(), bytes = try Data(contentsOf: f.store.url)
        f.io.failNextRead = true
        f.model.send()
        XCTAssertEqual(f.model.input, text)
        XCTAssertEqual(try f.store.read(), r)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        f.model.checkRecovery(); f.model.send()
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testMissingBoundReceiptCannotBecomeFreshPreparation() throws {
        let f = try fixture(), text = "Synthetic missing preparation"
        f.model.load(); try f.model.recovery.prepareForComposer(text); f.model.checkRecovery()
        try FileManager.default.removeItem(at: f.store.url)
        for _ in 0..<3 { f.model.checkRecovery(); f.model.send() }
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertNil(try f.store.read())
    }

    func testDuplicateExactMessageIdentityFailsClosedAndCopyRetainsInput() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic duplicate control"; f.model.send()
        let receipt = try XCTUnwrap(f.store.read())
        f.repository.base.messages.append(receipt.message)
        let bytes = try Data(contentsOf: f.store.url), messages = f.repository.base.messages, tasks = f.tasks.tasks
        let restarted = f.reopen()
        for _ in 0..<3 { restarted.checkRecovery(); restarted.send() }
        XCTAssertEqual(restarted.recovery.evidence, .unknown)
        XCTAssertTrue(restarted.recovery.blocksOtherWrites)
        var copied = ""
        restarted.copyRecoveryText { copied = $0; return true }
        XCTAssertEqual(copied, receipt.originalText)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.tasks.tasks, tasks)
    }

    func testCancelledInferenceLateResultAndRepeatedInspectionCannotExecute() async throws {
        let provider = QueuedIntentTestProvider(), f = try fixture(provider: provider)
        let original = "Could you recommend one suitable task?"
        f.model.load(); f.model.input = original
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(original)
        f.model.checkRecovery()
        XCTAssertTrue(f.model.recoveryCheckFeedback?.contains("not started") == true)
        f.model.cancelInference()
        f.model.input = "A different unsaved synthetic draft"
        for _ in 0..<3 { f.model.checkRecovery() }
        await provider.resume(original, with: IntentCandidate(kind: .nextAction))
        await sending.value
        XCTAssertEqual(f.model.input, "A different unsaved synthetic draft")
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertEqual(try f.store.read()?.phase, .prepared)
    }

    func testCopyPreferenceAcrossEveryReceiptWriteFailureBoundary() throws {
        for phase in [MainSubmissionReceipt.Phase.prepared, .started, .returned] {
            for after in [false, true] {
                let f = try fixture()
                f.model.load(); f.model.input = "Add synthetic previous"; f.model.send()
                let new = "  Add synthetic current \n"
                f.io.failPhase = phase; f.io.failAfterCommit = after
                f.model.input = new; f.model.send()
                var copy = "untouched"
                f.model.copyRecoveryText { copy = $0; return true }
                XCTAssertEqual(copy, new, "phase=\(phase), after=\(after)")
                let expectedSource = f.model.input.isEmpty ? "Retained request" : "Current draft"
                XCTAssertTrue(f.model.recoveryCopyFeedback?.hasPrefix(expectedSource) == true)
                XCTAssertFalse(copy.contains("previous"))
            }
        }
    }

    func testCopyWhitespaceFailureAndEmptySourcePreserveEvidence() throws {
        let f = try fixture()
        f.model.load(); f.model.input = " \n\t "
        var copied: String?
        f.model.copyRecoveryText { copied = $0; return false }
        XCTAssertEqual(copied, " \n\t ")
        XCTAssertTrue(f.model.recoveryCopyFeedback?.contains("could not be copied") == true)
        XCTAssertEqual(f.model.input, " \n\t ")
        f.model.input = ""
        var writes = 0
        f.model.copyRecoveryText { _ in writes += 1; return true }
        XCTAssertEqual(writes, 0)
        XCTAssertTrue(f.model.recoveryCopyFeedback?.contains("Nothing was copied") == true)
        XCTAssertNil(try f.store.read())
    }

    func testInspectionReadOnlyPhaseMatrixIncludesOversizedClarification() throws {
        for phase in [MainSubmissionReceipt.Phase.prepared, .started, .returned, .deletingHistory] {
            for match in [false, true] {
                let f = try fixture()
                let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Synthetic retained task"))
                var r = MainSubmissionReceipt(scopeID: f.store.scopeID, originalText: "Synthetic request", createdAt: Date())
                r.phase = phase
                try f.store.replace(r, expecting: nil)
                if match { try f.repository.base.save(r.message) }
                let clarification = ConversationClarification(sourceText: "Synthetic choice", intent: .complete,
                    candidates: (0...ConversationClarification.maximumCandidateCount).map { _ in ClarificationCandidate(task: task) }, createdAt: Date())
                f.repository.base.session.activeClarification = clarification
                let bytes = try Data(contentsOf: f.store.url), session = f.repository.base.session, messages = f.repository.base.messages
                let rw = f.io.writes, cw = f.repository.writes
                for _ in 0..<4 { f.model.checkRecovery() }
                XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
                XCTAssertEqual(f.repository.base.session, session)
                XCTAssertEqual(f.repository.base.messages, messages)
                XCTAssertEqual(f.repository.writes, cw)
                XCTAssertEqual(f.io.writes, rw)
                XCTAssertEqual(f.tasks.tasks, [task])
                XCTAssertNil(f.model.activeClarification)
                if phase != .returned || !match { XCTAssertTrue(f.model.recovery.blocksOtherWrites) }
            }
        }
    }

    func testPresentationFailureCannotRetireExpiredClarification() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic existing task"; f.model.send()
        let task = try XCTUnwrap(f.tasks.tasks.first)
        let clarification = ConversationClarification(sourceText: "Synthetic", intent: .complete,
            candidates: [ClarificationCandidate(task: task)], createdAt: Date(timeIntervalSince1970: 1))
        f.repository.base.session.activeClarification = clarification
        f.repository.failRecent = true
        let writes = f.repository.writes, bytes = try Data(contentsOf: f.store.url)
        f.model.checkRecovery()
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertTrue(f.model.recoveryCheckFeedback?.contains("could not be refreshed") == true)
        XCTAssertEqual(f.repository.base.session.activeClarification, clarification)
        f.repository.failRecent = false
        f.model.checkRecovery()
        XCTAssertNil(f.model.errorMessage)
        XCTAssertEqual(f.repository.base.session.activeClarification, clarification)
        XCTAssertEqual(f.repository.writes, writes)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }

    func testWrongScopeAndUnreadableReceiptNeverUnlockOrOverwrite() throws {
        let f = try fixture()
        var wrong = MainSubmissionReceipt(scopeID: UUID(), originalText: "Synthetic other scope", createdAt: Date())
        wrong.phase = .returned
        let bytes = try JSONEncoder().encode(wrong)
        try bytes.write(to: f.store.url)
        f.model.input = "Synthetic unsaved new text"
        for _ in 0..<4 { f.model.checkRecovery(); f.model.send() }
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertEqual(f.model.input, "Synthetic unsaved new text")
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
    }

    func testKnownMissingReceiptAndHistoryCleanupRemainReadOnly() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic retained"; f.model.send()
        let old = try XCTUnwrap(f.store.read())
        var marker = old; marker.phase = .deletingHistory
        try f.store.replace(marker, expecting: old)
        f.model.checkRecovery() // Observe marker without cleanup.
        try FileManager.default.removeItem(at: f.store.url) // Synthetic incomplete cleanup.
        f.repository.base.messages = []
        let writes = f.io.writes, conversationWrites = f.repository.writes
        for _ in 0..<4 { f.model.checkRecovery() }
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertEqual(f.model.recovery.recoveryIssue, .historyCleanupPending)
        XCTAssertEqual(f.io.writes, writes)
        XCTAssertEqual(f.repository.writes, conversationWrites)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testUserMessageCommitThenErrorRetainsStartedIdentityAndCannotReplay() throws {
        let f = try fixture()
        f.model.load(); f.repository.throwAfterUser = true
        f.model.input = "Add synthetic must not execute"; f.model.send()
        XCTAssertEqual(f.repository.userCommits, 1)
        let old = try XCTUnwrap(f.store.read()), bytes = try Data(contentsOf: f.store.url)
        XCTAssertEqual(old.phase, .started)
        XCTAssertEqual(f.repository.base.messages, [old.message])
        f.repository.throwAfterUser = false
        let restarted = f.reopen()
        for _ in 0..<5 { restarted.checkRecovery(); restarted.send() }
        XCTAssertEqual(restarted.recovery.evidence, .inputCommitted(processingReturned: false))
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertEqual(f.repository.base.messages, [old.message])
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }

    func testAnotherModelCompletesPreparedReceiptWithoutReplayingRestoredDraft() throws {
        let f = try fixture()
        try f.model.recovery.prepareForComposer("Add synthetic shared preparation")
        f.model.checkRecovery()
        XCTAssertEqual(f.model.recovery.evidence, .definitelyUncommitted)
        let other = f.reopen(); other.checkRecovery(); other.send()
        let old = try XCTUnwrap(f.store.read()), bytes = try Data(contentsOf: f.store.url)
        for _ in 0..<3 { f.model.checkRecovery(); f.model.send() }
        XCTAssertEqual(f.model.input, "")
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [old.messageID])
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }
}

@MainActor private final class AuditIO {
    var failNextRead = false
    var readFailures = 0
    var failPhase: MainSubmissionReceipt.Phase?
    var failAfterCommit = false
    var writes = 0
}

@MainActor private final class AuditFixture {
    let tasks = PortableTaskRepository(tasks: [])
    let repository = AuditRepository()
    let io = AuditIO()
    let store: MainSubmissionReceiptStore
    let service: ConversationService
    let model: ConversationViewModel
    init(directory: URL, provider: (any IntentProvider)?) {
        let control = io
        var operations = MainSubmissionRecoveryIO.disk
        operations.read = { url in
            if control.failNextRead { control.failNextRead = false; control.readFailures += 1; throw PortableStorageError.unavailable }
            return try MainSubmissionRecoveryIO.disk.read(url)
        }
        operations.replace = { data, url in
            let phase = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data).phase
            if control.failPhase == phase && !control.failAfterCommit { throw PortableStorageError.unavailable }
            try data.write(to: url, options: .atomic)
            control.writes += 1
            if control.failPhase == phase && control.failAfterCommit { throw PortableStorageError.unavailable }
        }
        operations.remove = { url in control.writes += 1; try FileManager.default.removeItem(at: url) }
        store = MainSubmissionReceiptStore(directory: directory, scopeID: UUID(), io: operations)
        service = ConversationService(taskService: TaskService(repository: tasks), repository: repository, submissionPolicy: .routineOnSubmission)
        model = ConversationViewModel(service: service, intentProvider: provider, receiptStore: store)
    }
    func reopen() -> ConversationViewModel {
        ConversationViewModel(service: ConversationService(taskService: TaskService(repository: tasks), repository: repository,
            submissionPolicy: .routineOnSubmission), receiptStore: store)
    }
}

@MainActor private final class AuditRepository: ConversationRepository {
    let base = PortableConversationRepository()
    var failNextExact = false
    var failExact = false
    var failExactAt: Int?
    var exactReads = 0
    var exactFailures = 0
    var failRecent = false
    var throwAfterUser = false
    var userCommits = 0
    var writes = 0
    func fetchMessage(id: UUID) throws -> ConversationMessage? {
        exactReads += 1
        if failNextExact || failExact || failExactAt == exactReads { failNextExact = false; exactFailures += 1; throw PortableStorageError.unavailable }
        return try base.fetchMessage(id: id)
    }
    func fetchMessages() throws -> [ConversationMessage] { try base.fetchMessages() }
    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] {
        if failRecent { throw PortableStorageError.unavailable }
        return try base.fetchRecentMessages(limit: limit)
    }
    func fetchSession() throws -> CapacityContext { try base.fetchSession() }
    func save(_ message: ConversationMessage) throws {
        try base.save(message); writes += 1
        if message.role == .user { userCommits += 1; if throwAfterUser { throw PortableStorageError.unavailable } }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws { try base.save(message, session: session); writes += 1 }
    func saveSession(_ context: CapacityContext) throws { try base.saveSession(context); writes += 1 }
    func deleteAll() throws { try base.deleteAll(); writes += 1 }
    func deleteAll(session: CapacityContext) throws { try base.deleteAll(session: session); writes += 1 }
}
