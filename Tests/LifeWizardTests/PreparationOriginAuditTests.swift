import Foundation
import XCTest
@testable import LifeWizard

private enum PreparationProbeError: Error { case injected }

@MainActor
final class PreparationOriginAuditTests: XCTestCase {
    private func fixture() throws -> PreparationProbe {
        let directory = try canonicalTestTemporaryDirectory().appendingPathComponent("PreparationAudit-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return PreparationProbe(directory: directory)
    }

    private func attempt(_ model: ConversationViewModel, optional: Bool) async {
        if optional { await model.sendWithOptionalInference(aiEnabled: true)?.value }
        else { model.send() }
    }

    private func lostPreparationAcknowledgment(optional: Bool, readback: Bool = false) async throws {
        let f = try fixture(), text = "Add synthetic origin probe"
        f.model.load(); f.model.input = text
        f.fault.afterPrepared = !readback
        f.fault.failReadbackAfterPrepared = readback
        await attempt(f.model, optional: optional)
        let prepared = try XCTUnwrap(f.store.read())
        XCTAssertEqual(prepared.phase, .prepared)
        XCTAssertEqual(f.fault.committedPreparations, 1)
        XCTAssertEqual(f.fault.readbackFailures, readback ? 1 : 0)
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        XCTAssertTrue(f.conversation.messages.isEmpty)
        f.fault.afterPrepared = false
        f.fault.failReadbackAfterPrepared = false
        for _ in 0..<3 { f.model.checkRecovery() }
        // Another supported main composer explicitly retries the same prepared attempt.
        let other = f.reopen(); other.checkRecovery()
        await attempt(other, optional: true)
        XCTAssertEqual(try f.store.read()?.attemptID, prepared.attemptID)
        XCTAssertEqual(try f.store.read()?.phase, .returned)
        let original = try XCTUnwrap(f.tasks.tasks.first)
        var draft = original.draft; draft.title = "Synthetic edited origin"
        let edited = try TaskService(repository: f.tasks).update(original, from: draft)
        let messages = f.conversation.messages, session = f.conversation.session, bytes = try Data(contentsOf: f.store.url)
        for _ in 0..<3 { f.model.checkRecovery() }
        XCTAssertEqual(f.conversation.messages, messages)
        XCTAssertEqual(f.conversation.session, session)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        // No assignment/edit to the original model since the original Send.
        await attempt(f.model, optional: optional)
        XCTAssertEqual(f.tasks.tasks, [edited], "Unacknowledged preparation must retain its submission origin")
        XCTAssertEqual(f.conversation.messages.filter { $0.role == .user }.map(\.id), [prepared.messageID])
        XCTAssertEqual(try f.store.read()?.attemptID, prepared.attemptID)
    }

    func testNormalSendRetainsOriginAfterPreparedCommitThenError() async throws {
        try await lostPreparationAcknowledgment(optional: false)
    }

    func testOptionalSendRetainsOriginAfterPreparedCommitThenError() async throws {
        try await lostPreparationAcknowledgment(optional: true)
    }

    func testPreparedWriteReadbackFailureAlsoRetainsOrigin() async throws {
        try await lostPreparationAcknowledgment(optional: true, readback: true)
    }

    func testLostPreparationOriginCannotRepeatInboxAdvance() async throws {
        let f = try fixture()
        for title in ["Synthetic one", "Synthetic two", "Synthetic three"] {
            _ = try TaskService(repository: f.tasks).create(draft: TaskDraft(title: title))
        }
        f.model.load(); f.model.input = "Start Inbox triage"; f.model.send()
        f.fault.afterPrepared = true
        f.model.input = "Next Inbox task"; f.model.send()
        let r = try XCTUnwrap(f.store.read())
        XCTAssertEqual(r.phase, .prepared)
        XCTAssertEqual(f.conversation.session.guidedInboxSession?.visitedTaskIDs.count, 1)
        f.fault.afterPrepared = false
        let other = f.reopen(); other.checkRecovery(); await attempt(other, optional: true)
        let session = f.conversation.session, messages = f.conversation.messages, tasks = f.tasks.tasks
        XCTAssertEqual(session.guidedInboxSession?.visitedTaskIDs.count, 2)
        f.model.checkRecovery(); f.model.send()
        XCTAssertEqual(f.conversation.session, session)
        XCTAssertEqual(f.conversation.messages.map(\.id), messages.map(\.id))
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(try f.store.read()?.attemptID, r.attemptID)
    }

    func testReconstructedComposerBindsTheSameFailedPreparation() async throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic reconstructed"
        f.fault.afterPrepared = true; f.model.send(); f.fault.afterPrepared = false
        let reconstructed = f.reopen(); reconstructed.checkRecovery()
        let other = f.reopen(); other.checkRecovery(); await attempt(other, optional: true)
        let messages = f.conversation.messages, bytes = try Data(contentsOf: f.store.url)
        for _ in 0..<3 { reconstructed.checkRecovery(); await attempt(reconstructed, optional: true) }
        XCTAssertEqual(reconstructed.input, "")
        XCTAssertEqual(f.conversation.messages, messages)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testGenuineEqualTextEditAfterFailedPreparationRemainsNewIntent() async throws {
        let f = try fixture(), text = "Add synthetic intentional repeat"
        f.model.load(); f.model.input = text
        f.fault.afterPrepared = true; f.model.send(); f.fault.afterPrepared = false
        let other = f.reopen(); other.checkRecovery(); await attempt(other, optional: true)
        let task = try XCTUnwrap(f.tasks.tasks.first)
        var draft = task.draft; draft.title = "Synthetic renamed control"
        _ = try TaskService(repository: f.tasks).update(task, from: draft)
        f.model.input = ""; f.model.input = text // Genuine editing action.
        f.model.checkRecovery(); await attempt(f.model, optional: true)
        XCTAssertEqual(f.tasks.tasks.count, 2)
        XCTAssertEqual(f.conversation.messages.filter { $0.role == .user }.count, 2)
        XCTAssertEqual(f.model.input, "")
    }

    func testSameComposerExplicitPreparedRetryKeepsIdentityAndDoesNotRepeat() async throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic single composer"
        f.fault.afterPrepared = true; await attempt(f.model, optional: true)
        let prepared = try XCTUnwrap(f.store.read())
        f.fault.afterPrepared = false
        f.model.checkRecovery(); await attempt(f.model, optional: true)
        for _ in 0..<3 { f.model.checkRecovery(); await attempt(f.model, optional: true) }
        XCTAssertEqual(try f.store.read()?.attemptID, prepared.attemptID)
        XCTAssertEqual(f.conversation.messages.filter { $0.role == .user }.map(\.id), [prepared.messageID])
        XCTAssertEqual(f.tasks.tasks.count, 1)
    }

    func testPrewriteRejectionMustNotBindEqualNewDraftToOldReceipt() async throws {
        let f = try fixture(), text = "Add synthetic prewrite control"
        f.model.load(); f.model.input = text; f.model.send()
        let old = try XCTUnwrap(f.store.read()), task = try XCTUnwrap(f.tasks.tasks.first)
        f.model.input = text
        f.fault.beforePrepared = true; f.model.send(); f.fault.beforePrepared = false
        XCTAssertEqual(try f.store.read(), old)
        XCTAssertEqual(f.model.input, text)
        var draft = task.draft; draft.title = "Synthetic old renamed"
        _ = try TaskService(repository: f.tasks).update(task, from: draft)
        f.model.checkRecovery(); await attempt(f.model, optional: true)
        XCTAssertEqual(f.tasks.tasks.count, 2)
        XCTAssertNotEqual(try f.store.read()?.attemptID, old.attemptID)
    }
}

@MainActor private final class PreparationProbeFault {
    var beforePrepared = false
    var afterPrepared = false
    var committedPreparations = 0
    var failReadbackAfterPrepared = false
    var armedReadbackFailure = false
    var readbackFailures = 0
    var hideAfterWrite = false
    var unavailableReads = false
}

@MainActor private final class PreparationProbe {
    let tasks = PortableTaskRepository(tasks: [])
    let conversation = PortableConversationRepository()
    let fault = PreparationProbeFault()
    let store: MainSubmissionReceiptStore
    let service: ConversationService
    let model: ConversationViewModel
    init(directory: URL) {
        let fault = fault
        var io = MainSubmissionRecoveryIO.disk
        io.read = { url in
            if fault.unavailableReads { throw PreparationProbeError.injected }
            if fault.armedReadbackFailure {
                fault.armedReadbackFailure = false
                fault.readbackFailures += 1
                throw PreparationProbeError.injected
            }
            return try MainSubmissionRecoveryIO.disk.read(url)
        }
        io.replace = { data, url in
            let r = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data)
            if r.phase == .prepared && fault.beforePrepared { throw PreparationProbeError.injected }
            try data.write(to: url, options: .atomic)
            if r.phase == .prepared {
                fault.committedPreparations += 1
                fault.unavailableReads = fault.hideAfterWrite
                fault.armedReadbackFailure = fault.failReadbackAfterPrepared
                if fault.afterPrepared { throw PreparationProbeError.injected }
            }
        }
        store = MainSubmissionReceiptStore(directory: directory, scopeID: UUID(), io: io)
        service = ConversationService(taskService: TaskService(repository: tasks), repository: conversation, submissionPolicy: .routineOnSubmission)
        model = ConversationViewModel(service: service, intentProvider: QueuedIntentTestProvider(), receiptStore: store)
    }
    func reopen() -> ConversationViewModel {
        ConversationViewModel(service: ConversationService(taskService: TaskService(repository: tasks), repository: conversation,
            submissionPolicy: .routineOnSubmission), intentProvider: QueuedIntentTestProvider(), receiptStore: store)
    }
}

// Remediation controls in addition to the unchanged eight auditor methods.
extension PreparationOriginAuditTests {
    func testUnreadableAcknowledgmentRetainsOriginThroughOtherComposerCompletion() async throws {
        for optional in [false, true] {
            let f = try fixture(), text = "Add synthetic hidden preparation"
            f.model.load(); f.model.input = text
            f.fault.hideAfterWrite = true; f.fault.afterPrepared = true
            await attempt(f.model, optional: optional)
            let disk = try XCTUnwrap(MainSubmissionRecoveryIO.disk.read(f.store.url))
            let prepared = try JSONDecoder().decode(MainSubmissionReceipt.self, from: disk)
            XCTAssertEqual(prepared.phase, .prepared)
            for _ in 0..<3 { f.model.checkRecovery(); await attempt(f.model, optional: optional) }
            XCTAssertEqual(f.model.input, text)
            XCTAssertTrue(f.tasks.tasks.isEmpty)
            XCTAssertTrue(f.conversation.messages.isEmpty)
            var copied = ""
            f.model.copyRecoveryText { copied = $0; return true }
            XCTAssertEqual(copied, text)
            f.fault.unavailableReads = false; f.fault.hideAfterWrite = false; f.fault.afterPrepared = false
            let other = f.reopen(); other.checkRecovery(); await attempt(other, optional: true)
            let task = try XCTUnwrap(f.tasks.tasks.first)
            var draft = task.draft; draft.title = "Synthetic hidden renamed"
            let edited = try TaskService(repository: f.tasks).update(task, from: draft)
            let messages = f.conversation.messages, bytes = try Data(contentsOf: f.store.url)
            for _ in 0..<3 { f.model.checkRecovery(); await attempt(f.model, optional: optional) }
            XCTAssertEqual(f.tasks.tasks, [edited])
            XCTAssertEqual(f.conversation.messages, messages)
            XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
            XCTAssertEqual(try f.store.read()?.attemptID, prepared.attemptID)
            XCTAssertEqual(f.model.input, "")
        }
    }

    func testOriginCannotReplayAfterAnotherReturnedReceiptReplacesIt() async throws {
        let f = try fixture()
        f.model.load(); f.model.input = "Add synthetic superseded preparation"
        f.fault.afterPrepared = true; f.model.send(); f.fault.afterPrepared = false
        let other = f.reopen(); other.checkRecovery(); await attempt(other, optional: true)
        other.input = "Add synthetic subsequent request"; other.send()
        let tasks = f.tasks.tasks, messages = f.conversation.messages, bytes = try Data(contentsOf: f.store.url)
        for _ in 0..<3 { f.model.checkRecovery(); await attempt(f.model, optional: true) }
        XCTAssertEqual(f.tasks.tasks, tasks)
        XCTAssertEqual(f.conversation.messages, messages)
        XCTAssertEqual(try Data(contentsOf: f.store.url), bytes)
        XCTAssertEqual(f.model.input, "Add synthetic superseded preparation")
    }

    func testAbsentPriorReceiptPrewriteRejectionPreservesDraftAndExplicitRetry() async throws {
        let f = try fixture(), text = "Add synthetic first prewrite"
        f.model.load(); f.model.input = text; f.fault.beforePrepared = true; f.model.send()
        XCTAssertNil(try f.store.read())
        XCTAssertEqual(f.model.input, text)
        XCTAssertTrue(f.tasks.tasks.isEmpty)
        f.fault.beforePrepared = false; f.model.checkRecovery(); await attempt(f.model, optional: true)
        let receipt = try XCTUnwrap(f.store.read()), messages = f.conversation.messages
        for _ in 0..<3 { f.model.checkRecovery(); f.model.send() }
        XCTAssertEqual(f.tasks.tasks.count, 1)
        XCTAssertEqual(f.conversation.messages, messages)
        XCTAssertEqual(try f.store.read()?.attemptID, receipt.attemptID)
    }

    func testEqualTextEditDuringUnreadablePreparationRemainsNewDraft() async throws {
        let f = try fixture(), text = "Add synthetic edited hidden request"
        f.model.load(); f.model.input = text
        f.fault.hideAfterWrite = true; f.fault.afterPrepared = true
        await attempt(f.model, optional: true)
        f.model.input = ""; f.model.input = text
        f.fault.unavailableReads = false; f.fault.hideAfterWrite = false; f.fault.afterPrepared = false
        let other = f.reopen(); other.checkRecovery(); await attempt(other, optional: true)
        let task = try XCTUnwrap(f.tasks.tasks.first)
        var draft = task.draft; draft.title = "Synthetic edited hidden renamed"
        _ = try TaskService(repository: f.tasks).update(task, from: draft)
        f.model.checkRecovery(); await attempt(f.model, optional: true)
        XCTAssertEqual(f.tasks.tasks.count, 2)
        XCTAssertEqual(f.conversation.messages.filter { $0.role == .user }.count, 2)
        XCTAssertEqual(f.model.input, "")
    }
}
