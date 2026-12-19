import Foundation

// Adapted selectively from the isolated intent-routing prototype. Providers
// receive only the submitted text, never repositories, history, or task lists.
enum DeviceIntentKind: String, Codable, Sendable {
    case nextAction, availableTasks, quickTask, taskDetails, unsupported
}

struct IntentCandidate: Equatable, Sendable {
    let kind: DeviceIntentKind
    var reference = ""
    var minutes = 0
}

enum IntentResolution: Equatable, Sendable {
    case nextAction
    case availableTasks
    case quickTask(minutes: Int)
    case taskDetails(id: UUID, modifiedAt: Date)
}

protocol IntentProvider: Sendable {
    /// nil means unavailable, unsupported, or uncertain. No tools or mutations.
    func candidate(for originalText: String) async throws -> IntentCandidate?
}

/// Only discussion accepts generated prose. A structured provider can
/// propose an interpretation for a bounded ledger query, never its answer.
enum ConversationRequestRoute {
    case deterministic(ConversationInterpretation)
    case structuredQuery(ConversationInterpretation)
    case discussion(String)

    static func classify(_ text: String, tasks: [LifeTask], interpreter: any TaskRequestInterpreting) -> Self {
        let result = interpreter.interpret(text, tasks: tasks)
        guard case let .response(message) = result,
              message == OfflineTaskInterpreter.unsupportedResponse || message == OfflineTaskInterpreter.ambiguousCaptureResponse
        else { return .deterministic(result) }
        if let query = IntentValidator.ledgerQuery(text, tasks: tasks) { return query }
        return .discussion(message)
    }

    var offline: ConversationInterpretation {
        switch self {
        case let .deterministic(result), let .structuredQuery(result): result
        case let .discussion(message): .response(message)
        }
    }

    func permitsInference(localConversation: Bool) -> Bool {
        switch self {
        case .discussion: true
        case .structuredQuery: !localConversation
        default: false
        }
    }
}

/// Model output is untrusted. This admits only a bounded task-query vocabulary
/// and exact, source-anchored details references. It does not translate model
/// output into command text or pass it to the mutation interpreter.
enum IntentValidator {
    static func resolve(_ candidate: IntentCandidate, originalText: String, tasks: [LifeTask]) -> IntentResolution? {
        guard isSuitable(originalText), candidate.kind != .unsupported else { return nil }
        let text = normalized(originalText)
        if let reference = detailReference(in: text) {
            guard candidate.kind == .taskDetails, candidate.minutes == 0 else { return nil }
            let alternatives = [reference, sentenceTrimmed(reference)]
            let matches = tasks.filter { alternatives.contains(normalized($0.title)) }
            guard matches.count == 1, let task = matches.first,
                  normalized(candidate.reference) == normalized(task.title) else { return nil }
            return .taskDetails(id: task.id, modifiedAt: task.modifiedAt)
        }
        guard candidate.reference.isEmpty else { return nil }
        let words = sentenceTrimmed(text).split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
        // Unknown clauses (location, weather, dates, instructions to the model)
        // cannot be silently dropped from a model-classified task query.
        let allowed = Set("a an the i my me you we our it is are be would could can should may might please kindly tell show give suggest recommend choose pick find help see know have get do doing work working on to for of from with in within under at most minutes minute mins min next action actions task tasks something anything useful suitable sensible appropriate available options list all which what what's want worth tackle now right currently some one there how about thanks".split(separator: " ").map(String.init))
        guard !words.isEmpty, words.allSatisfy({ allowed.contains($0) || Int($0) != nil }),
              words.contains(where: { ["task", "tasks", "action", "actions", "work", "working", "tackle"].contains($0) }) || text.contains("something") && text.contains("do") else { return nil }
        let amounts = minuteAmounts(in: text)
        let allNumbers = words.compactMap(Int.init)
        let hasDuration = words.contains { ["minutes", "minute", "mins", "min"].contains($0) }
        let list = words.contains { ["list", "all", "options", "available"].contains($0) }
        let next = words.contains { ["next", "one"].contains($0) }
        guard !(list && next) else { return nil }
        if hasDuration || !allNumbers.isEmpty {
            // Word tokenization discards signs. Never reinterpret a signed
            // duration as an unsigned positive constraint from a model query.
            guard text.range(of: #"[-+−]\s*\d"#, options: .regularExpression) == nil else { return nil }
            guard candidate.kind == .quickTask, !list, amounts.count == 1,
                  allNumbers == amounts, let minutes = amounts.first,
                  (1...240).contains(minutes), candidate.minutes == minutes else { return nil }
            return .quickTask(minutes: minutes)
        }
        guard candidate.minutes == 0 else { return nil }
        if list {
            return candidate.kind == .availableTasks ? .availableTasks : nil
        }
        let asksForAction = next || words.contains { ["suggest", "recommend", "choose", "pick", "tackle"].contains($0) } ||
            ["work on", "to do", "can i do", "should i do"].contains { text.contains($0) }
        return candidate.kind == .nextAction && asksForAction ? .nextAction : nil
    }

    static func isSuitable(_ originalText: String) -> Bool {
        let text = normalized(originalText)
        guard !text.isEmpty, text.count <= 600 else { return false }
        let mutation = #"\b(add|create|make|change|edit|rename|move|delete|remove|cancel|complete|finish|mark|reopen|schedule|reschedule|remind|set|start|stop|pause|continue|update|clear|organize|save|forget)\b"#
        guard text.range(of: mutation, options: .regularExpression) == nil else { return false }
        return ["what ", "what's ", "which ", "how ", "can ", "could ", "would ", "is there ", "show ", "find ", "suggest ", "recommend ", "give ", "tell ", "please ", "any ", "anything "]
            .contains { text.hasPrefix($0) }
    }

    /// Interpret a ledger question using the same source constraints used to
    /// validate structured model output. A recognized but unresolved details
    /// question stays in this read-only domain even when no model is loaded.
    static func ledgerQuery(_ original: String, tasks: [LifeTask]) -> ConversationRequestRoute? {
        var request = normalized(original)
        for prefix in ["could you ", "can you ", "would you "] where request.hasPrefix(prefix) {
            request.removeFirst(prefix.count)
            break
        }
        if request.hasPrefix("please ") { request.removeFirst(7) }
        let detailsPrefixes = ["show details for ", "details for ", "show task "]
        if let reference = detailReference(in: request)
            ?? detailsPrefixes.first(where: request.hasPrefix).map({ String(request.dropFirst($0.count)) }) {
            let matches = tasks.filter { [reference, sentenceTrimmed(reference)].contains(normalized($0.title)) }
            guard matches.count == 1 else { return .deterministic(.response(unresolvedQuery)) }
            let title = matches[0].title
            let answer = ConversationInterpretation.taskSearch(.details(title))
            let candidate = IntentCandidate(kind: .taskDetails, reference: title)
            return resolve(candidate, originalText: original, tasks: tasks) != nil
                ? .structuredQuery(answer) : .deterministic(answer)
        }
        request = sentenceTrimmed(request)
        let fullInventory = #"^(?:(?:show|list)(?: me)? (?:all (?:of )?(?:my |the )?tasks|my (?:entire |full )?backlog)|(?:show(?: me)? |give me )?(?:my )?(?:full status|full (?:task )?inventory)|(?:which|what) tasks do i have|(?:list|show)(?: me)? my tasks)$"#
        if request.range(of: fullInventory, options: .regularExpression) != nil { return .deterministic(.todayQuery(.fullInventory)) }
        if request.range(of: #"^(?:(?:show(?: me)?|give me) )?(?:my |a )?(?:quick |task )?status$"#, options: .regularExpression) != nil {
            return .deterministic(.todayQuery(.status))
        }
        var candidates = [IntentCandidate(kind: .availableTasks), IntentCandidate(kind: .nextAction)]
        if let minutes = minuteAmounts(in: request).first { candidates.append(.init(kind: .quickTask, minutes: minutes)) }
        for candidate in candidates {
            switch resolve(candidate, originalText: original, tasks: tasks) {
            case .availableTasks: return .structuredQuery(.taskSearch(.available))
            case .nextAction: return .structuredQuery(.nextActionRequest)
            case let .quickTask(minutes): return .structuredQuery(.todayQuery(.quick(minutes: minutes)))
            default: continue
            }
        }
        // Retain unsupported qualifiers; do not answer a ledger question
        // about e.g. available tasks at a location using invented facts.
        if request.range(of: #"\b(my (?:tasks?|backlog|status)|available tasks?|tasks? (?:are|is) available|task inventory)\b"#, options: .regularExpression) != nil {
            return .deterministic(.response(unresolvedQuery))
        }
        return nil
    }

    static let unresolvedQuery = "I couldn’t safely interpret that read-only task question. Try naming the task or asking for a next action. No task changes were made."

    private static func detailReference(in text: String) -> String? {
        for prefix in ["could you tell me about ", "can you tell me about ", "tell me about ",
                       "could you show me details about ", "show me details about ",
                       "what are the details of ", "what do i have recorded for ",
                       "what is the status of ", "what's the status of ", "what is the priority of ", "what's the priority of "] {
            if text.hasPrefix(prefix) { return String(text.dropFirst(prefix.count)) }
        }
        return nil
    }

    private static func minuteAmounts(in text: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"\b([1-9][0-9]{0,2})\s*(?:minutes?|mins?)\b"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).flatMap { Int(text[$0]) }
        }
    }

    private static func sentenceTrimmed(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " .?"))
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct LocalConversationPrompt: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        let isUser: Bool
        let text: String

        init(isUser: Bool, text: String) {
            self.isUser = isUser
            if text.utf8.count > 1_600 {
                self.text = "[Earlier turn omitted because of its size]"
            } else {
                self.text = text.count <= 400 ? text : "[Earlier turn abbreviated] " + String(text.prefix(360))
            }
        }
    }

    static let maximumMessageLength = 4_000

    static func validate(_ message: String) throws {
        guard message.count <= maximumMessageLength, message.utf8.count <= 16_384 else {
            throw LocalConversationError.messageTooLong
        }
    }

    let taskTitle: String?
    let history: [Turn]
    let message: String
}

protocol LocalConversationResponding: Sendable {
    @MainActor func checkAvailability() throws
    func reply(to prompt: LocalConversationPrompt) async throws -> String
}

extension LocalConversationResponding {
    @MainActor func checkAvailability() throws {}
}

enum LocalConversationError: LocalizedError {
    case notLoaded, emptyReply, messageTooLong, replyTooLong

    var errorDescription: String? {
        switch self {
        case .notLoaded: "Check the selected local model in Settings → Models, then retry."
        case .messageTooLong: "Shorten the message to 4,000 characters and 16 KiB before asking the local model. Your text was retained."
        case .replyTooLong: "The model answer exceeded the reply limit. Try a narrower question."
        case .emptyReply: "The local model did not return an answer. Try again."
        }
    }

    static func checkedReply(_ text: String) throws -> String {
        guard text.count <= 8_192 else { throw Self.replyTooLong }
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { throw Self.emptyReply }
        return reply
    }
}

struct IntentRequestSnapshot: Equatable {
    let originalText: String
    let acceptsLocalReply: Bool
    let tasks: [LifeTask]
    let context: CapacityContext
    let messages: [ConversationMessage]
}

enum IntentSubmissionError: Error, LocalizedError {
    case busy, stale

    var errorDescription: String? {
        switch self {
        case .busy: "A request is already being interpreted. Please wait or cancel it."
        case .stale: "The request expired or task or conversation state changed. Review the current state before retrying."
        }
    }
}

/// Asynchronous inference surrounds the existing synchronous service. No await
/// occurs between validation, transcript persistence, and answering a query.
@MainActor
final class ConversationSubmissionCoordinator {
    private let service: ConversationService
    private let provider: (any IntentProvider)?
    private let localResponder: (any LocalConversationResponding)?
    private let now: () -> Date
    private var cancelActiveRequest: (() -> Void)?
    private var inferenceID: UUID?
    var isInferring: Bool { cancelActiveRequest != nil }

    func isBound(to service: ConversationService) -> Bool { self.service === service }

    init(service: ConversationService, provider: (any IntentProvider)?, now: (() -> Date)? = nil,
         localResponder: (any LocalConversationResponding)? = nil) {
        self.service = service
        self.provider = provider
        self.localResponder = localResponder
        self.now = now ?? service.executionClock
    }

    func cancel() {
        cancelActiveRequest?()
        cancelActiveRequest = nil
        inferenceID = nil
    }

    func checkBeforeLocalPreparation(_ text: String, expectedClarification: TypedClarificationExpectation?) throws {
        do {
            try LocalConversationPrompt.validate(text)
            guard let localResponder else { throw LocalConversationError.notLoaded }
            try localResponder.checkAvailability()
        } catch {
            // A disabled/busy runtime has no bearing on deterministic commands.
            if try service.intentSnapshot(for: text, expectedClarification: expectedClarification,
                                          forLocalConversation: true) != nil { throw error }
        }
    }

    func submit(_ original: String, aiEnabled: Bool, useLocalConversation: Bool = false,
                expectedClarification: TypedClarificationExpectation? = nil,
                expectedRecommendation: RecommendationExpectation? = nil,
                expectedFocusedTaskID: UUID? = nil, namedCompletion: NamedCompletionAuthority = .direct,
                userMessageID: UUID? = nil, submittedAt: Date? = nil,
                beforeWrite: () throws -> Void = {}) async throws -> [ConversationMessage] {
        guard !isInferring else { throw IntentSubmissionError.busy }
        try Task.checkCancellation()
        guard aiEnabled || useLocalConversation,
              let snapshot = try service.intentSnapshot(for: original, expectedClarification: expectedClarification,
                                                        forLocalConversation: useLocalConversation) else {
            return try service.submit(original, expectedClarification: expectedClarification,
                                      expectedRecommendation: expectedRecommendation,
                                      expectedFocusedTaskID: expectedFocusedTaskID, namedCompletion: namedCompletion,
                                      userMessageID: userMessageID, userMessageCreatedAt: submittedAt, clock: now, beforeWrite: beforeWrite)
        }
        // Task facts require a source-anchored ledger lookup. A missing or
        // ambiguous structured result must not fall back to free-form prose.
        if useLocalConversation {
            try LocalConversationPrompt.validate(original)
            guard let localResponder else { throw LocalConversationError.notLoaded }
            let prompt = LocalConversationPrompt(
                taskTitle: nil,
                history: snapshot.messages.suffix(6).sorted { $0.createdAt < $1.createdAt }.map {
                    .init(isUser: $0.role == .user, text: $0.content)
                },
                message: original
            )
            let reply = try await infer { try await localResponder.reply(to: prompt) }
            return try service.submitIntentResult(original, candidate: nil, snapshot: snapshot, isFresh: true,
                userMessageID: userMessageID, at: submittedAt ?? now(),
                localReply: LocalConversationError.checkedReply(reply), beforeWrite: beforeWrite)
        }
        let candidate = try await infer { [provider] in
            do { return aiEnabled ? try await provider?.candidate(for: original) : nil }
            catch is CancellationError { throw CancellationError() }
            catch { return nil }
        }
        return try service.submitIntentResult(original, candidate: candidate, snapshot: snapshot, isFresh: true,
            userMessageID: userMessageID, at: submittedAt ?? now(), beforeWrite: beforeWrite)
    }

    private func infer<Value: Sendable>(_ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        let request = PendingIntentInference<Value>()
        cancelActiveRequest = { request.cancel() }
        let id = UUID()
        inferenceID = id
        let started = now()
        defer {
            // Cancellation may already have admitted a new submission. Old
            // cleanup must never clear the newer request's busy state.
            if inferenceID == id {
                cancelActiveRequest = nil
                inferenceID = nil
            }
        }
        let result = try await request.value(work)
        try Task.checkCancellation()
        guard inferenceID == id else { throw CancellationError() }
        guard (0...90).contains(now().timeIntervalSince(started)) else { throw IntentSubmissionError.stale }
        return result
    }
}

/// Cancellation completes the wait independently of provider cooperation.
/// This object owns no service or repository; a late provider can only attempt
/// to settle an already-consumed continuation and is then ignored.
@MainActor
final class PendingIntentInference<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, any Error>?
    private var worker: Task<Void, Never>?
    private var isFinished = false

    func value(_ work: @escaping @MainActor () async throws -> Value) async throws -> Value {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard !isFinished else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                worker = Task { [weak self] in
                    do { self?.finish(.success(try await work())) }
                    catch { self?.finish(.failure(error)) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        worker?.cancel()
        finish(.failure(CancellationError()))
    }

    private func finish(_ result: Result<Value, any Error>) {
        guard !isFinished else { return }
        isFinished = true
        let waiting = continuation
        continuation = nil
        worker = nil
        waiting?.resume(with: result)
    }
}
