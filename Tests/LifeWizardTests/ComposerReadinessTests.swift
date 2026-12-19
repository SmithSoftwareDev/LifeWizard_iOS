import Foundation
import XCTest
@testable import LifeWizard

/// Actual composer, production executor and disk receipts. No SwiftUI simulator
/// claim: these assertions cover the state consumed by the UI.
@MainActor
final class ComposerReadinessTests: XCTestCase {
    private func fixture(provider: (any IntentProvider)? = nil) throws -> ComposerFixture {
        let directory = try canonicalTestTemporaryDirectory()
            .appendingPathComponent("LW028-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return ComposerFixture(directory: directory, provider: provider)
    }

    func testActualComposerSendsExactIdentityOnceAndPreservesNewerDraft() throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic Alpha"
        f.model.send()
        let receipt = try XCTUnwrap(f.store.read())
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [receipt.messageID])
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(f.model.input, "")
        f.model.input = "Newer unsent text"
        for _ in 0..<3 { f.model.load() }
        XCTAssertEqual(f.model.input, "Newer unsent text")
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testRecoveryReloadCannotExpireClarificationOrWriteTranscript() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        f.model.load(); f.model.input = "Add synthetic Beta"
        f.repository.fault = .beforeUser
        f.model.send()
        f.repository.fault = .none
        let expired = ConversationClarification(sourceText: "Complete a task", intent: .complete,
            candidates: [ClarificationCandidate(task: task)], createdAt: Date(timeIntervalSinceReferenceDate: 1))
        f.repository.base.session.activeClarification = expired
        for _ in 0..<3 { f.model.load() }
        XCTAssertEqual(f.repository.base.session.activeClarification, expired)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertEqual(f.model.recovery.evidence, .unknown)
        XCTAssertNil(f.model.activeClarification)
        XCTAssertEqual(f.tasks.tasks, [task])
    }

    func testUnloadedComposerCannotExpirePromptBeforeDetectingAnotherReceipt() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        try another.prepareForComposer("Add Beta")
        let expired = ConversationClarification(sourceText: "Complete a task", intent: .complete,
            candidates: [ClarificationCandidate(task: task)], createdAt: Date(timeIntervalSinceReferenceDate: 1))
        f.repository.base.session.activeClarification = expired
        f.model.input = "Add Gamma"
        f.model.send()
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertEqual(f.repository.base.session.activeClarification, expired)
        XCTAssertEqual(f.tasks.tasks, [task])
        XCTAssertEqual(f.model.input, "Add Gamma")
    }

    func testLateSuccessfulInferenceDoesNotConsumeNewerDraft() async throws {
        let provider = QueuedIntentTestProvider()
        let f = try fixture(provider: provider)
        let text = "Could you recommend one suitable task?"
        f.model.load(); f.model.input = text
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        f.model.input = "New synthetic draft"
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        XCTAssertEqual(f.model.input, "New synthetic draft")
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.content), [text])
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testComposerBeforeAndAfterInputWriteFailuresCannotReplayAfterReconstruction() throws {
        for after in [false, true] {
            let f = try fixture()
            f.model.load(); f.model.input = "Add synthetic Alpha"
            f.repository.fault = after ? .afterUser : .beforeUser
            f.model.send()
            let id = try XCTUnwrap(f.store.read()?.messageID)
            XCTAssertEqual(f.repository.base.messages.map(\.id), after ? [id] : [])
            XCTAssertTrue(f.tasks.tasks.isEmpty)
            XCTAssertTrue(f.model.recovery.blocksOtherWrites)
            XCTAssertEqual(f.model.recovery.recoverableText, "Add synthetic Alpha")
            XCTAssertEqual(f.model.input, after ? "" : "Add synthetic Alpha")
            f.repository.fault = .none
            let reopened = ConversationViewModel(service: f.service, receiptStore: f.store)
            for _ in 0..<4 { reopened.load(); reopened.send() }
            XCTAssertTrue(reopened.recovery.blocksOtherWrites)
            XCTAssertTrue(f.tasks.tasks.isEmpty)
            XCTAssertEqual(f.repository.base.messages.map(\.id), after ? [id] : [])
        }
    }

    func testPendingReviewAndInlineActionsRecheckDurableReceiptAtTapTime() throws {
        for cancel in [false, true] {
            let f = try fixture()
            let proposal = ConversationProposal(sourceText: "Add Beta", operations: [.create(draft: TaskDraft(title: "Beta"))])
            try f.repository.save(ConversationMessage(role: .assistant, content: "Review", proposal: proposal))
            f.model.load()
            let review = f.model.makePendingProposalReview(); review.load()
            let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
            try another.prepareForComposer("Add Alpha")
            // Sheet opened before the new durable receipt must not bypass it.
            if cancel { f.model.cancel(proposal.id) } else { f.model.approve(proposal.id) }
            review.approve(proposal.id); review.cancel(proposal.id)
            XCTAssertTrue(f.tasks.tasks.isEmpty)
            XCTAssertEqual(f.repository.base.messages.first?.proposal?.status, .pending)
            XCTAssertEqual(try f.store.read()?.phase, .prepared)
        }
    }

    func testNativeInboxControlsRecheckReceiptBeforeDispatch() throws {
        let f = try fixture()
        _ = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        f.model.load()
        let offered = f.model.guidedControlsState
        XCTAssertTrue(offered.canStart)
        let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        try another.prepareForComposer("Add Beta")
        f.model.performGuided(.start, expecting: offered)
        XCTAssertNil(f.repository.base.session.guidedInboxSession)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testRestartConfirmationRechecksAnotherSessionsReceiptAtFinalTap() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        f.model.load()
        f.model.performGuided(.start, expecting: f.model.guidedControlsState)
        f.model.requestRestart(expecting: f.model.guidedControlsState)
        XCTAssertNotNil(f.model.restartConfirmation)
        let before = f.repository.base.messages, context = f.repository.base.session
        let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        try another.prepareForComposer("Add synthetic Beta")
        let receipt = try f.store.read()
        f.model.confirmRestart()
        f.model.confirmRestart()
        XCTAssertNil(f.model.restartConfirmation)
        XCTAssertEqual(f.repository.base.messages, before)
        XCTAssertEqual(f.repository.base.session, context)
        XCTAssertEqual(try f.store.read(), receipt)
        XCTAssertEqual(f.tasks.tasks, [task])
    }

    func testStaleHistoryDeletionCannotRemoveOutstandingInputOrOtherHistory() throws {
        let f = try fixture()
        let old = ConversationMessage(role: .assistant, content: "Synthetic retained history")
        try f.repository.save(old)
        f.model.load()
        let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        try another.prepareForComposer("Add synthetic Alpha")
        let receipt = try f.store.read()
        f.model.clearHistory()
        XCTAssertEqual(f.repository.base.messages, [old])
        XCTAssertEqual(try f.store.read(), receipt)
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testClarificationTapRechecksDurableReceiptAndPreservesPrompt() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        let clarification = ConversationClarification(sourceText: "Complete Alpha", intent: .complete,
            candidates: [ClarificationCandidate(task: task)])
        f.repository.base.session.activeClarification = clarification
        f.model.load()
        let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        try another.prepareForComposer("Add synthetic Beta")
        f.model.selectClarification(clarification.id, candidateID: task.id)
        XCTAssertEqual(f.repository.base.session.activeClarification, clarification)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertEqual(f.tasks.tasks, [task])
    }

    func testNavigationFromStaleComposerCannotReplaceAnotherPreparedAttempt() async throws {
        for optional in [false, true] {
            let f = try fixture(provider: optional ? ComposerNilProvider() : nil)
            let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
            f.model.load()
            let another = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
            try another.prepareForComposer("Add synthetic Beta")
            let receipt = try f.store.read()
            f.model.input = "Open task conversation for Alpha"
            if optional { await f.model.sendWithOptionalInference(aiEnabled: true)?.value }
            else { f.model.send() }
            XCTAssertNil(f.model.requestedTaskThread)
            XCTAssertTrue(f.repository.base.messages.isEmpty)
            XCTAssertEqual(try f.store.read(), receipt)
            XCTAssertEqual(f.tasks.tasks, [task])
            XCTAssertEqual(f.model.input, "Open task conversation for Alpha")
        }
    }

    func testRestoredDraftDoesNotBindToNewClarificationOrInferenceSetting() async throws {
        let f = try fixture(provider: ComposerNilProvider())
        let a = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        let b = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Beta"))
        try f.model.recovery.prepareForComposer("Number 2", aiEnabled: false)
        let id = try XCTUnwrap(f.store.read()?.messageID)
        f.repository.base.session.activeClarification = ConversationClarification(sourceText: "Complete a task",
            intent: .complete, candidates: [ClarificationCandidate(task: a), ClarificationCandidate(task: b)])
        let reopened = ConversationViewModel(service: f.service, intentProvider: ComposerNilProvider(), receiptStore: f.store)
        reopened.load()
        XCTAssertEqual(reopened.input, "Number 2")
        let sending = try XCTUnwrap(reopened.sendWithOptionalInference(aiEnabled: true))
        await sending.value
        XCTAssertEqual(f.tasks.tasks, [a,b])
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [id])
        XCTAssertEqual(try f.store.read()?.interpretationMode, .deterministic)
    }

    func testCancelledInferenceRetainsPreparedInputAndExplicitRetryExecutesOnce() async throws {
        let provider = QueuedIntentTestProvider()
        let f = try fixture(provider: provider)
        let text = "Could you recommend one suitable task?"
        f.model.load(); f.model.input = text
        let sending = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let prepared = try XCTUnwrap(f.store.read())
        f.model.cancelInference()
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await sending.value
        f.model.load()
        XCTAssertEqual(f.model.recovery.recoverableText, text)
        XCTAssertTrue(f.model.recovery.blocksOtherWrites)
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertEqual(f.model.recovery.draftForExplicitSubmission, text)
        XCTAssertEqual(try f.store.read(), prepared)

        let reopened = ConversationViewModel(service: f.service, intentProvider: ComposerNilProvider(), receiptStore: f.store)
        reopened.load()
        XCTAssertEqual(reopened.input, text)
        let retry = try XCTUnwrap(reopened.sendWithOptionalInference(aiEnabled: true))
        await retry.value
        XCTAssertEqual(try f.store.read()?.phase, .returned)
        XCTAssertEqual(try f.store.read()?.attemptID, prepared.attemptID)
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.map(\.id), [prepared.messageID])
        XCTAssertEqual(f.repository.base.messages.count, 2)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        f.model.checkRecovery()
        XCTAssertEqual(f.model.input, "")
    }

    func testRefreshFailureAfterProcessingDoesNotLoseNewTextOrReplayNavigation() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Alpha"))
        f.model.load(); f.model.input = "Open task conversation for Alpha"
        f.repository.failRecent = true
        f.model.send()
        XCTAssertNil(f.model.requestedTaskThread)
        XCTAssertEqual(f.model.input, "")
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        let messages = f.repository.base.messages
        f.model.input = "Keep new text"
        f.repository.failRecent = false
        for _ in 0..<3 { f.model.load() }
        XCTAssertNil(f.model.requestedTaskThread)
        XCTAssertEqual(f.model.input, "Keep new text")
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(f.tasks.tasks, [task])
    }
}

@MainActor
final class FocusedCompletionTests: XCTestCase {
    private func fixture(betaTitle: String = "Audit Beta", now: @escaping () -> Date = Date.init) throws -> FocusedCompletionFixture {
        let directory = try canonicalTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return try FocusedCompletionFixture(directory: directory, betaTitle: betaTitle, now: now)
    }

    func testDoneCannotCompleteFocusWhenConversationRecommendsAnotherTask() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        await f.submit("What's next?")
        XCTAssertEqual(f.repository.base.session.focusedTaskID, f.alpha.id)
        XCTAssertEqual(f.service.displayedRecommendation?.id, f.beta.id)
        let before = f.snapshot

        await f.submit("Done")

        f.assertUnchanged(before)
        XCTAssertNil(f.model.messages.last?.proposal)
        XCTAssertTrue(f.model.messages.last?.content.contains("name the task") == true)
    }

    func testBareDoneCannotSelectATaskNamedDoneFromAnOpenClarification() async throws {
        let f = try fixture(betaTitle: "Done")
        await f.submit("Start working on Audit Alpha")
        await f.submit("What's next?")
        XCTAssertEqual(f.service.displayedRecommendation?.id, f.beta.id)
        let candidates = try [f.alpha.id, f.beta.id].map { ClarificationCandidate(task: try f.tasks.fetchTask(id: $0)) }
        let clarification = ConversationClarification(sourceText: "Mark a task done", intent: .complete,
            candidates: candidates, createdAt: Date())
        f.repository.base.session.activeClarification = clarification
        f.model.load()
        let before = f.snapshot

        await f.submit("Done")

        f.assertUnchanged(before)
        XCTAssertNil(f.model.messages.last?.proposal)
        XCTAssertEqual(f.model.activeClarification?.id, clarification.id)
        f.model.selectClarification(clarification.id, candidateID: f.beta.id)
        XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id).status, .completed)
        XCTAssertEqual(try f.tasks.fetchTask(id: f.alpha.id).status, .inProgress)
    }

    func testDoneDraftCannotFollowFocusChangedByAnotherComposer() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        f.model.editInput("Done", from: f.model.inputFieldGeneration)
        let other = f.reopen()
        await f.submit("Start working on Audit Beta", using: other)
        f.model.refreshForExternalChange()
        XCTAssertEqual(f.repository.base.session.focusedTaskID, f.beta.id)
        XCTAssertEqual(f.model.input, "Done")
        let before = f.snapshot

        await f.send(f.model)

        f.assertUnchanged(before)
        XCTAssertNil(f.model.messages.last?.proposal)
        XCTAssertTrue(f.model.messages.last?.content.contains("changed") == true)
    }

    func testDoneCannotTransferToSameTitleReplacement() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        f.model.editInput("Done", from: f.model.inputFieldGeneration)
        try f.serviceTasks.delete(f.tasks.fetchTask(id: f.alpha.id))
        let replacement = try f.serviceTasks.create(draft: TaskDraft(title: f.alpha.title))
        let other = f.reopen()
        await f.submit("Start working on Audit Alpha", using: other)
        XCTAssertEqual(f.repository.base.session.focusedTaskID, replacement.id)
        let before = f.snapshot

        f.model.send()

        f.assertUnchanged(before)
        XCTAssertNil(f.model.messages.last?.proposal)
    }

    func testRestoredPreparedDoneHasNoDraftTimeFocusAuthority() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        try f.model.recovery.prepareForComposer("Done")
        let reopened = f.reopen()
        XCTAssertEqual(reopened.input, "Done")
        XCTAssertEqual(reopened.recovery.evidence, .definitelyUncommitted)
        let before = f.snapshot

        await f.send(reopened)

        f.assertUnchanged(before)
        XCTAssertNil(reopened.messages.last?.proposal)
        XCTAssertEqual(reopened.recovery.evidence, .inputCommitted(processingReturned: true))
    }

    func testStableFocusedCompletionCanBeReviewedAndCancelledWithoutExecution() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        let before = f.snapshot
        await f.submit("Done")
        let proposal = try XCTUnwrap(f.model.messages.last?.proposal)
        XCTAssertEqual(proposal.status, .pending)
        let task = try f.tasks.fetchTask(id: f.alpha.id)
        XCTAssertEqual(proposal.operations, [.complete(taskID: task.id, title: task.title,
            expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)])
        f.assertUnchanged(before)

        f.model.cancel(proposal.id)
        f.model.approve(proposal.id)

        f.assertUnchanged(before)
        XCTAssertEqual(f.model.messages.first(where: { $0.proposal?.id == proposal.id })?.proposal?.status, .cancelled)
    }

    func testClarificationChoiceRejectsSameTimestampEditBeforeSelection() async throws {
        let f = try fixture()
        await f.submit("Mark Audit complete")
        let choice = try XCTUnwrap(f.model.activeClarification)
        let task = try f.tasks.fetchTask(id: f.alpha.id)
        XCTAssertTrue(choice.candidates.contains { $0.id == task.id })
        var changed = task.draft
        changed.notes = "Changed after displaying the choices"
        _ = try f.serviceTasks.update(task, from: changed, at: task.modifiedAt)
        let before = f.snapshot
        f.model.selectClarification(choice.id, candidateID: task.id)
        f.assertNoTaskEffects(before)
        XCTAssertNil(f.model.activeClarification)
        XCTAssertNil(f.model.messages.last?.proposal)
    }

    func testBareDoneReviewRejectsSameTimestampEditBeforeRecurringCompletion() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        await f.submit("Done")
        let proposal = try XCTUnwrap(f.model.messages.last?.proposal)
        let task = try f.tasks.fetchTask(id: f.alpha.id)
        var changed = task.draft
        changed.notes = "Changed after review"
        _ = try f.serviceTasks.update(task, from: changed, at: task.modifiedAt)
        let before = f.snapshot
        f.model.approve(proposal.id)
        f.assertUnchanged(before)
    }

    func testApprovingFocusedCompletionUsesExistingRecurrenceAndReplayGuards() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        let before = f.snapshot
        await f.submit("Done")
        let proposal = try XCTUnwrap(f.model.messages.last?.proposal)
        f.assertUnchanged(before)

        f.model.approve(proposal.id)

        XCTAssertNil(f.model.errorMessage)
        XCTAssertEqual(try f.tasks.fetchTask(id: f.alpha.id).status, .completed)
        XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id).status, .pending)
        XCTAssertEqual(f.tasks.tasks.count, before.tasks.count + 1)
        XCTAssertEqual(f.repository.executingWrites, before.executingWrites + 1)
        let approved = f.snapshot

        f.reopen().approve(proposal.id)

        XCTAssertEqual(f.snapshot, approved)
    }

    func testDurableDonePreservesDraftTimeFocusAndConflictingSuggestion() async throws {
        for conflictingSuggestion in [false, true] {
            let f = try fixture()
            let drafts = UnsubmittedDraftStore(receipts: f.store)
            await f.submit("Start working on Audit Alpha")
            if conflictingSuggestion { await f.submit("What's next?") }
            let first = ConversationViewModel(service: f.service, receiptStore: f.store, draftStore: drafts)
            first.load()
            first.input = "Done"
            let saved = try XCTUnwrap(drafts.read())
            XCTAssertEqual(saved.focusedTaskID, f.alpha.id)
            XCTAssertEqual(saved.suggestedTaskID, conflictingSuggestion ? f.beta.id : nil)

            if !conflictingSuggestion { await f.submit("Start working on Audit Beta") }
            let before = f.snapshot
            let reopened = ConversationViewModel(service: f.service, receiptStore: f.store, draftStore: drafts)
            reopened.load()
            XCTAssertEqual(reopened.input, "Done")
            reopened.send()
            XCTAssertNil(reopened.messages.last?.proposal)
            XCTAssertTrue(reopened.messages.last?.content.contains("name the task") == true)
            f.assertUnchanged(before)
        }
    }

    func testCompetingComposerCannotExecuteDuringInterpretationAndLateResultCannotReplayRetry() async throws {
        let f = try fixture()
        let before = f.snapshot
        let provider = QueuedIntentTestProvider()
        let original = ConversationViewModel(service: f.service, intentProvider: provider, receiptStore: f.store)
        original.load()
        let text = "Could you recommend one suitable task?"
        original.input = text
        let first = try XCTUnwrap(original.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let prepared = try XCTUnwrap(f.store.read())
        let competing = f.reopen()
        let competingSend = try XCTUnwrap(competing.sendWithOptionalInference(aiEnabled: true))
        await competingSend.value
        XCTAssertNotNil(competing.errorMessage)
        XCTAssertEqual(try f.store.read(), prepared)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        f.assertUnchanged(before)

        original.cancelInference()
        await first.value  // cancellation returns even while the provider remains suspended
        let retry = try XCTUnwrap(competing.sendWithOptionalInference(aiEnabled: true))
        await retry.value
        let messages = f.repository.base.messages
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.filter { $0.role == .user }.map(\.id), [prepared.messageID])
        let returned = try XCTUnwrap(f.store.read())
        XCTAssertEqual(returned.attemptID, prepared.attemptID)
        XCTAssertEqual(returned.phase, .returned)
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        original.checkRecovery()
        XCTAssertTrue(original.input.isEmpty)
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(try f.store.read(), returned)
        f.assertUnchanged(before)
    }

    func testQueuedSendCannotAdoptAnotherPreparedAttemptEvenAfterRefresh() async throws {
        let f = try fixture()
        f.model.input = "Add synthetic first task"
        let queued = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: false))
        let original = try XCTUnwrap(f.store.read())
        // This whole section is synchronous on MainActor, before the queued send starts.
        let competing = f.reopen()
        competing.send()
        let messages = f.repository.base.messages
        XCTAssertEqual(messages.filter { $0.role == .user }.map(\.id), [original.messageID])
        let before = f.snapshot
        try competing.recovery.prepareForComposer("Add synthetic second task")
        let second = try XCTUnwrap(f.store.read())
        XCTAssertNotEqual(second.attemptID, original.attemptID)
        f.model.recovery.reload()
        await queued.value

        XCTAssertEqual(try f.store.read(), second)
        XCTAssertEqual(second.phase, .prepared)
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertEqual(f.repository.base.messages, messages)
        f.assertUnchanged(before)
    }

    func testCancelledQueuedDoneRetryKeepsOriginalFocusAndRecommendationAuthority() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        await f.submit("What's next?")
        XCTAssertEqual(f.service.displayedRecommendation?.id, f.beta.id)
        f.model.input = "Done"
        let before = f.snapshot
        let messages = f.repository.base.messages
        let original = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        f.model.cancelInference()
        await original.value
        XCTAssertEqual(f.repository.base.messages, messages)
        XCTAssertEqual(try f.store.read()?.phase, .prepared)
        let retry = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: true))
        await retry.value
        XCTAssertNil(f.model.messages.last?.proposal)
        XCTAssertTrue(f.model.messages.last?.content.contains("name the task") == true)
        f.assertUnchanged(before)
    }

    func testPreparedSelectionUsesExecutionTimeAndKeepsReceiptMessageIdentity() async throws {
        for timing in ["valid", "expired", "duringCheckpoint"] {
            let start = Date()
            var executionTime = start
            let f = try fixture(now: { executionTime })
            let choice = ConversationClarification(sourceText: "Mark Audit done", intent: .complete,
                candidates: [f.alpha, f.beta].map(ClarificationCandidate.init(task:)), createdAt: start)
            f.repository.base.session.activeClarification = choice
            f.model.load()
            f.model.input = "1"
            let queued = try XCTUnwrap(f.model.sendWithOptionalInference(aiEnabled: false))
            f.model.cancelInference()
            await queued.value
            let receipt = try XCTUnwrap(f.store.read())
            let before = f.snapshot
            executionTime = timing == "expired" ? choice.expiresAt : receipt.createdAt.addingTimeInterval(1)
            if timing == "duringCheckpoint" {
                f.repository.didSaveExecuting = { executionTime = choice.expiresAt }
            }
            await f.send(f.model)
            XCTAssertEqual(try f.store.read()?.phase, .returned)
            XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }, [receipt.message])
            XCTAssertNil(f.repository.base.session.activeClarification)
            if timing == "valid" {
                XCTAssertEqual(try f.tasks.fetchTask(id: f.alpha.id).status, .completed)
                XCTAssertEqual(f.snapshot.executingWrites, before.executingWrites + 1)
            } else {
                XCTAssertEqual(f.snapshot.tasks, before.tasks)
                XCTAssertEqual(f.snapshot.series, before.series)
                XCTAssertEqual(f.snapshot.reminders, before.reminders)
                XCTAssertEqual(f.snapshot.notifications, before.notifications)
                XCTAssertEqual(f.snapshot.taskMutations, before.taskMutations)
                XCTAssertEqual(f.snapshot.executingWrites, before.executingWrites + (timing == "duringCheckpoint" ? 1 : 0))
                XCTAssertTrue(f.model.messages.last?.content.contains("expired") == true, "\(timing): \(f.model.messages.last?.content ?? "missing")")
            }
            let after = f.snapshot
            f.reopen().checkRecovery()
            f.assertUnchanged(after)
        }
    }

    func testClarificationAppearingAndExpiringDuringInferenceCannotAuthorizeAWrite() async throws {
        let start = Date()
        var executionTime = start
        let f = try fixture(now: { executionTime })
        let provider = QueuedIntentTestProvider()
        let composer = f.reopen(durable: true, provider: provider)
        let text = "Could you recommend one suitable task?"
        composer.input = text
        let queued = try XCTUnwrap(composer.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(text)
        let choice = ConversationClarification(sourceText: "Mark Audit done", intent: .complete,
            candidates: [f.alpha, f.beta].map(ClarificationCandidate.init(task:)), createdAt: start)
        f.repository.base.session.activeClarification = choice
        executionTime = choice.expiresAt
        let before = f.snapshot
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        await queued.value
        XCTAssertEqual(composer.recovery.receipt?.phase, .prepared)
        XCTAssertTrue(f.repository.base.messages.isEmpty)
        f.assertUnchanged(before)
    }

    func testRestoredNamedDraftPreservesVerifiedVersionAndRejectsCompetingSend() async throws {
        let f = try fixture()
        let original = f.reopen(durable: true)
        original.input = "Mark Audit Beta done"
        let restored = f.reopen(durable: true)
        await f.send(restored)
        XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id).status, .completed)
        let after = f.snapshot
        _ = await original.sendWithOptionalInference(aiEnabled: false)?.value
        f.assertUnchanged(after)
        XCTAssertEqual(f.repository.base.messages.filter { $0.role == .user }.count, 1)
    }

    func testRestoredNamedCompletionRequiresReviewForReplacementOrChangedVersion() async throws {
        for change in ["renamed", "deleted", "version", "staleApproval"] {
            let f = try fixture()
            let original = f.reopen(durable: true)
            original.input = "Mark Audit Beta done"
            var target = f.beta
            if change == "deleted" {
                try f.serviceTasks.delete(f.beta)
            } else {
                var draft = f.beta.draft
                draft.notes = "new synthetic information"
                if change != "version" { draft.title = "Renamed Beta" }
                target = try f.serviceTasks.update(f.beta, from: draft)
            }
            if change != "version" { target = try f.serviceTasks.create(draft: TaskDraft(title: "Audit Beta")) }
            let restored = f.reopen(durable: true)
            let before = f.snapshot
            await f.send(restored)
            let review = try XCTUnwrap(restored.messages.last?.proposal)
            XCTAssertEqual(review.status, .pending)
            XCTAssertEqual(review.namedCompletionTarget?.id, target.id)
            f.assertUnchanged(before)
            if change == "deleted" {
                restored.approve(review.id)
                XCTAssertEqual(try f.tasks.fetchTask(id: target.id).status, .completed)
            } else if change == "staleApproval" {
                var edit = target.draft
                edit.notes = "edited after review"
                _ = try f.serviceTasks.update(target, from: edit)
                let changed = f.snapshot
                restored.approve(review.id)
                f.assertUnchanged(changed)
                XCTAssertNotNil(restored.errorMessage)
            } else {
                restored.cancel(review.id)
                f.assertUnchanged(before)
            }
        }
    }

    func testLegacyOrdinaryDraftAndRestoredReceiptNeedReviewWithoutNamedIdentity() throws {
        for hasReceipt in [false, true] {
            let f = try fixture()
            let text = "Mark Audit Beta done"
            if hasReceipt {
                try f.model.recovery.prepareForComposer(text)
            } else {
                f.reopen(durable: true).input = text
                let url = UnsubmittedDraftStore.applicationStore(receipts: f.store).url
                var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                XCTAssertNotNil(legacy.removeValue(forKey: "namedCompletionTarget"))
                try JSONSerialization.data(withJSONObject: legacy).write(to: url, options: .atomic)
            }
            let restored = f.reopen(durable: true)
            XCTAssertEqual(restored.input, text)
            let before = f.snapshot
            restored.send()
            let review = try XCTUnwrap(restored.messages.last?.proposal)
            XCTAssertEqual(review.status, .pending)
            XCTAssertEqual(review.namedCompletionTarget?.id, f.beta.id)
            f.assertUnchanged(before)
        }
    }

    func testDuplicateTitlesAfterDraftRequireFreshUUIDSelection() async throws {
        let f = try fixture()
        let first = f.reopen(durable: true)
        first.input = "Mark Audit Beta done"
        let duplicate = try f.serviceTasks.create(draft: TaskDraft(title: f.beta.title))
        let restored = f.reopen(durable: true)
        let before = f.snapshot
        await f.send(restored)
        let prompt = try XCTUnwrap(restored.activeClarification)
        XCTAssertEqual(Set(prompt.candidates.map(\.id)), [f.beta.id, duplicate.id])
        XCTAssertEqual(f.snapshot.taskMutations, before.taskMutations)
        XCTAssertEqual(f.snapshot.executingWrites, before.executingWrites)
        restored.selectClarification(prompt.id, candidateID: duplicate.id)
        XCTAssertEqual(try f.tasks.fetchTask(id: duplicate.id).status, .completed)
        XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id), f.beta)
    }

    func testReadOnlyCommandsMatchingChoiceTitlesStayReadOnlyAcrossListChanges() async throws {
        for (query, lifecycle) in [("full status", "open"), ("show all my tasks", "expired"),
                                   ("status", "competing"), ("full status", "cancelled")] {
            var now = Date()
            let f = try fixture(betaTitle: query, now: { now })
            let prompt = ConversationClarification(sourceText: "did audit", intent: .complete,
                candidates: [f.alpha, f.beta].map(ClarificationCandidate.init(task:)), createdAt: now)
            f.repository.base.session.activeClarification = prompt
            f.model.load()
            f.model.editInput(query, from: f.model.inputFieldGeneration)
            switch lifecycle {
            case "expired": now = prompt.expiresAt
            case "competing":
                f.repository.base.session.activeClarification = ConversationClarification(
                    sourceText: "different prompt", intent: .complete, candidates: prompt.candidates.reversed(), createdAt: now)
            case "cancelled":
                _ = try f.service.submit("Cancel", expectedClarification: prompt.typedResponseExpectation)
            default: break
            }
            let before = f.snapshot
            let previousIDs = Set(f.model.messages.map(\.id))
            let expectedReply = TodayPlanner().response(to: query == "status" ? .status : .fullInventory,
                tasks: before.tasks, context: before.session, now: now)
            await f.model.sendWithOptionalInference(aiEnabled: lifecycle != "open")?.value
            XCTAssertNil(f.model.errorMessage)
            let replies = f.model.messages.filter { !previousIDs.contains($0.id) && $0.role == .assistant }
            XCTAssertEqual(replies.filter { $0.content == expectedReply }.count, 1, query)
            f.assertNoTaskEffects(before)
        }
    }

    func testCommandMatchingClarificationTitleRequiresExplicitSelection() async throws {
        for aiEnabled in [false, true] {
            let f = try fixture()
            var draft = f.alpha.draft
            draft.title = "Mark Audit Beta done"
            let commandTask = try f.serviceTasks.update(f.alpha, from: draft)
            _ = try f.serviceTasks.create(draft: TaskDraft(title: "Mark Audit Gamma done"))
            await f.submit("did Mark Audit")
            let prompt = try XCTUnwrap(f.model.activeClarification)
            let before = f.snapshot
            f.model.editInput(commandTask.title, from: f.model.inputFieldGeneration)
            await f.model.sendWithOptionalInference(aiEnabled: aiEnabled)?.value
            XCTAssertNil(f.model.errorMessage)
            XCTAssertEqual(f.model.activeClarification?.id, prompt.id)
            XCTAssertNil(f.model.messages.last?.proposal)
            f.assertUnchanged(before)
            if aiEnabled {
                f.model.selectClarification(prompt.id, candidateID: commandTask.id)
            } else {
                let index = try XCTUnwrap(prompt.candidates.firstIndex { $0.id == commandTask.id })
                await f.submit(String(index + 1))
            }
            XCTAssertEqual(try f.tasks.fetchTask(id: commandTask.id).status, .completed)
            XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id), f.beta)
        }
    }

    func testSuggestionCommandCannotSelectMatchingTitleFromClarification() async throws {
        let f = try fixture()
        await f.submit("Start working on Audit Alpha")
        await f.submit("What's next?")
        XCTAssertEqual(f.service.displayedRecommendation?.id, f.beta.id)
        let collision = try f.serviceTasks.create(draft: TaskDraft(title: "Complete this suggestion"))
        let prompt = ConversationClarification(sourceText: "did a task", intent: .complete,
            candidates: [collision, f.alpha].map(ClarificationCandidate.init(task:)))
        f.repository.base.session.activeClarification = prompt
        f.model.load()
        let before = f.snapshot
        await f.submit("Complete this suggestion")
        XCTAssertEqual(f.model.activeClarification?.id, prompt.id)
        XCTAssertNil(f.model.messages.last?.proposal)
        f.assertUnchanged(before)
    }

    func testEquivalentCompletionEditsPreserveTargetAcrossReplacementAndReopen() async throws {
        for (edit, restored) in [("Mark Audit Beta done ", false), ("  MARK Audit   BETA DONE", true),
                                 ("did Audit Beta already", false), ("completed Audit Beta", true)] {
            let f = try fixture()
            let live = f.reopen(durable: true)
            live.editInput("Mark Audit Beta done", from: live.inputFieldGeneration)
            if restored {
                try f.serviceTasks.delete(f.beta)
            } else {
                var draft = f.beta.draft
                draft.title = "Renamed Beta"
                _ = try f.serviceTasks.update(f.beta, from: draft)
            }
            let replacement = try f.serviceTasks.create(draft: TaskDraft(title: "Audit Beta"))
            let composer = restored ? f.reopen(durable: true) : live
            composer.refreshForExternalChange()
            composer.editInput(edit, from: composer.inputFieldGeneration)
            let before = f.snapshot
            await composer.sendWithOptionalInference(aiEnabled: restored)?.value
            let proposal = try XCTUnwrap(composer.messages.last?.proposal, edit)
            XCTAssertEqual(proposal.namedCompletionTarget?.id, replacement.id)
            XCTAssertEqual(proposal.status, .pending)
            f.assertUnchanged(before)
            composer.cancel(proposal.id)
            f.assertUnchanged(before)
        }
    }

    func testMateriallyChangedReferenceBindsNewTaskAndEquivalentEditKeepsVersion() async throws {
        for changeReference in [true, false] {
            let f = try fixture()
            let live = f.reopen(durable: true)
            live.editInput("Mark Audit Beta done", from: live.inputFieldGeneration)
            var draft = f.beta.draft
            draft.notes = "Version changed"
            _ = try f.serviceTasks.update(f.beta, from: draft)
            let composer = f.reopen(durable: true)
            // A partial field update can temporarily stop parsing as a completion.
            composer.editInput("Mark Audit Beta do", from: composer.inputFieldGeneration)
            let before = f.snapshot
            await f.submit(changeReference ? "Mark Audit Alpha done" : "did Audit Beta", using: composer)
            if changeReference {
                let review = try XCTUnwrap(composer.messages.last?.proposal)
                XCTAssertEqual(review.status, .pending)
                XCTAssertEqual(review.namedCompletionTarget?.id, f.alpha.id)
                f.assertUnchanged(before)
                composer.approve(review.id)
                XCTAssertEqual(try f.tasks.fetchTask(id: f.alpha.id).status, .completed)
                XCTAssertNotEqual(try f.tasks.fetchTask(id: f.beta.id).status, .completed)
            } else {
                XCTAssertEqual(composer.messages.last?.proposal?.status, .pending)
                f.assertUnchanged(before)
            }
        }
    }

    func testPriorityEditAfterDraftBindingRequiresReviewAcrossFieldCallbacks() async throws {
        for sameClock in [false, true] {
            let f = try fixture()
            let original = "Mark Audit Beta done"
            let initial = f.reopen(durable: true)
            initial.editInput(original, from: initial.inputFieldGeneration)
            let composer = f.reopen(durable: true)
            var edit = f.beta.draft
            edit.priority = .low
            if sameClock {
                _ = try f.serviceTasks.update(f.beta, from: edit, at: f.beta.modifiedAt)
            } else {
                let editor = TaskDetailsEditorCoordinator(taskService: f.serviceTasks)
                editor.taskToEdit = f.beta
                _ = try editor.save(edit)
            }
            composer.refreshForExternalChange()
            let before = f.snapshot
            let generation = composer.inputFieldGeneration
            for text in [String(original.dropLast()), original, "", original] {
                composer.editInput(text, from: generation)
            }
            await f.send(composer)
            XCTAssertEqual(composer.messages.last?.proposal?.status, .pending)
            f.assertUnchanged(before)
            let review = try XCTUnwrap(composer.messages.last?.proposal)
            let pendingTask = try f.tasks.fetchTask(id: f.beta.id)
            var anotherEdit = pendingTask.draft
            anotherEdit.notes = "Updated after the review appeared"
            _ = try f.serviceTasks.update(pendingTask, from: anotherEdit, at: pendingTask.modifiedAt)
            composer.approve(review.id)
            XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id).status, .pending)
            XCTAssertTrue(f.notifications.addedRequests.isEmpty)
        }
    }

    func testNamedCompletionAndExplicitSuggestionKeepTheirOwnTargets() async throws {
        for request in ["Mark Audit Beta done", "Complete this suggestion"] {
            let f = try fixture()
            await f.submit("Start working on Audit Alpha")
            await f.submit("What's next?")
            let alphaBefore = try f.tasks.fetchTask(id: f.alpha.id)
            XCTAssertEqual(f.service.displayedRecommendation?.id, f.beta.id)

            await f.submit(request)

            XCTAssertEqual(try f.tasks.fetchTask(id: f.alpha.id), alphaBefore)
            XCTAssertEqual(try f.tasks.fetchTask(id: f.beta.id).status, .completed, request)
            XCTAssertEqual(f.repository.base.session.focusedTaskID, f.alpha.id)
        }
    }
}

@MainActor
private final class FocusedCompletionFixture {
    let tasks = PortableTaskRepository(tasks: [])
    let repository = ComposerReadinessRepository()
    let notifications = ReminderTestNotificationCenter()
    let reminderStore = ReminderTestReminderRepository(reminders: [])
    let serviceTasks: TaskService
    let service: ConversationService
    let store: MainSubmissionReceiptStore
    let model: ConversationViewModel
    let alpha: LifeTask
    let beta: LifeTask
    private var taskMutations = 0

    init(directory: URL, betaTitle: String, now: @escaping () -> Date) throws {
        serviceTasks = TaskService(repository: tasks)
        alpha = try serviceTasks.create(draft: TaskDraft(title: "Audit Alpha",
            scheduledStart: Date().addingTimeInterval(-60), organization: .now,
            recurrence: TaskRecurrence(frequency: .daily, interval: 1)))
        beta = try serviceTasks.create(draft: TaskDraft(title: betaTitle, priority: .urgent, organization: .now))
        reminderStore.reminders = [LocalReminder(taskID: alpha.id,
            schedule: .oneTime(fireDate: Date().addingTimeInterval(600), timeZoneIdentifier: "UTC"))]
        notifications.pendingIdentifiers = ["existing-test-notification"]
        let reminders = ReminderService(repository: reminderStore, taskRepository: tasks, notificationCenter: notifications)
        service = ConversationService(taskService: serviceTasks, repository: repository, reminderService: reminders,
            submissionPolicy: .routineOnSubmission,
            recommendationLoop: OneActionLoop(taskService: serviceTasks, conversationRepository: repository), now: now)
        store = MainSubmissionReceiptStore(directory: directory, scopeID: UUID())
        model = ConversationViewModel(service: service, intentProvider: ComposerNilProvider(), receiptStore: store)
        serviceTasks.setMutationHandler { [weak self] in self?.taskMutations += 1 }
        model.load()
    }

    func reopen(durable: Bool = false, provider: any IntentProvider = ComposerNilProvider()) -> ConversationViewModel {
        let composer = ConversationViewModel(service: service, intentProvider: provider, receiptStore: store,
            draftStore: durable ? .applicationStore(receipts: store) : nil)
        composer.load()
        return composer
    }

    func submit(_ input: String, using composer: ConversationViewModel? = nil) async {
        let composer = composer ?? model
        composer.editInput(input, from: composer.inputFieldGeneration)
        await send(composer)
    }

    func send(_ composer: ConversationViewModel) async {
        let submission = composer.sendWithOptionalInference(aiEnabled: false)
        XCTAssertNotNil(submission)
        await submission?.value
        XCTAssertNil(composer.errorMessage)
    }

    struct Snapshot: Equatable {
        let tasks: [LifeTask]
        let series: [UUID: RecurrenceSeriesState]
        let session: CapacityContext
        let reminders: [LocalReminder]
        let notifications: Set<String>
        let executingWrites: Int
        let taskMutations: Int
    }

    var snapshot: Snapshot {
        Snapshot(tasks: tasks.tasks, series: tasks.series, session: repository.base.session,
            reminders: reminderStore.reminders, notifications: notifications.pendingIdentifiers,
            executingWrites: repository.executingWrites, taskMutations: taskMutations)
    }

    func assertNoTaskEffects(_ before: Snapshot, file: StaticString = #filePath, line: UInt = #line) {
        let after = snapshot
        XCTAssertEqual(after.tasks, before.tasks, file: file, line: line)
        XCTAssertEqual(after.series, before.series, file: file, line: line)
        XCTAssertEqual(after.reminders, before.reminders, file: file, line: line)
        XCTAssertEqual(after.notifications, before.notifications, file: file, line: line)
        XCTAssertTrue(notifications.addedRequests.isEmpty, file: file, line: line)
        XCTAssertEqual(after.executingWrites, before.executingWrites, file: file, line: line)
        XCTAssertEqual(after.taskMutations, before.taskMutations, file: file, line: line)
    }

    func assertUnchanged(_ before: Snapshot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(snapshot, before, file: file, line: line)
        XCTAssertTrue(notifications.addedRequests.isEmpty, file: file, line: line)
    }
}

@MainActor
private final class ComposerFixture {
    let tasks = PortableTaskRepository(tasks: [])
    let repository = ComposerReadinessRepository()
    let store: MainSubmissionReceiptStore
    let service: ConversationService
    let model: ConversationViewModel
    init(directory: URL, provider: (any IntentProvider)?) {
        store = MainSubmissionReceiptStore(directory: directory, scopeID: UUID())
        service = ConversationService(taskService: TaskService(repository: tasks), repository: repository,
            submissionPolicy: .routineOnSubmission)
        model = ConversationViewModel(service: service, intentProvider: provider, receiptStore: store)
    }
}

private struct ComposerNilProvider: IntentProvider {
    func candidate(for originalText: String) async throws -> IntentCandidate? { nil }
}

@MainActor
private final class ComposerReadinessRepository: ConversationRepository {
    enum Fault { case none, beforeUser, afterUser }
    let base = PortableConversationRepository()
    var fault = Fault.none
    var failRecent = false
    var didSaveExecuting: (() -> Void)?
    private(set) var executingWrites = 0
    func fetchMessages() throws -> [ConversationMessage] { try base.fetchMessages() }
    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] {
        if failRecent { throw ConversationRepositoryError.invalidStoredData }
        return try base.fetchRecentMessages(limit: limit)
    }
    func save(_ message: ConversationMessage) throws {
        if message.role == .user && fault == .beforeUser { throw ConversationRepositoryError.invalidStoredData }
        if message.proposal?.status == .executing { executingWrites += 1 }
        try base.save(message)
        if message.role == .user && fault == .afterUser { throw ConversationRepositoryError.invalidStoredData }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        if message.proposal?.status == .executing { executingWrites += 1 }
        try base.save(message, session: session)
        if message.proposal?.status == .executing { didSaveExecuting?() }
    }
    func fetchSession() throws -> CapacityContext { try base.fetchSession() }
    func saveSession(_ session: CapacityContext) throws { try base.saveSession(session) }
    func deleteAll() throws { try base.deleteAll() }
    func deleteAll(session: CapacityContext) throws { try base.deleteAll(session: session) }
}
