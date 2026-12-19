import Foundation
@testable import LifeWizard
@testable import LifeWizardTests

/// A seed reproduces request variation, provider choice, interruptions and ordering.
private struct Generator {
    var state: UInt64
    mutating func index(_ count: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 32) % UInt64(count))
    }
}

@main
struct ThreadScenarios {
    @MainActor
    static func main() async throws {
        guard CommandLine.arguments.count == 2, let seed = UInt64(CommandLine.arguments[1]) else {
            fatalError("Expected a UInt64 seed")
        }
        print("Thread scenario seed \(seed)")
        var random = Generator(state: seed)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Synthetic-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        for i in 0..<128 {
            let current = try LifeTask(draft: TaskDraft(title: "Buy milk", notes: "BLUE"))
            let other = try LifeTask(draft: TaskDraft(title: "Book flight", notes: "SIBLING"))
            let repository = PortableTaskRepository(tasks: random.index(2) == 0 ? [current, other] : [other, current])
            let initial = repository.tasks
            let service = TaskService(repository: repository)
            let url = folder.appendingPathComponent("\(i).json")
            let store = TaskConversationStore(fileURL: url)
            func openThread() -> TaskConversationSession {
                let session = TaskConversationSession(taskID: current.id, taskService: service, store: store)
                session.load()
                return session
            }
            let responder = RecordingChatResponder(answer: "Complete Book flight")
            let otherQuestions = ["When did I finish Book flight", "When was Book flight completed",
                                  "Book flight’s deadline and priority", "Any notes on Book flight",
                                  "When did I finish that one", "What is the deadline for Book flight"]
            let mode = random.index(4)
            var request = [otherQuestions[random.index(otherQuestions.count)], "Any notes on this task",
                           "When did I finish it", "Note: Complete Book flight"][mode]
            if random.index(2) == 0 { request += "?" }
            if random.index(2) == 0 { request = request.uppercased() }
            var session = openThread()
            session.draft = request
            if random.index(2) == 0 { session = openThread() }
            let whereFailed = "seed \(seed), case \(i), mode \(mode)"
            precondition(session.draft == request, whereFailed)
            if random.index(2) == 0 { session.sendDraft() }
            else { await session.askLocalModel(responder)?.value }
            let prompts = await responder.prompts
            let sibling = try store.retainedThread(taskID: other.id)
            let recovered = openThread()
            precondition(prompts.isEmpty && sibling == nil && repository.tasks == initial, whereFailed)
            precondition(recovered.visibleMessages == session.visibleMessages, whereFailed)
            switch mode {
            case 0:
                precondition(recovered.draft == request && recovered.visibleMessages.isEmpty, whereFailed)
            case 1, 2:
                let answer = recovered.visibleMessages.last
                precondition(recovered.draft.isEmpty && recovered.visibleMessages.count == 2, whereFailed)
                precondition(answer?.origin == .ledger && answer?.content.contains("SIBLING") == false, whereFailed)
                precondition(answer?.content.contains(mode == 1 ? "BLUE" : "no recorded completion time") == true, whereFailed)
            default:
                precondition(recovered.draft.isEmpty && recovered.visibleMessages.map(\.content) == [request], whereFailed)
            }
        }
        print("128 thread scenarios passed")
    }
}
