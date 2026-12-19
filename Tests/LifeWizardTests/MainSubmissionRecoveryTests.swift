import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class MainSubmissionRecoveryTests: XCTestCase {
    private let date = Date(timeIntervalSinceReferenceDate: 100)
    private let scope = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    private let attempt = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
    private let message = UUID(uuidString: "10000000-0000-0000-0000-000000000003")!

    private func fixture(io: MainSubmissionRecoveryIO = .disk) throws -> RecoveryFixture {
        let directory = try canonicalTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return RecoveryFixture(directory: directory, scope: scope, io: io)
    }

    private func prepare(_ f: RecoveryFixture, text: String = "  Add synthetic item\n") throws {
        try f.session.prepare(text, attemptID: attempt, messageID: message, at: date)
    }

    func testOpeningCommittedReceiptPreservesInconsistentSidecarForInspection() throws {
        let original = "Add Café"
        for sameID in [false, true] {
            for sameBytes in [false, true] {
                let f = try fixture()
                try prepare(f, text: original)
                try f.session.send()
                let draftStore = UnsubmittedDraftStore(receipts: f.store)
                let sidecar = UnsubmittedDraft(scopeID: scope, id: sameID ? attempt : UUID(),
                    text: sameBytes ? original : original.decomposedStringWithCanonicalMapping,
                    focusedTaskID: nil, suggestedTaskID: nil, clarification: nil)
                try draftStore.replace(sidecar, expecting: nil)
                let before = try Data(contentsOf: draftStore.url)
                let transcript = f.repository.backing.messages
                let model = ConversationViewModel(service: f.service, receiptStore: f.store, draftStore: draftStore)
                model.load()
                XCTAssertEqual(model.input.isEmpty, sameID && sameBytes)
                if !sameID || !sameBytes {
                    XCTAssertTrue(model.input.utf8.elementsEqual(sidecar.text.utf8))
                }
                if sameID && !sameBytes {
                    XCTAssertTrue(model.hasInconsistentDraftSidecar)
                    XCTAssertNotNil(model.draftStorageIssue)
                    model.editInput("Other text", from: model.inputFieldGeneration)
                    model.input = ""
                    model.send()
                    model.checkRecovery()
                    var copied = ""
                    model.copyRecoveryText { copied = $0; return true }
                    XCTAssertTrue(copied.utf8.elementsEqual(sidecar.text.utf8))
                    XCTAssertEqual(try Data(contentsOf: draftStore.url), before)
                    XCTAssertEqual(f.repository.backing.messages, transcript)
                } else {
                    XCTAssertFalse(model.hasInconsistentDraftSidecar)
                }
            }
        }
    }

    func testEquivalentUnicodeCannotClaimAnotherPreparedInputOrClearNewDraft() throws {
        let f = try fixture()
        let text = "Add Café"
        let normalized = text.decomposedStringWithCanonicalMapping
        try prepare(f, text: text)
        XCTAssertThrowsError(try f.session.prepareForComposer(normalized, continuingSubmission: (attempt, message)))
        let prepared = try XCTUnwrap(f.session.receipt)
        let substituted = MainSubmissionReceipt(scopeID: scope, attemptID: attempt, messageID: message,
                                                originalText: normalized, createdAt: date)
        XCTAssertNotEqual(substituted, prepared)
        XCTAssertFalse(prepared.matchesStoredInput(substituted.message))
        XCTAssertThrowsError(try f.store.replace(prepared, expecting: substituted))
        try f.session.send()
        XCTAssertTrue(f.session.composerInput(afterSubmitting: text, currentDraft: normalized).utf8.elementsEqual(normalized.utf8))
    }

    func testExistingServiceReproductionThrowDoesNotMeanUserWriteRolledBack() throws {
        let f = try fixture()
        f.repository.fault = .afterUser
        XCTAssertThrowsError(try f.service.submit("Add synthetic item", at: date))
        XCTAssertEqual(f.repository.backing.messages.map(\.content), ["Add synthetic item"])
        XCTAssertEqual(f.tasks.tasks.count, 0)
    }

    func testSuccessfulSendHasExactInputIdentityAndNoDuplicateRetry() throws {
        let f = try fixture()
        try prepare(f)
        XCTAssertEqual(f.session.evidence, .definitelyUncommitted)
        XCTAssertEqual(f.session.draftForExplicitSubmission, "  Add synthetic item\n")
        try f.session.send()
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: true))
        XCTAssertNil(f.session.draftForExplicitSubmission)
        XCTAssertEqual(f.session.recoverableText, "  Add synthetic item\n")
        XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
        XCTAssertEqual(f.tasks.tasks.count, 1)
        let saved = f.repository.backing.messages
        XCTAssertThrowsError(try f.session.send())
        XCTAssertThrowsError(try f.service.submit("Add synthetic item", userMessageID: message, at: date))
        XCTAssertEqual(f.repository.backing.messages, saved)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testPreparationFailureRetainsInputAndCannotExecute() throws {
        for afterCommit in [false, true] {
            var io = MainSubmissionRecoveryIO.disk
            io.replace = { data, url in
                if afterCommit { try data.write(to: url, options: .atomic) }
                throw RecoveryFault.injected
            }
            let f = try fixture(io: io)
            XCTAssertThrowsError(try prepare(f))
            XCTAssertEqual(f.session.recoverableText, "  Add synthetic item\n")
            XCTAssertTrue(f.repository.backing.messages.isEmpty)
            XCTAssertThrowsError(try f.session.send())
            XCTAssertTrue(f.tasks.tasks.isEmpty)
        }
    }

    func testPreparedReceiptReopensAsUncommittedAndRequiresExplicitSend() throws {
        let f = try fixture()
        try prepare(f)
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.reload() }
        XCTAssertEqual(reopened.evidence, .definitelyUncommitted)
        XCTAssertEqual(reopened.recoverableText, "  Add synthetic item\n")
        XCTAssertTrue(f.repository.backing.messages.isEmpty)
        try reopened.send()
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertThrowsError(try f.session.send())
    }

    func testFailureBeforeUserWriteIsUnknownAfterExecutionStarted() throws {
        let f = try fixture()
        try prepare(f)
        f.repository.fault = .beforeUser
        XCTAssertThrowsError(try f.session.send())
        XCTAssertTrue(f.repository.backing.messages.isEmpty)
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertNil(f.session.draftForExplicitSubmission)
        f.repository.fault = .none
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .unknown)
        XCTAssertThrowsError(try reopened.send())
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testUserCommitsThenThrowsRetainsExactTextWithoutClaimingTaskCompletion() throws {
        let f = try fixture()
        try prepare(f)
        f.repository.fault = .afterUser
        XCTAssertThrowsError(try f.session.send())
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: false))
        XCTAssertEqual(f.session.recoverableText, "  Add synthetic item\n")
        XCTAssertEqual(f.repository.backing.messages.map(\.id), [message])
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        f.repository.fault = .none
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.reload(); _ = try f.service.historyProjection(pageSize: 2) }
        XCTAssertThrowsError(try reopened.send())
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertEqual(f.repository.backing.messages.map(\.id), [message])
    }

    func testSessionAndAssistantFailuresPreserveInputEvidence() throws {
        for fault in [RecoveryRepository.Fault.sessionRead, .sessionWrite, .beforeAssistant, .afterAssistant] {
            let f = try fixture()
            try prepare(f, text: "Pause")
            f.repository.fault = fault
            XCTAssertThrowsError(try f.session.send(), "\(fault)")
            XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: false))
            XCTAssertEqual(f.session.recoverableText, "Pause")
            XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
            XCTAssertTrue(f.tasks.tasks.isEmpty)
        }
    }

    func testTaskCommitThenOutcomeSaveFailsReloadNeverReexecutes() throws {
        let f = try fixture()
        try prepare(f)
        f.repository.fault = .outcomeWrite
        XCTAssertThrowsError(try f.session.send())
        let savedTasks = f.tasks.tasks
        XCTAssertEqual(savedTasks.count, 1)
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: false))
        f.repository.fault = .none
        let reopened = f.reopen()
        for _ in 0..<4 { reopened.reload(); _ = try f.service.historyProjection(pageSize: 2) }
        XCTAssertThrowsError(try reopened.send())
        XCTAssertEqual(f.tasks.tasks, savedTasks)
        let proposal = try XCTUnwrap(f.repository.backing.messages.compactMap(\.proposal).first)
        XCTAssertEqual(proposal.status, .executing)
        XCTAssertThrowsError(try f.service.approve(proposalID: proposal.id))
    }

    func testPostCommitRefreshFailureAndReadRecoveryDoNotReplay() throws {
        let f = try fixture()
        try prepare(f)
        try f.session.send()
        let saved = f.repository.backing.messages
        f.repository.failTranscriptRead = true
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertEqual(f.session.recoverableText, "  Add synthetic item\n")
        f.repository.failTranscriptRead = false
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .inputCommitted(processingReturned: true))
        XCTAssertThrowsError(try reopened.send())
        XCTAssertEqual(f.repository.backing.messages, saved)
    }

    func testReturnedReceiptWriteFailureKeepsCommittedInputAndBlocksReplay() throws {
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            let receipt = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data)
            if receipt.phase == .returned { throw RecoveryFault.injected }
            try data.write(to: url, options: .atomic)
        }
        let f = try fixture(io: io)
        try prepare(f)
        XCTAssertThrowsError(try f.session.send())
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: false))
        XCTAssertEqual(f.tasks.tasks.count, 1)
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertThrowsError(try reopened.send())
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testUnreadableReceiptFailsClosedAcrossReconstruction() throws {
        let f = try fixture()
        try prepare(f)
        var io = MainSubmissionRecoveryIO.disk
        io.read = { _ in throw RecoveryFault.injected }
        let store = MainSubmissionReceiptStore(directory: f.directory, scopeID: scope, io: io)
        let reopened = MainSubmissionRecoverySession(service: f.service, receipts: store)
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .unknown)
        XCTAssertThrowsError(try reopened.send())
        XCTAssertNotNil(try f.store.read())
        XCTAssertTrue(f.repository.backing.messages.isEmpty)
    }

    func testConflictingDuplicateOrMissingMessageEvidenceCannotAuthorizeReplay() throws {
        for corruption in 0..<4 {
            let f = try fixture()
            try prepare(f)
            f.repository.fault = .afterUser
            XCTAssertThrowsError(try f.session.send())
            f.repository.fault = .none
            switch corruption {
            case 0: f.repository.backing.messages[0].content = "Different input"
            case 1: f.repository.backing.messages.append(f.repository.backing.messages[0])
            case 2: f.repository.backing.messages = []
            default: f.repository.backing.messages = [ConversationMessage(id: message, role: .assistant, content: "Add synthetic item", createdAt: date)]
            }
            let reopened = f.reopen()
            reopened.reload()
            XCTAssertEqual(reopened.evidence, .unknown)
            XCTAssertEqual(reopened.recoverableText, "  Add synthetic item\n")
            XCTAssertThrowsError(try reopened.send())
            XCTAssertTrue(f.tasks.tasks.isEmpty)
        }
    }

    func testMalformedUnsupportedAndWrongScopeReceiptsAreNeverDeleted() throws {
        let f = try fixture()
        try prepare(f)
        let original = try Data(contentsOf: f.store.url)
        for key in ["version", "scopeID", "phase"] {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            object[key] = key == "version" ? 99 : "unsupported"
            let malformed = try JSONSerialization.data(withJSONObject: object)
            try malformed.write(to: f.store.url)
            let reopened = f.reopen()
            reopened.reload()
            XCTAssertEqual(reopened.evidence, .unknown)
            XCTAssertThrowsError(try reopened.send())
            XCTAssertEqual(try Data(contentsOf: f.store.url), malformed)
        }
    }

    func testIndependentStoresSerializeAndRetainUnrelatedHistory() throws {
        let f = try fixture()
        let old = ConversationMessage(id: UUID(uuidString: "20000000-0000-0000-0000-000000000001")!, role: .assistant, content: "Synthetic retained history", createdAt: date.addingTimeInterval(-1))
        f.repository.backing.messages = [old]
        try prepare(f)
        let second = f.reopen()
        second.reload()
        try f.session.send()
        XCTAssertThrowsError(try second.send())
        XCTAssertEqual(f.repository.backing.messages.first, old)
        XCTAssertEqual(f.repository.backing.messages.filter { $0.id == message }.count, 1)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testMissingEstablishedReceiptFailsClosedAndDoesNotEraseDraft() throws {
        let f = try fixture()
        try prepare(f)
        try FileManager.default.removeItem(at: f.store.url)
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertEqual(f.session.recoverableText, "  Add synthetic item\n")
        XCTAssertThrowsError(try f.session.send())
    }

    func testOversizedInputAndSymlinkReceiptDoNotWrite() throws {
        let f = try fixture()
        XCTAssertThrowsError(try prepare(f, text: String(repeating: "x", count: 16_385)))
        let target = f.directory.appendingPathComponent("unrelated.json")
        let original = Data("unrelated".utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: f.store.url, withDestinationURL: target)
        XCTAssertThrowsError(try prepare(f))
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testStaleSessionCannotSendAnotherSessionsNewDraft() throws {
        let f = try fixture()
        try prepare(f)
        let stale = f.reopen()
        stale.reload()
        try f.session.send()
        try f.session.prepare("Add second synthetic item", at: date.addingTimeInterval(1))
        XCTAssertThrowsError(try stale.send())
        XCTAssertEqual(f.tasks.tasks.count, 1)
        // Only the explicit owner of the new prepared attempt sends it.
        try f.session.send()
        XCTAssertEqual(f.tasks.tasks.count, 2)
    }

    func testStartedMarkerCommitThenThrowDoesNotExecuteAndReopensUnknown() throws {
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            try data.write(to: url, options: .atomic)
            if try JSONDecoder().decode(MainSubmissionReceipt.self, from: data).phase == .started {
                throw RecoveryFault.injected
            }
        }
        let f = try fixture(io: io)
        try prepare(f)
        XCTAssertThrowsError(try f.session.send())
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .unknown)
        XCTAssertThrowsError(try reopened.send())
        XCTAssertTrue(f.repository.backing.messages.isEmpty)
    }

    func testReceiptCompareAndSwapRejectsStaleWriterAndWrongScope() throws {
        let f = try fixture()
        try prepare(f)
        let receipt = try XCTUnwrap(f.store.read())
        XCTAssertThrowsError(try f.store.replace(receipt, expecting: nil))
        let wrong = MainSubmissionReceiptStore(directory: f.directory, scopeID: message)
        XCTAssertThrowsError(try wrong.read())
        XCTAssertEqual(try f.store.read(), receipt)
    }

    func testOptionalInferenceUsesSameStableIdentityAndRetainsInputOnFailure() async throws {
        for fault in [RecoveryRepository.Fault.none, .afterUser, .afterAssistant] {
            let f = try fixture()
            let text = "Could you recommend one suitable task?"
            try prepare(f, text: "  \(text)\n")
            let provider = QueuedIntentTestProvider()
            let coordinator = ConversationSubmissionCoordinator(service: f.service, provider: provider, now: { self.date })
            f.repository.fault = fault
            let sending = Task { try await f.session.sendWithOptionalInference(using: coordinator) }
            await provider.waitUntilStarted(text)
            await provider.resume(text, with: IntentCandidate(kind: .nextAction))
            do {
                try await sending.value
                XCTAssertEqual(fault, .none)
            } catch { XCTAssertNotEqual(fault, .none) }
            XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: fault == .none))
            XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
            XCTAssertEqual(f.session.recoverableText, "  \(text)\n")
            XCTAssertTrue(f.tasks.tasks.isEmpty)
        }
    }

    func testCancelledLateInferenceDuplicateTapAndReloadNeverExecute() async throws {
        let f = try fixture()
        let text = "Could you recommend one suitable task?"
        try prepare(f, text: text)
        let provider = QueuedIntentTestProvider()
        let coordinator = ConversationSubmissionCoordinator(service: f.service, provider: provider, now: { self.date })
        let sending = Task { try await f.session.sendWithOptionalInference(using: coordinator) }
        await provider.waitUntilStarted(text)
        XCTAssertThrowsError(try f.session.send())
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .definitelyUncommitted)
        sending.cancel()
        do { try await sending.value; XCTFail("Cancellation must not submit") }
        catch { XCTAssertTrue(error is CancellationError) }
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.reload() }
        XCTAssertEqual(reopened.evidence, .definitelyUncommitted)
        XCTAssertEqual(reopened.recoverableText, text)
        XCTAssertEqual(reopened.draftForExplicitSubmission, text)
        XCTAssertTrue(f.repository.backing.messages.isEmpty)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testCancellationAfterDurableStartedDoesNotSplitInputFromAcknowledgment() async throws {
        let text = "Could you recommend one suitable task?"
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            let receipt = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data)
            try MainSubmissionRecoveryIO.disk.replace(data, url)
            if receipt.phase == .started { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let f = try fixture(io: io)
        try prepare(f, text: text)
        let provider = QueuedIntentTestProvider()
        let coordinator = ConversationSubmissionCoordinator(service: f.service, provider: provider)
        let sending = Task { try await f.session.sendWithOptionalInference(using: coordinator) }
        await provider.waitUntilStarted(text)
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        try await sending.value
        XCTAssertTrue(sending.isCancelled)
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.receipt?.phase, .returned)
        XCTAssertEqual(reopened.evidence, .inputCommitted(processingReturned: true))
        XCTAssertThrowsError(try reopened.send())
        XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
        XCTAssertEqual(f.repository.backing.messages.count, 2)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testInferenceCoordinatorCannotCrossConversationScope() async throws {
        let first = try fixture()
        let other = try fixture()
        try prepare(first)
        let coordinator = ConversationSubmissionCoordinator(service: other.service, provider: QueuedIntentTestProvider())
        do { try await first.session.sendWithOptionalInference(using: coordinator); XCTFail("Wrong repository") }
        catch { XCTAssertTrue(error is MainSubmissionRecoveryError) }
        XCTAssertTrue(first.repository.backing.messages.isEmpty)
        XCTAssertTrue(other.repository.backing.messages.isEmpty)
        XCTAssertEqual(try first.store.read()?.phase, .prepared)
    }

    func testApprovalCommitsThenConfirmationFailureCannotApproveAgain() throws {
        let f = try fixture()
        let proposal = ConversationProposal(sourceText: "Add approval sample", createdAt: date,
                                             operations: [.create(draft: TaskDraft(title: "Approval sample"))])
        try f.repository.save(ConversationMessage(role: .assistant, content: "Review", createdAt: date, proposal: proposal))
        f.repository.fault = .outcomeWrite
        XCTAssertThrowsError(try f.service.approve(proposalID: proposal.id, at: date))
        XCTAssertEqual(f.tasks.tasks.count, 1)
        f.repository.fault = .none
        let saved = f.tasks.tasks
        _ = try f.service.historyProjection()
        XCTAssertThrowsError(try f.service.approve(proposalID: proposal.id, at: date))
        XCTAssertEqual(f.tasks.tasks, saved)
    }

    func testSerializedDeleteProposalRejectsSameTimestampChangedTask() throws {
        let f = try fixture()
        let taskService = TaskService(repository: f.tasks)
        let original = try taskService.create(draft: TaskDraft(title: "Sample record A"), at: date)
        let response = try f.service.submit("Delete Sample record A", at: date)
        let proposal = try XCTUnwrap(response.compactMap(\.proposal).last)
        XCTAssertEqual(proposal.status, .pending)
        // Authentic Codable proposal round-trip, not a live TaskService snapshot.
        f.repository.backing.messages = try JSONDecoder().decode([ConversationMessage].self,
            from: JSONEncoder().encode(f.repository.backing.messages))
        var changed = original.draft
        changed.notes = "Synthetic concurrent edit"
        let current = try taskService.update(original, from: changed, at: date)
        XCTAssertEqual(current.modifiedAt, original.modifiedAt)
        _ = try f.service.approve(proposalID: proposal.id, at: date.addingTimeInterval(1))
        XCTAssertEqual(f.tasks.tasks, [current], "A timestamp collision must not authorize deletion of changed data")
    }

    func testFreshDeletionSnapshotRoundTripsAndApprovalExecutesOnce() throws {
        let f = try fixture()
        let taskService = TaskService(repository: f.tasks)
        let original = try taskService.create(draft: TaskDraft(title: "Sample record A"), at: date)
        let other = try taskService.create(draft: TaskDraft(title: "Sample record B"), at: date)
        let result = try f.service.submit("Delete Sample record A", at: date)
        let proposal = try XCTUnwrap(result.compactMap(\.proposal).last)
        XCTAssertEqual(proposal.deletionSnapshot?.taskID, original.id)
        let encoded = try JSONEncoder().encode(proposal)
        XCTAssertEqual(try JSONDecoder().decode(ConversationProposal.self, from: encoded), proposal)
        _ = try f.service.approve(proposalID: proposal.id, at: date)
        XCTAssertEqual(f.tasks.tasks, [other])
        XCTAssertThrowsError(try f.service.approve(proposalID: proposal.id, at: date))
        XCTAssertEqual(f.tasks.tasks, [other])
    }

    func testLegacyDeletionDecodesButCannotInventCurrentApprovalAuthority() throws {
        let f = try fixture()
        let original = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Sample record A"), at: date)
        let legacy = ConversationProposal(sourceText: "Delete Sample record A", createdAt: date,
            operations: [.delete(taskID: original.id, title: original.title, expectedModifiedAt: date)])
        let encoded = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("deletionSnapshot"))
        let decoded = try JSONDecoder().decode(ConversationProposal.self, from: encoded)
        XCTAssertNil(decoded.deletionSnapshot)
        try f.repository.save(ConversationMessage(role: .assistant, content: "Review", createdAt: date, proposal: decoded))
        let result = try f.service.approve(proposalID: decoded.id, at: date)
        XCTAssertEqual(result.first?.proposal?.status, .rejected)
        XCTAssertEqual(f.tasks.tasks, [original])
    }

    func testDeletionSnapshotCannotAuthorizeMixedOperationsOrOtherTask() throws {
        for mixed in [false, true] {
            let f = try fixture()
            let service = TaskService(repository: f.tasks)
            let original = try service.create(draft: TaskDraft(title: "Sample record A"), at: date)
            let other = try service.create(draft: TaskDraft(title: "Sample record B"), at: date)
            var operations: [TaskOperation] = [.delete(taskID: original.id, title: original.title, expectedModifiedAt: date)]
            if mixed { operations.insert(.create(draft: TaskDraft(title: "Must not create")), at: 0) }
            let proposal = ConversationProposal(sourceText: "Synthetic conflicting proposal", createdAt: date,
                operations: operations, deletionSnapshot: try DeletionApprovalSnapshot(task: mixed ? original : other))
            try f.repository.save(ConversationMessage(role: .assistant, content: "Review", createdAt: date, proposal: proposal))
            _ = try f.service.approve(proposalID: proposal.id, at: date)
            XCTAssertEqual(f.tasks.tasks, [original, other])
        }
    }
    func testTaskCommitThenThrowMustNotReportRollbackOrEnableReplay() throws {
        let f = try fixture()
        try prepare(f)
        f.tasks.failAfterBatchCommit = true
        XCTAssertThrowsError(try f.session.send())
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: false))
        XCTAssertNil(f.session.draftForExplicitSubmission)
        XCTAssertEqual(f.repository.backing.messages.compactMap(\.proposal).last?.status, .executing)
        let before = f.tasks.tasks
        f.tasks.failAfterBatchCommit = false
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.reload() }
        XCTAssertThrowsError(try reopened.send())
        XCTAssertEqual(f.tasks.tasks, before)
    }

    func testApprovalTaskCommitThenThrowRetainsExecutingProposal() throws {
        let f = try fixture()
        let proposal = ConversationProposal(sourceText: "Add sample approval", createdAt: date,
            operations: [.create(draft: TaskDraft(title: "Sample approval"))])
        try f.repository.save(ConversationMessage(role: .assistant, content: "Review", createdAt: date, proposal: proposal))
        f.tasks.failAfterBatchCommit = true
        XCTAssertThrowsError(try f.service.approve(proposalID: proposal.id, at: date)) {
            XCTAssertEqual($0 as? ConversationError, .approvalOutcomeNeedsRecovery)
        }
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(f.repository.backing.messages.first?.proposal?.status, .executing)
        f.tasks.failAfterBatchCommit = false
        XCTAssertThrowsError(try f.service.approve(proposalID: proposal.id, at: date))
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testAfterUserCommitUnreadableTranscriptReopensUnknownWithText() throws {
        let f = try fixture()
        try prepare(f)
        f.repository.fault = .afterUserUnreadable
        XCTAssertThrowsError(try f.session.send())
        let reopened = f.reopen()
        for _ in 0..<3 { reopened.reload() }
        XCTAssertEqual(reopened.evidence, .unknown)
        XCTAssertEqual(reopened.recoverableText, "  Add synthetic item\n")
        XCTAssertNil(reopened.draftForExplicitSubmission)
        XCTAssertEqual(f.repository.backing.messages.map(\.id), [message])
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        f.repository.failTranscriptRead = false
        f.repository.fault = .none
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .inputCommitted(processingReturned: false))
        XCTAssertThrowsError(try reopened.send())
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testTaskAuthorityReadFailureRetainsInputAndNoMutation() throws {
        let f = try fixture()
        try prepare(f)
        f.tasks.failReads = true
        XCTAssertThrowsError(try f.session.send())
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: false))
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        f.tasks.failReads = false
        f.session.reload()
        XCTAssertThrowsError(try f.session.send())
        XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
    }

    func testPreparedRenameCannotMutateRemovedOrRenamedTarget() throws {
        for deleted in [false, true] {
            let f = try fixture()
            let taskService = TaskService(repository: f.tasks)
            let task = try taskService.create(draft: TaskDraft(title: "Sample record A"), at: date)
            try prepare(f, text: "Rename Sample record A to Sample record B")
            if deleted { try taskService.delete(task) }
            else {
                var draft = task.draft
                draft.title = "Changed sample"
                _ = try taskService.update(task, from: draft, at: date)
            }
            let before = f.tasks.tasks
            try f.session.send()
            XCTAssertEqual(f.tasks.tasks, before)
            XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
        }
    }

    func testLargeHistoryProjectionRetainsAllSourcesWithoutExecuting() throws {
        for count in [1_000, 10_000, 50_000] {
            let f = try fixture()
            f.repository.backing.messages = (0..<count).map { index in
                ConversationMessage(id: UUID(uuidString: String(format: "30000000-0000-0000-0000-%012x", index))!,
                    role: .user, content: "Quoted synthetic command \(index)", createdAt: date.addingTimeInterval(Double(index)))
            }
            let began = ProcessInfo.processInfo.systemUptime
            let projection = try f.service.historyProjection()
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            let bytes = try JSONEncoder().encode(f.repository.backing.messages).count
            print("LW026_HISTORY count=\(count) seconds=\(elapsed) encodedBytes=\(bytes)")
            XCTAssertEqual(projection.retainedMessageCount, count)
            XCTAssertLessThanOrEqual(projection.activeMessages.count, 120)
            XCTAssertEqual(try projection.sourceMessages(for: projection.continuity).map(\.id),
                           Array(f.repository.backing.messages.suffix(20).map(\.id)))
            XCTAssertTrue(f.tasks.tasks.isEmpty)
            XCTAssertNil(try f.store.read())
        }
    }
}

@MainActor
extension MainSubmissionRecoveryTests {
    func testUnmarkedMissingReturnedMessageIsNotDiscardedToRestoreUsability() throws {
        let f = try fixture()
        try prepare(f)
        try f.session.send()
        // Simulates a legacy ambiguous state without durable deletion intent.
        try f.service.deleteHistory()
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .unknown)
        XCTAssertThrowsError(try reopened.reconcileHistoryCleanup())
        XCTAssertNotNil(try f.store.read())
        XCTAssertEqual(reopened.recoverableText, "  Add synthetic item\n")
        XCTAssertThrowsError(try reopened.send())
    }

    func testDeletionMarkerCommitsThenThrowsDoesNotDeleteHistory() throws {
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            try data.write(to: url, options: .atomic)
            if try JSONDecoder().decode(MainSubmissionReceipt.self, from: data).phase == .deletingHistory {
                throw RecoveryFault.injected
            }
        }
        let f = try fixture(io: io)
        try prepare(f)
        try f.session.send()
        let before = f.repository.backing.messages
        XCTAssertThrowsError(try f.session.deleteHistory())
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.backing.messages, before)
    }
    func testDeletionCleanupFailureReopensWithoutExecutionOrPermanentBlock() throws {
        for removedBeforeThrow in [false, true] {
            var io = MainSubmissionRecoveryIO.disk
            io.remove = { url in
                if removedBeforeThrow { try FileManager.default.removeItem(at: url) }
                throw RecoveryFault.injected
            }
            let f = try fixture(io: io)
            try prepare(f)
            try f.session.send()
            let tasks = f.tasks.tasks
            XCTAssertThrowsError(try f.session.deleteHistory())
            XCTAssertTrue(f.repository.backing.messages.isEmpty)
            if !removedBeforeThrow {
                XCTAssertEqual(try f.store.read()?.phase, .deletingHistory)
                f.repository.failTranscriptRead = true
                f.session.reload()
                XCTAssertEqual(f.session.evidence, .unknown)
                XCTAssertThrowsError(try f.session.send())
                XCTAssertNotNil(try f.store.read())
                f.repository.failTranscriptRead = false
            }
            let reopened = f.reopen()
            reopened.reload()
            XCTAssertEqual(reopened.evidence, .idle)
            XCTAssertNil(try f.store.read())
            XCTAssertEqual(f.tasks.tasks, tasks)
            XCTAssertTrue(f.repository.backing.messages.isEmpty)
        }
    }

    func testDeletionAuthorizationFailureNeverDeletesTranscriptOrUnsentReceipt() throws {
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            if try JSONDecoder().decode(MainSubmissionReceipt.self, from: data).phase == .deletingHistory {
                throw RecoveryFault.injected
            }
            try data.write(to: url, options: .atomic)
        }
        let f = try fixture(io: io)
        try prepare(f)
        XCTAssertThrowsError(try f.session.deleteHistory())
        XCTAssertEqual(try f.store.read()?.phase, .prepared)
        try f.session.send()
        let before = f.repository.backing.messages
        XCTAssertThrowsError(try f.session.deleteHistory())
        XCTAssertEqual(f.repository.backing.messages, before)
        XCTAssertEqual(try f.store.read()?.phase, .returned)
    }

    func testInterruptedDeletionBeforeTranscriptWriteRestoresReturnedEvidenceOnly() throws {
        let f = try fixture()
        try prepare(f)
        try f.session.send()
        let prior = try XCTUnwrap(f.store.read())
        var marker = prior
        marker.phase = .deletingHistory
        try f.store.replace(marker, expecting: prior)
        let before = f.repository.backing.messages
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.backing.messages, before)
        XCTAssertEqual(try f.store.read()?.phase, .returned)
    }

    func testApplicationSupportReceiptReopensWithoutReplayInIsolatedNamespace() throws {
        let fm = FileManager.default
        let support = try XCTUnwrap(fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let namespace = support.appendingPathComponent("LW-Receipt-Test-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: namespace, withIntermediateDirectories: false)
        addTeardownBlock { try fm.removeItem(at: namespace) }
        let f = try fixture()
        let factory = MainSubmissionRecoverySession.applicationStore(applicationSupport: namespace)
        let first = MainSubmissionRecoverySession(service: f.service, receipts: factory)
        first.reload()
        XCTAssertEqual(first.evidence, .idle)
        XCTAssertNil(try factory.read())
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: namespace.path).isEmpty)
        let text = "  Add synthetic path-check task\n"
        try first.prepareForComposer(text)
        let prepared = try XCTUnwrap(factory.read())
        let bytes = try Data(contentsOf: factory.url)
        let reopenedStore = MainSubmissionRecoverySession.applicationStore(applicationSupport: namespace)
        let reopened = MainSubmissionRecoverySession(service: f.service, receipts: reopenedStore)
        for _ in 0..<2 { reopened.reload(allowHistoryCleanup: false) }
        XCTAssertEqual(reopened.evidence, .definitelyUncommitted)
        XCTAssertEqual(reopened.receipt, prepared)
        XCTAssertEqual(reopened.recoverableText, text)
        XCTAssertEqual(try Data(contentsOf: reopenedStore.url), bytes)
        #if os(iOS)
        // Device containers may be returned in either spelling. A simulator
        // under the host user's home still exercises its actual support path.
        let originalPath = namespace.path
        let alternatePath: String?
        if originalPath.hasPrefix("/private/var/") {
            alternatePath = String(originalPath.dropFirst("/private".count))
        } else if originalPath.hasPrefix("/var/") {
            alternatePath = "/private" + originalPath
        } else {
            alternatePath = nil
        }
        if let alternatePath {
            let otherSpelling = MainSubmissionRecoverySession.applicationStore(
                applicationSupport: URL(fileURLWithPath: alternatePath, isDirectory: true))
            XCTAssertEqual(try otherSpelling.read(), prepared)
            XCTAssertEqual(try Data(contentsOf: otherSpelling.url), bytes)
        }
        #endif
        XCTAssertTrue(f.repository.backing.messages.isEmpty)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testApplicationFactoryRejectsSymlinkBeforeAnyDirectoryCreation() throws {
        let f = try fixture()
        let external = f.directory.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let link = f.directory.appendingPathComponent("linked-support")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        let store = MainSubmissionRecoverySession.applicationStore(applicationSupport: link)
        XCTAssertThrowsError(try store.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: external.appendingPathComponent("LifeWizard").path))
        let safe = MainSubmissionRecoverySession.applicationStore(applicationSupport: f.directory)
        XCTAssertNil(try safe.read())
        let session = MainSubmissionRecoverySession(service: f.service, receipts: safe)
        try session.prepareForComposer("Add sample A", at: date)
        XCTAssertEqual(session.evidence, .definitelyUncommitted)
        let other = try fixture()
        try FileManager.default.createSymbolicLink(at: other.directory.appendingPathComponent("LifeWizard"), withDestinationURL: external)
        let childLinkStore = MainSubmissionRecoverySession.applicationStore(applicationSupport: other.directory)
        XCTAssertThrowsError(try childLinkStore.read())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: external.path), [])
    }

    func testExplicitRetryRetainsInterpretationChoiceAcrossReconstruction() async throws {
        let f = try fixture()
        let text = "Could you recommend one suitable task?"
        try f.session.prepareForComposer(text, aiEnabled: true, at: date)
        let reopened = f.reopen()
        reopened.reload()
        XCTAssertEqual(reopened.receipt?.interpretationMode, .onDevice)
        XCTAssertThrowsError(try reopened.send())
        try reopened.prepareForComposer(text, aiEnabled: false, at: date)
        XCTAssertEqual(reopened.receipt?.interpretationMode, .onDevice)
        let provider = QueuedIntentTestProvider()
        let coordinator = ConversationSubmissionCoordinator(service: f.service, provider: provider)
        let sending = Task { try await f.session.sendWithOptionalInference(using: coordinator, aiEnabled: false) }
        await provider.waitUntilStarted(text)
        await provider.resume(text, with: IntentCandidate(kind: .nextAction))
        try await sending.value
        XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testDeterministicPreparedModeCannotBeEnabledByLaterToggle() async throws {
        let f = try fixture()
        let text = "Could you recommend one suitable task?"
        try f.session.prepareForComposer(text, aiEnabled: false, at: date)
        let coordinator = ConversationSubmissionCoordinator(service: f.service, provider: RejectingRecoveryProvider())
        try await f.session.sendWithOptionalInference(using: coordinator, aiEnabled: true)
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.count, 1)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
    }

    func testPendingReviewCannotBypassOutstandingComposerReceipt() throws {
        let f = try fixture()
        let proposal = ConversationProposal(sourceText: "Add sample B", operations: [.create(draft: TaskDraft(title: "Sample B"))])
        try f.repository.save(ConversationMessage(role: .assistant, content: "Review", proposal: proposal))
        let review = PendingProposalReview(service: f.service, permitsWrite: {
            f.session.reload()
            return !f.session.blocksOtherWrites
        })
        review.load()
        try prepare(f)
        review.approve(proposal.id)
        review.cancel(proposal.id)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertNotNil(review.errorMessage)
        XCTAssertEqual(f.repository.backing.messages.first?.proposal?.status, .pending)
        try f.session.send()
        review.approve(proposal.id)
        XCTAssertEqual(f.tasks.tasks.count, 2)
    }
    func testExplicitHistoryDeletionRetiresOnlyReturnedReceipt() throws {
        let f = try fixture()
        try prepare(f)
        XCTAssertThrowsError(try f.session.didDeleteHistory())
        try f.session.send()
        try f.session.deleteHistory()
        XCTAssertNil(try f.store.read())
        XCTAssertEqual(f.session.evidence, .idle)
        try f.session.prepareForComposer("Add sample B", at: date)
    }
    func testComposerPreservesNewerDraftAndCannotReplacePreparedText() throws {
        let f = try fixture()
        try f.session.prepareForComposer("Add sample A", at: date)
        let id = f.session.receipt?.attemptID
        try f.session.prepareForComposer("Add sample A", at: date)
        XCTAssertEqual(f.session.receipt?.attemptID, id)
        XCTAssertThrowsError(try f.session.prepareForComposer("Different draft", at: date))
        try f.session.send()
        XCTAssertEqual(f.session.composerInput(afterSubmitting: "Add sample A", currentDraft: "Newer draft"), "Newer draft")
        XCTAssertEqual(f.session.composerInput(afterSubmitting: "Add sample A", currentDraft: "Add sample A"), "")
        XCTAssertFalse(f.session.blocksOtherWrites)
        f.repository.failTranscriptRead = true
        f.session.reload()
        XCTAssertEqual(f.session.composerInput(afterSubmitting: "Add sample A", currentDraft: "Add sample A"), "Add sample A")
        f.repository.failTranscriptRead = false
        f.session.reload()
        XCTAssertEqual(f.session.composerInput(afterSubmitting: "Add sample A", currentDraft: "Add sample A"), "")
        XCTAssertEqual(f.session.composerInput(afterSubmitting: "Add sample A", currentDraft: "Newer draft"), "Newer draft")
    }

    func testComposerNavigationUsesReceiptIdentityAndCannotReplay() throws {
        let f = try fixture()
        let task = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: "Sample task A"), at: date)
        try prepare(f, text: "Open task conversation for Sample task A")
        XCTAssertTrue(f.session.blocksOtherWrites)
        try f.session.send()
        XCTAssertEqual(f.session.navigationResult, .opened(task))
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(f.repository.backing.messages.filter { $0.role == .user }.map(\.id), [message])
        XCTAssertThrowsError(try f.session.send())
        XCTAssertEqual(f.repository.backing.messages.count, 2)
        XCTAssertEqual(f.tasks.tasks, [task])
    }

    func testComposerUnknownAndUnconfirmedInputKeepCopyTextAndBlockOtherWrites() throws {
        for fault in [RecoveryRepository.Fault.beforeUser, .afterUser] {
            let f = try fixture()
            try prepare(f)
            f.repository.fault = fault
            XCTAssertThrowsError(try f.session.send())
            XCTAssertTrue(f.session.blocksOtherWrites)
            XCTAssertNil(f.session.draftForExplicitSubmission)
            XCTAssertEqual(f.session.recoverableText, "  Add synthetic item\n")
            XCTAssertNotNil(f.session.statusText)
            let reopened = f.reopen()
            reopened.reload()
            XCTAssertTrue(reopened.blocksOtherWrites)
            XCTAssertEqual(reopened.recoverableText, f.session.recoverableText)
        }
    }
}

private enum RecoveryFault: Error { case injected }

private struct RejectingRecoveryProvider: IntentProvider {
    func candidate(for originalText: String) async throws -> IntentCandidate? { throw RecoveryFault.injected }
}

@MainActor
private final class RecoveryFixture {
    let directory: URL
    let scope: UUID
    let tasks = PortableTaskRepository(tasks: [])
    let repository = RecoveryRepository()
    let store: MainSubmissionReceiptStore
    let service: ConversationService
    let session: MainSubmissionRecoverySession

    init(directory: URL, scope: UUID, io: MainSubmissionRecoveryIO) {
        self.directory = directory
        self.scope = scope
        store = MainSubmissionReceiptStore(directory: directory, scopeID: scope, io: io)
        service = ConversationService(taskService: TaskService(repository: tasks), repository: repository,
                                      submissionPolicy: .routineOnSubmission)
        session = MainSubmissionRecoverySession(service: service, receipts: store)
    }
    func reopen() -> MainSubmissionRecoverySession {
        // New production service/session, retained repository rows and actual
        // disk receipt. This is not a claim of process-level SwiftData migration.
        let restarted = ConversationService(taskService: TaskService(repository: tasks), repository: repository,
                                             submissionPolicy: .routineOnSubmission)
        return MainSubmissionRecoverySession(service: restarted,
            receipts: MainSubmissionReceiptStore(directory: directory, scopeID: scope))
    }
}

/// Storage-boundary faults only. Production interpretation, authority and
/// execution are never replaced by a mock conversation executor.
@MainActor
private final class RecoveryRepository: ConversationRepository {
    enum Fault { case none, beforeUser, afterUser, afterUserUnreadable, sessionRead, sessionWrite, beforeAssistant, afterAssistant, outcomeWrite }
    let backing = PortableConversationRepository()
    var fault: Fault = .none
    var failTranscriptRead = false
    func fetchMessages() throws -> [ConversationMessage] {
        if failTranscriptRead { throw RecoveryFault.injected }
        return try backing.fetchMessages()
    }
    func save(_ message: ConversationMessage) throws {
        if (fault == .beforeUser && message.role == .user)
            || (fault == .beforeAssistant && message.role == .assistant)
            || (fault == .outcomeWrite && message.proposal?.status == .approved) { throw RecoveryFault.injected }
        try backing.save(message)
        if fault == .afterUserUnreadable && message.role == .user {
            failTranscriptRead = true
            throw RecoveryFault.injected
        }
        if (fault == .afterUser && message.role == .user)
            || (fault == .afterAssistant && message.role == .assistant) { throw RecoveryFault.injected }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        try backing.save(message, session: session)
    }
    func fetchSession() throws -> CapacityContext {
        if fault == .sessionRead { throw RecoveryFault.injected }
        return try backing.fetchSession()
    }
    func saveSession(_ context: CapacityContext) throws {
        if fault == .sessionWrite { throw RecoveryFault.injected }
        try backing.saveSession(context)
    }
    func deleteAll() throws { try backing.deleteAll() }
    func deleteAll(session: CapacityContext) throws { try backing.deleteAll(session: session) }
}
