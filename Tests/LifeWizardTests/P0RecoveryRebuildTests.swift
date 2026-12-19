import Foundation
import XCTest
@testable import LifeWizard

/// Real production services, disk receipts, and deterministic storage-boundary
/// faults. Reconstructed models retain portable repository rows, not SwiftData.
@MainActor
final class P0RecoveryRebuildTests: XCTestCase {
    private func fixture(provider: (any IntentProvider)? = nil, durableDrafts: Bool = false) throws -> P0RebuildFixture {
        let directory = try canonicalTestTemporaryDirectory().appendingPathComponent("P0-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return P0RebuildFixture(directory: directory, provider: provider, durableDrafts: durableDrafts)
    }

    func testNeverSubmittedDraftSurvivesReconstructionWithoutReceiptOrWrites() throws {
        let f = try fixture(durableDrafts: true)
        let text = "  Synthetic unsubmitted draft e\u{301} \n"
        f.model.load()
        f.model.editInput(text, from: f.model.inputFieldGeneration)
        f.model.load()
        XCTAssertEqual(Array(f.model.input.utf8), Array(text.utf8))
        let reopened = f.reopen()
        reopened.load()
        XCTAssertEqual(Array(reopened.input.utf8), Array(text.utf8))
        XCTAssertNil(try f.store.read())
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testCompetingDraftEditsCannotOverwriteSendOrClearNewerDraft() throws {
        let f = try fixture(durableDrafts: true)
        f.model.load()
        f.model.input = "Add synthetic original"
        let stale = f.reopen()
        stale.load()
        f.model.input = "Add synthetic updated"
        stale.input = "Add synthetic stale"
        XCTAssertNotNil(stale.draftStorageIssue)
        stale.send()
        XCTAssertNil(try f.store.read())
        XCTAssertEqual(f.repository.writes, 0)
        stale.input = ""
        let latest = f.reopen()
        latest.load()
        XCTAssertEqual(latest.input, "Add synthetic updated")
        latest.input = ""
        let cleared = f.reopen()
        cleared.load()
        XCTAssertTrue(cleared.input.isEmpty)
        XCTAssertNil(try f.drafts?.read())
    }

    func testDraftStorageFailurePreservesVisibleTextAndPreventsStaleSend() throws {
        let f = try fixture(durableDrafts: true)
        f.model.load()
        f.model.input = "Add synthetic saved"
        f.fault.rejectDraft = true
        f.model.input = "Add synthetic unsaved"
        XCTAssertEqual(f.model.input, "Add synthetic unsaved")
        XCTAssertNotNil(f.model.draftStorageIssue)
        f.model.send()
        XCTAssertNil(try f.store.read())
        XCTAssertEqual(f.repository.writes, 0)
        f.fault.rejectDraft = false
        f.model.input = "Add synthetic final"
        XCTAssertNil(f.model.draftStorageIssue)
        f.fault.rejectDraftRemoval = true
        f.model.input = ""
        XCTAssertEqual(f.model.input, "Add synthetic final")
        XCTAssertNotNil(f.model.draftStorageIssue)
        let reopened = f.reopen()
        reopened.load()
        XCTAssertEqual(reopened.input, f.model.input)
    }

    func testInterruptedDraftHandoffRequiresExactReceiptAndOneExplicitRetry() throws {
        let f = try fixture(durableDrafts: true)
        f.model.load()
        let text = "Add synthetic handoff"
        f.model.input = text
        let draft = try XCTUnwrap(f.drafts?.read())
        f.fault.rejectDraftRemoval = true
        f.model.send()
        let receipt = try XCTUnwrap(f.store.read())
        XCTAssertEqual(receipt.attemptID, draft.id)
        XCTAssertEqual(receipt.phase, .prepared)
        XCTAssertEqual(try f.drafts?.read(), draft)
        XCTAssertEqual(f.repository.writes, 0)

        let reopened = f.reopen()
        reopened.load()
        XCTAssertEqual(reopened.input, text)
        XCTAssertEqual(reopened.recovery.evidence, .definitelyUncommitted)
        f.fault.rejectDraftRemoval = false
        reopened.send()
        XCTAssertNil(try f.drafts?.read())
        XCTAssertEqual(try f.store.read()?.attemptID, receipt.attemptID)
        XCTAssertEqual(f.tasks.tasks.count, 1)
        let final = f.reopen()
        final.load()
        XCTAssertTrue(final.input.isEmpty)
        let writes = f.repository.writes
        f.model.send()
        XCTAssertEqual(f.repository.writes, writes)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testUnrelatedEqualTextDraftCannotAdoptPreparedReceiptOrClearUncertainState() throws {
        let f = try fixture(durableDrafts: true)
        f.model.load()
        let text = "Add synthetic equal text"
        f.model.input = text
        let other = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        try other.prepareForComposer(text)
        let prepared = try XCTUnwrap(f.store.read())
        f.model.send()
        XCTAssertEqual(try f.store.read(), prepared)
        XCTAssertEqual(f.repository.writes, 0)
        var started = prepared
        started.phase = .started
        try f.store.replace(started, expecting: prepared)
        let reopened = f.reopen()
        reopened.load()
        XCTAssertEqual(reopened.input, text)
        XCTAssertEqual(reopened.recovery.evidence, .unknown)
        reopened.input = ""
        reopened.send()
        XCTAssertEqual(try f.store.read(), started)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testExactRetryPreservesNewerDraftEvenWhenItsTextMatches() async throws {
        let original = "Add synthetic retained task"
        for newer in ["Add synthetic new task", original] {
            let f = try fixture(provider: QueuedIntentTestProvider(), durableDrafts: true)
            f.model.load()
            f.model.input = original
            let queued = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: false))
            f.model.cancelInference()
            await queued.value
            f.model.input = "A genuine intervening edit"
            f.model.input = newer
            let saved = try XCTUnwrap(f.drafts?.read())
            let reopened = f.reopen(provider: QueuedIntentTestProvider())
            reopened.load()
            let shown = try XCTUnwrap(reopened.retryableReceipt)
            XCTAssertNotEqual(shown.attemptID, saved.id)

            await reopened.retryUnsentRequest(shown, aiEnabled: true)?.value

            XCTAssertEqual(reopened.input, newer)
            XCTAssertEqual(try f.drafts?.read(), saved)
            XCTAssertEqual(f.tasks.tasks.map { $0.title.lowercased() }, ["synthetic retained task"], "Only the retained request may execute")
            XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }, [shown.message])
            XCTAssertEqual(try f.store.read()?.phase, .returned)
            let writes = f.repository.writes
            f.model.checkRecovery()
            XCTAssertNil(f.model.retryUnsentRequest(shown, aiEnabled: false))
            XCTAssertEqual(f.repository.writes, writes)
            let after = f.reopen()
            after.load()
            XCTAssertEqual(after.input, newer)
        }
    }

    func testExactRetryRejectsUnavailableEvidenceAndReplacementReceipt() throws {
        let f = try fixture(durableDrafts: true)
        f.model.load()
        f.model.input = "Add synthetic retained task"
        f.fault.throwAfterPrepared = true
        f.model.send()
        f.fault.throwAfterPrepared = false
        let shown = try XCTUnwrap(f.model.retryableReceipt)
        let originalDraft = try XCTUnwrap(f.drafts?.read())

        f.repository.exactReadFails = true
        XCTAssertNil(f.model.retryUnsentRequest(shown, aiEnabled: false))
        XCTAssertEqual(f.model.recovery.evidence, .unknown)
        XCTAssertEqual(try f.store.read(), shown)
        XCTAssertEqual(try f.drafts?.read(), originalDraft)
        f.repository.exactReadFails = false

        let replacement = MainSubmissionReceipt(scopeID: shown.scopeID,
            originalText: shown.originalText, createdAt: shown.createdAt)
        try f.store.replace(replacement, expecting: shown)
        XCTAssertNil(f.model.retryUnsentRequest(shown, aiEnabled: false))
        XCTAssertEqual(try f.store.read(), replacement)
        XCTAssertEqual(try f.drafts?.read(), originalDraft)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testExactRetryRetiresInterruptedHandoffBeforeExecution() throws {
        let f = try fixture(durableDrafts: true)
        f.model.load()
        f.model.input = "Add synthetic retained task"
        f.fault.rejectDraftRemoval = true
        f.model.send()
        let reopened = f.reopen()
        reopened.load()
        let shown = try XCTUnwrap(reopened.retryableReceipt)
        reopened.retryUnsentRequest(shown, aiEnabled: false)
        XCTAssertEqual(try f.store.read(), shown)
        XCTAssertEqual(f.repository.writes, 0)

        f.fault.rejectDraftRemoval = false
        reopened.retryUnsentRequest(shown, aiEnabled: false)

        XCTAssertNil(try f.drafts?.read())
        XCTAssertEqual(try f.store.read()?.attemptID, shown.attemptID)
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }, [shown.message])
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(reopened.input, "")
    }

    func testPreSendFieldCallbacksCannotDetachInFlightDraftOrEnableSecondSend() async throws {
        let f = try fixture(provider: QueuedIntentTestProvider())
        f.model.load()
        let oldField = f.model.inputFieldGeneration
        let partial = "Add synthetic"
        let text = "Add synthetic audit example"
        f.model.editInput(partial, from: oldField)
        f.model.editInput(text, from: oldField)
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: false))
        XCTAssertTrue(f.model.isInferring)
        let original = try XCTUnwrap(f.store.read())

        // Re-deliver both values from the old binding before the send task runs.
        f.model.editInput(partial, from: oldField)
        f.model.editInput(text, from: oldField)
        await sending.value
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.model.input, "")
        XCTAssertEqual(f.model.recovery.recoverableText, text)
        let receiptBytes = try Data(contentsOf: f.store.url)

        let second = f.model.sendWithOptionalInference(aiEnabled: false)
        XCTAssertNil(second)
        await second?.value
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [original.messageID])
        XCTAssertEqual(try Data(contentsOf: f.store.url), receiptBytes)
        XCTAssertEqual(f.tasks.tasks.count, 1)

        // An intentional equal-text edit through the new field is a new draft.
        f.model.editInput(text, from: f.model.inputFieldGeneration)
        let repeated = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: false))
        await repeated.value
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.count, 2)
        XCTAssertNotEqual(try f.store.read()?.attemptID, original.attemptID)
        XCTAssertEqual(f.model.input, "")
    }

    func testLateFieldCallbackCannotReinsertSubmittedTaskAndDuplicateIt() async throws {
        let f = try fixture(provider: QueuedIntentTestProvider())
        f.model.load()
        let field = f.model.inputFieldGeneration
        let text = "  Add synthetic Alpha\n"
        f.model.editInput(text, from: field)
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: false))
        await sending.value
        XCTAssertEqual(f.model.input, "")
        XCTAssertFalse(f.model.recovery.showsRecoveryWarning)
        let receiptBytes = try Data(contentsOf: f.store.url)
        f.model.editInput(text, from: field)
        XCTAssertNil(f.model.sendWithOptionalInference(aiEnabled: false))
        XCTAssertEqual(f.model.input, "")
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(f.model.recovery.recoverableText, text)
        XCTAssertEqual(try Data(contentsOf: f.store.url), receiptBytes)
        f.model.editInput(text, from: f.model.inputFieldGeneration)
        XCTAssertEqual(f.model.input, text, "The new field may intentionally start an equal-text draft")
    }

    func testUnchangedFieldCallbackCannotInvalidateAsyncReadOnlySubmission() async throws {
        let provider = QueuedIntentTestProvider(), text = "Could you recommend one suitable task?"
        let f = try fixture(provider: provider)
        f.model.load()
        let field = f.model.inputFieldGeneration
        f.model.editInput(text, from: field)
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        f.model.editInput(text, from: field)
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        XCTAssertEqual(f.model.input, "")
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.model.recovery.recoverableText, text)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testUncertainSubmissionPreservesDraftAndBlocksReplay() throws {
        let f = try fixture()
        let text = "Add synthetic uncertain task"
        f.model.load()
        f.model.editInput(text, from: f.model.inputFieldGeneration)
        let oldField = f.model.inputFieldGeneration
        f.fault.throwAfterStarted = true
        f.model.send()
        f.model.editInput("Stale field callback", from: oldField)
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.model.recovery.showsRecoveryWarning)
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertEqual(try f.store.read()?.phase, .started)
        f.fault.throwAfterStarted = false
        f.model.send()
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
    }

    func testF1NewDraftWithOlderCommittedTextSurvivesReadRecovery() throws {
        let f = try fixture(), text = "Add synthetic Alpha"
        f.model.load(); f.model.input = text; f.model.send()
        XCTAssertEqual(f.model.input, "")
        let tasks = f.tasks.tasks, messages = f.repository.base.messages, bytes = try Data(contentsOf: f.store.url)
        f.model.input = text // A different edit, never submitted.
        f.repository.exactReadFails = true; f.model.load()
        XCTAssertEqual(f.model.recovery.evidence, .unknown)
        f.repository.exactReadFails = false; f.model.load()
        XCTAssertEqual(f.model.input, text)
        XCTAssertFalse(f.model.recovery.blocksOtherWrites)
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }

    func testF2CopyAfterPreparationFailureSelectsCurrentDraft() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic old input"; f.model.send()
        let bytes = try Data(contentsOf: f.store.url), tasks = f.tasks.tasks, messages = f.repository.base.messages
        let text = "  Add synthetic NEW draft\n"
        f.fault.rejectPrepared = true; f.model.input = text; f.model.send()
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertEqual(f.model.input, text)
        var copied = ""
        f.model.copyRecoveryText { copied = $0; return true }
        XCTAssertEqual(copied, text)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(f.repository.base.messages, messages)
    }

    func testF3CheckAgainDoesNotExpireClarificationAfterReadRecovers() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic Alpha"; f.model.send()
        let task = try XCTUnwrap(f.tasks.tasks.first)
        let expired = ConversationClarification(sourceText: "Complete synthetic item", intent: .complete,
            candidates: [ClarificationCandidate(task: task)], createdAt: Date(timeIntervalSinceReferenceDate: 1))
        f.repository.base.session.activeClarification = expired
        f.repository.exactReadFails = true; f.model.checkRecovery()
        let messages = f.repository.base.messages, writes = f.repository.writes, receiptWrites = f.fault.writes
        f.repository.exactReadFails = false
        for _ in 0..<3 { f.model.checkRecovery() }
        XCTAssertEqual(f.repository.base.session.activeClarification, expired)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.repository.writes, writes)
        XCTAssertEqual(f.fault.writes, receiptWrites)
        XCTAssertNil(f.model.activeClarification)
        XCTAssertEqual(f.tasks.tasks, [task])
    }

    func testAsyncCompletionCannotConsumeRecreatedEqualTextDraft() async throws {
        let provider = QueuedIntentTestProvider(), text = "Could you recommend one suitable task?"
        let f = try fixture(provider: provider)
        f.model.load(); f.model.input = text
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let newField = f.model.inputFieldGeneration
        f.model.editInput("", from: newField)
        f.model.editInput(text, from: newField)
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        XCTAssertEqual(f.model.input, text)
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testCancelledInferenceRejectsObsoleteFieldAndReopensForExplicitRetry() async throws {
        let provider = QueuedIntentTestProvider()
        let text = "Could you recommend one suitable task?"
        let f = try fixture(provider: provider)
        f.model.load()
        let oldField = f.model.inputFieldGeneration
        f.model.editInput(text, from: oldField)
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        XCTAssertEqual(try f.store.read()?.phase, .prepared)
        let receiptBytes = try Data(contentsOf: f.store.url)
        f.model.cancelInference()
        f.model.editInput("Stale field callback", from: oldField)
        await provider.resume(text, with: nil)
        await sending.value
        f.model.checkRecovery()

        let reopened = f.reopen()
        reopened.checkRecovery()
        XCTAssertEqual(reopened.recovery.evidence, .definitelyUncommitted)
        XCTAssertEqual(reopened.recovery.draftForExplicitSubmission, text)
        XCTAssertTrue(reopened.recovery.blocksOtherWrites)
        XCTAssertEqual(f.model.input, text)
        XCTAssertEqual(reopened.recovery.recoverableText, text)
        XCTAssertEqual(try Data(contentsOf: f.store.url), receiptBytes)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        let messages = f.repository.base.messages
        reopened.send()
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testProviderReturningAfterReceiptReplacementCannotAdoptSameTextRetry() async throws {
        let provider = QueuedIntentTestProvider(), text = "Could you recommend one suitable task?"
        let f = try fixture(provider: provider)
        f.model.load()
        f.model.input = text
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let original = try XCTUnwrap(f.store.read())
        // Inject a different durable owner at the storage boundary while the
        // first provider is off-actor. Both requests have identical text.
        var replacement = MainSubmissionReceipt(scopeID: original.scopeID, originalText: text, createdAt: original.createdAt)
        replacement.interpretationMode = .onDevice
        try f.store.replace(replacement, expecting: original)
        f.model.recovery.reload()
        let bytes = try Data(contentsOf: f.store.url)
        let writes = f.fault.writes
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.fault.writes, writes)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testOptionalSendCannotReconcileAnotherPendingHistoryDeletion() async throws {
        let f = try fixture(provider: QueuedIntentTestProvider())
        f.model.load()
        f.model.input = "Add synthetic original"
        f.model.send()
        let prior = try XCTUnwrap(f.store.read())
        var pending = prior
        pending.phase = .deletingHistory
        try f.store.replace(pending, expecting: prior)
        let bytes = try Data(contentsOf: f.store.url)
        let writes = f.fault.writes
        let messages = f.repository.base.messages
        let tasks = f.tasks.tasks
        f.model.input = "Add synthetic second"
        let request = f.model.sendWithOptionalInference(aiEnabled: true)
        XCTAssertNil(request)
        await request?.value
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.fault.writes, writes)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
    }

    func testCancellationBeforeColdSendCannotRetireExpiredClarification() async throws {
        let f = try fixture(provider: QueuedIntentTestProvider())
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Synthetic choice"))
        let expired = ConversationClarification(sourceText: "Complete synthetic item", intent: .complete,
            candidates: [ClarificationCandidate(task: task)], createdAt: Date(timeIntervalSinceReferenceDate: 1))
        f.repository.base.session.activeClarification = expired
        f.model.input = "Could you recommend one suitable task?"
        let queued = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        f.model.cancelInference()
        await queued.value
        XCTAssertEqual(f.repository.base.session.activeClarification, expired)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertEqual(f.tasks.tasks, [task])
        XCTAssertEqual(try f.store.read()?.phase, .prepared)
    }

    func testInferenceRechecksExactHistoryBeforeStartedAndPreservesUncertainRead() async throws {
        let provider = QueuedIntentTestProvider(), text = "Could you recommend one suitable task?"
        let f = try fixture(provider: provider)
        f.model.load()
        f.model.input = text
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let prepared = try XCTUnwrap(f.store.read())
        let bytes = try Data(contentsOf: f.store.url)
        f.repository.exactReadFails = true
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        let reopened = f.reopen()
        reopened.checkRecovery()
        XCTAssertEqual(reopened.recovery.evidence, .unknown)
        XCTAssertTrue(reopened.recovery.blocksOtherWrites)
        XCTAssertNil(reopened.recovery.draftForExplicitSubmission)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(prepared.phase, .prepared)
        f.repository.exactReadFails = false
        reopened.checkRecovery()
        XCTAssertEqual(reopened.recovery.evidence, .definitelyUncommitted)
        XCTAssertEqual(reopened.recovery.receipt, prepared)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testCancelledInferenceRejectsObsoleteFieldAndRetainsUncertainReceiptAcrossReopen() async throws {
        let provider = QueuedIntentTestProvider(), text = "Could you recommend one suitable task?"
        let f = try fixture(provider: provider)
        f.model.load()
        let oldField = f.model.inputFieldGeneration
        f.model.editInput(text, from: oldField)
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let prepared = try XCTUnwrap(f.store.read())
        // Simulate interruption after the real started replacement, followed
        // by lost acknowledgment. This remains genuine execution uncertainty.
        f.fault.onStarted = { [weak model = f.model] in model?.cancelInference() }
        f.fault.throwAfterStarted = true
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        XCTAssertTrue(sending.isCancelled)
        f.model.editInput("Stale field callback", from: oldField)
        XCTAssertEqual(f.model.input, text)
        let started = try XCTUnwrap(f.store.read())
        XCTAssertEqual(started.phase, .started)
        XCTAssertEqual(started.attemptID, prepared.attemptID)
        let bytes = try Data(contentsOf: f.store.url)
        f.fault.throwAfterStarted = false
        let reopened = f.reopen(provider: provider)
        for _ in 0..<2 {
            reopened.checkRecovery()
            XCTAssertEqual(reopened.recovery.evidence, .unknown)
            XCTAssertTrue(reopened.recovery.blocksOtherWrites)
            XCTAssertNil(reopened.recovery.draftForExplicitSubmission)
            XCTAssertNil(reopened.sendWithOptionalInference(aiEnabled: true))
        }
        XCTAssertEqual(reopened.input, text)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.repository.writes, 0)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testReceiptCommitThenReportingErrorReconcilesWithoutReplay() throws {
        let f = try fixture()
        f.fault.throwAfterReturned = true
        f.model.load(); f.model.input = "Add synthetic Alpha"; f.model.send()
        XCTAssertEqual(try f.store.read()?.phase, .returned)
        XCTAssertEqual(f.tasks.tasks.count, 1)
        let reopened = f.reopen(), messages = f.repository.base.messages, tasks = f.tasks.tasks
        for _ in 0..<3 { reopened.checkRecovery(); reopened.send() }
        XCTAssertFalse(reopened.recovery.blocksOtherWrites)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.tasks.tasks, tasks)
    }

    func testPreparedCommitThenErrorRetainsExactInputAcrossReconstruction() throws {
        let f = try fixture(), text = "  Add synthetic prepared item\n"
        f.fault.throwAfterPrepared = true
        f.model.load(); f.model.input = text; f.model.send()
        XCTAssertEqual(try f.store.read()?.phase, .prepared)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.checkRecovery() }
        XCTAssertEqual(reopened.input, text)
        XCTAssertEqual(reopened.recovery.evidence, .definitelyUncommitted)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        f.fault.throwAfterPrepared = false
        reopened.send()
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(reopened.input, "")
    }

    func testStartedCommitThenThrowRemainsBlockedAfterRestart() throws {
        let f = try fixture(), text = "Add synthetic blocked item"
        f.fault.throwAfterStarted = true
        f.model.load(); f.model.input = text; f.model.send()
        XCTAssertEqual(try f.store.read()?.phase, .started)
        let reopened = f.reopen(), bytes = try Data(contentsOf: f.store.url)
        for _ in 0..<3 { reopened.checkRecovery(); reopened.send() }
        XCTAssertEqual(reopened.input, text)
        XCTAssertTrue(reopened.recovery.blocksOtherWrites)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }

    func testCopyReportsSourceAndRetainsBothDifferentTexts() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic retained input"; f.model.send()
        f.model.input = "  synthetic current draft\n"
        var copy = ""
        f.model.copyRecoveryText { copy = $0; return true }
        XCTAssertEqual(copy, f.model.input)
        XCTAssertTrue(f.model.recoveryCopyFeedback?.contains("Current draft") == true)
        f.model.copyRetainedRecoveryText { copy = $0; return true }
        XCTAssertEqual(copy, f.model.recovery.recoverableText)
        XCTAssertTrue(f.model.recoveryCopyFeedback?.contains("Retained request") == true)
        f.model.copyRecoveryText { _ in false }
        XCTAssertTrue(f.model.recoveryCopyFeedback?.contains("could not be copied") == true)
        XCTAssertEqual(f.model.input, "  synthetic current draft\n")
    }

    func testEmptyAndMalformedSourcesNeverInvokeClipboardWriter() throws {
        let f = try fixture()
        let bytes = Data("synthetic invalid JSON".utf8)
        try bytes.write(to: f.store.url)
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.checkRecovery() }
        reopened.copyRecoveryText { _ in XCTFail("Do not overwrite clipboard with empty source"); return true }
        reopened.copyRetainedRecoveryText { _ in XCTFail("No verified receipt text exists"); return true }
        XCTAssertTrue(reopened.recoveryCopyFeedback?.contains("Nothing was copied") == true)
        XCTAssertTrue(reopened.recovery.blocksOtherWrites)
        XCTAssertTrue(reopened.recovery.supportSummary.contains("invalidReceipt"))
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }

    func testUnavailableReceiptRecoversToReturnedWithoutMutation() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic Alpha"; f.model.send()
        let tasks = f.tasks.tasks, messages = f.repository.base.messages
        f.fault.failRead = true
        let reopened = f.reopen()
        reopened.checkRecovery()
        XCTAssertTrue(reopened.recovery.blocksOtherWrites)
        XCTAssertTrue(reopened.recovery.supportSummary.contains("receiptReadFailed"))
        f.fault.failRead = false
        let writes = f.fault.writes, repositoryWrites = f.repository.writes
        for count in 2...4 {
            reopened.checkRecovery()
            XCTAssertTrue(reopened.recoveryCheckFeedback?.contains("Check \(count) completed") == true)
        }
        XCTAssertFalse(reopened.recovery.blocksOtherWrites)
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.fault.writes, writes)
        XCTAssertEqual(f.repository.writes, repositoryWrites)
    }

    func testCheckAgainCannotPerformPendingHistoryMetadataCleanup() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic Alpha"; f.model.send()
        let prior = try XCTUnwrap(f.store.read())
        var marker = prior; marker.phase = .deletingHistory
        try f.store.replace(marker, expecting: prior)
        // Test both a deletion that did not execute, and one that committed.
        for empty in [false, true] {
            if empty { try f.repository.base.deleteAll() }
            let bytes = try Data(contentsOf: f.store.url), writes = f.fault.writes, repositoryWrites = f.repository.writes
            for _ in 0..<3 { f.model.checkRecovery() }
            XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
            XCTAssertEqual(f.fault.writes, writes)
            XCTAssertEqual(f.repository.writes, repositoryWrites)
            XCTAssertEqual(f.model.recovery.evidence, .unknown)
            XCTAssertTrue(f.model.recovery.blocksOtherWrites)
            XCTAssertEqual(f.tasks.tasks.count, 1)
        }
    }

    func testPairedCommitThenErrorNeverRepeatsSessionTransition() throws {
        let f = try fixture()
        _ = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Synthetic Inbox seed"))
        f.repository.throwAfterPair = true
        f.model.load(); f.model.input = "Start Inbox triage"; f.model.send()
        XCTAssertGreaterThan(f.repository.pairedWrites, 0)
        XCTAssertNotNil(f.repository.base.session.guidedInboxSession)
        XCTAssertEqual(try f.store.read()?.phase, .started)
        let session = f.repository.base.session, messages = f.repository.base.messages, writes = f.repository.writes
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.checkRecovery(); reopened.send() }
        XCTAssertEqual(reopened.recovery.evidence, .inputCommitted(processingReturned: false))
        XCTAssertEqual(f.repository.base.session, session)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.repository.writes, writes)
    }

    func testMismatchedReturnedMessageKeepsReceiptAndBlocksNewSubmission() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic Alpha"; f.model.send()
        let receipt = try XCTUnwrap(f.store.read()), bytes = try Data(contentsOf: f.store.url)
        try f.repository.base.save(ConversationMessage(id: receipt.messageID, role: .user,
            content: "Different synthetic input", createdAt: receipt.createdAt))
        let reopened = f.reopen(), tasks = f.tasks.tasks, messages = f.repository.base.messages
        for _ in 0..<3 { reopened.checkRecovery(); reopened.send() }
        XCTAssertEqual(reopened.recovery.evidence, .unknown)
        XCTAssertTrue(reopened.recovery.supportSummary.contains("messageMismatch"))
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(f.repository.base.messages, messages)
    }

    func testSanitizedDetailsContainNoPayloadIDsOrPaths() throws {
        let f = try fixture()
        try f.model.recovery.prepareForComposer("Synthetic private draft")
        f.model.checkRecovery()
        var details = ""
        f.model.copyRecoveryDetails { details = $0; return true }
        XCTAssertFalse(details.contains("Synthetic private"))
        XCTAssertFalse(details.contains(f.store.scopeID.uuidString))
        XCTAssertFalse(details.contains(f.store.url.path))
        XCTAssertFalse(details.contains(try XCTUnwrap(f.store.read()).attemptID.uuidString))
        XCTAssertTrue(details.contains("prepared"))
    }

    func testCheckAgainAndCopyDoNotWriteReminderIntentOrScheduleNotifications() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Synthetic retained task"))
        let reminderStore = P0RebuildReminderRepository()
        let center = ReminderTestNotificationCenter()
        center.pendingIdentifiers = ["synthetic-existing-notification"]
        let reminders = ReminderService(repository: reminderStore, taskRepository: f.tasks, notificationCenter: center)
        let service = ConversationService(taskService: TaskService(repository: f.tasks), repository: f.repository,
            reminderService: reminders, submissionPolicy: .routineOnSubmission)
        let model = ConversationViewModel(service: service, receiptStore: f.store)
        try model.recovery.prepareForComposer("Add synthetic blocked input")
        let prior = try XCTUnwrap(f.store.read())
        var started = prior; started.phase = .started
        try f.store.replace(started, expecting: prior)
        let bytes = try Data(contentsOf: f.store.url), writes = f.repository.writes, receiptWrites = f.fault.writes
        for _ in 0..<3 {
            model.checkRecovery(); model.copyRecoveryText { _ in true }; model.copyRecoveryDetails { _ in true }
        }
        XCTAssertTrue(model.recovery.blocksOtherWrites)
        XCTAssertEqual(reminderStore.writes, 0)
        XCTAssertTrue(center.addedRequests.isEmpty)
        XCTAssertEqual(center.pendingIdentifiers, ["synthetic-existing-notification"])
        XCTAssertEqual(f.repository.writes, writes)
        XCTAssertEqual(f.fault.writes, receiptWrites)
        XCTAssertEqual(f.tasks.tasks, [task])
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
    }
}

@MainActor
private final class P0RebuildReminderRepository: ReminderRepository {
    var writes = 0
    func fetchReminders() throws -> [LocalReminder] { [] }
    func fetchSettings() throws -> DailyReviewSettings { DailyReviewSettings() }
    func save(_ reminder: LocalReminder) throws { writes += 1 }
    func saveSettings(_ settings: DailyReviewSettings) throws { writes += 1 }
    func delete(id: UUID) throws { writes += 1 }
    func delete(taskID: UUID) throws { writes += 1 }
}

@MainActor
private final class P0RebuildFault {
    var rejectPrepared = false
    var rejectDraft = false
    var rejectDraftRemoval = false
    var throwAfterPrepared = false
    var onStarted: (() -> Void)?
    var throwAfterStarted = false
    var throwAfterReturned = false
    var failRead = false
    var writes = 0
}

@MainActor
private final class P0RebuildFixture {
    let tasks = PortableTaskRepository(tasks: [])
    let repository = P0RebuildRepository()
    let fault = P0RebuildFault()
    let store: MainSubmissionReceiptStore
    let service: ConversationService
    let model: ConversationViewModel
    let drafts: UnsubmittedDraftStore?
    init(directory: URL, provider: (any IntentProvider)?, durableDrafts: Bool) {
        let fault = fault
        var io = MainSubmissionRecoveryIO.disk
        io.read = { url in
            if fault.failRead { throw ConversationRepositoryError.invalidStoredData }
            return try MainSubmissionRecoveryIO.disk.read(url)
        }
        io.replace = { data, url in
            let receipt = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data)
            if fault.rejectPrepared && receipt.phase == .prepared { throw ConversationRepositoryError.invalidStoredData }
            try data.write(to: url, options: .atomic)
            fault.writes += 1
            if receipt.phase == .started { fault.onStarted?() }
            if (fault.throwAfterPrepared && receipt.phase == .prepared) ||
                (fault.throwAfterStarted && receipt.phase == .started) ||
                (fault.throwAfterReturned && receipt.phase == .returned) { throw ConversationRepositoryError.invalidStoredData }
        }
        io.remove = { url in fault.writes += 1; try FileManager.default.removeItem(at: url) }
        store = MainSubmissionReceiptStore(directory: directory, scopeID: UUID(), io: io)
        service = ConversationService(taskService: TaskService(repository: tasks), repository: repository,
            submissionPolicy: .routineOnSubmission)
        var draftIO = MainSubmissionRecoveryIO.disk
        draftIO.replace = { data, url in
            if fault.rejectDraft { throw ConversationRepositoryError.invalidStoredData }
            try MainSubmissionRecoveryIO.disk.replace(data, url)
        }
        draftIO.remove = { url in
            if fault.rejectDraftRemoval { throw ConversationRepositoryError.invalidStoredData }
            try MainSubmissionRecoveryIO.disk.remove(url)
        }
        drafts = durableDrafts ? UnsubmittedDraftStore(receipts: store, io: draftIO) : nil
        model = ConversationViewModel(service: service, intentProvider: provider, receiptStore: store, draftStore: drafts)
    }
    func reopen(provider: (any IntentProvider)? = nil) -> ConversationViewModel {
        ConversationViewModel(service: ConversationService(taskService: TaskService(repository: tasks), repository: repository,
            submissionPolicy: .routineOnSubmission), intentProvider: provider, receiptStore: store, draftStore: drafts)
    }
}

@MainActor
private final class P0RebuildRepository: ConversationRepository {
    let base = PortableConversationRepository()
    var exactReadFails = false
    var throwAfterPair = false
    var writes = 0
    var pairedWrites = 0
    func fetchMessage(id: UUID) throws -> ConversationMessage? {
        if exactReadFails { throw ConversationRepositoryError.invalidStoredData }
        return try base.fetchMessage(id: id)
    }
    func fetchMessages() throws -> [ConversationMessage] { try base.fetchMessages() }
    func fetchSession() throws -> CapacityContext { try base.fetchSession() }
    func save(_ message: ConversationMessage) throws { writes += 1; try base.save(message) }
    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        writes += 1; try base.save(message, session: session); pairedWrites += 1
        if throwAfterPair { throw ConversationRepositoryError.invalidStoredData }
    }
    func saveSession(_ context: CapacityContext) throws { writes += 1; try base.saveSession(context) }
    func deleteAll() throws { writes += 1; try base.deleteAll() }
    func deleteAll(session: CapacityContext) throws { writes += 1; try base.deleteAll(session: session) }
}
