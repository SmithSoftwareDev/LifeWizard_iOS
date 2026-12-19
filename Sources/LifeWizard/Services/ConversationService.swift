import Foundation

extension Notification.Name {
    /// Posted only after the local session record has been persisted. It
    /// deliberately carries no conversation or capacity data.
    static let lifeWizardSessionDidChange = Notification.Name("LifeWizardSessionDidChange")
}

struct ConversationExecutionResult: Equatable {
    enum Outcome: Equatable {
        case completed
        case rejected
        case partiallyCompleted
        case unknown
    }

    let outcome: Outcome
    let message: String

    var proposalStatus: ConversationProposalStatus {
        switch outcome {
        case .completed: .approved
        case .rejected: .rejected
        case .partiallyCompleted: .partiallyCompleted
        // Existing durable status already means execution may have begun.
        // Do not introduce a persisted enum case or call uncertainty rejection.
        case .unknown: .executing
        }
    }
}

enum NavigationSubmissionError: Error, LocalizedError, Equatable {
    case notCommitted
    case recoveryRequired

    var errorDescription: String? {
        switch self {
        case .notCommitted:
            "The navigation request was not saved. Your draft is still here; you may retry."
        case .recoveryRequired:
            "This navigation request may already be saved. Reload conversation to inspect its history. It will not be replayed or opened automatically. No tasks were changed."
        }
    }
}

enum TaskThreadNavigationResult: Equatable {
    case notRequested
    case opened(LifeTask)
    case handledWithoutTarget
}

enum GuidedInboxPresentationError: Error, LocalizedError {
    case stateChanged

    var errorDescription: String? {
        "Review state changed; reload and try again. No native review command was submitted."
    }
}

/// Only fresh user submissions opt in. Loading a transcript never executes it.
/// Review mode remains available for legacy clients and saved proposals.
enum ConversationSubmissionPolicy {
    case reviewRequired
    case routineOnSubmission
}

@MainActor
final class ConversationService {
    private let taskService: TaskService
    private let repository: any ConversationRepository
    private let interpreter: any TaskRequestInterpreting
    private let reminderService: ReminderService?
    private let submissionPolicy: ConversationSubmissionPolicy
    let executionClock: () -> Date
    private let recommendationLoop: OneActionLoop?

    init(
        taskService: TaskService,
        repository: any ConversationRepository,
        interpreter: any TaskRequestInterpreting = OfflineTaskInterpreter(),
        reminderService: ReminderService? = nil,
        submissionPolicy: ConversationSubmissionPolicy = .reviewRequired,
        recommendationLoop: OneActionLoop? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.taskService = taskService
        self.repository = repository
        self.executionClock = now
        self.interpreter = interpreter
        self.reminderService = reminderService
        self.submissionPolicy = submissionPolicy
        self.recommendationLoop = recommendationLoop
    }

    func draftAuthority(for text: String, focusedTaskID: UUID?, suggestion: RecommendationExpectation?) -> NamedCompletionAuthority {
        guard let tasks = try? taskService.allTasks() else { return .draft(nil) }
        func bind(_ target: NamedCompletionTarget?) -> NamedCompletionAuthority {
            guard let target, let task = tasks.first(where: { $0.id == target.id }),
                  task.modifiedAt == target.modifiedAt else { return .draft(nil) }
            return .draft(try? .bound(to: task))
        }
        switch interpreter.interpret(text, tasks: tasks) {
        case let .proposal(proposal, _) where proposal.operations.count == 1:
            if let parent = proposal.creationParent {
                return bind(.init(id: parent.id, modifiedAt: parent.modifiedAt))
            }
            let operation = proposal.operations[0]
            if case .createWithReminder = operation { return .newReminderDraft }
            return bind(operation.mutationTarget)
        case .recommendationFollowUp(.complete):
            guard case let .task(task) = suggestion else { return .draft(nil) }
            return bind(.init(id: task.id, modifiedAt: task.modifiedAt))
        case .finishFocusedTaskRequest:
            let matches = tasks.filter { $0.id == focusedTaskID }
            guard matches.count == 1 else { return .draft(nil) }
            return bind(.init(id: matches[0].id, modifiedAt: matches[0].modifiedAt))
        default: return .draft(nil)
        }
    }

    func allMessages() throws -> [ConversationMessage] {
        try repository.fetchMessages()
    }

    /// Point-read capability; default repositories still load full history.
    /// Do not fall back to a second archive read on failure or missing evidence.
    func exactMessage(id: UUID) throws -> ConversationMessage? {
        let message = try repository.fetchMessage(id: id)
        guard message == nil || message?.id == id else { throw ConversationRepositoryError.invalidStoredData }
        return message
    }

    /// Identity is allocated by a recovery-aware caller, never inferred from
    /// text. A read failure is not permission to overwrite/reexecute a request.
    private func validateUnusedSubmissionIdentity(_ id: UUID?) throws {
        if let id, try repository.fetchMessage(id: id) != nil {
            throw ConversationError.submissionIdentityAlreadyUsed
        }
    }

    func recentMessages(limit: Int) throws -> [ConversationMessage] {
        guard limit > 0 else { return [] }
        return try repository.fetchRecentMessages(limit: limit)
    }

    /// Explicit archive/resumption requests only, never an ordinary UI refresh.
    /// This projection has no write path and does not execute historical text.
    func historyProjection(pageSize: Int = 120) throws -> ConversationHistoryProjection {
        try ConversationHistoryProjection(messages: repository.fetchMessages(), tasks: taskService.allTasks(),
                                          context: repository.fetchSession(), pageSize: pageSize)
    }

    /// Explicit recovery action. Only journal the retained input and its
    /// disposition; never enter interpretation, navigation or task execution.
    func saveWithoutExecution(_ receipt: MainSubmissionReceipt) throws {
        try validateUnusedSubmissionIdentity(receipt.messageID)
        try repository.save(receipt.message)
        var explanation = "Saved for reference at your request. This request was not executed."
        if !receipt.originalText.utf8.elementsEqual(receipt.message.content.utf8) {
            explanation += "\nOriginal input:\n" + receipt.originalText
        }
        try repository.save(ConversationMessage(role: .assistant, content: explanation,
            createdAt: receipt.createdAt.addingTimeInterval(0.001)))
    }

    /// Only explicit navigation wording enters this path. Identity is resolved
    /// from current tasks; a malformed request cannot fall through to mutations.
    func submitTaskThreadNavigation(_ text: String, userMessageID: UUID? = nil, at date: Date = Date(),
                                    beforeWrite: () throws -> Void = {}) throws -> TaskThreadNavigationResult {
        let words = normalizedThreadReference(text)
        let stems = ["open the conversation", "open conversation", "open task conversation"]
        guard stems.contains(where: { words.hasPrefix($0) }) else { return .notRequested }
        try validateUnusedSubmissionIdentity(userMessageID)
        let prefixes = ["open the conversation about ", "open conversation about ", "open task conversation for "]
        let reference = prefixes.first(where: { words.hasPrefix($0) }).map { String(words.dropFirst($0.count)) }
        let matches: [LifeTask]
        if let reference, !reference.isEmpty {
            matches = try taskService.allTasks().filter { normalizedThreadReference($0.title) == reference }
        } else {
            matches = []
        }
        let target = matches.count == 1 ? matches.first : nil
        let response: String
        if let target {
            response = "Opening the conversation for \(target.title)."
        } else if matches.count > 1 {
            response = "I found multiple tasks with that exact title. Open the intended task’s conversation from its task row."
        } else {
            response = "I couldn’t find one task matching that exact title. Use “Open task conversation for <exact task title>”. No task changes were made."
        }
        let user = ConversationMessage(id: userMessageID ?? UUID(), role: .user, content: text, createdAt: date)
        let reply = ConversationMessage(role: .assistant, content: response, createdAt: date.addingTimeInterval(0.001))
        try beforeWrite()
        do {
            try repository.save(user)
        } catch {
            // A throwing write alone does not prove rollback. Read back this
            // exact generated ID before deciding whether retrying is safe.
            let definitelyAbsent: Bool
            do { definitelyAbsent = try repository.fetchMessage(id: user.id) == nil }
            catch { throw NavigationSubmissionError.recoveryRequired }
            if definitelyAbsent { throw NavigationSubmissionError.notCommitted }
            throw NavigationSubmissionError.recoveryRequired
        }
        do { try repository.save(reply) }
        catch { throw NavigationSubmissionError.recoveryRequired }
        return target.map(TaskThreadNavigationResult.opened) ?? .handledWithoutTarget
    }

    private func normalizedThreadReference(_ value: String) -> String {
        value.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// On-demand only: do not scan retained history on normal UI refresh.
    func pendingProposalMessages() throws -> [ConversationMessage] {
        try repository.fetchMessages().filter { $0.proposal?.status == .pending }
    }

    func currentCapacity() throws -> CapacityContext {
        try repository.fetchSession()
    }

    func taskInventory() throws -> TaskInventory {
        try TaskInventory(tasks: taskService.allTasks())
    }

    /// A standalone read. It does not add transcript messages or replace the
    /// conversation's displayed recommendation identity.
    func quickAction(at date: Date = Date()) throws -> String {
        switch TodayRecommendationPlanner().recommendation(from: try taskService.allTasks(),
                                                           context: try currentCapacity(), now: date) {
        case .paused: return recommendationText(.paused)
        case .selection(.task(_, let explanation)), .selection(.noConfidentMatch(let explanation)):
            return explanation
        }
    }

    var displayedRecommendation: LifeTask? {
        guard case let .task(task, _) = recommendationLoop?.snapshot?.recommendation else { return nil }
        return task
    }

    /// Preflight is read-only. Clarification routing and all understood
    /// deterministic commands remain wholly on the existing submit path.
    func intentSnapshot(for text: String, expectedClarification: TypedClarificationExpectation?,
                        forLocalConversation: Bool = false) throws -> IntentRequestSnapshot? {
        guard expectedClarification == nil, forLocalConversation || IntentValidator.isSuitable(text) else { return nil }
        let context = try repository.fetchSession()
        guard context.activeClarification == nil, !context.isPaused else { return nil }
        let tasks = try taskService.allTasks()
        let request = ConversationRequestRoute.classify(text, tasks: tasks, interpreter: interpreter)
        guard request.permitsInference(localConversation: forLocalConversation) else { return nil }
        return IntentRequestSnapshot(originalText: text, acceptsLocalReply: forLocalConversation,
            tasks: tasks, context: context, messages: try repository.fetchMessages())
    }

    /// This entry point cannot execute a TaskOperation. Revalidation and the
    /// response use one authoritative synchronous snapshot after inference.
    func submitIntentResult(_ original: String, candidate: IntentCandidate?, snapshot: IntentRequestSnapshot,
                            isFresh: Bool, userMessageID: UUID? = nil, at date: Date,
                            localReply: String? = nil, beforeWrite: () throws -> Void = {}) throws -> [ConversationMessage] {
        try validateUnusedSubmissionIdentity(userMessageID)
        let tasks = try taskService.allTasks()
        let context = try repository.fetchSession()
        let messages = try repository.fetchMessages()
        guard isFresh, snapshot.originalText.utf8.elementsEqual(original.utf8),
              (localReply == nil || snapshot.acceptsLocalReply), tasks == snapshot.tasks, context == snapshot.context, messages == snapshot.messages else {
            throw IntentSubmissionError.stale
        }
        let resolution = candidate.flatMap { IntentValidator.resolve($0, originalText: original, tasks: tasks) }
        let response: String
        if let localReply {
            response = localReply
        } else if let resolution {
            switch resolution {
            case .nextAction:
                if let recommendationLoop {
                    response = recommendationText(try recommendationLoop.reload(at: date).recommendation)
                } else {
                    switch NextActionSelector().select(from: tasks, using: context, now: date) {
                    case let .task(_, explanation): response = explanation
                    case let .noConfidentMatch(message): response = message
                    }
                }
            case .availableTasks:
                response = TaskSearchService().response(to: .available, tasks: tasks, context: context, now: date)
            case let .quickTask(minutes):
                response = TodayPlanner().response(to: .quick(minutes: minutes), tasks: tasks, context: context, now: date)
            case let .taskDetails(id, modifiedAt):
                guard let task = tasks.first(where: { $0.id == id && $0.modifiedAt == modifiedAt }) else {
                    throw OneActionLoopError.taskMissing
                }
                response = TaskSearchService().response(to: .details(task.title), tasks: tasks, context: context, now: date)
            }
        } else {
            response = IntentValidator.unresolvedQuery
        }
        try beforeWrite()
        // Exactly one original user message. No generated canonical command is
        // persisted or resubmitted, and history is never interpreted on reload.
        try repository.save(ConversationMessage(id: userMessageID ?? UUID(), role: .user, content: original, createdAt: date))
        do {
            var message = ConversationMessage(role: .assistant, content: response, createdAt: date.addingTimeInterval(0.001))
            if localReply != nil { message.localModelReply = true }
            try repository.save(message)
            return try allMessages()
        } catch {
            throw ConversationError.submissionNeedsRecovery
        }
    }

    /// Native controls use the same transcript, precedence and navigation engine
    /// as typed M10-C commands. Never assign these strings to the composer.
    func submitGuidedInboxCommand(
        _ command: GuidedInboxCommand,
        expecting displayedSession: InboxTriageSession?,
        at date: Date = Date()
    ) throws -> [ConversationMessage] {
        guard try repository.fetchSession().guidedInboxSession == displayedSession else {
            throw GuidedInboxPresentationError.stateChanged
        }
        let text = switch command {
        case .start: "Start Inbox triage"
        case .next: "Next Inbox task"
        case .showCurrent: "Show current Inbox task"
        case .end: "End Inbox triage"
        }
        return try submit(text, expectedClarification: nil, at: date)
    }

    /// Returns the authoritative active clarification for presentation. Expired
    /// and legacy oversized lists are cleared on read; no timer or background
    /// work is required for the lifetime policy.
    func activeClarification(at date: Date = Date()) throws -> ConversationClarification? {
        let session = try repository.fetchSession()
        guard let clarification = session.activeClarification else { return nil }
        if clarification.isExpired(at: date) {
            _ = try clearClarification(
                in: session,
                message: "That clarification expired after 24 hours. Please repeat the original request.",
                at: date
            )
            return nil
        }
        if clarification.candidates.count > ConversationClarification.maximumCandidateCount {
            _ = try clearClarification(
                in: session,
                message: "That clarification has too many matches to present safely. Please repeat the request with a more specific task title.",
                at: date
            )
            return nil
        }
        return clarification
    }

    func submit(
        _ input: String,
        expectedClarification: TypedClarificationExpectation? = nil,
        expectedRecommendation: RecommendationExpectation? = nil,
        expectedFocusedTaskID: UUID? = nil,
        namedCompletion: NamedCompletionAuthority = .direct,
        userMessageID: UUID? = nil, userMessageCreatedAt: Date? = nil,
        at executionTime: Date? = nil,
        clock: (() -> Date)? = nil,
        beforeWrite: () throws -> Void = {}
    ) throws -> [ConversationMessage] {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ConversationError.emptyMessage }

        try validateUnusedSubmissionIdentity(userMessageID)
        // A retry keeps the original user message identity. Only a live
        // execution clock can authorize a time-limited choice.
        let currentTime = { executionTime ?? (clock ?? self.executionClock)() }
        let date = currentTime()
        let userMessage = ConversationMessage(id: userMessageID ?? UUID(), role: .user, content: text, createdAt: userMessageCreatedAt ?? date)
        try beforeWrite()
        try repository.save(userMessage)

        var session = try repository.fetchSession()
        var activeClarification = session.activeClarification
        // A position or cancellation refers only to the displayed list. Do not
        // reinterpret it as a task command or require a ledger read to cancel.
        let reservedReply = (activeClarification != nil || expectedClarification != nil)
            && (ConversationClarification.isPositionalReply(text) || isClarificationCancellation(text))
        let parsed = reservedReply ? nil : ConversationRequestRoute.classify(text, tasks: try taskService.allTasks(), interpreter: interpreter).offline
        let independentCommand = parsed?.takesPrecedenceOverClarification == true || OfflineTaskInterpreter.isConversationalRequest(text)
        if let clarification = activeClarification, clarification.isExpired(at: date) {
            _ = try clearClarification(
                in: session,
                message: "That clarification expired after 24 hours. Please repeat the original request.",
                at: date
            )
            // The expired object is now invalid. Only its bounded displayed
            // selection grammar may classify this input as stale; it must
            // never be used to build a proposal after clearing session state.
            if !independentCommand && (clarification.isSelectionAttempt(text) || isClarificationCancellation(text)) {
                return try allMessages()
            }
            session = try repository.fetchSession()
            activeClarification = session.activeClarification
        }

        if let expectedClarification, !expectedClarification.matches(activeClarification) {
            // Never feed text composed for list A into list B's selection
            // parser, even if the text happens to name a candidate unique
            // to B. A separately understood task command can still proceed.
            if !independentCommand && (expectedClarification.isSelectionAttempt(text)
                || (activeClarification?.isSelectionAttempt(text) ?? false)
                || isClarificationCancellation(text)) {
                return try clarificationResponse(
                    "Those choices changed while you were typing. Please choose again from the current list. No task changes were made.",
                    at: date
                )
            }
            if !independentCommand, case .response = parsed {
                return try clarificationResponse(
                    "Those choices changed while you were typing. Please choose again from the current list. No task changes were made.",
                    at: date
                )
            }
            if activeClarification != nil {
                session.activeClarification = nil
                try saveSession(session)
                activeClarification = nil
            }
        }
        // A choice typed before a prompt was displayed has no authoritative
        // list identity. Native buttons use their own UUID-bound path.
        if !independentCommand, expectedClarification == nil,
           let activeClarification,
           activeClarification.isSelectionAttempt(text) {
            return try clarificationResponse(
                "Please choose again from the displayed list. No task changes were made.",
                at: date
            )
        }

        if let clarification = activeClarification {
            if clarification.candidates.count > ConversationClarification.maximumCandidateCount {
                return try clearClarification(
                    in: session,
                    message: "That clarification has too many matches to present safely. Please repeat the request with a more specific task title.",
                    at: date
                )
            }
            if isClarificationCancellation(text) {
                return try clearClarification(
                    in: session,
                    message: "Cancelled that clarification. No task changes were made.",
                    at: date
                )
            }
            if !independentCommand {
                switch clarification.selection(for: text) {
                case let .candidate(candidate):
                    if let parsed, parsed != .response(OfflineTaskInterpreter.unsupportedResponse) {
                        return try clarificationResponse(
                            "That reply also reads as a command. Choose the task by number or tap its option, or cancel the choices to issue a new command.", at: date)
                    }
                    // A title can itself be an instruction or a discussion.
                    // Only an explicit position in the displayed list (or a
                    // native UUID selection) authorizes immediate execution.
                    let current = try taskService.uniqueTask(id: candidate.id)
                    let target = try current.map { try NamedCompletionTarget.bound(to: $0) }
                    let changedTarget: Bool
                    if case let .draft(bound?) = namedCompletion { changedTarget = bound != target }
                    else { changedTarget = false }
                    return try resolveClarification(clarification, candidate: candidate, session: session,
                        at: date, currentTime: currentTime,
                        requiresReview: changedTarget || !ConversationClarification.isPositionalReply(text))
                case .ambiguousTitle:
                    return try clarificationResponse("Multiple tasks have that title. Please choose a number.", at: date)
                case .invalid where clarification.isSelectionAttempt(text):
                    return try clarificationResponse("Please choose one of the numbered tasks, or say Cancel. No task changes were made.", at: date)
                case .invalid:
                    break
                }
            }
            // A fresh ordinary request deliberately supersedes an old choice
            // list. The old clarification has no mutation authority.
            session.activeClarification = nil
            try saveSession(session)
        }

        let interpretation = try parsed ?? interpreter.interpret(text, tasks: taskService.allTasks())
        var assistantMessage: ConversationMessage
        switch interpretation {
        case let .proposal(interpretedProposal, introduction):
            var proposal = interpretedProposal
            proposal.operations = try proposal.operations.map { operation in
                guard case let .setReminder(taskID, title, version, draft) = operation else { return operation }
                guard let reminderService else { throw ConversationExecutionError.remindersUnavailable }
                return .setReminderGuarded(
                    taskID: taskID, title: title, expectedModifiedAt: version,
                    expectedReminder: ReminderIntentExpectation(try reminderService.reminder(for: taskID)),
                    reminder: draft
                )
            }
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: introduction,
                createdAt: date.addingTimeInterval(0.001),
                proposal: proposal
            )
        case let .clarification(clarification):
            var updatedSession = try repository.fetchSession()
            let persistedClarification = ConversationClarification(
                id: clarification.id,
                sourceText: clarification.sourceText,
                intent: clarification.intent,
                candidates: clarification.candidates,
                createdAt: date
            )
            updatedSession.activeClarification = persistedClarification
            let message = ConversationMessage(
                role: .assistant,
                content: persistedClarification.prompt,
                createdAt: date.addingTimeInterval(0.001)
            )
            // The production repository persists this pair with one SwiftData
            // save, so a visible choice prompt cannot be orphaned from its
            // typed state after a successful write.
            try repository.save(message, session: updatedSession)
            NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
            return try allMessages()
        case let .response(message):
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: message,
                createdAt: date.addingTimeInterval(0.001)
            )
        case let .capacityUpdate(update, response):
            let context = update.applying(to: try repository.fetchSession())
            try saveSession(context)
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: response,
                createdAt: date.addingTimeInterval(0.001)
            )
        case .inboxTriageRequest:
            let tasks = try taskService.allTasks()
            let context = try repository.fetchSession()
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: InboxTriagePlanner().response(tasks: tasks, context: context, now: date),
                createdAt: date.addingTimeInterval(0.001)
            )
        case let .guidedInboxRequest(command):
            let context = try repository.fetchSession()
            let transition = try InboxTriagePlanner().guidedTransition(command, tasks: taskService.allTasks(), context: context, now: date)
            assistantMessage = ConversationMessage(role: .assistant, content: transition.message, createdAt: date.addingTimeInterval(0.001))
            if transition.session != context.guidedInboxSession {
                var updated = context
                updated.guidedInboxSession = transition.session
                try repository.save(assistantMessage, session: updated)
                NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
                return try allMessages()
            }
        case .nextActionRequest:
            let context = try repository.fetchSession()
            if context.isPaused {
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "Conversation is paused. Say Continue when you want another suggestion.",
                    createdAt: date.addingTimeInterval(0.001)
                )
            } else {
                if let recommendationLoop {
                    assistantMessage = recommendationMessage(
                        try recommendationLoop.reload(at: date).recommendation,
                        at: date.addingTimeInterval(0.001)
                    )
                } else {
                    assistantMessage = recommendationMessage(
                        NextActionSelector().select(from: try taskService.allTasks(), using: context, now: date),
                        at: date.addingTimeInterval(0.001)
                    )
                }
            }
        case let .recommendationFollowUp(action):
            do {
                assistantMessage = try recommendationFollowUpMessage(action, source: text,
                    expected: expectedRecommendation, at: date)
            } catch {
                // Follow-up preparation is read-only with respect to tasks.
                // A stale/missing suggestion is a completed refusal, not a
                // failed submission that should remain in the composer.
                let explanation = error is OneActionLoopError
                    ? "That suggestion changed or is no longer available."
                    : "I couldn’t verify that suggestion."
                assistantMessage = ConversationMessage(role: .assistant,
                    content: "\(explanation) No task changes were made. Refresh the suggestion or name the task before making a new request.",
                    createdAt: date.addingTimeInterval(0.001))
            }
        case let .todayQuery(query):
            let context = try repository.fetchSession()
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: TodayPlanner().response(to: query, tasks: try taskService.allTasks(), context: context, now: date),
                createdAt: date.addingTimeInterval(0.001)
            )
        case let .taskSearch(query):
            let context = try repository.fetchSession()
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: TaskSearchService().response(
                    to: query,
                    tasks: try taskService.allTasks(),
                    context: context,
                    now: date
                ),
                createdAt: date.addingTimeInterval(0.001)
            )
        case .focusedTaskQuestion:
            let context = try repository.fetchSession()
            let tasks = try taskService.allTasks()
            let focused = context.focusedTaskID.flatMap { id in tasks.first(where: { $0.id == id }) }
            let response: String
            if let focused, focused.status.isOpen {
                response = "You last explicitly selected \(focused.title)."
            } else {
                response = "There is no currently focused open task."
            }
            assistantMessage = ConversationMessage(role: .assistant, content: response, createdAt: date.addingTimeInterval(0.001))
        case .focusedTaskRecovery:
            var context = try repository.fetchSession()
            context.isPaused = false
            try saveSession(context)
            let tasks = try taskService.allTasks()
            guard let focusedID = context.focusedTaskID,
                  let focused = tasks.first(where: { $0.id == focusedID }),
                  focused.isOpen else {
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "There is no currently focused open task. Ask “What’s next?” for an eligible suggestion.",
                    createdAt: date.addingTimeInterval(0.001)
                )
                break
            }
            switch TaskEligibilityPolicy().assess(focused, in: tasks, context: context, now: date) {
            case .eligible:
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "You can continue \(focused.title).",
                    createdAt: date.addingTimeInterval(0.001)
                )
            case let .blocked(blockers):
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "You last focused \(focused.title), but it is blocked by \(blockers.map(\.displayDescription).joined(separator: ", ")).",
                    createdAt: date.addingTimeInterval(0.001)
                )
            case let .futureScheduled(start):
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "You last focused \(focused.title), but it is scheduled for \(start.formatted(date: .abbreviated, time: .shortened)).",
                    createdAt: date.addingTimeInterval(0.001)
                )
            case .capacityIncompatible:
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "You last focused \(focused.title), but it does not fit the current schedule or capacity constraints.",
                    createdAt: date.addingTimeInterval(0.001)
                )
            case .notActionable:
                assistantMessage = ConversationMessage(
                    role: .assistant,
                    content: "Your focused task is no longer open. Ask “What’s next?” for an eligible suggestion.",
                    createdAt: date.addingTimeInterval(0.001)
                )
            }
        case .finishFocusedTaskRequest:
            guard let focusedID = try repository.fetchSession().focusedTaskID,
                  let task = try taskService.allTasks().first(where: { $0.id == focusedID }),
                  task.status.isOpen else {
                return try clarificationResponse(
                    "I don’t have one open, explicitly focused task to finish. Please name the task.", at: date)
            }
            if expectedFocusedTaskID == nil, submissionPolicy == .routineOnSubmission {
                return try clarificationResponse(
                    "This draft has no confirmed focused task. Please name the task you want to complete.", at: date)
            }
            if let expectedFocusedTaskID, expectedFocusedTaskID != focusedID {
                return try clarificationResponse(
                    "The focused task changed while you were typing. Please name the task you want to complete.", at: date)
            }
            let suggestedWhileTyping = expectedRecommendation?.taskID
            if (suggestedWhileTyping ?? focusedID) != focusedID ||
                (displayedRecommendation?.id ?? focusedID) != focusedID {
                return try clarificationResponse(
                    "Your focused task and the suggestion differ. Please name the task you want to complete.", at: date)
            }
            // Bare completion can offer a review of this exact task. It
            // must never enter routine execution on Send.
            var proposal = try prepareTerminalProposal(ConversationProposal(
                sourceText: text,
                operations: [.complete(taskID: task.id, title: task.title, expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)]
            ))
            proposal.namedCompletionTarget = try .bound(to: task)
            try repository.save(ConversationMessage(
                role: .assistant,
                content: "Review completion of your focused task, “\(task.title)”.",
                createdAt: date.addingTimeInterval(0.001),
                proposal: proposal
            ))
            return try allMessages()
        case .pause:
            var context = try repository.fetchSession()
            context.isPaused = true
            try saveSession(context)
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: "Paused. No tasks were changed. Say Continue when you’re ready.",
                createdAt: date.addingTimeInterval(0.001)
            )
        case .resume:
            var context = try repository.fetchSession()
            context.isPaused = false
            try saveSession(context)
            assistantMessage = ConversationMessage(
                role: .assistant,
                content: "Continued. No tasks were changed. Ask “What’s next?” when you want a suggestion.",
                createdAt: date.addingTimeInterval(0.001)
            )
        }
        do {
            if let proposal = assistantMessage.proposal {
                var prepared = try prepareTerminalProposal(proposal)
                if prepared.operations.count == 1, let operation = prepared.operations.first {
                    // The persisted field keeps its historical coding key. For
                    // targeted proposals it guards both approval and execution.
                    if namedCompletion != .direct || permitsImmediateExecution(prepared) {
                        prepared.namedCompletionTarget = try boundTarget(for: operation)
                    }
                    if namedCompletion.requiresReview(for: operation, currentTarget: prepared.namedCompletionTarget) {
                        assistantMessage.content = "Review this change: \(operation.preview). The original draft target could not be confirmed."
                        assistantMessage.proposal = prepared
                        try repository.save(assistantMessage)
                        return try allMessages()
                    }
                }
                assistantMessage.proposal = prepared
                if permitsImmediateExecution(prepared) {
                    return try executeSubmission(assistantMessage, at: date)
                }
            }
            try repository.save(assistantMessage)
            return try allMessages()
        } catch {
            // The original follow-up message is already durable. If its reply,
            // checkpoint, or final read fails, consume the draft and allow only
            // history reload. Never replay to fill in a missing response.
            if case .recommendationFollowUp = interpretation { throw ConversationError.submissionNeedsRecovery }
            throw error
        }
    }

    private func recommendationFollowUpMessage(_ action: RecommendationFollowUp, source: String,
                                             expected: RecommendationExpectation?, at date: Date) throws -> ConversationMessage {
        if case .restoredTaskID = expected, action != .reset {
            return ConversationMessage(role: .assistant,
                content: "This draft was restored. Ask for a current suggestion or name the task.",
                createdAt: date.addingTimeInterval(0.001))
        }
        if expected == .missing, action != .reset {
            return ConversationMessage(role: .assistant,
                content: "There was no suggestion identified when you began this request. Ask for a suggestion or name the task.",
                createdAt: date.addingTimeInterval(0.001))
        }
        let expectedTask: LifeTask?
        if case let .task(task) = expected { expectedTask = task } else { expectedTask = nil }
        guard let recommendationLoop else {
            return ConversationMessage(role: .assistant,
                content: "I don’t have a current suggestion in this conversation. Ask “What can I do now?” first.",
                createdAt: date.addingTimeInterval(0.001))
        }
        switch action {
        case .reset:
            return recommendationMessage(try recommendationLoop.resetSkipped(at: date).recommendation,
                                         at: date.addingTimeInterval(0.001))
        case .skip:
            let snapshot = try recommendationLoop.skipCurrentRecommendation(expecting: expectedTask, at: date)
            return ConversationMessage(role: .assistant,
                content: "Skipped for now. " + recommendationText(snapshot.recommendation),
                createdAt: date.addingTimeInterval(0.001))
        case .details:
            let details = try recommendationLoop.detailsForCurrentRecommendation(expecting: expectedTask, at: date)
            return ConversationMessage(role: .assistant, content: detailsResponse(details),
                                       createdAt: date.addingTimeInterval(0.001))
        case .complete:
            let task = try recommendationLoop.currentDisplayedRecommendation(expecting: expectedTask, at: date)
            let proposal = try prepareTerminalProposal(ConversationProposal(sourceText: source,
                operations: [.complete(taskID: task.id, title: task.title, expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)]))
            return ConversationMessage(role: .assistant, content: "Saving completion for \(task.title).",
                                       createdAt: date.addingTimeInterval(0.001), proposal: proposal)
        }
    }

    private func permitsImmediateExecution(_ proposal: ConversationProposal) -> Bool {
        guard submissionPolicy == .routineOnSubmission,
              proposal.status == .pending,
              proposal.operations.count == 1, let operation = proposal.operations.first else { return false }
        switch operation {
        case let .create(draft):
            // Recurrence/project creation and multi-task capture keep review.
            let uncertain = draft.title.range(
                of: "\\b(maybe|perhaps|possibly|might|not sure)\\b",
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            return !uncertain && draft.status == .pending && draft.recurrence == nil &&
                draft.parentTaskID == nil && draft.dependencyIDs.isEmpty
        case let .createWithReminder(draft, _):
            let uncertain = draft.title.range(
                of: "\\b(maybe|perhaps|possibly|might|not sure)\\b",
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            return !uncertain && draft.status == .pending && draft.recurrence == nil &&
                draft.parentTaskID == nil && draft.dependencyIDs.isEmpty && reminderService != nil
        case .complete, .reopen, .updatePriority, .rename, .setOrganization,
             .setDeadline, .setScheduledStart, .setReminderGuarded:
            return true
        case let .setStatus(_, _, status, _, _):
            return status != .cancelled
        default:
            return false
        }
    }

    /// Persist the same non-replayable checkpoint used by approval before any
    /// task write. The user's submitted command supplies authorization; the
    /// existing executor still re-reads identity, versions and recurrence state.
    private func executeSubmission(
        _ original: ConversationMessage,
        session: CapacityContext? = nil,
        at date: Date, authorizeWrite: @escaping () throws -> Void = {}
    ) throws -> [ConversationMessage] {
        var message = original
        guard var proposal = message.proposal else { throw ConversationError.proposalNotFound }
        proposal.status = .executing
        message.proposal = proposal
        message.content = "Saving your request. If interrupted, inspect the task before submitting it again."
        if let session {
            try repository.save(message, session: session)
            NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
        } else {
            try repository.save(message)
        }
        let execution = execute(proposal, at: date, authorizeWrite: authorizeWrite)
        proposal.status = execution.proposalStatus
        message.proposal = proposal
        message.content = execution.message
        if execution.outcome == .completed, let operation = proposal.operations.first {
            switch operation {
            case let .create(draft) where execution.message.hasPrefix("Created "):
                message.content = "Added: \(draft.title)"
            case let .complete(_, title, _, _):
                message.content = "Completed: \(title)"
            default: break
            }
        }
        do {
            try repository.save(message)
            if execution.outcome == .unknown { throw ConversationError.submissionNeedsRecovery }
            return try allMessages()
        } catch {
            // A failed outcome/refresh cannot authorize a second submission.
            throw ConversationError.submissionNeedsRecovery
        }
    }

    private func boundTarget(for operation: TaskOperation) throws -> NamedCompletionTarget? {
        guard let target = operation.mutationTarget else { return nil }
        guard let task = try taskService.uniqueTask(id: target.id), task.modifiedAt == target.modifiedAt else {
            // Keep the operation's claimed identity so the normal execution
            // path records a rejected outcome for this submission.
            return target
        }
        return try .bound(to: task)
    }

    private func validateNamedCompletion(_ proposal: ConversationProposal) throws {
        guard let expected = proposal.namedCompletionTarget else {
            if proposal.operations.count == 1, case .complete = proposal.operations[0],
               case .finishFocusedTaskRequest = OfflineTaskInterpreter().interpret(proposal.sourceText, tasks: []) {
                throw ConversationExecutionError.rejectedBeforeTaskWrite("Please request a fresh review of this focused task.")
            }
            return
        }
        guard expected.recordDigest != nil, proposal.operations.count == 1,
              let current = try boundTarget(for: proposal.operations[0]), current == expected else {
            throw ConversationExecutionError.rejectedBeforeTaskWrite("That task changed. Please review a fresh request.")
        }
    }

    func approve(proposalID: UUID, at date: Date = Date()) throws -> [ConversationMessage] {
        var message = try proposalMessage(id: proposalID)
        guard var proposal = message.proposal else { throw ConversationError.proposalNotFound }
        guard proposal.status == .pending else { throw ConversationError.proposalNotPending }

        try validateNamedCompletion(proposal)

        // This durable checkpoint is intentionally separate from task storage:
        // it makes an interrupted approval non-replayable rather than risking
        // a second destructive mutation after relaunch.
        proposal.status = .executing
        message.proposal = proposal
        try repository.save(message)

        let execution = execute(proposal, at: date)
        proposal.status = execution.proposalStatus
        message.proposal = proposal
        do {
            try repository.save(message)
        } catch {
            throw ConversationError.approvalOutcomeNeedsRecovery
        }
        if execution.outcome == .unknown { throw ConversationError.approvalOutcomeNeedsRecovery }
        do {
            try repository.save(
                ConversationMessage(
                    role: .assistant,
                    content: execution.message,
                    createdAt: date
                )
            )
        } catch {
            // The proposal outcome is already durable. Do not replay task
            // operations merely because the explanatory message was lost.
            throw ConversationError.confirmationMessageNotSaved
        }
        return try allMessages()
    }

    func cancel(proposalID: UUID) throws -> [ConversationMessage] {
        var message = try proposalMessage(id: proposalID)
        guard var proposal = message.proposal else { throw ConversationError.proposalNotFound }
        guard proposal.status == .pending else { throw ConversationError.proposalNotPending }

        proposal.status = .cancelled
        message.proposal = proposal
        try repository.save(message)
        try repository.save(ConversationMessage(role: .assistant, content: "Cancelled. No task changes were made."))
        return try allMessages()
    }

    func deleteHistory() throws {
        var context = try repository.fetchSession()
        context.activeClarification = nil
        context.guidedInboxSession = nil
        try repository.deleteAll(session: context)
    }

    /// Native choice buttons carry both IDs. They cannot be interpreted as a
    /// position in whatever clarification happens to be active later.
    func selectClarification(
        clarificationID: UUID,
        candidateID: UUID,
        at executionTime: Date? = nil
    ) throws -> [ConversationMessage] {
        let currentTime = { executionTime ?? self.executionClock() }
        let date = currentTime()
        let session = try repository.fetchSession()
        guard let clarification = session.activeClarification else {
            return try clarificationResponse("That choice is no longer available. Please make the request again.", at: date)
        }
        guard clarification.id == clarificationID else {
            return try clarificationResponse("That choice belongs to an older clarification. Please choose from the current list or repeat the request.", at: date)
        }
        if clarification.candidates.count > ConversationClarification.maximumCandidateCount {
            return try clearClarification(
                in: session,
                message: "That clarification has too many matches to present safely. Please repeat the request with a more specific task title.",
                at: date
            )
        }
        if clarification.isExpired(at: date) {
            return try clearClarification(
                in: session,
                message: "That clarification expired after 24 hours. Please repeat the original request.",
                at: date
            )
        }
        guard let candidate = clarification.candidates.first(where: { $0.id == candidateID }) else {
            return try clarificationResponse("That choice is no longer valid. Please choose from the current list.", at: date)
        }
        return try resolveClarification(clarification, candidate: candidate, session: session, at: date, currentTime: currentTime)
    }

    private func resolveClarification(
        _ clarification: ConversationClarification,
        candidate: ClarificationCandidate,
        session: CapacityContext,
        at date: Date, currentTime: @escaping () -> Date, requiresReview: Bool = false
    ) throws -> [ConversationMessage] {
        guard let task = try taskService.uniqueTask(id: candidate.id), try candidate.matches(task) else {
            var updatedSession = session
            updatedSession.activeClarification = nil
            let assistant = ConversationMessage(
                role: .assistant,
                content: "That task changed or is no longer available. Please make the request again so I can use the current task state.",
                createdAt: date.addingTimeInterval(0.001)
            )
            try repository.save(assistant, session: updatedSession)
            NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
            return try allMessages()
        }
        guard isEligible(task, for: clarification.intent) else {
            var updatedSession = session
            updatedSession.activeClarification = nil
            let assistant = ConversationMessage(
                role: .assistant,
                content: "That task is no longer in a state where this change is safe. Please make a new request.",
                createdAt: date.addingTimeInterval(0.001)
            )
            try repository.save(assistant, session: updatedSession)
            NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
            return try allMessages()
        }
        var proposal = try prepareTerminalProposal(ConversationProposal(
            sourceText: clarification.sourceText,
            operations: [clarification.intent.operation(for: task)]
        ))
        proposal.namedCompletionTarget = try .bound(to: task)
        var updatedSession = session
        updatedSession.activeClarification = nil
        let assistant = ConversationMessage(
            role: .assistant,
            content: "I selected \(task.title). Review the proposed change before applying it.",
            createdAt: date.addingTimeInterval(0.001),
            proposal: proposal
        )
        if !requiresReview, permitsImmediateExecution(proposal) {
            func authorizeChoice() throws {
                guard let current = try taskService.uniqueTask(id: candidate.id), try candidate.matches(current) else {
                    throw ConversationExecutionError.staleTask(candidate.title)
                }
                guard !clarification.isExpired(at: currentTime()) else {
                    throw ConversationExecutionError.rejectedBeforeTaskWrite("That clarification expired. Please repeat the request.")
                }
            }
            if clarification.isExpired(at: currentTime()) {
                return try clearClarification(in: session, message: "That clarification expired. Please repeat the request.", at: date)
            }
            return try executeSubmission(assistant, session: updatedSession, at: date, authorizeWrite: authorizeChoice)
        }
        try repository.save(assistant, session: updatedSession)
        NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
        return try allMessages()
    }

    private func isClarificationCancellation(_ text: String) -> Bool {
        switch text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) {
        case "cancel", "never mind", "nevermind", "cancel that": true
        default: false
        }
    }

    private func clarificationResponse(_ content: String, at date: Date) throws -> [ConversationMessage] {
        try repository.save(ConversationMessage(role: .assistant, content: content, createdAt: date.addingTimeInterval(0.001)))
        return try allMessages()
    }

    private func clearClarification(
        in session: CapacityContext,
        message: String,
        at date: Date
    ) throws -> [ConversationMessage] {
        var updated = session
        updated.activeClarification = nil
        try repository.save(
            ConversationMessage(role: .assistant, content: message, createdAt: date.addingTimeInterval(0.001)),
            session: updated
        )
        NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
        return try allMessages()
    }

    private func proposalMessage(id: UUID) throws -> ConversationMessage {
        let messages = try repository.fetchMessages()
        let matches = messages.filter { $0.proposal?.id == id }
        guard let message = matches.first else {
            throw ConversationError.proposalNotFound
        }
        // A durable proposal ID must select exactly one source record. Choosing
        // a first match after corruption could execute another record's task
        // operations. Also reject an ambiguous containing message identity
        // before checkpointing, cancelling, or consulting task authority.
        guard matches.count == 1, messages.filter({ $0.id == message.id }).count == 1 else {
            throw ConversationRepositoryError.invalidStoredData
        }
        return message
    }

    private func recommendationMessage(_ selection: NextActionSelection, at date: Date) -> ConversationMessage {
        switch selection {
        case let .task(_, explanation):
            ConversationMessage(role: .assistant, content: explanation, createdAt: date)
        case let .noConfidentMatch(message):
            ConversationMessage(role: .assistant, content: message, createdAt: date)
        }
    }

    private func recommendationMessage(_ recommendation: OneActionLoopRecommendation, at date: Date) -> ConversationMessage {
        ConversationMessage(role: .assistant, content: recommendationText(recommendation), createdAt: date)
    }

    private func recommendationText(_ recommendation: OneActionLoopRecommendation) -> String {
        switch recommendation {
        case let .task(_, explanation): explanation
        case .paused: "Recommendations are paused. Say Continue when you want a suggestion."
        case .skippedExhausted: "Every currently eligible task has been skipped. Reset skipped tasks from the Next Action card when you want to see them again."
        case let .noAction(message): message
        }
    }

    private func detailsResponse(_ details: OneActionDetails) -> String {
        let task = details.task
        var fields = ["Status: \(task.status.displayName)", "Priority: \(task.priority.displayName)", "Organization: \(task.organization.displayName)"]
        if let duration = task.estimatedDurationMinutes { fields.append("Estimate: \(duration) minutes") }
        if let dueDate = task.dueDate { fields.append("Deadline: \(dueDate.formatted(date: .abbreviated, time: .shortened))") }
        if let scheduledStart = task.scheduledStart { fields.append("Scheduled: \(scheduledStart.formatted(date: .abbreviated, time: .shortened))") }
        if let projectTitle = details.projectTitle { fields.append("Project: \(projectTitle)") }
        if !details.blockers.isEmpty { fields.append("Blocked by: \(details.blockers.map(\.displayDescription).joined(separator: ", "))") }
        if let description = task.taskDescription { fields.append("Description: \(description)") }
        if let notes = task.notes { fields.append("Notes: \(notes)") }
        return "\(task.title). \(fields.joined(separator: ". "))"
    }

    /// All fresh proposal paths share capture. Approval never calls this helper
    /// or upgrades a historical proposal using the task's current authority.
    private func prepareTerminalProposal(_ proposal: ConversationProposal) throws -> ConversationProposal {
        if proposal.operations.contains(where: { if case .delete = $0 { return true }; return false }) {
            guard proposal.operations.count == 1,
                  case let .delete(id, title, modifiedAt) = proposal.operations[0],
                  proposal.terminalEffect == nil, proposal.creationParent == nil else {
                throw ConversationExecutionError.invalidTerminalProposal
            }
            let task = try currentTask(id: id, expectedTitle: title)
            guard task.modifiedAt == modifiedAt, task.title == title else {
                throw ConversationExecutionError.staleTask(title)
            }
            var prepared = proposal
            prepared.deletionSnapshot = try DeletionApprovalSnapshot(task: task)
            return prepared
        }
        guard proposal.deletionSnapshot == nil else { throw ConversationExecutionError.invalidTerminalProposal }
        let actions = proposal.operations.compactMap(\.terminalAction)
        guard !actions.isEmpty else {
            guard proposal.terminalEffect == nil else { throw ConversationExecutionError.invalidTerminalProposal }
            return proposal
        }
        guard proposal.operations.count == 1, actions.count == 1, let action = actions.first else {
            throw ConversationExecutionError.invalidTerminalProposal
        }
        let task = try currentTask(id: action.taskID, expectedTitle: action.title)
        guard task.title == action.title, task.status == action.expectedStatus,
              task.modifiedAt == action.expectedModifiedAt else {
            throw ConversationExecutionError.staleTask(action.title)
        }
        var prepared = proposal
        do {
            prepared.terminalEffect = try taskService.terminalEffectSnapshot(for: task, resultingStatus: action.resultingStatus)
        } catch {
            throw ConversationExecutionError.terminalStateUnavailable
        }
        return prepared
    }

    private func validateTerminalEffect(_ expected: TerminalEffectSnapshot?, for task: LifeTask, resultingStatus: TaskStatus) throws {
        guard let expected else { throw ConversationExecutionError.legacyTerminalProposal }
        let current: TerminalEffectSnapshot
        do {
            current = try taskService.terminalEffectSnapshot(for: task, resultingStatus: resultingStatus)
        } catch {
            throw ConversationExecutionError.terminalStateUnavailable
        }
        guard current == expected else { throw ConversationExecutionError.staleTerminalEffect(task.title) }
    }

    private func execute(_ proposal: ConversationProposal, at date: Date, authorizeWrite: @escaping () throws -> Void = {}) -> ConversationExecutionResult {
        let hasDeletion = proposal.operations.contains { if case .delete = $0 { return true }; return false }
        if hasDeletion || proposal.deletionSnapshot != nil {
            do {
                guard proposal.operations.count == 1,
                      case let .delete(id, title, modifiedAt) = proposal.operations[0],
                      let expected = proposal.deletionSnapshot,
                      proposal.terminalEffect == nil, proposal.creationParent == nil else {
                    return ConversationExecutionResult(outcome: .rejected,
                        message: "No task changes were made. Please resubmit one deletion request with a fresh task snapshot.")
                }
                let task = try currentTask(id: id, expectedTitle: title)
                guard task.modifiedAt == modifiedAt, task.title == title,
                      try DeletionApprovalSnapshot(task: task) == expected else {
                    return ConversationExecutionResult(outcome: .rejected,
                        message: "No task changes were made. The task changed since deletion was proposed. Please resubmit the request.")
                }
            } catch {
                return ConversationExecutionResult(outcome: .rejected,
                    message: "No task changes were made. The deletion snapshot could not be verified. Please reload and resubmit the request.")
            }
        }
        // A proposal-level precondition has exactly one operation. Reject the
        // entire mixed/multiple payload before even its first unrelated write.
        let terminalActions = proposal.operations.compactMap(\.terminalAction)
        if !terminalActions.isEmpty || proposal.terminalEffect != nil {
            guard proposal.operations.count == 1, terminalActions.count == 1,
                  let action = terminalActions.first else {
                return ConversationExecutionResult(outcome: .rejected, message: "No task changes were made. Please resubmit one completion or cancellation request at a time.")
            }
            guard let expected = proposal.terminalEffect else {
                return ConversationExecutionResult(outcome: .rejected, message: "No task changes were made. \(ConversationExecutionError.legacyTerminalProposal.localizedDescription)")
            }
            guard expected.taskID == action.taskID, expected.title == action.title,
                  expected.status == action.expectedStatus, expected.resultingStatus == action.resultingStatus else {
                return ConversationExecutionResult(outcome: .rejected, message: "No task changes were made. The saved request and its precondition disagree. Please resubmit the request.")
            }
        }
        // Project identity/version is frozen at capture. Never reparse source
        // text or silently reinterpret a renamed project at approval time.
        let linkedCreates = proposal.operations.compactMap { operation -> TaskDraft? in
            if case let .create(draft) = operation, draft.parentTaskID != nil { return draft }
            return nil
        }
        if !linkedCreates.isEmpty || proposal.creationParent != nil {
            do {
                guard proposal.operations.count == 1, let draft = linkedCreates.first,
                      let expected = proposal.creationParent, draft.parentTaskID == expected.id,
                      let parent = try taskService.allTasks().first(where: { $0.id == expected.id }),
                      parent.isOpen, parent.title == expected.title, parent.modifiedAt == expected.modifiedAt else {
                    return ConversationExecutionResult(outcome: .rejected, message: "No task changes were made. The project changed, is unavailable, or lacks a saved approval snapshot. Please resubmit the capture request.")
                }
            } catch {
                return ConversationExecutionResult(outcome: .rejected, message: "No task changes were made. The project could not be verified: \(error.localizedDescription) Please resubmit the request.")
            }
        }
        var completedDescriptions: [String] = []
        for operation in proposal.operations {
            do {
                completedDescriptions.append(try execute(operation, terminalEffect: proposal.terminalEffect,
                                                        deletionSnapshot: proposal.deletionSnapshot, at: date) {
                    try authorizeWrite()
                    try self.validateNamedCompletion(proposal)
                })
            } catch let error as ConversationExecutionError {
                if case let .taskChanged(detail) = error {
                    return ConversationExecutionResult(
                        outcome: .partiallyCompleted,
                        message: "The task change was saved, but \(detail) Review the task before making another change."
                    )
                }
                if case let .reminderIntentNotSaved(title, detail) = error {
                    return ConversationExecutionResult(
                        outcome: .partiallyCompleted,
                        message: "Created \(title), but its local reminder could not be saved: \(detail) The task is saved. Open its editor to set the reminder; do not repeat task creation."
                    )
                }
                let prefix = completedDescriptions.isEmpty ? "No task changes were made." : "Completed \(completedDescriptions.count) change(s) before the error."
                return ConversationExecutionResult(
                    outcome: completedDescriptions.isEmpty ? .rejected : .partiallyCompleted,
                    message: "\(prefix) \(error.localizedDescription)"
                )
            } catch {
                // Repository failures have no general rollback guarantee. This
                // includes commit-then-throw; retain the executing checkpoint.
                return ConversationExecutionResult(
                    outcome: .unknown,
                    message: "The task operation's outcome could not be confirmed. Inspect current task state before making another change; this request will not be replayed."
                )
            }
        }
        return ConversationExecutionResult(outcome: .completed, message: completedDescriptions.joined(separator: " "))
    }

    /// A validation error is a rejection only if it preceded the actual first
    /// repository write attempt. The synchronous authorization check runs
    /// immediately before TaskService enters persistence. A thrown
    /// repository write (even one shaped like a validation error) stays unknown.
    private func taskMutation<T>(_ authorize: @escaping () throws -> Void, _ body: (@escaping () throws -> Void) throws -> T) throws -> T {
        var writeAttempted = false
        do {
            return try body {
                do { try authorize() }
                catch let rejection as ConversationExecutionError { throw rejection }
                catch {
                    throw ConversationExecutionError.rejectedBeforeTaskWrite("Authorization could not be verified. Review the task before retrying.")
                }
                writeAttempted = true
            }
        } catch let error as TaskValidationError where !writeAttempted {
            throw ConversationExecutionError.rejectedBeforeTaskWrite(error.localizedDescription)
        } catch let error as RecurrenceError where !writeAttempted {
            throw ConversationExecutionError.rejectedBeforeTaskWrite(error.localizedDescription)
        }
    }

    private func execute(_ operation: TaskOperation, terminalEffect: TerminalEffectSnapshot?,
                         deletionSnapshot: DeletionApprovalSnapshot?, at date: Date, authorizeWrite: @escaping () throws -> Void) throws -> String {
        switch operation {
        case let .create(draft):
            let result = try taskMutation(authorizeWrite) { try taskService.saveReviewedDrafts([draft], at: date, willAttemptWrite: $0) }
            if result.created.count == 1, let task = result.created.first {
                return "Created \(task.title)."
            }
            return "Skipped \(result.skippedDuplicateTitles.first ?? draft.title) because an open task with that title already exists."

        case let .createMany(drafts):
            let result = try taskMutation(authorizeWrite) { try taskService.saveReviewedDrafts(drafts, at: date, willAttemptWrite: $0) }
            let created = result.created.count
            let skipped = result.skippedDuplicateTitles.count
            if skipped == 0 {
                return "Created \(created) task\(created == 1 ? "" : "s")."
            }
            return "Created \(created) task\(created == 1 ? "" : "s"). Skipped \(skipped) duplicate open task\(skipped == 1 ? "" : "s")."

        case let .complete(taskID, title, expectedStatus, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.status == expectedStatus }) else {
                throw ConversationExecutionError.staleTask(title)
            }
            guard task.status == expectedStatus else { throw ConversationExecutionError.staleTask(title) }
            guard task.status != .completed else { throw ConversationExecutionError.alreadyCompleted(task.title) }
            try validateTerminalEffect(terminalEffect, for: task, resultingStatus: .completed)
            _ = try taskMutation(authorizeWrite) { try taskService.setStatus(.completed, for: task, at: date, willAttemptWrite: $0) }
            do { try clearFocusIfNeeded(taskID: task.id) }
            catch { throw ConversationExecutionError.taskChanged("the focused-task state could not be saved") }
            return "Marked \(task.title) complete."

        case let .reopen(taskID, title, expectedStatus, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.status == expectedStatus }) else {
                throw ConversationExecutionError.staleTask(title)
            }
            guard task.status == expectedStatus else { throw ConversationExecutionError.staleTask(title) }
            guard task.status == .completed else { throw ConversationExecutionError.notCompleted(task.title) }
            _ = try taskMutation(authorizeWrite) { try taskService.setStatus(.pending, for: task, at: date, willAttemptWrite: $0) }
            return "Reopened \(task.title)."

        case let .updatePriority(taskID, title, priority, expectedPriority, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.priority == expectedPriority }) else {
                throw ConversationExecutionError.staleTask(title)
            }
            guard task.priority == expectedPriority else { throw ConversationExecutionError.staleTask(title) }
            var draft = task.draft
            draft.priority = priority
            _ = try taskMutation(authorizeWrite) { try taskService.update(task, from: draft, at: date, willAttemptWrite: $0) }
            return "Set \(task.title) to \(priority.displayName) priority."

        case let .setDeadline(taskID, title, deadline, expectedDeadline, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.dueDate == expectedDeadline }) else {
                throw ConversationExecutionError.staleTask(title)
            }
            guard task.dueDate == expectedDeadline else { throw ConversationExecutionError.staleTask(title) }
            var draft = task.draft
            draft.dueDate = deadline
            _ = try taskMutation(authorizeWrite) { try taskService.update(task, from: draft, at: date, willAttemptWrite: $0) }
            return deadline.map { "Set \(task.title)'s deadline to \($0.formatted(date: .abbreviated, time: .shortened))." }
                ?? "Removed the deadline from \(task.title)."

        case let .setScheduledStart(taskID, title, scheduledStart, expectedScheduledStart, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.scheduledStart == expectedScheduledStart }) else {
                throw ConversationExecutionError.staleTask(title)
            }
            guard task.scheduledStart == expectedScheduledStart else { throw ConversationExecutionError.staleTask(title) }
            var draft = task.draft
            draft.scheduledStart = scheduledStart
            _ = try taskMutation(authorizeWrite) { try taskService.update(task, from: draft, at: date, willAttemptWrite: $0) }
            return scheduledStart.map { "Scheduled \(task.title) to start at \($0.formatted(date: .abbreviated, time: .shortened))." }
                ?? "Cleared the scheduled start for \(task.title)."

        case let .setStatus(taskID, title, status, expectedStatus, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.status == expectedStatus }),
                  task.status == expectedStatus else {
                throw ConversationExecutionError.staleTask(title)
            }
            if !status.isOpen { try validateTerminalEffect(terminalEffect, for: task, resultingStatus: status) }
            _ = try taskMutation(authorizeWrite) { try taskService.setStatus(status, for: task, at: date, willAttemptWrite: $0) }
            do {
                if status == .inProgress {
                    try setFocus(task.id)
                } else if !status.isOpen {
                    try clearFocusIfNeeded(taskID: task.id)
                }
            } catch {
                throw ConversationExecutionError.taskChanged("the focused-task state could not be saved")
            }
            return "Set \(task.title) to \(status.displayName)."

        case let .setOrganization(taskID, title, organization, expectedOrganization, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard isSafeAfterChange(task, expectedModifiedAt: expectedModifiedAt, when: { $0.organization == expectedOrganization }),
                  task.organization == expectedOrganization else {
                throw ConversationExecutionError.staleTask(title)
            }
            let saved = try taskService.setOrganization(organization, for: task, at: date, willAttemptWrite: authorizeWrite)
            if saved.organization == expectedOrganization {
                return "\(task.title) is already in \(organization.displayName)."
            }
            return "Moved \(task.title) to \(organization.displayName)."

        case let .rename(taskID, title, newTitle, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard task.modifiedAt == expectedModifiedAt else { throw ConversationExecutionError.staleTask(title) }
            var draft = task.draft
            draft.title = newTitle
            let updated = try taskMutation(authorizeWrite) { try taskService.update(task, from: draft, at: date, willAttemptWrite: $0) }
            return "Renamed \(task.title) to \(updated.title)."

        case let .endRecurrence(taskID, title, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard task.modifiedAt == expectedModifiedAt else { throw ConversationExecutionError.staleTask(title) }
            guard task.recurrence != nil else { throw ConversationExecutionError.notRecurring(task.title) }
            _ = try taskService.endRecurrence(for: task, at: date)
            return "Ended future recurrence for \(task.title)."

        case let .delete(taskID, title, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard task.modifiedAt == expectedModifiedAt, let deletionSnapshot,
                  try DeletionApprovalSnapshot(task: task) == deletionSnapshot else {
                throw ConversationExecutionError.staleTask(title)
            }
            try taskService.delete(task)
            return "Deleted \(task.title)."

        case let .createWithReminder(draft, reminderDraft):
            // A missing reminder subsystem is known before either write. Do
            // not create an avoidable partial task in this case.
            guard reminderService != nil else { throw ConversationExecutionError.remindersUnavailable }
            // Reject already expired or invalid timing before task creation.
            _ = try reminderDraft.schedule.resolve(at: date)
            let normalizedTitle = draft.title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard !(try taskService.allTasks()).contains(where: { $0.isOpen && $0.normalizedTitle == normalizedTitle }) else {
                throw ConversationExecutionError.duplicateReminderTask(draft.title)
            }
            let task = try taskMutation(authorizeWrite) { try taskService.create(draft: draft, at: date, willAttemptWrite: $0) }
            let reminder: LocalReminder
            do {
                reminder = try saveReminder(taskID: task.id, draft: reminderDraft, at: date)
            } catch {
                throw ConversationExecutionError.reminderIntentNotSaved(task.title, error.localizedDescription)
            }
            scheduleReminderReconciliation()
            return "Created \(task.title). Local reminder requested (\(reminder.status.rawValue)); iOS scheduling will be reconciled separately."

        case .setReminder:
            throw ConversationExecutionError.legacyReminderProposal

        case let .setReminderGuarded(taskID, title, expectedModifiedAt, expectedReminder, reminderDraft):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard task.modifiedAt == expectedModifiedAt else { throw ConversationExecutionError.staleTask(title) }
            guard let reminderService else { throw ConversationExecutionError.remindersUnavailable }
            guard ReminderIntentExpectation(try reminderService.reminder(for: task.id)) == expectedReminder else {
                throw ConversationExecutionError.staleReminder(title)
            }
            try authorizeWrite()
            let reminder = try saveReminder(taskID: task.id, draft: reminderDraft, at: date)
            scheduleReminderReconciliation()
            return "Local reminder requested for \(task.title) (\(reminder.status.rawValue)); iOS scheduling will be reconciled separately."

        case let .createProject(title, subtasks):
            let created = try taskService.createProject(title: title, subtaskTitles: subtasks, at: date)
            return "Created project \(created[0].title) with \(max(0, created.count - 1)) subtasks."

        case let .createSubtasks(parentID, parentTitle, expectedModifiedAt, titles):
            let parent = try currentTask(id: parentID, expectedTitle: parentTitle)
            guard parent.modifiedAt == expectedModifiedAt else { throw ConversationExecutionError.staleTask(parentTitle) }
            let created = try taskService.createSubtasks(for: parent, titles: titles, at: date)
            return "Added \(created.count) subtask\(created.count == 1 ? "" : "s") under \(parent.title)."

        case let .moveToParent(taskID, title, parentID, parentTitle, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard task.modifiedAt == expectedModifiedAt else { throw ConversationExecutionError.staleTask(title) }
            if let parentID {
                let parent = try currentTask(id: parentID, expectedTitle: parentTitle ?? "")
                _ = try taskService.move(task, toParent: parent.id, at: date)
                return "Moved \(task.title) under \(parent.title)."
            }
            _ = try taskService.move(task, toParent: nil, at: date)
            return "Removed \(task.title) from its project."

        case .setDependencies:
            throw ConversationExecutionError.legacyDependencyProposal

        case let .setDependenciesGuarded(taskID, title, dependencyIDs, references, expectedModifiedAt):
            let task = try currentTask(id: taskID, expectedTitle: title)
            guard task.modifiedAt == expectedModifiedAt else { throw ConversationExecutionError.staleTask(title) }
            let all = try taskService.allTasks()
            let requiredIDs = Set(task.dependencyIDs + dependencyIDs)
            guard Set(references.map(\.id)).count == references.count,
                  requiredIDs.isSubset(of: Set(references.map(\.id))),
                  references.allSatisfy({ expected in
                      all.contains { $0.id == expected.id && $0.title == expected.title && $0.modifiedAt == expected.modifiedAt }
                  }) else {
                throw ConversationExecutionError.staleTask(title)
            }
            _ = try taskService.setDependencies(dependencyIDs, for: task, at: date)
            let dependencyTitles = dependencyIDs.compactMap { id in references.first { $0.id == id }?.title }
            return dependencyIDs.isEmpty
                ? "Removed prerequisites from \(task.title)."
                : "Updated prerequisites for \(task.title): \(dependencyTitles.joined(separator: ", "))."
        }
    }

    private func saveReminder(taskID: UUID, draft: ReminderDraft, at date: Date) throws -> LocalReminder {
        guard let reminderService else { throw ConversationExecutionError.remindersUnavailable }
        return try reminderService.saveReminder(taskID: taskID, draft: draft, at: date)
    }

    private func scheduleReminderReconciliation() {
        guard let reminderService else { return }
        Task { await reminderService.reconcile() }
    }

    private func currentTask(id: UUID, expectedTitle: String) throws -> LifeTask {
        guard let task = try taskService.allTasks().first(where: { $0.id == id }) else {
            throw ConversationExecutionError.staleTask(expectedTitle)
        }
        guard task.normalizedTitle == expectedTitle.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") else {
            throw ConversationExecutionError.staleTask(expectedTitle)
        }
        return task
    }

    private func isSafeAfterChange(
        _ task: LifeTask,
        expectedModifiedAt: Date,
        when relevantStateMatches: (LifeTask) -> Bool
    ) -> Bool {
        task.modifiedAt == expectedModifiedAt || relevantStateMatches(task)
    }

    private func setFocus(_ taskID: UUID) throws {
        var context = try repository.fetchSession()
        context.focusedTaskID = taskID
        try saveSession(context)
    }

    private func clearFocusIfNeeded(taskID: UUID) throws {
        var context = try repository.fetchSession()
        guard context.focusedTaskID == taskID else { return }
        context.focusedTaskID = nil
        try saveSession(context)
    }

    private func saveSession(_ context: CapacityContext) throws {
        try repository.saveSession(context)
        NotificationCenter.default.post(name: .lifeWizardSessionDidChange, object: self)
    }

    private func isEligible(_ task: LifeTask, for intent: ClarificationIntent) -> Bool {
        switch intent {
        case .complete, .setStatus:
            return task.status.isOpen
        case .reopen:
            return task.status == .completed
        case .setPriority:
            // Priority remains editable for historical and cancelled tasks,
            // matching the direct update operation.
            return true
        case .setOrganization:
            // Organization is historical metadata and can be corrected without
            // changing a task's status.
            return true
        }
    }
}

enum ConversationExecutionError: Error, LocalizedError, Equatable {
    case rejectedBeforeTaskWrite(String)
    case staleTask(String)
    case alreadyCompleted(String)
    case notCompleted(String)
    case notRecurring(String)
    case remindersUnavailable
    case reminderIntentNotSaved(String, String)
    case taskChanged(String)
    case legacyReminderProposal
    case legacyDependencyProposal
    case legacyTerminalProposal
    case invalidTerminalProposal
    case terminalStateUnavailable
    case staleTerminalEffect(String)
    case staleReminder(String)
    case duplicateReminderTask(String)

    var errorDescription: String? {
        switch self {
        case let .rejectedBeforeTaskWrite(detail): detail
        case let .staleTask(title): "\(title) changed or was removed before approval. Please submit the request again."
        case let .alreadyCompleted(title): "\(title) is already complete."
        case let .notCompleted(title): "\(title) is not completed, so it cannot be reopened."
        case let .notRecurring(title): "\(title) is not a recurring task."
        case .remindersUnavailable: "Local reminders are unavailable right now."
        case let .reminderIntentNotSaved(_, detail): detail
        case let .taskChanged(detail): detail
        case .legacyReminderProposal: "This older reminder proposal has no saved reminder precondition. Please resubmit the reminder request. No reminder was changed."
        case .legacyDependencyProposal: "This older prerequisite proposal has no saved identity preconditions. Please resubmit the request. No prerequisites were changed."
        case .legacyTerminalProposal: "This older completion or cancellation request has no saved recurrence precondition. Please resubmit the request."
        case .invalidTerminalProposal: "Please resubmit one completion or cancellation request at a time; the saved precondition cannot authorize multiple changes."
        case .terminalStateUnavailable: "The task’s recurrence effects could not be verified. No terminal change was saved. Review its recurrence state and resubmit when storage is available."
        case let .staleTerminalEffect(title): "The recurrence effects for \(title) changed before approval. Please resubmit the request."
        case let .staleReminder(title): "The reminder for \(title) changed or was removed before approval. Please resubmit the request."
        case let .duplicateReminderTask(title): "An open task named \(title) was created before approval. This duplicate proposal was rejected; its reminder was not applied to another task."
        }
    }
}
