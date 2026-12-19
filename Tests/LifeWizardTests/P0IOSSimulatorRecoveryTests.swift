#if canImport(SwiftData)
import Foundation
import SwiftData
import XCTest
@testable import LifeWizard

/// Independent containers share only synthetic disk storage and the receipt URL.
/// No production store, UI injection, notification delivery or model download.
@MainActor
final class P0IOSSimulatorRecoveryTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = try canonicalTestTemporaryDirectory().appendingPathComponent("P0-Simulator-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func send(_ model: ConversationViewModel, optional: Bool) async {
        if optional { await model.sendWithOptionalInference(aiEnabled: true)?.value }
        else { model.send() }
    }

    func testPreparedCommitErrorAcrossIndependentComposersPreservesOriginAndNewEqualText() async throws {
        for optional in [false, true] {
            let dir = try directory(), a = try SimulatorDiskFixture(dir)
            let text = "Add synthetic simulator origin"
            a.model.checkRecovery(); a.model.input = text
            a.fault.afterPrepared = true
            await send(a.model, optional: optional)
            let prepared = try XCTUnwrap(a.receipts.read())
            XCTAssertEqual(prepared.phase, .prepared)
            XCTAssertNotNil(a.model.errorMessage)
            XCTAssertEqual(a.model.input, text)
            a.fault.afterPrepared = false
            do {
                let b = try SimulatorDiskFixture(dir)
                b.model.checkRecovery()
                XCTAssertEqual(b.model.input, text)
                XCTAssertTrue(try b.tasks.allTasks().isEmpty)
                await send(b.model, optional: optional)
                XCTAssertEqual(try b.receipts.read()?.attemptID, prepared.attemptID)
                XCTAssertEqual(try b.receipts.read()?.phase, .returned)
            }
            do {
                let independent = try SimulatorDiskFixture(dir)
                let task = try XCTUnwrap(independent.tasks.allTasks().first)
                var draft = task.draft; draft.title = "Synthetic renamed control"
                _ = try independent.tasks.update(task, from: draft)
            }
            let bytes = try Data(contentsOf: a.receipts.url)
            for _ in 0..<3 { a.model.checkRecovery(); await send(a.model, optional: optional) }
            XCTAssertEqual(a.model.input, "")
            do {
                let independent = try SimulatorDiskFixture(dir)
                XCTAssertEqual(try independent.tasks.allTasks().count, 1)
                XCTAssertEqual(try independent.repository.fetchMessages().filter { $0.role == .user }.map(\.id), [prepared.messageID])
                XCTAssertEqual(try Data(contentsOf: a.receipts.url), bytes)
            }
            // A deliberate equal-text edit has a new draft identity and is valid new intent.
            let fresh = try SimulatorDiskFixture(dir)
            fresh.model.checkRecovery(); fresh.model.input = text
            fresh.model.checkRecovery()
            XCTAssertEqual(fresh.model.input, text)
            await send(fresh.model, optional: optional)
            let final = try SimulatorDiskFixture(dir)
            XCTAssertEqual(try final.tasks.allTasks().count, 2)
            XCTAssertEqual(try final.repository.fetchMessages().filter { $0.role == .user }.count, 2)
            XCTAssertNotEqual(try final.receipts.read()?.attemptID, prepared.attemptID)
            XCTAssertTrue(try SwiftDataReminderRepository(context: final.context).fetchReminders().isEmpty)
        }
    }

    func testReturnedReceiptTransientExactReadFailureReopenAndCopyNeverReplay() throws {
        let dir = try directory(), text = "Add synthetic simulator returned"
        do {
            let a = try SimulatorDiskFixture(dir)
            a.model.checkRecovery(); a.model.input = text; a.model.send()
            XCTAssertEqual(try a.receipts.read()?.phase, .returned)
        }
        let b = try SimulatorDiskFixture(dir)
        let receipt = try XCTUnwrap(b.receipts.read()), bytes = try Data(contentsOf: b.receipts.url)
        let messages = try b.repository.fetchMessages(), session = try b.repository.fetchSession()
        b.repository.failNextExact = true
        b.model.checkRecovery()
        XCTAssertEqual(b.repository.exactFailures, 1)
        XCTAssertEqual(b.model.input, "", "Final verified committed evidence must consume only restored origin")
        var copied = ""
        b.model.copyRecoveryText { copied = $0; return true }
        XCTAssertEqual(copied, text)
        for _ in 0..<3 { b.model.checkRecovery(); b.model.send() }
        let final = try SimulatorDiskFixture(dir)
        final.model.checkRecovery()
        XCTAssertEqual(try final.tasks.allTasks().count, 1)
        XCTAssertEqual(try final.repository.fetchMessages(), messages)
        XCTAssertEqual(try final.repository.fetchSession(), session)
        XCTAssertEqual(try Data(contentsOf: final.receipts.url), bytes)
        XCTAssertEqual(try final.receipts.read()?.messageID, receipt.messageID)
    }

    func testUserMessageCommitThenErrorReopenRemainsBlockedWithoutTaskOrReplay() throws {
        let dir = try directory(), text = "Add synthetic simulator uncertain"
        do {
            let a = try SimulatorDiskFixture(dir)
            a.model.checkRecovery(); a.repository.throwAfterUser = true
            a.model.input = text; a.model.send()
            XCTAssertEqual(a.repository.userCommits, 1)
            XCTAssertEqual(try a.receipts.read()?.phase, .started)
            XCTAssertTrue(try a.tasks.allTasks().isEmpty)
        }
        let b = try SimulatorDiskFixture(dir)
        let receipt = try XCTUnwrap(b.receipts.read()), bytes = try Data(contentsOf: b.receipts.url)
        let messages = try b.repository.fetchMessages(), session = try b.repository.fetchSession()
        for _ in 0..<3 { b.model.checkRecovery(); b.model.send() }
        XCTAssertEqual(b.model.recovery.evidence, .inputCommitted(processingReturned: false))
        XCTAssertTrue(b.model.recovery.blocksOtherWrites)
        var copied = ""; b.model.copyRecoveryText { copied = $0; return true }
        XCTAssertEqual(copied, text)
        let final = try SimulatorDiskFixture(dir)
        XCTAssertTrue(try final.tasks.allTasks().isEmpty)
        XCTAssertEqual(try final.repository.fetchMessages(), messages)
        XCTAssertEqual(messages.filter { $0.role == .user }.map(\.id), [receipt.messageID])
        XCTAssertEqual(try final.repository.fetchSession(), session)
        XCTAssertEqual(try Data(contentsOf: final.receipts.url), bytes)
        XCTAssertTrue(try SwiftDataReminderRepository(context: final.context).fetchReminders().isEmpty)
    }
}

private enum SimulatorFault: Error { case injected }
@MainActor private final class SimulatorReceiptFault { var afterPrepared = false }

@MainActor private final class SimulatorDiskFixture {
    let container: ModelContainer
    let context: ModelContext
    let tasks: TaskService
    let repository: SimulatorConversationRepository
    let receipts: MainSubmissionReceiptStore
    let model: ConversationViewModel
    let fault = SimulatorReceiptFault()
    init(_ directory: URL) throws {
        container = try TaskModelContainer.make(storeURL: directory.appendingPathComponent("synthetic.store"))
        context = ModelContext(container)
        tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
        repository = SimulatorConversationRepository(base: SwiftDataConversationRepository(context: context))
        let fault = fault
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            let receipt = try JSONDecoder().decode(MainSubmissionReceipt.self, from: data)
            try data.write(to: url, options: .atomic)
            if fault.afterPrepared && receipt.phase == .prepared { throw SimulatorFault.injected }
        }
        receipts = MainSubmissionReceiptStore(directory: directory,
            scopeID: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!, io: io)
        let service = ConversationService(taskService: tasks, repository: repository, submissionPolicy: .routineOnSubmission)
        model = ConversationViewModel(service: service, intentProvider: QueuedIntentTestProvider(), receiptStore: receipts)
    }
}

@MainActor private final class SimulatorConversationRepository: ConversationRepository {
    let base: SwiftDataConversationRepository
    var failNextExact = false
    var exactFailures = 0
    var throwAfterUser = false
    var userCommits = 0
    init(base: SwiftDataConversationRepository) { self.base = base }
    func fetchMessage(id: UUID) throws -> ConversationMessage? {
        if failNextExact { failNextExact = false; exactFailures += 1; throw SimulatorFault.injected }
        return try base.fetchMessage(id: id)
    }
    func fetchMessages() throws -> [ConversationMessage] { try base.fetchMessages() }
    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] { try base.fetchRecentMessages(limit: limit) }
    func fetchSession() throws -> CapacityContext { try base.fetchSession() }
    func save(_ message: ConversationMessage) throws {
        try base.save(message)
        if message.role == .user { userCommits += 1; if throwAfterUser { throw SimulatorFault.injected } }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws { try base.save(message, session: session) }
    func saveSession(_ session: CapacityContext) throws { try base.saveSession(session) }
    func deleteAll() throws { try base.deleteAll() }
    func deleteAll(session: CapacityContext) throws { try base.deleteAll(session: session) }
}
#endif
