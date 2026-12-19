import Foundation
import SwiftData
import XCTest
@testable import LifeWizard

@MainActor
final class GuidedInboxControlsTests: XCTestCase {
    /// Observe actual stored user/reply records, then fail only the presentation
    /// API. Executing proposal checkpoints are not completed-operation evidence.
    private func failPresentationAfterCommittedReply(
        _ repository: ControlsReadRepository, receipts: MainSubmissionReceiptStore,
        accepting: @escaping (ConversationMessage) -> Bool,
        verifyTasks: @escaping () throws -> Bool
    ) -> ControlsFaultProof {
        let proof = ControlsFaultProof()
        repository.afterMessageSaveReturned = { message in
            guard accepting(message) else { return }
            do {
                let receipt = try XCTUnwrap(receipts.read())
                guard receipt.phase == .started,
                      try repository.base.fetchMessage(id: receipt.messageID) == receipt.message,
                      try repository.base.fetchMessage(id: message.id) == message,
                      try verifyTasks() else {
                    XCTFail("The intended user/reply/task outcome was not stored before arming")
                    return
                }
                proof.started = receipt
                proof.reply = message
                repository.failNextPresentationAfterVerifiedReply = message.id
            } catch { XCTFail("Independent commit verification failed: \(error)") }
        }
        repository.beforePresentationRead = {
            guard repository.failNextPresentationAfterVerifiedReply != nil else { return }
            do {
                let receipt = try XCTUnwrap(receipts.read())
                let started = try XCTUnwrap(proof.started)
                let reply = try XCTUnwrap(proof.reply)
                XCTAssertEqual(receipt.phase, .returned)
                XCTAssertEqual(receipt.attemptID, started.attemptID)
                XCTAssertEqual(receipt.messageID, started.messageID)
                XCTAssertEqual(try repository.base.fetchMessage(id: receipt.messageID), receipt.message)
                XCTAssertEqual(try repository.base.fetchMessage(id: reply.id), reply)
                XCTAssertTrue(try verifyTasks())
                proof.returned = receipt
            } catch { XCTFail("The presentation fault did not follow completed durable submission: \(error)") }
        }
        return proof
    }

    func testComposerCancellationRetainsPreparedInputAndRejectsSecondExecution() async throws {
        let f = try ControlsFixture(titles: ["Real action"])
        let provider = QueuedIntentTestProvider()
        defer { Task { await provider.resumeAll() } }
        let model = ConversationViewModel(service: f.service, intentProvider: provider, receiptStore: try isolatedMainReceiptStore())
        model.load()
        let firstText = "Could you recommend one suitable task?"
        let secondText = "Could you show all available tasks?"
        model.input = firstText
        let first = try XCTUnwrap(model.sendWithOptionalInference(aiEnabled: true))
        await provider.waitUntilStarted(firstText)
        model.cancelInference()
        XCTAssertFalse(model.isInferring)
        XCTAssertEqual(model.input, firstText)
        XCTAssertTrue(model.messages.isEmpty)
        model.input = secondText
        XCTAssertNil(model.sendWithOptionalInference(aiEnabled: true))
        await provider.resume(firstText, with: IntentCandidate(kind: .nextAction))
        await first.value
        XCTAssertFalse(model.isInferring)
        XCTAssertEqual(model.input, secondText)
        model.load()
        XCTAssertEqual(model.recovery.recoverableText, firstText)
        XCTAssertEqual(model.recovery.evidence, .definitelyUncommitted)
        XCTAssertTrue(model.recovery.blocksOtherWrites)
        XCTAssertNil(model.sendWithOptionalInference(aiEnabled: true))
        XCTAssertEqual(model.input, secondText)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(try f.tasks.allTasks().first?.status, .pending)
    }

    func testCancellationBeforeSubmissionStartsCannotExecuteQueuedDeterministicMutation() async throws {
        let f = try ControlsFixture(submissionPolicy: .routineOnSubmission)
        let model = ConversationViewModel(service: f.service, intentProvider: ControlsIntentProvider(), receiptStore: try isolatedMainReceiptStore())
        model.load()
        model.input = "Buy milk"
        let queued = try XCTUnwrap(model.sendWithOptionalInference(aiEnabled: true))
        let prepared = try XCTUnwrap(model.recovery.receipt)
        model.cancelInference()
        XCTAssertFalse(model.isInferring)
        await queued.value
        model.checkRecovery()
        XCTAssertEqual(model.recovery.evidence, .definitelyUncommitted)
        XCTAssertEqual(model.recovery.receipt, prepared)
        XCTAssertEqual(model.input, "Buy milk")
        XCTAssertTrue(try f.tasks.allTasks().isEmpty)
        XCTAssertTrue(f.control.messages.isEmpty)
    }

    func testStaleFollowUpRefreshFailureConsumesDraftAndReloadCannotResubmit() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        let loop = OneActionLoop(taskService: f.tasks, conversationRepository: f.repository)
        let service = ConversationService(taskService: f.tasks, repository: f.repository,
            submissionPolicy: .routineOnSubmission, recommendationLoop: loop)
        let receipts = try isolatedMainReceiptStore()
        let model = ConversationViewModel(service: service, receiptStore: receipts)
        model.load()
        guard case let .task(first, _) = try loop.reload().recommendation else { return XCTFail("Expected suggestion") }
        model.input = "Complete that task"
        _ = try loop.skip(displayed: first)
        let originalTasks = try f.tasks.allTasks()
        let proof = failPresentationAfterCommittedReply(f.repository, receipts: receipts,
            accepting: { $0.role == .assistant && $0.proposal == nil },
            verifyTasks: { try f.tasks.allTasks() == originalTasks })
        defer { f.repository.afterMessageSaveReturned = nil; f.repository.beforePresentationRead = nil }
        model.send()
        XCTAssertEqual(model.input, "")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(f.control.messages.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(f.control.messages.last?.content.contains("No task changes were made") == true)
        let returned = try XCTUnwrap(proof.returned)
        let reply = try XCTUnwrap(proof.reply)
        XCTAssertEqual(f.repository.failedMessageBoundaries, [.presentation])
        XCTAssertEqual(f.repository.presentationFailureReplyIDs, [reply.id])
        XCTAssertEqual(try f.repository.base.fetchMessage(id: returned.messageID), returned.message)
        XCTAssertEqual(try receipts.read(), returned)
        XCTAssertEqual(model.recovery.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(try f.tasks.allTasks(), originalTasks)
        let storedMessages = try f.repository.base.fetchMessages()
        XCTAssertEqual(storedMessages.count, 2)
        XCTAssertEqual(Set(storedMessages.map(\.id)).count, storedMessages.count)
        print("LW035-R3 stale follow-up: returned receipt; exact user/reply stored; presentation fault fired; tasks unchanged")
        let writes = f.control.messageSaveCount
        let receiptBytes = try Data(contentsOf: receipts.url)
        model.send() // Empty composer cannot resubmit the committed command.
        XCTAssertEqual(try f.repository.base.fetchMessages(), storedMessages)
        XCTAssertEqual(f.control.messageSaveCount, writes)
        f.repository.clearReadFailures()
        for _ in 0..<3 { model.load() }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.messages.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(try f.tasks.allTasks().allSatisfy { $0.status == .pending })
        XCTAssertEqual(try f.tasks.allTasks(), originalTasks)
        XCTAssertEqual(model.messages, storedMessages)
        XCTAssertEqual(f.control.messageSaveCount, writes)
        XCTAssertEqual(try Data(contentsOf: receipts.url), receiptBytes)
    }

    func testOptionalInferenceComposerPreservesOriginalTextAndBlocksDoubleSend() async throws {
        let f = try ControlsFixture(titles: ["Real action"])
        let loop = OneActionLoop(taskService: f.tasks, conversationRepository: f.repository)
        let service = ConversationService(taskService: f.tasks, repository: f.repository,
            submissionPolicy: .routineOnSubmission, recommendationLoop: loop)
        let model = ConversationViewModel(service: service, intentProvider: ControlsIntentProvider(), receiptStore: try isolatedMainReceiptStore())
        model.load()
        let original = "Could you recommend one suitable task?"
        model.input = original
        let running = try XCTUnwrap(model.sendWithOptionalInference(aiEnabled: true))
        XCTAssertTrue(model.isInferring)
        XCTAssertNil(model.sendWithOptionalInference(aiEnabled: true))
        await running.value
        XCTAssertFalse(model.isInferring)
        XCTAssertEqual(model.input, "")
        XCTAssertEqual(model.messages.filter { $0.role == .user }.map(\.content), [original])
        XCTAssertTrue(model.messages.last?.content.contains("Real action") == true)
        XCTAssertTrue(model.messages.allSatisfy { $0.proposal == nil })
        XCTAssertEqual(try f.tasks.allTasks().first?.status, .pending)
    }

    func testComposerFollowUpKeepsDisplayedIdentityAcrossExternalRecommendationRefresh() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        let loop = OneActionLoop(taskService: f.tasks, conversationRepository: f.repository)
        let service = ConversationService(taskService: f.tasks, repository: f.repository,
            submissionPolicy: .routineOnSubmission, recommendationLoop: loop)
        let model = ConversationViewModel(service: service, receiptStore: try isolatedMainReceiptStore())
        model.load()
        guard case let .task(first, _) = try loop.reload().recommendation else { return XCTFail("Expected suggestion") }
        model.input = "Complete that task"
        _ = try loop.skip(displayed: first)
        model.refreshForExternalChange()
        model.send()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.input, "")
        XCTAssertTrue(model.messages.last?.content.contains("No task changes were made") == true)
        XCTAssertNil(model.messages.last?.proposal)
        XCTAssertTrue(try f.tasks.allTasks().allSatisfy { $0.status == .pending })
    }

    func testRoutineComposerConsumesSubmittedCommandAfterPostWriteRefreshFailureWithoutReplayingIt() throws {
        let f = try ControlsFixture(submissionPolicy: .routineOnSubmission)
        f.model.load()
        f.model.input = "Remind me to buy milk"
        var committedTasks: [LifeTask]?
        let proof = failPresentationAfterCommittedReply(f.repository, receipts: f.receipts,
            accepting: { $0.role == .assistant && $0.proposal?.status == .approved },
            verifyTasks: {
                let tasks = try f.tasks.allTasks()
                guard tasks.map(\.title) == ["buy milk"] else { return false }
                if committedTasks == nil { committedTasks = tasks }
                return tasks == committedTasks
            })
        defer { f.repository.afterMessageSaveReturned = nil; f.repository.beforePresentationRead = nil }
        f.model.send()
        XCTAssertEqual(try f.tasks.allTasks().map(\.title), ["buy milk"])
        XCTAssertEqual(f.model.input, "")
        XCTAssertNotNil(f.model.errorMessage)
        let messages = f.control.messages
        let returned = try XCTUnwrap(proof.returned)
        let reply = try XCTUnwrap(proof.reply)
        XCTAssertEqual(f.repository.failedMessageBoundaries, [.presentation])
        XCTAssertEqual(f.repository.presentationFailureReplyIDs, [reply.id])
        XCTAssertEqual(try f.repository.base.fetchMessage(id: returned.messageID), returned.message)
        XCTAssertEqual(try f.repository.base.fetchMessage(id: reply.id), reply)
        XCTAssertEqual(try f.receipts.read(), returned)
        XCTAssertEqual(f.model.recovery.evidence, .inputCommitted(processingReturned: true))
        let taskSnapshot = try XCTUnwrap(committedTasks)
        XCTAssertEqual(try f.tasks.allTasks(), taskSnapshot)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(Set(messages.map(\.id)).count, messages.count)
        print("LW035-R3 routine: returned receipt; approved reply and task stored; presentation fault fired")
        let writes = f.control.messageSaveCount
        let receiptBytes = try Data(contentsOf: f.receipts.url)
        f.model.send()
        XCTAssertEqual(f.control.messages, messages)
        XCTAssertEqual(f.control.messageSaveCount, writes)
        f.repository.clearReadFailures()
        for _ in 0..<3 { f.model.load() }
        XCTAssertEqual(f.model.messages, messages)
        XCTAssertEqual(try f.tasks.allTasks().count, 1)
        XCTAssertFalse(f.model.messages.contains { $0.proposal?.status == .pending })
        XCTAssertNil(f.model.errorMessage)
        XCTAssertEqual(try f.tasks.allTasks(), taskSnapshot)
        XCTAssertEqual(f.control.messageSaveCount, writes)
        XCTAssertEqual(try Data(contentsOf: f.receipts.url), receiptBytes)
    }

    func testPreparedExactReadFailureRetainsInputAndNeverExecutesOnReload() throws {
        let f = try ControlsFixture(titles: ["Unrelated synthetic task"], submissionPolicy: .routineOnSubmission)
        let text = "Remind me to buy milk"
        // Identical old text is not evidence that this new submission committed.
        let old = ConversationMessage(role: .user, content: text)
        try f.control.save(old)
        let originalTasks = try f.tasks.allTasks()
        let originalMessages = f.control.messages
        let writes = f.control.messageSaveCount
        f.model.load()
        f.model.input = text
        let readsBeforeSend = f.repository.messageReads
        var preparedAtFault: MainSubmissionReceipt?
        f.repository.shouldFailExactRead = { id in
            do {
                let receipt = try XCTUnwrap(f.receipts.read())
                guard receipt.phase == .prepared, receipt.messageID == id else { return false }
                XCTAssertNil(try f.repository.base.fetchMessage(id: id))
                preparedAtFault = receipt
                return true
            } catch { XCTFail("Cannot establish the intended prepared receipt boundary: \(error)"); return false }
        }
        defer { f.repository.shouldFailExactRead = nil }
        f.model.send()
        let prepared = try XCTUnwrap(preparedAtFault)
        let firstAfterSend = try XCTUnwrap(f.repository.numberedMessageBoundaries.first { $0.number > readsBeforeSend })
        XCTAssertEqual(firstAfterSend.number, readsBeforeSend + 1) // Observation, not an injection threshold.
        XCTAssertEqual(firstAfterSend.boundary, .identity(prepared.messageID))
        print("LW035-R3 pre-execution: first read after Send is exact-ID recovery; prepared receipt exists; attempted user record absent")
        XCTAssertEqual(f.model.recovery.evidence, .unknown)
        XCTAssertEqual(f.model.input, text)
        XCTAssertEqual(f.model.recovery.recoverableText, text)
        XCTAssertNil(f.model.recovery.draftForExplicitSubmission)
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertEqual(try f.receipts.read(), prepared)
        XCTAssertEqual(prepared.phase, .prepared)
        XCTAssertNotEqual(prepared.messageID, old.id)
        XCTAssertNil(try f.repository.base.fetchMessage(id: prepared.messageID))
        let receiptBytes = try Data(contentsOf: f.receipts.url)
        f.model.send()
        f.model.load()
        let reconstructed = ConversationViewModel(service: f.service, receiptStore: f.receipts)
        for _ in 0..<3 { reconstructed.load() }
        reconstructed.send()
        XCTAssertEqual(reconstructed.recovery.evidence, .unknown)
        XCTAssertEqual(reconstructed.input, text)
        XCTAssertEqual(try f.repository.base.fetchMessages(), originalMessages)
        XCTAssertEqual(try f.tasks.allTasks(), originalTasks)
        XCTAssertEqual(f.control.messageSaveCount, writes)
        XCTAssertEqual(try Data(contentsOf: f.receipts.url), receiptBytes)
        XCTAssertFalse(f.repository.failedMessageBoundaries.isEmpty)
        XCTAssertTrue(f.repository.failedMessageBoundaries.allSatisfy { $0 == .identity(prepared.messageID) })
        f.repository.shouldFailExactRead = nil
        f.repository.clearReadFailures()
        for _ in 0..<3 { reconstructed.load() }
        XCTAssertEqual(reconstructed.recovery.evidence, .definitelyUncommitted)
        XCTAssertEqual(reconstructed.input, text)
        XCTAssertEqual(reconstructed.recovery.draftForExplicitSubmission, text)
        XCTAssertEqual(try f.receipts.read(), prepared)
        XCTAssertEqual(try f.tasks.allTasks(), originalTasks)
        XCTAssertEqual(try f.repository.base.fetchMessages(), originalMessages)
        XCTAssertEqual(f.control.messageSaveCount, writes)
        XCTAssertEqual(try Data(contentsOf: f.receipts.url), receiptBytes)
    }

    func testU01EmptyTranscriptOffersStartWithoutWritingOnLoad() throws {
        let f = try ControlsFixture()
        f.model.load()
        XCTAssertTrue(f.model.guidedControlsState.canStart)
        XCTAssertFalse(f.model.guidedControlsState.canNext)
        XCTAssertNil(f.model.guidedControlsState.progress)
        XCTAssertEqual(f.model.messages, [])
        XCTAssertEqual(f.control.messageSaveCount, 0)
        XCTAssertEqual(f.control.sessionSaveCount, 0)
    }

    func testU02TypedAdapterUsesCanonicalParserAndNormalTranscript() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        for (command, text) in [(GuidedInboxCommand.start, "Start Inbox triage"), (.next, "Next Inbox task"), (.showCurrent, "Show current Inbox task"), (.end, "End Inbox triage")] {
            let before = try f.service.currentCapacity().guidedInboxSession
            let ids = Set(try f.repository.fetchMessages().map(\.id))
            let result = try f.service.submitGuidedInboxCommand(command, expecting: before)
            let input = try XCTUnwrap(result.first { !ids.contains($0.id) && $0.role == .user })
            XCTAssertEqual(input.content, text)
            XCTAssertEqual(OfflineTaskInterpreter.inboxTriageRequest(from: input.content), .guidedInboxRequest(command))
            XCTAssertTrue(result.filter { !ids.contains($0.id) }.allSatisfy { $0.proposal == nil })
            if command == .start { XCTAssertEqual(try f.current().visitedTaskIDs.count, 1) }
            if command == .next { XCTAssertEqual(try f.current().visitedTaskIDs.count, 2) }
            if command == .showCurrent { XCTAssertEqual(try f.current(), before) }
            if command == .end { XCTAssertNil(try f.repository.fetchSession().guidedInboxSession) }
        }
    }

    func testU03ActiveProjectionUsesVisitedCountInsteadOfInboxTotalOrTaskDetails() throws {
        let f = try ControlsFixture(titles: ["Private Alpha", "Private Beta", "Private Gamma"])
        f.start()
        let state = f.model.guidedControlsState
        XCTAssertFalse(state.canStart)
        XCTAssertTrue(state.canRestart && state.canNext && state.canShow && state.canEnd)
        XCTAssertEqual(state.progress, "1 tasks reviewed this session")
        XCTAssertFalse((state.progress ?? "").contains("Private"))
        XCTAssertFalse((state.progress ?? "").contains(try f.current().currentTaskID.uuidString))
        XCTAssertFalse((state.progress ?? "").contains("remaining"))
    }

    func testU04NextAdvancesOnceAndShowRefreshesAuthoritativeCurrent() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        f.start()
        f.act(.next)
        let cursor = try f.current()
        XCTAssertEqual(cursor.visitedTaskIDs.count, 2)
        let task = try XCTUnwrap(f.tasks.allTasks().first { $0.id == cursor.currentTaskID })
        var draft = task.draft
        draft.title = "Renamed current"
        draft.dueDate = Date().addingTimeInterval(-3600)
        _ = try f.tasks.update(task, from: draft)
        f.act(.showCurrent)
        XCTAssertEqual(try f.current(), cursor)
        XCTAssertTrue(f.model.messages.contains { $0.content.hasPrefix("Inbox review: Renamed current\n") && $0.content.contains("overdue") })
        XCTAssertEqual(f.control.messages.filter { $0.role == .user && $0.content == "Next Inbox task" }.count, 1)
    }

    func testU05EndPreservesCapacityFocusTasksRemindersProposalsAndHistory() throws {
        let f = try ControlsFixture(titles: ["Alpha"])
        let source = try XCTUnwrap(f.tasks.allTasks().first)
        try f.reminders.save(LocalReminder(taskID: source.id, schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))))
        f.control.session = CapacityContext(physicalEnergy: .low, availableMinutes: 15, focusedTaskID: source.id)
        let proposal = try XCTUnwrap(f.service.submit("Put Alpha in Later").compactMap(\.proposal).last)
        f.start()
        let before = try f.repository.fetchSession()
        let reminders = try f.reminders.fetchReminders()
        let tasks = try f.tasks.allTasks()
        let oldMessages = Set(f.control.messages.map(\.id))
        f.act(.end)
        var expected = before
        expected.guidedInboxSession = nil
        XCTAssertEqual(try f.repository.fetchSession(), expected)
        XCTAssertEqual(try f.tasks.allTasks(), tasks)
        XCTAssertEqual(try f.reminders.fetchReminders(), reminders)
        XCTAssertEqual(f.control.messages.compactMap(\.proposal).first { $0.id == proposal.id }, proposal)
        XCTAssertTrue(oldMessages.isSubset(of: Set(f.control.messages.map(\.id))))
        XCTAssertFalse(f.model.guidedControlsState.canNext)
    }

    func testU06RestartCancelWritesNothingAndConfirmResetsOnlyNavigation() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        f.start()
        f.act(.next)
        let old = try f.current()
        let messages = f.control.messages
        f.model.requestRestart(expecting: f.model.guidedControlsState)
        XCTAssertEqual(f.model.restartConfirmation, old)
        f.model.cancelRestart()
        f.model.confirmRestart() // A cancelled token cannot be used later.
        XCTAssertEqual(f.control.messages, messages)
        XCTAssertEqual(try f.current(), old)
        let tasks = try f.tasks.allTasks()
        f.model.requestRestart(expecting: f.model.guidedControlsState)
        f.model.confirmRestart()
        XCTAssertNotEqual(try f.current().id, old.id)
        XCTAssertEqual(try f.current().visitedTaskIDs.count, 1)
        XCTAssertEqual(try f.tasks.allTasks(), tasks)
    }

    func testU07PausedControlsPermitOnlyEndWithoutExposingTaskDetails() throws {
        let f = try ControlsFixture(titles: ["Private title"])
        f.start()
        f.control.session.isPaused = true
        f.model.refreshForExternalChange()
        let state = f.model.guidedControlsState
        XCTAssertFalse(state.canStart || state.canRestart || state.canNext || state.canShow)
        XCTAssertTrue(state.canEnd)
        XCTAssertTrue(state.explanation?.contains("Paused") == true)
        XCTAssertFalse(state.explanation?.contains("Private title") == true)
        let messages = f.control.messages
        f.model.performGuided(.next, expecting: state)
        XCTAssertEqual(f.control.messages, messages)
        f.model.performGuided(.end, expecting: state)
        XCTAssertTrue(f.control.session.isPaused)
        XCTAssertNil(f.control.session.guidedInboxSession)
    }

    func testU08DraftDisablesEveryActionAndPreservesCapturedTypedChoice() throws {
        let f = try ControlsFixture(titles: ["Report alpha", "Report beta"])
        f.start()
        f.model.input = "Put Report in Later"
        f.model.send()
        let original = try XCTUnwrap(f.control.session.activeClarification)
        let offered = f.model.guidedControlsState
        let cursor = try f.current()
        f.model.input = " 2\n"
        let before = f.control.messages
        let state = f.model.guidedControlsState
        XCTAssertFalse(state.canStart || state.canRestart || state.canNext || state.canShow || state.canEnd)
        XCTAssertTrue(state.explanation?.contains("Send or clear the draft") == true)
        for command in GuidedInboxCommand.allCases { f.model.performGuided(command, expecting: offered) }
        f.model.requestRestart(expecting: offered)
        XCTAssertNil(f.model.restartConfirmation)
        XCTAssertEqual(f.model.input, " 2\n")
        XCTAssertEqual(f.control.messages, before)
        f.control.session.activeClarification = ConversationClarification(sourceText: original.sourceText,
            intent: original.intent, candidates: Array(original.candidates.reversed()))
        f.model.load() // Must not rebind the already composed choice.
        f.model.send()
        XCTAssertFalse(f.control.messages.contains { $0.proposal != nil })
        XCTAssertEqual(try f.current(), cursor)
        XCTAssertTrue(try f.tasks.allTasks().allSatisfy { $0.organization == .inbox })
    }

    func testU09WhitespaceDraftIsNeverOverwrittenByCanonicalCommand() throws {
        let f = try ControlsFixture(titles: ["Alpha"])
        f.model.load()
        let bytes = " \t\n  "
        f.model.input = bytes
        f.act(.start)
        XCTAssertEqual(f.model.input, bytes)
        XCTAssertEqual(f.control.messages.first?.content, "Start Inbox triage")
        XCTAssertEqual(try f.current().visitedTaskIDs.count, 1)
    }

    func testU10CleanupPrecedesSnapshotAndFailedFinalReadNeverPublishesHalfRefresh() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        let tasks = try f.tasks.allTasks()
        f.control.session.activeClarification = ConversationClarification(sourceText: "Old", intent: .complete,
            candidates: tasks.map(ClarificationCandidate.init), createdAt: Date().addingTimeInterval(-90000))
        f.model.load()
        XCTAssertNil(f.model.activeClarification)
        XCTAssertTrue(f.model.messages.contains { $0.content.contains("expired") })
        let cleanup = try XCTUnwrap(f.repository.trace.firstIndex(of: "pair"))
        let messages = try XCTUnwrap(f.repository.trace.lastIndex(of: "messages"))
        let session = try XCTUnwrap(f.repository.trace.lastIndex(of: "session"))
        XCTAssertLessThan(cleanup, messages)
        XCTAssertLessThan(messages, session)
        f.act(.start)
        let oldMessages = f.model.messages
        let oldCursor = f.model.guidedControlsState.session
        f.control.messages.append(ConversationMessage(role: .assistant, content: "New stored message"))
        let failAt = f.repository.sessionReads + 2
        f.repository.failSessionReadAt = failAt
        f.repository.onSessionRead = { count in
            if count == failAt {
                XCTAssertEqual(f.model.messages, oldMessages)
                XCTAssertEqual(f.model.guidedControlsState.session, oldCursor)
                XCTAssertFalse(f.model.guidedControlsState.canNext)
            }
        }
        f.model.load()
        XCTAssertEqual(f.model.messages, oldMessages)
        XCTAssertFalse(f.model.guidedControlsState.isValid)
        XCTAssertNil(f.model.guidedControlsState.progress)
        f.repository.onSessionRead = nil
        f.repository.failSessionReadAt = nil
        f.model.load()
        XCTAssertTrue(f.model.messages.contains { $0.content == "New stored message" })
    }

    func testU11FetchFailuresHideControlsPreserveDraftAndExplicitReloadNeverSubmits() throws {
        for failure in ["messages", "session"] {
            let f = try ControlsFixture(titles: ["Alpha"])
            f.start()
            f.model.input = "Unsent private draft"
            let stored = f.control.messages
            f.repository.failMessages = failure == "messages"
            f.repository.failSessions = failure == "session"
            f.model.load()
            XCTAssertFalse(f.model.guidedControlsState.isValid)
            XCTAssertNil(f.model.guidedControlsState.session)
            XCTAssertNil(f.model.guidedControlsState.progress)
            XCTAssertFalse(f.model.guidedControlsState.canEnd)
            XCTAssertEqual(f.model.input, "Unsent private draft")
            XCTAssertNotNil(f.model.errorMessage)
            f.repository.failMessages = false
            f.repository.failSessions = false
            f.model.load()
            XCTAssertTrue(f.model.guidedControlsState.isValid)
            XCTAssertEqual(f.control.messages, stored)
            XCTAssertEqual(f.model.input, "Unsent private draft")
        }
    }

    func testU12PairedFailuresRequireReloadAndNeverFakeAdvancement() throws {
        for command in [GuidedInboxCommand.start, .next, .end] {
            let f = try ControlsFixture(titles: ["Alpha", "Beta"])
            if command == .start { f.model.load() } else { f.start() }
            let old = f.control.session.guidedInboxSession
            let offered = f.model.guidedControlsState
            let count = f.control.messages.count
            f.control.failPairedSaves = true
            f.model.performGuided(command, expecting: offered)
            XCTAssertEqual(f.control.session.guidedInboxSession, old)
            XCTAssertEqual(f.control.messages.count, count + 1) // User bubble only.
            XCTAssertEqual(f.control.messages.last?.role, .user)
            XCTAssertFalse(f.model.guidedControlsState.isValid)
            XCTAssertNil(f.model.guidedControlsState.progress)
            f.control.failPairedSaves = false
            f.model.performGuided(command, expecting: offered)
            XCTAssertEqual(f.control.messages.count, count + 1) // No retry while invalid.
            f.model.load()
            f.act(command)
            if command == .start { XCTAssertEqual(try f.current().visitedTaskIDs.count, 1) }
            if command == .next { XCTAssertEqual(try f.current().visitedTaskIDs.count, 2) }
            if command == .end { XCTAssertNil(f.control.session.guidedInboxSession) }
        }
    }

    func testU13PostCommitServiceOrPresentationReadFailureNeedsReloadNotReplay() throws {
        for failure in ["serviceMessages", "presentationMessages", "presentationSession"] {
            let f = try ControlsFixture(titles: ["Alpha", "Beta"])
            f.model.load()
            let offered = f.model.guidedControlsState
            f.repository.afterPair = {
                if failure == "serviceMessages" { f.repository.failMessages = true }
                if failure == "presentationMessages" { f.repository.failMessageReadAt = f.repository.messageReads + 2 }
                if failure == "presentationSession" { f.repository.failSessionReadAt = f.repository.sessionReads + 2 }
            }
            f.model.performGuided(.start, expecting: offered)
            XCTAssertEqual(try f.current().visitedTaskIDs.count, 1)
            XCTAssertFalse(f.model.guidedControlsState.isValid)
            XCTAssertTrue(f.model.errorMessage?.contains("may have changed") == true)
            let stored = f.control.messages
            f.model.performGuided(.start, expecting: offered)
            XCTAssertEqual(f.control.messages, stored)
            f.repository.afterPair = nil
            f.repository.clearReadFailures()
            f.model.load()
            XCTAssertEqual(f.model.guidedControlsState.session, f.control.session.guidedInboxSession)
            XCTAssertEqual(f.control.messages, stored)
            XCTAssertEqual(stored.filter { $0.role == .user }.count, 1)
        }
    }

    func testU14NativeCommandSupersedesClarificationWithoutProposalOrTaskMutation() throws {
        let f = try ControlsFixture(titles: ["Start Inbox triage", "Other task"])
        let tasks = try f.tasks.allTasks()
        let clarification = ConversationClarification(sourceText: "Mark something complete", intent: .complete,
            candidates: tasks.map(ClarificationCandidate.init))
        f.control.session.activeClarification = clarification
        f.model.load()
        f.act(.start)
        XCTAssertNil(f.control.session.activeClarification)
        XCTAssertNil(f.model.activeClarification)
        XCTAssertEqual(try f.tasks.allTasks(), tasks)
        XCTAssertTrue(f.control.messages.allSatisfy { $0.proposal == nil })
        let cursor = try f.current()
        f.model.selectClarification(clarification.id, candidateID: tasks[0].id)
        XCTAssertEqual(try f.current(), cursor)
        XCTAssertTrue(f.control.messages.allSatisfy { $0.proposal == nil })
    }

    func testU15NormalSendKeepsMatchingStaleAbsentAndNativeUUIDGuards() throws {
        for mode in ["matching", "stale", "absent"] {
            let f = try ControlsFixture(titles: ["Report alpha", "Report beta"])
            let tasks = try f.tasks.allTasks()
            let first = ConversationClarification(sourceText: "Put Report in Later", intent: .setOrganization(.later), candidates: tasks.map(ClarificationCandidate.init))
            if mode == "absent" { f.model.input = "1" }
            f.control.session.activeClarification = first
            f.model.load()
            if mode != "absent" { f.model.input = "1" }
            if mode == "stale" {
                f.control.session.activeClarification = ConversationClarification(sourceText: first.sourceText, intent: first.intent, candidates: Array(first.candidates.reversed()))
                f.model.load()
            }
            f.model.send()
            XCTAssertEqual(f.control.messages.compactMap(\.proposal).count, mode == "matching" ? 1 : 0)
            XCTAssertEqual(try f.tasks.allTasks(), tasks)
            if mode != "matching" {
                f.model.selectClarification(UUID(), candidateID: tasks[0].id)
                XCTAssertTrue(f.control.messages.allSatisfy { $0.proposal == nil })
            }
        }
    }

    func testU16ExpiredAndOversizedClarificationsRetainCanonicalRetryPolicy() throws {
        for oversized in [false, true] {
            let f = try ControlsFixture(titles: ["Alpha"])
            let source = try XCTUnwrap(f.tasks.allTasks().first)
            let count = oversized ? ConversationClarification.maximumCandidateCount + 1 : 1
            let candidates = try (0..<count).map { index in
                ClarificationCandidate(task: try LifeTask(draft: TaskDraft(title: "Choice \(index)")))
            }
            f.control.session.activeClarification = ConversationClarification(sourceText: "Old", intent: .complete,
                candidates: candidates, createdAt: oversized ? Date() : Date().addingTimeInterval(-90000))
            _ = try f.service.submitGuidedInboxCommand(.start, expecting: nil)
            if oversized {
                XCTAssertNil(f.control.session.guidedInboxSession)
                XCTAssertTrue(f.control.messages.contains { $0.content.contains("too many matches") })
                _ = try f.service.submitGuidedInboxCommand(.start, expecting: nil)
            }
            XCTAssertEqual(try f.current().currentTaskID, source.id)
            XCTAssertNil(f.control.session.activeClarification)
            XCTAssertTrue(f.control.messages.allSatisfy { $0.proposal == nil })
            f.model.load()
            XCTAssertNil(f.model.activeClarification)
        }
    }

    func testU17DuplicateTitlesNavigateByIDAndStillNeedSeparateApprovedMove() throws {
        let f = try ControlsFixture(titles: ["Same", "Same"])
        f.start()
        f.act(.next)
        let cursor = try f.current()
        XCTAssertEqual(Set(cursor.visitedTaskIDs).count, 2)
        f.model.input = "Put Same in Now"
        f.model.send()
        let clarification = try XCTUnwrap(f.model.activeClarification)
        XCTAssertTrue(f.control.messages.allSatisfy { $0.proposal == nil })
        let target = try XCTUnwrap(clarification.candidates.last)
        f.model.selectClarification(clarification.id, candidateID: target.id)
        let proposal = try XCTUnwrap(f.control.messages.compactMap(\.proposal).last)
        XCTAssertTrue(try f.tasks.allTasks().allSatisfy { $0.organization == .inbox })
        f.model.approve(proposal.id)
        XCTAssertEqual(try f.taskRepository.fetchTask(id: target.id).organization, .now)
        XCTAssertEqual(try f.tasks.allTasks().filter { $0.organization == .now }.count, 1)
        XCTAssertEqual(try f.current(), cursor)
    }

    func testU18ServiceAnswersEmptyExhaustedStaleLateArrivalAndCapWithoutUIInference() throws {
        let empty = try ControlsFixture()
        empty.start()
        XCTAssertTrue(empty.model.guidedControlsState.canStart)
        XCTAssertNil(empty.model.guidedControlsState.session)
        XCTAssertTrue(empty.control.messages.contains { $0.content.contains("no open Inbox tasks") })
        let f = try ControlsFixture(titles: ["Alpha"])
        f.start()
        f.act(.next)
        XCTAssertTrue(f.control.messages.contains { $0.content.contains("All currently open Inbox tasks") })
        XCTAssertTrue(f.model.guidedControlsState.canNext)
        let old = try f.current()
        let task = try f.taskRepository.fetchTask(id: old.currentTaskID)
        _ = try f.tasks.setOrganization(.later, for: task)
        f.act(.showCurrent)
        XCTAssertEqual(try f.current(), old)
        XCTAssertTrue(f.control.messages.contains { $0.content.contains("no longer available") })
        let new = try f.tasks.create(draft: TaskDraft(title: "Late arrival"))
        f.act(.next)
        XCTAssertEqual(try f.current().currentTaskID, new.id)
        let visited = (0..<256).map { _ in UUID() }
        f.control.session.guidedInboxSession = try InboxTriageSession(currentTaskID: visited[255], visitedTaskIDs: visited)
        f.model.load()
        let full = try f.current()
        f.act(.next)
        XCTAssertEqual(try f.current(), full)
        XCTAssertEqual(f.model.guidedControlsState.progress, "256 tasks reviewed this session")
        XCTAssertTrue(f.control.messages.contains { $0.content.contains("256-task limit") })
        for change in ["delete", "complete", "cancel"] {
            let stale = try ControlsFixture(titles: ["Alpha", "Beta"])
            stale.start()
            let cursor = try stale.current()
            let source = try stale.taskRepository.fetchTask(id: cursor.currentTaskID)
            if change == "delete" { try stale.tasks.delete(source) }
            else { _ = try stale.tasks.setStatus(change == "complete" ? .completed : .cancelled, for: source) }
            stale.act(.showCurrent)
            XCTAssertEqual(try stale.current(), cursor)
            XCTAssertTrue(stale.control.messages.contains { $0.content.contains("no longer available") })
            XCTAssertTrue(stale.model.guidedControlsState.canNext)
            stale.act(.next)
            XCTAssertEqual(try stale.current().visitedTaskIDs.count, 2)
        }
    }

    func testU19HistoryDeletionRefreshFailureAndDeletionFailureNeverFakeState() throws {
        for failure in ["none", "delete", "readback"] {
            let f = try ControlsFixture(titles: ["Alpha"])
            f.start()
            f.control.session.availableMinutes = 15
            f.control.session.focusedTaskID = try f.current().currentTaskID
            f.control.session.isPaused = true
            f.control.session.activeClarification = ConversationClarification(sourceText: "Old choice", intent: .complete,
                candidates: try f.tasks.allTasks().map(ClarificationCandidate.init))
            f.model.input = "Unsent draft"
            let before = f.control.session
            let messages = f.control.messages
            if failure == "delete" { f.control.failDeletes = true }
            if failure == "readback" { f.repository.afterDelete = { f.repository.failMessages = true } }
            f.model.clearHistory()
            if failure == "delete" {
                XCTAssertEqual(f.control.session, before)
                XCTAssertEqual(f.control.messages, messages)
                XCTAssertNotNil(f.model.errorMessage)
            } else {
                XCTAssertNil(f.control.session.guidedInboxSession)
                XCTAssertNil(f.control.session.activeClarification)
                XCTAssertEqual(f.control.messages, [])
                XCTAssertEqual(f.model.messages, [])
            }
            XCTAssertEqual(f.control.session.availableMinutes, 15)
            XCTAssertEqual(f.control.session.isPaused, before.isPaused)
            XCTAssertEqual(f.control.session.focusedTaskID, before.focusedTaskID)
            XCTAssertEqual(f.model.input, "Unsent draft")
            if failure != "none" {
                XCTAssertFalse(f.model.guidedControlsState.isValid)
                XCTAssertNil(f.model.guidedControlsState.progress)
            }
            f.control.failDeletes = false
            f.repository.afterDelete = nil
            f.repository.clearReadFailures()
            f.model.load()
            XCTAssertEqual(f.model.guidedControlsState.session, f.control.session.guidedInboxSession)
        }
    }

    func testU20RestartConfirmationRejectsChangedProgressPauseEndAndNewDraft() throws {
        for change in ["next", "restart", "end", "pause", "draft"] {
            let f = try ControlsFixture(titles: ["Alpha", "Beta"])
            f.start()
            let old = try f.current()
            f.model.requestRestart(expecting: f.model.guidedControlsState)
            if change == "next" { _ = try f.service.submitGuidedInboxCommand(.next, expecting: old) }
            if change == "restart" { _ = try f.service.submitGuidedInboxCommand(.start, expecting: old) }
            if change == "end" { _ = try f.service.submitGuidedInboxCommand(.end, expecting: old) }
            if change == "pause" { f.control.session.isPaused = true }
            if change == "draft" { f.model.input = "New unsent draft" }
            let before = f.control.session
            let messages = f.control.messages
            f.model.confirmRestart()
            XCTAssertEqual(f.control.session, before)
            XCTAssertEqual(f.control.messages, messages)
            XCTAssertNil(f.model.restartConfirmation)
            XCTAssertNotNil(f.model.errorMessage)
            if change == "next" {
                XCTAssertEqual(before.guidedInboxSession?.id, old.id)
                XCTAssertEqual(before.guidedInboxSession?.visitedTaskIDs.count, 2)
            }
            if change == "draft" { XCTAssertEqual(f.model.input, "New unsent draft") }
        }
    }

    func testU21StaleStartNextEndAndPauseAbortButCapacityChangeIsNotConflict() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        f.model.load()
        let startOffer = f.model.guidedControlsState
        _ = try f.service.submitGuidedInboxCommand(.start, expecting: nil)
        let messages = f.control.messages
        XCTAssertThrowsError(try f.service.submitGuidedInboxCommand(.start, expecting: nil)) {
            XCTAssertTrue($0 is GuidedInboxPresentationError)
        }
        XCTAssertEqual(f.control.messages, messages)
        f.model.performGuided(.start, expecting: startOffer)
        XCTAssertEqual(f.control.messages, messages)
        XCTAssertEqual(f.model.guidedControlsState.session, f.control.session.guidedInboxSession)
        for command in [GuidedInboxCommand.next, .end] {
            let offered = f.model.guidedControlsState
            _ = try f.service.submitGuidedInboxCommand(.start, expecting: f.control.session.guidedInboxSession)
            let before = f.control.session
            let messages = f.control.messages
            f.model.performGuided(command, expecting: offered)
            XCTAssertEqual(f.control.session, before)
            XCTAssertEqual(f.control.messages, messages)
        }
        let offered = f.model.guidedControlsState
        f.control.session.isPaused = true
        let before = f.control.messages
        f.model.performGuided(.next, expecting: offered)
        XCTAssertEqual(f.control.messages, before)
        XCTAssertTrue(f.model.guidedControlsState.isPaused)
        f.control.session.isPaused = false
        f.model.load()
        f.control.session.availableMinutes = 10 // Unrelated context is not a stale navigation conflict.
        f.act(.next)
        XCTAssertEqual(try f.current().visitedTaskIDs.count, 2)
    }

    func testU22ExternalRefreshOnlyReconcilesAndFailureDisablesControls() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta"])
        f.start()
        let stored = f.control.messages
        for _ in 0..<3 { // session notification, task notification, active-scene entry share this path.
            f.model.refreshForExternalChange()
            XCTAssertEqual(f.control.messages, stored)
        }
        _ = try f.service.submitGuidedInboxCommand(.next, expecting: f.control.session.guidedInboxSession)
        f.model.refreshForExternalChange()
        XCTAssertEqual(f.model.guidedControlsState.progress, "2 tasks reviewed this session")
        f.repository.failSessions = true
        f.model.refreshForExternalChange()
        XCTAssertFalse(f.model.guidedControlsState.isValid)
        XCTAssertNil(f.model.guidedControlsState.progress)
        f.repository.clearReadFailures()
        let count = f.control.messages.count
        f.model.refreshForExternalChange()
        XCTAssertEqual(f.control.messages.count, count)
    }

    func testU23OldButtonDoubleTapReentrantNotificationAndRepeatedConfirmDoNotDuplicate() throws {
        let f = try ControlsFixture(titles: ["Alpha", "Beta", "Gamma"])
        f.start()
        let offered = f.model.guidedControlsState
        f.repository.afterPair = {
            XCTAssertTrue(f.model.guidedControlsState.isProcessing)
            XCTAssertFalse(f.model.guidedControlsState.canNext)
            f.model.refreshForExternalChange()
            f.model.performGuided(.next, expecting: offered)
            f.model.requestRestart(expecting: offered)
        }
        f.model.performGuided(.next, expecting: offered)
        f.repository.afterPair = nil
        f.model.performGuided(.next, expecting: offered) // Same rendered button, stale record.
        XCTAssertEqual(try f.current().visitedTaskIDs.count, 2)
        XCTAssertEqual(f.control.messages.filter { $0.role == .user && $0.content == "Next Inbox task" }.count, 1)
        f.model.requestRestart(expecting: f.model.guidedControlsState)
        f.model.confirmRestart()
        let saved = f.control.messages
        f.model.confirmRestart()
        XCTAssertEqual(f.control.messages, saved)
        XCTAssertEqual(try f.current().visitedTaskIDs.count, 1)
    }

    func testU24NavigationAddsNoTaskOperationOrMutationAndDoesNotExpandGrammar() throws {
        let f = try ControlsFixture()
        let task = try f.tasks.create(draft: TaskDraft(title: "Daily", scheduledStart: Date(), recurrence: .init(frequency: .daily, interval: 1)))
        try f.reminders.save(LocalReminder(taskID: task.id, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))))
        let beforeTasks = try f.tasks.allTasks()
        let series = try f.series()
        let reminders = try f.reminders.fetchReminders()
        let settings = try f.reminders.fetchSettings()
        f.start()
        f.act(.next)
        f.act(.showCurrent)
        f.act(.end)
        XCTAssertTrue(f.control.messages.allSatisfy { $0.proposal == nil })
        XCTAssertEqual(try f.tasks.allTasks(), beforeTasks)
        XCTAssertEqual(try f.series(), series)
        XCTAssertEqual(try f.reminders.fetchReminders(), reminders)
        XCTAssertEqual(try f.reminders.fetchSettings(), settings)
        XCTAssertNil(f.control.session.focusedTaskID)
        XCTAssertEqual(f.center.addAttemptCount, 0)
        for text in ["Next", "Skip", "move this", "do it"] {
            XCTAssertNil(OfflineTaskInterpreter.inboxTriageRequest(from: text))
        }
    }

    func testU25AccessibleProjectionExplainsDraftPauseAndInvalidStateWithoutPrivateDetails() throws {
        let f = try ControlsFixture(titles: ["Secret title"])
        f.start()
        f.model.input = "draft"
        XCTAssertEqual(f.model.guidedControlsState.explanation, "Send or clear the draft to use Inbox review controls.")
        f.model.input = ""
        f.control.session.isPaused = true
        f.model.load()
        XCTAssertTrue(f.model.guidedControlsState.explanation?.contains("Paused") == true)
        XCTAssertFalse(f.model.guidedControlsState.explanation?.contains("Secret title") == true)
        f.repository.failSessions = true
        f.model.load()
        XCTAssertTrue(f.model.guidedControlsState.explanation?.contains("Reload conversation") == true)
        // SwiftUI labels, adaptive grid, 44pt targets and alerts compile in CI.
        // Actual VoiceOver/keyboard/Dynamic Type interaction is device-only evidence.
    }

    func testU26NativeControlsReopenActualStoreAndPreserveCurrentSchemaState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let session: InboxTriageSession
        do {
            let f = try ControlsFixture(titles: ["Alpha", "Beta"], storeURL: url)
            f.start()
            session = try f.current()
        }
        let reopened = try ControlsFixture(storeURL: url)
        reopened.model.load()
        XCTAssertEqual(reopened.model.guidedControlsState.session, session)
        reopened.act(.next)
        XCTAssertEqual(try reopened.current().visitedTaskIDs.count, 2)
        XCTAssertEqual(try reopened.current().id, session.id)
        // Full automatic package CI includes the unchanged original 264 tests.
        // This is a current-schema reopen, not an M8 historical migration.
    }
}

private struct ControlsIntentProvider: IntentProvider {
    func candidate(for originalText: String) async throws -> IntentCandidate? {
        IntentCandidate(kind: .nextAction)
    }
}

@MainActor
private final class ControlsFaultProof {
    var started: MainSubmissionReceipt?
    var returned: MainSubmissionReceipt?
    var reply: ConversationMessage?
}

@MainActor
private final class ControlsFixture {
    private let receiptDirectory: URL
    let container: ModelContainer
    let context: ModelContext
    let taskRepository: SwiftDataTaskRepository
    let tasks: TaskService
    let control: ControllableConversationRepository
    let repository: ControlsReadRepository
    let reminders: SwiftDataReminderRepository
    let center: MockNotificationCenter
    let service: ConversationService
    let model: ConversationViewModel
    let receipts: MainSubmissionReceiptStore

    init(titles: [String] = [], storeURL: URL? = nil, submissionPolicy: ConversationSubmissionPolicy = .reviewRequired) throws {
        let container = try TaskModelContainer.make(isStoredInMemory: storeURL == nil, storeURL: storeURL)
        let context = ModelContext(container)
        let taskRepository = SwiftDataTaskRepository(context: context)
        let tasks = TaskService(repository: taskRepository)
        let control = ControllableConversationRepository()
        let base: any ConversationRepository = storeURL == nil ? control : SwiftDataConversationRepository(context: context)
        let repository = ControlsReadRepository(base: base)
        let reminders = SwiftDataReminderRepository(context: context)
        let center = MockNotificationCenter()
        let reminderService = ReminderService(repository: reminders, taskRepository: taskRepository, notificationCenter: center)
        let service = ConversationService(taskService: tasks, repository: repository, reminderService: reminderService, submissionPolicy: submissionPolicy)
        self.container = container
        self.context = context
        self.taskRepository = taskRepository
        self.tasks = tasks
        self.control = control
        self.repository = repository
        self.reminders = reminders
        self.center = center
        self.service = service
        receiptDirectory = try canonicalTestTemporaryDirectory()
            .appendingPathComponent("LW028-Controls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: receiptDirectory, withIntermediateDirectories: false)
        let receipts = MainSubmissionReceiptStore(directory: receiptDirectory, scopeID: UUID())
        self.receipts = receipts
        model = ConversationViewModel(service: service, receiptStore: receipts)
        for title in titles { _ = try tasks.create(draft: TaskDraft(title: title)) }
    }

    deinit { try? FileManager.default.removeItem(at: receiptDirectory) }

    func start() { model.load(); act(.start) }
    func act(_ command: GuidedInboxCommand) { model.performGuided(command, expecting: model.guidedControlsState) }
    func current() throws -> InboxTriageSession {
        // Read the backing repository so an injected presentation failure does
        // not prevent the test from inspecting the committed authoritative state.
        try XCTUnwrap(repository.base.fetchSession().guidedInboxSession)
    }
    func series() throws -> [RecurrenceSeriesState] {
        try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()).map { $0.state() }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}

/// Read-boundary/after-commit faults only. Paired write atomicity is delegated
/// unchanged to the existing controllable or real SwiftData repository.
@MainActor
private final class ControlsReadRepository: ConversationRepository {
    enum ReadError: Error { case unavailable }
    enum MessageBoundary: Equatable { case history, identity(UUID), presentation }
    let base: any ConversationRepository
    var trace: [String] = []
    var messageReads = 0
    var sessionReads = 0
    var failMessages = false
    var failSessions = false
    var failMessageReadAt: Int?
    var failSessionReadAt: Int?
    var onSessionRead: ((Int) -> Void)?
    var afterPair: (() -> Void)?
    var afterDelete: (() -> Void)?
    var afterMessageSaveReturned: ((ConversationMessage) -> Void)?
    var beforePresentationRead: (() -> Void)?
    var shouldFailExactRead: ((UUID) -> Bool)?
    var failNextPresentationAfterVerifiedReply: UUID?
    private(set) var numberedMessageBoundaries: [(number: Int, boundary: MessageBoundary)] = []
    private(set) var failedMessageBoundaries: [MessageBoundary] = []
    private(set) var presentationFailureReplyIDs: [UUID] = []

    init(base: any ConversationRepository) { self.base = base }
    private func beginMessageRead(_ boundary: MessageBoundary) throws {
        messageReads += 1
        trace.append("messages")
        numberedMessageBoundaries.append((messageReads, boundary))
        if failMessages || failMessageReadAt == messageReads {
            failedMessageBoundaries.append(boundary)
            throw ReadError.unavailable
        }
    }
    func fetchMessages() throws -> [ConversationMessage] {
        try beginMessageRead(.history)
        return try base.fetchMessages()
    }
    func fetchMessage(id: UUID) throws -> ConversationMessage? {
        try beginMessageRead(.identity(id))
        if shouldFailExactRead?(id) == true {
            failedMessageBoundaries.append(.identity(id))
            throw ReadError.unavailable
        }
        return try base.fetchMessage(id: id)
    }
    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] {
        guard limit > 0 else { return [] }
        try beginMessageRead(.presentation)
        beforePresentationRead?()
        if let replyID = failNextPresentationAfterVerifiedReply {
            failNextPresentationAfterVerifiedReply = nil
            failedMessageBoundaries.append(.presentation)
            presentationFailureReplyIDs.append(replyID)
            throw ReadError.unavailable
        }
        return try base.fetchRecentMessages(limit: limit)
    }
    func fetchSession() throws -> CapacityContext {
        sessionReads += 1
        trace.append("session")
        onSessionRead?(sessionReads)
        if failSessions || failSessionReadAt == sessionReads { throw ReadError.unavailable }
        return try base.fetchSession()
    }
    func save(_ message: ConversationMessage) throws {
        try base.save(message)
        afterMessageSaveReturned?(message)
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        try base.save(message, session: session)
        afterMessageSaveReturned?(message)
        trace.append("pair")
        afterPair?()
    }
    func saveSession(_ context: CapacityContext) throws { try base.saveSession(context) }
    func deleteAll() throws { try base.deleteAll() }
    func deleteAll(session: CapacityContext) throws {
        try base.deleteAll(session: session)
        afterDelete?()
    }
    func clearReadFailures() {
        failMessages = false
        failSessions = false
        failMessageReadAt = nil
        failSessionReadAt = nil
        failNextPresentationAfterVerifiedReply = nil
    }
}
