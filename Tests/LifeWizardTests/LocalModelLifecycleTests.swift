import XCTest
@testable import LifeWizard

/// Suspend allocation until the test releases it, including after cancellation.
private actor SuspendedModelRuntime: LocalModelRuntime {
    var verifications = 0
    var loads = 0
    var answers = 0
    var holdGeneration = false
    private var generation: CheckedContinuation<Void, Never>?
    func suspendGeneration() { holdGeneration = true }
    func releaseGeneration() { generation?.resume(); generation = nil }
    var failGeneration = false
    private var allocation: CheckedContinuation<Void, Never>?
    func setGenerationFailure() { failGeneration = true }
    func verifiedReceipt(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelReceipt? {
        verifications += 1
        guard descriptor == .qwen25HalfB else { return nil }
        return LocalModelReceipt(descriptorID: descriptor.id, repository: descriptor.repository,
            revision: String(repeating: "a", count: 40), assets: ["model.safetensors", "config.json", "tokenizer.json", "tokenizer_config.json"].map {
                LocalModelAsset(relativePath: $0, byteCount: 3, sha256: String(repeating: "a", count: 64))
            }, verifiedAt: Date(timeIntervalSince1970: 0))
    }
    func beginLoad() -> UUID { UUID() }
    func load(from directory: URL, generation: UUID, requiredMemory: UInt64) async throws {
        loads += 1
        await withCheckedContinuation { allocation = $0 }
    }
    func release() { allocation?.resume(); allocation = nil }
    func answer(_ prompt: LocalConversationPrompt) async throws -> String {
        answers += 1
        if holdGeneration { await withCheckedContinuation { generation = $0 } }
        if failGeneration { throw LocalConversationError.emptyReply }
        return "synthetic answer"
    }
    func unload() {}
    func repairTarget(at root: URL, descriptor: LocalModelDescriptor) throws -> LocalModelRepairTarget? { nil }
    func generateFixedPrompt() throws -> LocalGenerationMetrics { throw LocalModelRuntimeError.notLoaded }
    func install(at root: URL, descriptor: LocalModelDescriptor, from staging: URL, receipt: LocalModelReceipt,
                 verifiedPaths: Set<String>, replacing prior: LocalModelReceipt?, repairing target: LocalModelRepairTarget?) throws {
        XCTFail("Unexpected installation")
    }
    func verifyDownload(_ asset: LocalModelDownloadAsset, at file: URL) throws -> LocalModelAsset {
        XCTFail("Unexpected download"); throw LocalModelRuntimeError.notLoaded
    }
    func deleteDownload(at root: URL, descriptor: LocalModelDescriptor, expecting receipt: LocalModelReceipt) throws {
        XCTFail("Unexpected deletion")
    }
}

@MainActor
final class LocalModelLifecycleTests: XCTestCase {
    private let prompt = LocalConversationPrompt(taskTitle: nil, history: [], message: "Why does milk curdle?")
    private func fixture() -> (LocalModelTestController, SuspendedModelRuntime) {
        let runtime = SuspendedModelRuntime()
        return (LocalModelTestController(runtime: runtime, applicationRoot: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            defaults: UserDefaults(suiteName: UUID().uuidString)!), runtime)
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let limit = clock.now.advanced(by: .seconds(3))
        while !(await condition()) {
            guard clock.now < limit else { throw IntentSubmissionError.stale }
            await Task.yield()
        }
    }

    func testSendJoinsRefreshUpgradedToPreloadAndHonorsCallerCancellation() async throws {
        let (model, runtime) = fixture()
        model.refresh()
        model.load()
        try model.checkAvailability()
        let first = Task { try await model.reply(to: prompt) }
        try await waitFor { model.preparingConversation }
        first.cancel()
        if case .success = await first.result { XCTFail("Cancelled waiter published") }
        let second = Task { try await model.reply(to: prompt) }
        try await waitFor { await runtime.loads == 1 && model.preparingConversation }
        await runtime.release()
        let answer = try await second.value
        XCTAssertTrue(answer.contains("synthetic answer"))
        let loads = await runtime.loads
        let answers = await runtime.answers
        let verifications = await runtime.verifications
        XCTAssertEqual(verifications, 1)
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(answers, 1)
    }

    func testStartupWaiterCancelsIndependentlyAndSecondCallerCanJoin() async throws {
        let (model, runtime) = fixture()
        model.load()
        try await waitFor { await runtime.loads == 1 }
        let first = Task { try await model.reply(to: prompt) }
        try await waitFor { model.preparingConversation }
        do { _ = try await model.reply(to: prompt); XCTFail("Competing reply started") }
        catch IntentSubmissionError.busy {}
        first.cancel()
        try await waitFor { !model.preparingConversation }
        if case .success = await first.result { XCTFail("Cancelled reply succeeded") }
        let next = Task { try await model.reply(to: prompt) }
        try await waitFor { model.preparingConversation }
        await runtime.release()
        let answer = try await next.value
        XCTAssertTrue(answer.contains("synthetic answer"))
        let counts = await (runtime.loads, runtime.answers)
        XCTAssertEqual(counts.0, 1)
        XCTAssertEqual(counts.1, 1)
    }

    func testForegroundAfterCancelledAllocationHonorsLastUnloadOrLoad() async throws {
        for finalUnload in [true, false] {
            let (model, runtime) = fixture()
            model.load()
            try await waitFor { await runtime.loads == 1 }
            model.cancel()
            model.load()
            if finalUnload { model.unload() }
            await runtime.release()
            if !finalUnload {
                try await waitFor { await runtime.loads == 2 }
                await runtime.release()
            }
            try await waitFor { !model.isBusy }
            switch (finalUnload, model.state) {
            case (true, .ready), (false, .loaded): break
            default: XCTFail("Stale lifecycle result \(model.state)")
            }
        }
    }

    func testSwitchDuringPreloadDropsOldAnswerAndDoesNotDownload() async throws {
        let (model, runtime) = fixture()
        model.load()
        try await waitFor { await runtime.loads == 1 }
        let waiting = Task { try await model.reply(to: prompt) }
        try await waitFor { model.preparingConversation }
        model.select(.qwen25OneAndHalfB, preload: true)
        await runtime.release()
        if case .success = await waiting.result { XCTFail("Old model answer delivered") }
        try await waitFor { !model.isBusy }
        XCTAssertEqual(model.descriptor, .qwen25OneAndHalfB)
        XCTAssertEqual(model.state, .notDownloaded)
        let answers = await runtime.answers
        XCTAssertEqual(answers, 0)
    }

    func testLateGenerationAfterEvictionCannotPublishOrStartACompetingGeneration() async throws {
        let (model, runtime) = fixture()
        model.load()
        try await waitFor { await runtime.loads == 1 }
        await runtime.release()
        try await waitFor { !model.isBusy }
        await runtime.suspendGeneration()
        let answer = Task { try await model.reply(to: prompt) }
        try await waitFor { await runtime.answers == 1 }
        model.cancel()
        model.load()
        do { _ = try await model.reply(to: prompt); XCTFail("Started a competing generation") }
        catch IntentSubmissionError.busy {}
        await runtime.releaseGeneration()
        guard case .failure(let error) = await answer.result, error is CancellationError else {
            return XCTFail("Published a late generation")
        }
        try await waitFor { await runtime.loads == 2 }
        await runtime.release()
        try await waitFor { !model.isBusy }
        guard case .loaded = model.state else { return XCTFail("Lost foreground preload") }
        let answers = await runtime.answers
        XCTAssertEqual(answers, 1)
    }

    func testShippingComposersJoinColdPreloadWhileInventoryStaysAvailable() async throws {
        for inThread in [false, true] {
            let (model, runtime) = fixture()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let tasks = PortableTaskRepository(tasks: [])
            let service = TaskService(repository: tasks)
            let task = try service.create(draft: .init(title: "Buy milk"))
            let receipts = MainSubmissionReceiptStore(directory: directory, scopeID: UUID())
            let chat = PortableConversationRepository()
            let main = ConversationViewModel(service: ConversationService(taskService: service, repository: chat),
                localResponder: model, receiptStore: receipts, draftStore: .applicationStore(receipts: receipts))
            let store = TaskConversationStore(fileURL: directory.appendingPathComponent("threads.json"))
            let thread = TaskConversationSession(taskID: task.id, taskService: service, store: store)
            main.load()
            thread.load()
            model.load()
            try await waitFor { await runtime.loads == 1 }
            main.input = "Show all my tasks"
            await main.sendWithOptionalInference(aiEnabled: false, useLocalConversation: true)?.value
            XCTAssertTrue(chat.messages.last?.content.contains("Buy milk") == true)
            let question = "Why does whole milk curdle?"
            let work: Task<Void, Never>?
            if inThread {
                thread.draft = question
                work = thread.askLocalModel(model)
            } else {
                main.input = question
                work = main.sendWithOptionalInference(aiEnabled: false, useLocalConversation: true)
            }
            try await waitFor { model.preparingConversation }
            let answersBeforeLoad = await runtime.answers
            XCTAssertEqual(answersBeforeLoad, 0)
            await runtime.release()
            await work?.value
            let contents = inThread ? thread.visibleMessages.map(\.content) : chat.messages.suffix(2).map(\.content)
            XCTAssertEqual(contents.first, question)
            XCTAssertTrue(contents.last?.hasSuffix("synthetic answer") == true)
            XCTAssertTrue(thread.draft.isEmpty)
            XCTAssertTrue(main.input.isEmpty)
            XCTAssertEqual(chat.messages.count, inThread ? 2 : 4)
            XCTAssertEqual(thread.visibleMessages.count, inThread ? 2 : 0)
            XCTAssertEqual(tasks.tasks, [task])
            let counts = await (runtime.loads, runtime.answers)
            XCTAssertEqual(counts.0, 1)
            XCTAssertEqual(counts.1, 1)
        }
    }

    func testGenerationFailureReleasesRuntimeAndKeepsVerifiedFilesAvailable() async throws {
        let (model, runtime) = fixture()
        model.load()
        try await waitFor { await runtime.loads == 1 }
        await runtime.release()
        try await waitFor { !model.isBusy }
        await runtime.setGenerationFailure()
        do { _ = try await model.reply(to: prompt); XCTFail("Expected failure") }
        catch LocalConversationError.emptyReply {}
        guard case .ready = model.state else { return XCTFail("Expected verified, unloaded state") }
        XCTAssertNotNil(model.loadDiagnostic)
    }
}
