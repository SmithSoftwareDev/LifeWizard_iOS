import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class StabilizationServiceTests: XCTestCase {
    func testMissingLongerReferenceNeverOpensShorterTitle() throws {
        let f = try fixture(["Pay"])
        let before = f.tasks.tasks
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("Open task conversation for Pay rent"), .handledWithoutTarget)
        XCTAssertEqual(f.tasks.tasks, before)
        XCTAssertNil(f.repository.session.focusedTaskID)
    }

    func testExactTitleWinsWithoutSubstringMatching() throws {
        let f = try fixture(["Report", "Quarterly report"])
        let expected = f.tasks.tasks[0]
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("Open task conversation for Report"), .opened(expected))
        XCTAssertEqual(f.tasks.tasks.map(\.title), ["Report", "Quarterly report"])
    }

    func testDuplicateExactTitlesAbstainAndKeepUUIDs() throws {
        let f = try fixture(["Report", "Report"])
        let before = f.tasks.tasks
        XCTAssertNotEqual(before[0].id, before[1].id)
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("Open conversation about Report"), .handledWithoutTarget)
        XCTAssertEqual(f.tasks.tasks, before)
    }

    func testIdentityPunctuationIsNotStripped() throws {
        let f = try fixture(["Release", "Release!", "Release?"])
        for task in f.tasks.tasks {
            XCTAssertEqual(try f.service.submitTaskThreadNavigation("Open task conversation for " + task.title), .opened(task))
        }
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("Open task conversation for Release."), .handledWithoutTarget)
        XCTAssertEqual(f.tasks.tasks.map(\.status), [.pending, .pending, .pending])
    }

    func testCaseAndWhitespaceAreLimitedNormalization() throws {
        let f = try fixture(["Quarterly Report"])
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("  OPEN   task conversation for  quarterly\n REPORT  "), .opened(f.tasks.tasks[0]))
    }

    func testMalformedMissingAndPartialReferencesCannotBecomeMutations() throws {
        let f = try fixture(["Report alpha", "Report beta"])
        let before = f.tasks.tasks
        for request in ["Open task conversation", "Open task conversation for", "Open conversation about   ",
                        "Open task conversation nonsense", "Open task conversationfor Pay", "Open conversationabout Pay", "Open conversation about Missing",
                        "Open conversation about Report", "Open conversation about Delete Report alpha"] {
            XCTAssertEqual(try f.service.submitTaskThreadNavigation(request), .handledWithoutTarget, request)
        }
        XCTAssertEqual(try f.service.submitTaskThreadNavigation(""), .notRequested)
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("Help with Report"), .notRequested)
        XCTAssertEqual(f.tasks.tasks, before)
        XCTAssertTrue(f.repository.messages.allSatisfy { $0.proposal == nil })
    }

    func testNavigationPersistenceBoundariesUseExactMessageIDs() throws {
        for mode in [StabilizationFaultRepository.Mode.beforeUser, .afterUser, .reply, .afterReply, .unknownFirst] {
            let tasks = PortableTaskRepository(tasks: [try LifeTask(draft: TaskDraft(title: "Alpha"))])
            let repository = StabilizationFaultRepository()
            repository.mode = mode
            let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
            let before = tasks.tasks
            XCTAssertThrowsError(try service.submitTaskThreadNavigation("Open conversation about Alpha")) { error in
                XCTAssertEqual(error as? NavigationSubmissionError, mode == .beforeUser ? .notCommitted : .recoveryRequired)
            }
            let expectedCount = mode == .beforeUser || mode == .unknownFirst ? 0 : (mode == .afterReply ? 2 : 1)
            XCTAssertEqual(repository.backing.messages.count, expectedCount)
            XCTAssertEqual(repository.backing.messages.map(\.id), Array(repository.attemptedIDs.prefix(expectedCount)))
            XCTAssertEqual(tasks.tasks, before)
        }
    }

    func testSuccessfulNavigationStoresOnlyTheRequiredPair() throws {
        let f = try fixture(["Alpha"])
        XCTAssertEqual(try f.service.submitTaskThreadNavigation("Open conversation about Alpha"), .opened(f.tasks.tasks[0]))
        XCTAssertEqual(f.repository.messages.map(\.role), [.user, .assistant])
        XCTAssertEqual(Set(f.repository.messages.map(\.id)).count, 2)
    }

    func testOldPendingProposalSurvivesWindowAndReloadWithoutMutation() throws {
        let f = try fixture(["Alpha"])
        let message = try saveDeletion(f)
        for i in 1...130 {
            try f.repository.save(ConversationMessage(role: .assistant, content: "History \(i)",
                createdAt: message.createdAt.addingTimeInterval(Double(i))))
        }
        XCTAssertFalse(try f.repository.fetchRecentMessages(limit: 120).contains { $0.id == message.id })
        let before = f.tasks.tasks
        let review = PendingProposalReview(service: f.service)
        review.load()
        XCTAssertTrue(review.isLoaded)
        XCTAssertEqual(review.messages.map(\.id), [message.id])
        let relaunched = PendingProposalReview(service: ConversationService(taskService: f.taskService, repository: f.repository))
        relaunched.load()
        XCTAssertEqual(relaunched.messages.first?.proposal?.id, message.proposal?.id)
        XCTAssertEqual(f.tasks.tasks, before)
    }

    func testPendingApproveUsesDurableIDAndCannotExecuteTwice() throws {
        let f = try fixture(["Alpha", "Keep"])
        let message = try saveDeletion(f)
        let id = try XCTUnwrap(message.proposal?.id)
        let review = PendingProposalReview(service: f.service)
        review.load()
        review.approve(id)
        XCTAssertEqual(f.tasks.tasks.map(\.title), ["Keep"])
        let after = f.tasks.tasks
        review.approve(id)
        XCTAssertEqual(f.tasks.tasks, after)
        XCTAssertNotNil(review.errorMessage)
        XCTAssertEqual(f.repository.messages.first { $0.id == message.id }?.proposal?.status, .approved)
    }

    func testPendingCancelUsesOriginalIDAndNeverWritesTasks() throws {
        let f = try fixture(["Alpha"])
        let message = try saveDeletion(f)
        let other = try saveDeletion(f)
        let before = f.tasks.tasks
        let review = PendingProposalReview(service: f.service)
        review.load()
        review.cancel(try XCTUnwrap(message.proposal?.id))
        XCTAssertEqual(f.repository.messages.first { $0.id == message.id }?.proposal?.status, .cancelled)
        XCTAssertEqual(f.repository.messages.first { $0.id == other.id }?.proposal?.status, .pending)
        XCTAssertEqual(f.tasks.tasks, before)
        XCTAssertEqual(review.messages.map(\.id), [other.id])
    }

    func testPendingApprovalRejectsChangedDeletedAndExternallyResolvedProposal() throws {
        for variant in 0...2 {
            let f = try fixture(["Alpha"])
            let message = try saveDeletion(f)
            let id = try XCTUnwrap(message.proposal?.id)
            let review = PendingProposalReview(service: f.service)
            review.load()
            if variant == 0 {
                var draft = f.tasks.tasks[0].draft
                draft.title = "Changed"
                _ = try f.taskService.update(f.tasks.tasks[0], from: draft, at: f.tasks.tasks[0].modifiedAt.addingTimeInterval(1))
            } else if variant == 1 {
                try f.tasks.delete(id: f.tasks.tasks[0].id)
            } else {
                _ = try f.service.cancel(proposalID: id)
            }
            let before = f.tasks.tasks
            review.approve(id)
            XCTAssertEqual(f.tasks.tasks, before)
            XCTAssertNotEqual(f.repository.messages.first { $0.id == message.id }?.proposal?.status, .approved)
        }
    }

    func testPendingReadFailureIsNotEmptySuccess() throws {
        let f = try fixture(["Alpha"])
        _ = try saveDeletion(f)
        let review = PendingProposalReview(service: f.service)
        review.load()
        XCTAssertEqual(review.messages.count, 1)
        f.repository.failMessageReads = true
        review.load()
        XCTAssertFalse(review.isLoaded)
        XCTAssertNotNil(review.errorMessage)
        XCTAssertEqual(review.messages.count, 1)
    }

    func testDetailsEditWaitsForDismissalAndRereadsSameUUID() throws {
        let f = try fixture(["Alpha", "Alpha similar"])
        let target = f.tasks.tasks[0]
        let coordinator = TaskDetailsEditorCoordinator(taskService: f.taskService)
        let loop = OneActionLoop(taskService: f.taskService, conversationRepository: f.repository)
        coordinator.showDetails(for: target, using: loop)
        coordinator.requestEdit(for: target.id)
        XCTAssertNil(coordinator.details)
        XCTAssertNil(coordinator.taskToEdit)
        var draft = target.draft
        draft.title = "Renamed"
        _ = try f.taskService.update(target, from: draft, at: target.modifiedAt.addingTimeInterval(1))
        coordinator.detailsDidDismiss()
        XCTAssertEqual(coordinator.taskToEdit?.id, target.id)
        XCTAssertEqual(coordinator.taskToEdit?.title, "Renamed")
        coordinator.detailsDidDismiss()
        XCTAssertEqual(coordinator.taskToEdit?.id, target.id)
        XCTAssertNil(coordinator.pendingEditID)
    }

    func testDetailsDismissCancelAndDeletedTaskNeverOpenReplacementOrWrite() throws {
        let f = try fixture(["Alpha", "Alpha similar"])
        let target = f.tasks.tasks[0]
        let coordinator = TaskDetailsEditorCoordinator(taskService: f.taskService)
        let loop = OneActionLoop(taskService: f.taskService, conversationRepository: f.repository)
        let before = f.tasks.tasks
        coordinator.showDetails(for: target, using: loop)
        coordinator.details = nil
        coordinator.detailsDidDismiss()
        XCTAssertNil(coordinator.taskToEdit)
        XCTAssertEqual(f.tasks.tasks, before)
        coordinator.showDetails(for: target, using: loop)
        coordinator.requestEdit(for: target.id)
        coordinator.requestEdit(for: target.id)
        try f.tasks.delete(id: target.id)
        coordinator.detailsDidDismiss()
        XCTAssertNil(coordinator.taskToEdit)
        XCTAssertNotNil(coordinator.errorMessage)
        XCTAssertEqual(f.tasks.tasks.map(\.id), [before[1].id])
    }

    func testDetailsLoadingAndDismissalReadFailuresAreVisibleWithoutMutation() throws {
        let f = try fixture(["Alpha"])
        let target = f.tasks.tasks[0]
        let before = f.tasks.tasks
        let coordinator = TaskDetailsEditorCoordinator(taskService: f.taskService)
        let loop = OneActionLoop(taskService: f.taskService, conversationRepository: f.repository)
        f.tasks.failReads = true
        coordinator.showDetails(for: target, using: loop)
        XCTAssertNil(coordinator.details)
        XCTAssertNotNil(coordinator.errorMessage)
        f.tasks.failReads = false
        coordinator.showDetails(for: target, using: loop)
        XCTAssertNotNil(coordinator.details)
        XCTAssertNil(coordinator.errorMessage)
        coordinator.requestEdit(for: target.id)
        f.tasks.failReads = true
        coordinator.detailsDidDismiss()
        XCTAssertNil(coordinator.taskToEdit)
        XCTAssertNil(coordinator.pendingEditID)
        XCTAssertNotNil(coordinator.errorMessage)
        XCTAssertEqual(f.tasks.tasks, before)
    }

    func testEditorSaveUsesVersionGuardAndCancelDoesNotSave() throws {
        let f = try fixture(["Alpha"])
        let target = f.tasks.tasks[0]
        let coordinator = TaskDetailsEditorCoordinator(taskService: f.taskService)
        let loop = OneActionLoop(taskService: f.taskService, conversationRepository: f.repository)
        coordinator.showDetails(for: target, using: loop)
        coordinator.requestEdit(for: target.id)
        coordinator.detailsDidDismiss()
        var draft = target.draft
        draft.title = "Saved"
        let saved = try coordinator.save(draft)
        XCTAssertEqual(saved, f.tasks.tasks[0])
        XCTAssertEqual(saved.id, target.id)
        XCTAssertEqual(f.tasks.tasks[0].id, target.id)
        XCTAssertEqual(f.tasks.tasks[0].title, "Saved")
        XCTAssertThrowsError(try coordinator.save(draft))
        XCTAssertNotNil(coordinator.errorMessage)
        let before = f.tasks.tasks
        coordinator.taskToEdit = nil
        XCTAssertEqual(f.tasks.tasks, before)
    }

    func testTaskThreadRereadsRenameImmediatelyBeforeAppend() throws {
        let f = try fixture(["Alpha"])
        let target = f.tasks.tasks[0]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"))
        let session = TaskConversationSession(taskID: target.id, taskService: f.taskService, store: store)
        session.load()
        XCTAssertTrue(session.append("First"))
        let firstIDs = try XCTUnwrap(session.thread).messages.map(\.id)
        var draft = target.draft
        draft.title = "Renamed"
        _ = try f.taskService.update(target, from: draft, at: target.modifiedAt.addingTimeInterval(1))
        XCTAssertTrue(session.append("Second"))
        XCTAssertEqual(session.thread?.taskID, target.id)
        XCTAssertEqual(session.thread?.taskTitleAtLastUpdate, "Renamed")
        XCTAssertEqual(Array(try XCTUnwrap(session.thread).messages.prefix(2)).map(\.id), firstIDs)
        XCTAssertEqual(session.thread?.progressSummary, "Second")
        let relaunched = TaskConversationSession(taskID: target.id, taskService: f.taskService, store: store)
        relaunched.load()
        XCTAssertEqual(relaunched.thread, session.thread)
    }

    func testCompletedDeletedAndUnreadableTasksKeepRetainedHistoryReadOnly() throws {
        for variant in 0...3 {
            let f = try fixture(["Alpha", "Alpha similar"])
            let target = f.tasks.tasks[0]
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"))
            let session = TaskConversationSession(taskID: target.id, taskService: f.taskService, store: store)
            session.load()
            XCTAssertTrue(session.append("Retain this"))
            let saved = try XCTUnwrap(session.thread)
            if variant == 0 {
                _ = try f.taskService.setStatus(.completed, for: target)
            } else if variant == 1 {
                try f.tasks.delete(id: target.id)
            } else if variant == 2 {
                f.tasks.failReads = true
            } else {
                _ = try f.taskService.setStatus(.cancelled, for: target)
            }
            let before = f.tasks.tasks
            XCTAssertFalse(session.append("Must not save"))
            XCTAssertFalse(session.canWrite)
            XCTAssertEqual(try store.retainedThread(taskID: target.id), saved)
            XCTAssertEqual(f.tasks.tasks, before)
            XCTAssertNotNil(session.errorMessage)
            f.tasks.failReads = false
            let staleDestination = TaskConversationSession(taskID: target.id, taskService: f.taskService, store: store)
            staleDestination.load()
            if variant != 2 { XCTAssertFalse(staleDestination.canWrite) }
            XCTAssertEqual(staleDestination.thread?.messages, saved.messages)
        }
    }

    private func fixture(_ titles: [String]) throws -> StabilizationFixture {
        let tasks = PortableTaskRepository(tasks: try titles.map { try LifeTask(draft: TaskDraft(title: $0)) })
        let repository = PortableConversationRepository()
        let taskService = TaskService(repository: tasks)
        return StabilizationFixture(tasks: tasks, repository: repository, taskService: taskService,
            service: ConversationService(taskService: taskService, repository: repository))
    }

    private func saveDeletion(_ f: StabilizationFixture) throws -> ConversationMessage {
        let target = f.tasks.tasks[0]
        // Exercise fresh production capture, including its deletion snapshot.
        // Legacy serialized proposals have separate fail-closed coverage.
        return try XCTUnwrap(f.service.submit("Delete " + target.title,
                                             at: Date(timeIntervalSince1970: 100)).last)
    }
}

@MainActor
private struct StabilizationFixture {
    let tasks: PortableTaskRepository
    let repository: PortableConversationRepository
    let taskService: TaskService
    let service: ConversationService
}

@MainActor
final class StabilizationFaultRepository: ConversationRepository {
    enum Mode: Equatable { case none, beforeUser, afterUser, reply, afterReply, unknownFirst, refresh }
    let backing = PortableConversationRepository()
    var mode: Mode = .none
    var attemptedIDs: [UUID] = []

    func fetchMessages() throws -> [ConversationMessage] { try backing.fetchMessages() }
    func fetchMessage(id: UUID) throws -> ConversationMessage? {
        if mode == .unknownFirst { throw ConversationRepositoryError.storage("Probe unavailable") }
        return backing.messages.first { $0.id == id }
    }
    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] {
        if mode == .refresh && backing.messages.count >= 2 { throw ConversationRepositoryError.storage("Refresh unavailable") }
        return try backing.fetchRecentMessages(limit: limit)
    }
    func save(_ message: ConversationMessage) throws {
        attemptedIDs.append(message.id)
        let count = attemptedIDs.count
        if count == 1 && (mode == .beforeUser || mode == .unknownFirst) ||
            count == 2 && mode == .reply {
            throw ConversationRepositoryError.storage("Before write")
        }
        try backing.save(message)
        if count == 1 && mode == .afterUser || count == 2 && mode == .afterReply {
            throw ConversationRepositoryError.storage("Unknown write result")
        }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws { try backing.save(message, session: session) }
    func deleteAll() throws { try backing.deleteAll() }
    func deleteAll(session: CapacityContext) throws { try backing.deleteAll(session: session) }
    func fetchSession() throws -> CapacityContext { try backing.fetchSession() }
    func saveSession(_ context: CapacityContext) throws { try backing.saveSession(context) }
}
