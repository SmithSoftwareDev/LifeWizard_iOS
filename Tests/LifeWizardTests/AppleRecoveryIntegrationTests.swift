#if canImport(SwiftData)
import Foundation
import SwiftData
import XCTest
@testable import LifeWizard

/// TEST_ADDED_NOT_EXECUTED in Linux. Each fixture uses a synthetic disposable
/// actual SwiftData container and actual receipt file, never default app storage.
@MainActor
final class AppleRecoveryIntegrationTests: XCTestCase {
    private func directory() throws -> URL {
        // Only canonicalize the system-owned temporary root, not a supplied
        // application-store path (whose symlink rejection remains under test).
        let url = try canonicalTestTemporaryDirectory()
            .appendingPathComponent("LW028-Synthetic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testPersistedCompletionTimeIsNeverInferredFromCreationDate() throws {
        let created = Date(timeIntervalSince1970: 100)
        let completion = Date(timeIntervalSince1970: 200)
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic task", status: .completed),
                                createdAt: created, completedAt: completion)
        let record = try PersistedTask(task: task)
        XCTAssertEqual(try record.task().completedAt, completion)
        record.completedAt = nil
        let legacy = try record.task()
        XCTAssertEqual(legacy.createdAt, created)
        XCTAssertEqual(legacy.status, .completed)
        XCTAssertNil(legacy.completedAt)
        XCTAssertEqual(legacy.threadCompletionTime, "This task has no recorded completion time.")
    }

    #if os(iOS) && !targetEnvironment(simulator)
    func testTaskThreadFilesUseFirstUnlockProtectionAfterAtomicReplacement() throws {
        let support = try TaskConversationStore.applicationSupportURL().deletingLastPathComponent()
        let root = support.appendingPathComponent("LW-Protection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let url = root.appendingPathComponent("threads.json")
        let store = TaskConversationStore(fileURL: url)
        let task = try LifeTask(draft: TaskDraft(title: "Synthetic task"))
        let draftURL = url.appendingPathExtension(task.id.uuidString + ".drafts.json")
        let files = [url, store.journalURL, draftURL]

        func verifyProtection() throws {
            for file in files {
                var fresh = URL(fileURLWithPath: file.path)
                fresh.removeAllCachedResourceValues()
                XCTAssertEqual(try fresh.resourceValues(forKeys: [.fileProtectionKey]).fileProtection,
                               .completeUntilFirstUserAuthentication, file.lastPathComponent)
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType,
                               .completeUntilFirstUserAuthentication, file.lastPathComponent)
            }
        }

        let initial = TaskConversationStore.ConflictDraft(id: UUID(), text: "Initial draft")
        let replacement = TaskConversationStore.ConflictDraft(id: UUID(), text: "Replacement draft")
        _ = try store.thread(for: task)
        try store.replaceDraft(for: task.id, previous: nil, with: initial)
        try verifyProtection()
        let previous = try store.appendUserMessage("Previous synthetic message", to: task)
        let initialBytes = try files.map { try Data(contentsOf: $0) }
        // Exercise existing files irrespective of this phone's default class.
        // Only the legacy transcript and journal lacked an explicit class.
        for file in [url, store.journalURL] {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.none],
                                                  ofItemAtPath: file.path)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, FileProtectionType.none)
        }
        let legacy = TaskConversationStore(fileURL: url)
        XCTAssertEqual(try legacy.retainedThread(taskID: task.id)?.messages, previous.messages)
        XCTAssertNil(try legacy.recovery(taskID: task.id))
        for (file, before) in zip(files, initialBytes) {
            XCTAssertEqual(try Data(contentsOf: file), before, file.lastPathComponent)
        }
        let initialInodes = try files.map { file in
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
        }

        try legacy.replaceDraft(for: task.id, previous: initial.id, with: replacement)
        let result = try legacy.submit("Synthetic submitted text", to: task)
        XCTAssertEqual(result.outcome, .committed)
        try verifyProtection()
        for (file, before) in zip(files, initialBytes) {
            XCTAssertNotEqual(try Data(contentsOf: file), before, file.lastPathComponent)
        }
        for (file, before) in zip(files, initialInodes) {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertNotEqual(try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber), before,
                              file.lastPathComponent)
        }

        let reopened = TaskConversationStore(fileURL: url)
        XCTAssertEqual(try reopened.recovery(taskID: task.id)?.receipt, result.receipt)
        XCTAssertEqual(try reopened.ordinaryDrafts(for: task.id), [replacement])
        XCTAssertEqual(try reopened.retainedThread(taskID: task.id)?.messages,
                       previous.messages + [result.receipt.user, result.receipt.assistant])
    }
    #endif

    func testPreparedAndReturnedReceiptsSurviveActualContainerReopen() throws {
        let dir = try directory()
        let id: UUID
        do {
            let f = try AppleRecoveryFixture(dir)
            try f.session.prepareForComposer("Add synthetic Alpha", aiEnabled: false)
            id = try XCTUnwrap(f.store.read()?.messageID)
        }
        do {
            let f = try AppleRecoveryFixture(dir)
            for _ in 0..<3 { f.session.reload() }
            XCTAssertEqual(f.session.evidence, .definitelyUncommitted)
            XCTAssertTrue(try f.tasks.allTasks().isEmpty)
            try f.session.send()
            XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: true))
            XCTAssertEqual(try f.repository.fetchMessages().filter { $0.role == .user }.map(\.id), [id])
        }
        let reopened = try AppleRecoveryFixture(dir)
        for _ in 0..<3 { reopened.session.reload() }
        XCTAssertEqual(reopened.session.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(try reopened.tasks.allTasks().count, 1)
        XCTAssertThrowsError(try reopened.session.send())
        XCTAssertEqual(try reopened.repository.fetchMessages().filter { $0.role == .user }.map(\.id), [id])
    }

    func testPreWriteCommitThenThrowAndTaskOutcomeFailureUseRealRepositories() throws {
        for fault in [AppleRecoveryRepository.Fault.beforeUser, .afterUser, .outcome] {
            let dir = try directory()
            let id: UUID
            do {
                let f = try AppleRecoveryFixture(dir)
                try f.session.prepareForComposer("Add synthetic Alpha")
                id = try XCTUnwrap(f.store.read()?.messageID)
                f.repository.fault = fault
                XCTAssertThrowsError(try f.session.send())
                XCTAssertEqual(f.session.evidence, fault == .beforeUser ? .unknown : .inputCommitted(processingReturned: false))
            }
            let reopened = try AppleRecoveryFixture(dir)
            for _ in 0..<3 { reopened.session.reload() }
            XCTAssertTrue(reopened.session.blocksOtherWrites)
            XCTAssertThrowsError(try reopened.session.send())
            let messages = try reopened.repository.fetchMessages()
            XCTAssertEqual(messages.filter { $0.role == .user }.map(\.id), fault == .beforeUser ? [] : [id])
            XCTAssertEqual(try reopened.tasks.allTasks().count, fault == .outcome ? 1 : 0)
            if fault == .outcome {
                let proposal = try XCTUnwrap(messages.compactMap(\.proposal).first)
                XCTAssertEqual(proposal.status, .executing)
                XCTAssertThrowsError(try reopened.service.approve(proposalID: proposal.id))
            }
        }
    }

    func testUnavailableReadbackAndIdentityConflictRetainTextWithoutReplay() throws {
        let f = try AppleRecoveryFixture(directory())
        try f.session.prepareForComposer("Add synthetic Alpha")
        f.repository.fault = .afterUser
        XCTAssertThrowsError(try f.session.send())
        let receipt = try XCTUnwrap(f.store.read())
        f.repository.unreadable = true
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertEqual(f.session.recoverableText, receipt.originalText)
        f.repository.unreadable = false; f.repository.fault = .none
        try f.repository.save(ConversationMessage(id: receipt.messageID, role: .assistant,
            content: "Conflicting synthetic content", createdAt: receipt.createdAt))
        for _ in 0..<3 { f.session.reload() }
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertNotNil(try f.store.read())
        XCTAssertThrowsError(try f.session.send())
        XCTAssertTrue(try f.tasks.allTasks().isEmpty)
    }

    func testDeletionMarkerPreparationFailureCannotDeleteHistory() throws {
        var io = MainSubmissionRecoveryIO.disk
        io.replace = { data, url in
            if try JSONDecoder().decode(MainSubmissionReceipt.self, from: data).phase == .deletingHistory {
                throw AppleRecoveryFault.injected
            }
            try data.write(to: url, options: .atomic)
        }
        let f = try AppleRecoveryFixture(directory(), io: io)
        try f.session.prepareForComposer("Add synthetic Alpha"); try f.session.send()
        let before = try f.repository.fetchMessages()
        XCTAssertThrowsError(try f.session.deleteHistory())
        XCTAssertEqual(try f.repository.fetchMessages(), before)
        XCTAssertEqual(try f.store.read()?.phase, .returned)
    }

    func testDeletionFailureAndPartialHistoryRemainNonExecuting() throws {
        let f = try AppleRecoveryFixture(directory())
        try f.session.prepareForComposer("Add synthetic Alpha"); try f.session.send()
        f.repository.fault = .delete
        let before = try f.repository.fetchMessages()
        XCTAssertThrowsError(try f.session.deleteHistory())
        f.repository.fault = .none
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .inputCommitted(processingReturned: true))
        XCTAssertEqual(try f.repository.fetchMessages(), before)
        // Marker exists but a nonempty partial transcript lacks the exact input.
        var marker = try XCTUnwrap(f.store.read()); let prior = marker
        marker.phase = .deletingHistory
        try f.store.replace(marker, expecting: prior)
        try f.repository.base.deleteAll()
        try f.repository.save(ConversationMessage(role: .assistant, content: "Unrelated retained history"))
        for _ in 0..<3 { f.session.reload() }
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertEqual(try f.store.read()?.phase, .deletingHistory)
        XCTAssertEqual(try f.repository.fetchMessages().count, 1)
        XCTAssertEqual(try f.tasks.allTasks().count, 1)
    }

    func testPostDeletionCleanupBeforeAndAfterRemovalFailuresReopenSafely() throws {
        for removeFirst in [false, true] {
            let dir = try directory()
            var io = MainSubmissionRecoveryIO.disk
            io.remove = { url in
                if removeFirst { try FileManager.default.removeItem(at: url) }
                throw AppleRecoveryFault.injected
            }
            do {
                let f = try AppleRecoveryFixture(dir, io: io)
                try f.session.prepareForComposer("Add synthetic Alpha"); try f.session.send()
                XCTAssertThrowsError(try f.session.deleteHistory())
                XCTAssertTrue(try f.repository.fetchMessages().isEmpty)
            }
            let f = try AppleRecoveryFixture(dir)
            for _ in 0..<3 { f.session.reload() }
            XCTAssertEqual(f.session.evidence, .idle)
            XCTAssertNil(try f.store.read())
            XCTAssertEqual(try f.tasks.allTasks().count, 1)
            XCTAssertTrue(try f.repository.fetchMessages().isEmpty)
        }
    }

    func testUnmarkedMissingReturnedMessageAndUnsupportedReceiptFailClosed() throws {
        let f = try AppleRecoveryFixture(directory())
        try f.session.prepareForComposer("Add synthetic Alpha"); try f.session.send()
        try f.repository.base.deleteAll()
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertNotNil(try f.store.read())
        let original = try Data(contentsOf: f.store.url)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String:Any])
        json["version"] = 99
        let invalid = try JSONSerialization.data(withJSONObject: json)
        try invalid.write(to: f.store.url, options: .atomic)
        f.session.reload()
        XCTAssertEqual(f.session.evidence, .unknown)
        XCTAssertEqual(try Data(contentsOf: f.store.url), invalid)
        XCTAssertThrowsError(try f.session.send())
    }

    func testLegacyOptionalModeAndApplicationFactoryAttributesAreExplicit() throws {
        let f = try AppleRecoveryFixture(directory())
        try f.session.prepareForComposer("Add synthetic Alpha")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.store.url)) as? [String:Any])
        json.removeValue(forKey: "interpretationMode")
        try JSONSerialization.data(withJSONObject: json).write(to: f.store.url, options: .atomic)
        let session = MainSubmissionRecoverySession(service: f.service, receipts: f.store)
        session.reload()
        XCTAssertEqual(session.evidence, .definitelyUncommitted)
        XCTAssertTrue(session.statusText?.contains("not recorded") == true)
        let support = try directory()
        let factory = MainSubmissionRecoverySession.applicationStore(applicationSupport: support)
        let factorySession = MainSubmissionRecoverySession(service: f.service, receipts: factory)
        try factorySession.prepareForComposer("Add synthetic Beta")
        try factorySession.send()
        XCTAssertEqual(try factory.read()?.phase, .returned, "Factory receipt replacement should complete through its protected writer")
        let attrs = try FileManager.default.attributesOfItem(atPath: factory.url.path)
        let excluded = try factory.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        print("LW028_FILE_ATTRIBUTES protection=\(String(describing: attrs[FileAttributeKey(rawValue: "NSFileProtectionKey")])) excludedFromBackup=\(String(describing: excluded))")
        XCTAssertNotEqual(excluded, true, "Recovery text must not deliberately be excluded from backup")
        #if os(iOS)
        var fresh = URL(fileURLWithPath: factory.url.path)
        fresh.removeAllCachedResourceValues()
        let observed = try fresh.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
        print("LW028_URL_PROTECTION basename=\(factory.url.lastPathComponent) protection=\(String(describing: observed))")
        XCTAssertEqual(observed, URLFileProtection.completeUntilFirstUserAuthentication)
        #if targetEnvironment(simulator)
        // Some Simulator Foundation versions omit this FileManager attribute.
        // The strict, uncached URL assertion above remains mandatory.
        if let raw = attrs[.protectionKey] {
            XCTAssertEqual(raw as? FileProtectionType, .completeUntilFirstUserAuthentication)
        }
        #else
        XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
        #endif
        let link = support.appendingPathComponent("linked-support")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: support)
        let unsafe = MainSubmissionRecoverySession.applicationStore(applicationSupport: link)
        XCTAssertThrowsError(try unsafe.read())
    }

    func testRealStatusAndPendingReviewHaveNoTaskWritesAndNoHistoryReplay() throws {
        let f = try AppleRecoveryFixture(directory())
        let original = try f.tasks.create(draft: TaskDraft(title: "Synthetic Alpha"))
        try f.session.prepareForComposer("Status?"); try f.session.send()
        let messages = try f.repository.fetchMessages()
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages.allSatisfy { $0.proposal == nil })
        let review = PendingProposalReview(service: f.service, permitsWrite: {
            f.session.reload(); return !f.session.blocksOtherWrites
        })
        review.load()
        XCTAssertTrue(review.messages.isEmpty)
        for _ in 0..<3 { f.session.reload() }
        XCTAssertEqual(try f.tasks.allTasks(), [original])
        XCTAssertEqual(try f.repository.fetchMessages(), messages)
    }
}

private enum AppleRecoveryFault: Error { case injected }

@MainActor
private final class AppleRecoveryFixture {
    let container: ModelContainer
    let context: ModelContext
    let tasks: TaskService
    let repository: AppleRecoveryRepository
    let store: MainSubmissionReceiptStore
    let service: ConversationService
    let session: MainSubmissionRecoverySession
    init(_ directory: URL, io: MainSubmissionRecoveryIO = .disk) throws {
        container = try TaskModelContainer.make(storeURL: directory.appendingPathComponent("synthetic.store"))
        context = ModelContext(container)
        tasks = TaskService(repository: SwiftDataTaskRepository(context: context))
        repository = AppleRecoveryRepository(base: SwiftDataConversationRepository(context: context))
        store = MainSubmissionReceiptStore(directory: directory,
            scopeID: UUID(uuidString: "02800000-0000-4000-8000-000000000001")!, io: io)
        service = ConversationService(taskService: tasks, repository: repository, submissionPolicy: .routineOnSubmission)
        session = MainSubmissionRecoverySession(service: service, receipts: store)
    }
}

/// Faults wrap real commit/read operations. They do not emulate a SwiftData
/// transaction, and a throw after commit is not asserted to roll anything back.
@MainActor
private final class AppleRecoveryRepository: ConversationRepository {
    enum Fault { case none, beforeUser, afterUser, outcome, delete }
    let base: SwiftDataConversationRepository
    var fault = Fault.none
    var unreadable = false
    init(base: SwiftDataConversationRepository) { self.base = base }
    func fetchMessages() throws -> [ConversationMessage] {
        if unreadable { throw AppleRecoveryFault.injected }
        return try base.fetchMessages()
    }
    func save(_ message: ConversationMessage) throws {
        if message.role == .user && fault == .beforeUser || message.proposal?.status == .approved && fault == .outcome {
            throw AppleRecoveryFault.injected
        }
        try base.save(message)
        if message.role == .user && fault == .afterUser { throw AppleRecoveryFault.injected }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws { try base.save(message, session: session) }
    func deleteAll() throws { try base.deleteAll() }
    func deleteAll(session: CapacityContext) throws {
        if fault == .delete { throw AppleRecoveryFault.injected }
        try base.deleteAll(session: session)
    }
    func fetchSession() throws -> CapacityContext { try base.fetchSession() }
    func saveSession(_ session: CapacityContext) throws { try base.saveSession(session) }
}
#endif
