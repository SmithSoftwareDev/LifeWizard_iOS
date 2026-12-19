import XCTest
import SwiftData
@testable import LifeWizard

@MainActor
final class NavigationArchitectureTests: XCTestCase {
    func testModelProvenanceSurvivesDiskReopenAlongsideLegacyLiteralReplies() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let literal = ConversationMessage(role: .assistant, content: "**[literal](https://example.invalid)**")
        var generated = ConversationMessage(role: .assistant, content: literal.content)
        generated.localModelReply = true
        do {
            let container = try TaskModelContainer.make(storeURL: url)
            let repository = SwiftDataConversationRepository(context: ModelContext(container))
            try repository.save(literal)
            try repository.save(generated)
        }
        let reopened = try TaskModelContainer.make(storeURL: url)
        let repository = SwiftDataConversationRepository(context: ModelContext(reopened))
        XCTAssertEqual(try repository.fetchMessage(id: literal.id), literal)
        XCTAssertEqual(try repository.fetchMessage(id: generated.id), generated)
    }

    func testConversationRemainsPrimaryWhenSettingsIsPresentedAndDismissed() throws {
        var navigation = ConversationFirstNavigation()
        XCTAssertNil(navigation.secondaryPresentation)

        let fixture = try makeFixture(titles: ["Pay bill"])
        fixture.repository.messages = [ConversationMessage(role: .assistant, content: "Keep this conversation.", createdAt: Date(timeIntervalSince1970: 1))]
        fixture.model.load()
        let messagesBefore = fixture.model.messages
        let tasksBefore = fixture.tasks.tasks

        navigation.present(.settings)
        XCTAssertEqual(navigation.secondaryPresentation, .settings)
        navigation.dismiss(.settings)

        XCTAssertNil(navigation.secondaryPresentation)
        XCTAssertEqual(fixture.model.messages, messagesBefore)
        XCTAssertEqual(fixture.tasks.tasks, tasksBefore)
    }

    func testPrioritiesAndSettingsAreSecondaryPresentationsNotPersistentTabs() {
        var navigation = ConversationFirstNavigation()

        navigation.present(.priorities)
        XCTAssertEqual(navigation.secondaryPresentation, .priorities)
        navigation.present(.settings)
        XCTAssertEqual(navigation.secondaryPresentation, .settings)
        navigation.dismiss(.settings)

        XCTAssertNil(navigation.secondaryPresentation)
    }

    func testExactTaskConversationRequestOpensTheResolvedTaskWithoutMutation() throws {
        let fixture = try makeFixture(titles: ["Alpha report", "Beta report"])
        let expected = try XCTUnwrap(fixture.tasks.tasks.last)
        let tasksBefore = fixture.tasks.tasks

        fixture.model.load()
        fixture.model.input = "Open task conversation for Beta report"
        fixture.model.send()

        XCTAssertEqual(fixture.model.requestedTaskThread?.id, expected.id)
        XCTAssertEqual(fixture.tasks.tasks, tasksBefore)
        XCTAssertTrue(fixture.repository.messages.last?.content.contains("Opening the conversation for Beta report.") == true)
    }

    func testAmbiguousAndMissingTaskConversationRequestsOpenNoThreadAndMutateNoTask() throws {
        let ambiguous = try makeFixture(titles: ["Plan", "Plan"])
        XCTAssertNotEqual(ambiguous.tasks.tasks[0].id, ambiguous.tasks.tasks[1].id)
        let ambiguousBefore = ambiguous.tasks.tasks
        ambiguous.model.load()
        ambiguous.model.input = "Open task conversation for Plan"
        ambiguous.model.send()

        XCTAssertNil(ambiguous.model.requestedTaskThread)
        XCTAssertEqual(ambiguous.tasks.tasks, ambiguousBefore)
        XCTAssertTrue(ambiguous.repository.messages.last?.content.contains("multiple tasks") == true)

        let missing = try makeFixture(titles: ["Plan report"])
        let missingBefore = missing.tasks.tasks
        missing.model.load()
        missing.model.input = "Open task conversation for Missing task"
        missing.model.send()

        XCTAssertNil(missing.model.requestedTaskThread)
        XCTAssertEqual(missing.tasks.tasks, missingBefore)
        XCTAssertTrue(missing.repository.messages.last?.content.contains("couldn’t find one task") == true)
    }

    private func makeFixture(titles: [String]) throws -> (model: ConversationViewModel, tasks: PortableTaskRepository, repository: PortableConversationRepository) {
        let tasks = try titles.map { try LifeTask(draft: TaskDraft(title: $0)) }
        let taskRepository = PortableTaskRepository(tasks: tasks)
        let repository = PortableConversationRepository()
        let service = ConversationService(taskService: TaskService(repository: taskRepository), repository: repository)
        return (ConversationViewModel(service: service, receiptStore: try isolatedMainReceiptStore()), taskRepository, repository)
    }
}


// Both public send entry points must share the same consumed-command recovery.
@MainActor
extension NavigationArchitectureTests {
    func testNavigationFaultBoundariesPreserveOrConsumeDraftWithoutReplay() async throws {
        for optional in [false, true] {
            for mode in [StabilizationFaultRepository.Mode.beforeUser, .afterUser, .reply, .afterReply, .unknownFirst, .refresh] {
                let task = try LifeTask(draft: TaskDraft(title: "Alpha"))
                let tasks = PortableTaskRepository(tasks: [task])
                let repository = StabilizationFaultRepository()
                let model = ConversationViewModel(
                    service: ConversationService(taskService: TaskService(repository: tasks), repository: repository),
                    intentProvider: optional ? StabilizationNilIntent() : nil,
                    receiptStore: try isolatedMainReceiptStore()
                )
                model.load()
                repository.mode = mode
                let request = "Open task conversation for Alpha"
                model.input = request
                if optional { await model.sendWithOptionalInference(aiEnabled: true)?.value } else { model.send() }
                let expectedCount = mode == .beforeUser || mode == .unknownFirst ? 0 : (mode == .afterReply || mode == .refresh ? 2 : 1)
                XCTAssertEqual(repository.backing.messages.count, expectedCount)
                XCTAssertEqual(repository.backing.messages.map(\.id), Array(repository.attemptedIDs.prefix(expectedCount)))
                XCTAssertEqual(tasks.tasks, [task])
                XCTAssertNil(model.requestedTaskThread)
                XCTAssertNotNil(model.errorMessage)
                let absent = mode == .beforeUser || mode == .unknownFirst
                XCTAssertEqual(model.input, absent ? request : "")
                XCTAssertEqual(model.recovery.recoverableText, request)
                if mode != .refresh {
                    // A started attempt without processing-returned evidence is
                    // blocked even when readable history currently has no input.
                    XCTAssertTrue(model.recovery.blocksOtherWrites)
                    model.input = request
                    if optional { await model.sendWithOptionalInference(aiEnabled: true)?.value } else { model.send() }
                    XCTAssertEqual(repository.backing.messages.count, expectedCount)
                }
                repository.mode = .none
                model.load()
                XCTAssertFalse(model.navigationNeedsReload)
                XCTAssertNil(model.requestedTaskThread)
                XCTAssertEqual(repository.backing.messages.count, expectedCount)
            }
        }
    }

    func testSuccessfulNavigationWaitsForRefreshInBothEntryPoints() async throws {
        for optional in [false, true] {
            let task = try LifeTask(draft: TaskDraft(title: "Alpha"))
            let tasks = PortableTaskRepository(tasks: [task])
            let repository = StabilizationFaultRepository()
            let model = ConversationViewModel(
                service: ConversationService(taskService: TaskService(repository: tasks), repository: repository),
                intentProvider: optional ? StabilizationNilIntent() : nil,
                receiptStore: try isolatedMainReceiptStore()
            )
            model.load()
            model.input = "Open task conversation for Alpha"
            if optional { await model.sendWithOptionalInference(aiEnabled: true)?.value } else { model.send() }
            XCTAssertEqual(model.requestedTaskThread?.id, task.id)
            XCTAssertEqual(model.messages.map(\.id), repository.backing.messages.map(\.id))
            XCTAssertEqual(model.messages.count, 2)
            XCTAssertEqual(tasks.tasks, [task])
            XCTAssertEqual(model.input, "")
            XCTAssertFalse(model.navigationNeedsReload)
        }
    }
}

private struct StabilizationNilIntent: IntentProvider {
    func candidate(for originalText: String) async throws -> IntentCandidate? { nil }
}

@MainActor
extension NavigationArchitectureTests {
    func testMalformedAndMissingNavigationCannotFallThroughToTaskMutations() async throws {
        for optional in [false, true] {
            for request in ["Open task conversation for Pay rent", "Open task conversationfor Pay", "Open task conversation for"] {
                let task = try LifeTask(draft: TaskDraft(title: "Pay"))
                let tasks = PortableTaskRepository(tasks: [task])
                let repository = StabilizationFaultRepository()
                let model = ConversationViewModel(
                    service: ConversationService(taskService: TaskService(repository: tasks), repository: repository,
                        submissionPolicy: .routineOnSubmission),
                    intentProvider: optional ? StabilizationNilIntent() : nil,
                    receiptStore: try isolatedMainReceiptStore()
                )
                model.load()
                model.input = request
                if optional { await model.sendWithOptionalInference(aiEnabled: true)?.value } else { model.send() }
                XCTAssertNil(model.requestedTaskThread)
                XCTAssertEqual(tasks.tasks, [task])
                XCTAssertEqual(model.input, "")
                XCTAssertEqual(repository.backing.messages.count, 2)
                XCTAssertTrue(repository.backing.messages.allSatisfy { $0.proposal == nil })
                XCTAssertNil(repository.backing.session.focusedTaskID)
            }
        }
    }
}

@MainActor
extension NavigationArchitectureTests {
    func testSwiftDataPendingProjectionAndExactMessageLookupSurviveDiskReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("tasks.store")
        let task = try LifeTask(draft: TaskDraft(title: "Alpha"))
        let proposal = ConversationProposal(sourceText: "Delete Alpha", operations: [
            .delete(taskID: task.id, title: task.title, expectedModifiedAt: task.modifiedAt)
        ])
        let original = ConversationMessage(role: .assistant, content: "Review", createdAt: Date(timeIntervalSince1970: 1), proposal: proposal)
        do {
            let container = try TaskModelContainer.make(storeURL: url)
            let repository = SwiftDataConversationRepository(context: ModelContext(container))
            try repository.save(original)
            for i in 1...130 {
                try repository.save(ConversationMessage(role: .assistant, content: "Later", createdAt: Date(timeIntervalSince1970: Double(i + 1))))
            }
            XCTAssertFalse(try repository.fetchRecentMessages(limit: 120).contains { $0.id == original.id })
            XCTAssertEqual(try repository.fetchMessage(id: original.id), original)
            XCTAssertNil(try repository.fetchMessage(id: UUID()))
        }
        let reopened = try TaskModelContainer.make(storeURL: url)
        let repository = SwiftDataConversationRepository(context: ModelContext(reopened))
        let tasks = PortableTaskRepository(tasks: [task])
        let service = ConversationService(taskService: TaskService(repository: tasks), repository: repository)
        let review = PendingProposalReview(service: service)
        review.load()
        XCTAssertEqual(review.messages.map(\.id), [original.id])
        XCTAssertEqual(try repository.fetchMessage(id: original.id), original)
        XCTAssertEqual(tasks.tasks, [task])
    }
}
