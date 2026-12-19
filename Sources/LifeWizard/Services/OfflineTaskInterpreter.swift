import Foundation

protocol TaskRequestInterpreting {
    func interpret(_ input: String, tasks: [LifeTask]) -> ConversationInterpretation
}

enum GuidedInboxCommand: CaseIterable, Equatable, Sendable {
    case start, next, showCurrent, end
}

enum RecommendationFollowUp: Equatable, Sendable {
    case skip
    case reset
    case complete
    case details
}

enum ConversationInterpretation: Equatable {
    case proposal(ConversationProposal, introduction: String)
    case clarification(ConversationClarification)
    case response(String)
    case capacityUpdate(CapacityContextUpdate, response: String)
    case nextActionRequest
    case recommendationFollowUp(RecommendationFollowUp)
    case inboxTriageRequest
    case guidedInboxRequest(GuidedInboxCommand)
    case todayQuery(TodayQuery)
    case taskSearch(TaskSearchQuery)
    case focusedTaskQuestion
    case focusedTaskRecovery
    case finishFocusedTaskRequest
    case pause
    case resume

    /// These commands have their own routing even if a displayed task has
    /// the same title. Guided Inbox commands already carry separate authority.
    var takesPrecedenceOverClarification: Bool {
        switch self {
        case .todayQuery, .taskSearch, .nextActionRequest, .focusedTaskQuestion,
             .recommendationFollowUp(.details), .inboxTriageRequest, .guidedInboxRequest:
            true
        case let .response(message):
            message != OfflineTaskInterpreter.unsupportedResponse
        default:
            false
        }
    }
}

struct OfflineTaskInterpreter: TaskRequestInterpreting {
    static let ambiguousCaptureResponse = "I couldn’t confirm a task request. To save a task explicitly, say “Add task: …”. No changes were made."
    static let unsupportedResponse = "That request isn’t supported offline yet because I couldn’t safely tell whether it was a new task, a change to an existing task, or a context update. Name the task you want to change, or describe each new task in a short phrase. No changes were made."
    private let now: () -> Date
    private var calendar: Calendar
    private let calendarProvider: (() -> Calendar)?

    private static let suggestionCompletionCommands: Set<String> = [
        "complete that task", "complete this task", "complete this suggestion", "complete that"
    ]
    private static let unqualifiedCompletionCommands: Set<String> = [
        "done", "completed", "complete", "i finished that", "mark it done", "mark that task done", "finish it"
    ]

    private static func normalizedCommand(_ request: String) -> String {
        request.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Shared with clarification routing so an explicit triage command cannot
    /// accidentally select a candidate whose stored title is the same phrase.
    static func inboxTriageRequest(from input: String) -> ConversationInterpretation? {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        return switch normalized {
        case "review one inbox task", "triage my inbox", "help me triage inbox": .inboxTriageRequest
        case "start inbox triage": .guidedInboxRequest(.start)
        case "next inbox task": .guidedInboxRequest(.next)
        case "show current inbox task": .guidedInboxRequest(.showCurrent)
        case "end inbox triage": .guidedInboxRequest(.end)
        default: nil
        }
    }

    init(now: @escaping () -> Date = Date.init, calendar: Calendar) {
        self.now = now
        self.calendar = calendar
        self.calendarProvider = nil
    }

    init(now: @escaping () -> Date = Date.init, calendarProvider: @escaping () -> Calendar = { .current }) {
        self.now = now
        self.calendar = .current
        self.calendarProvider = calendarProvider
    }

    func interpret(_ input: String, tasks: [LifeTask]) -> ConversationInterpretation {
        if let calendarProvider {
            // One current snapshot for every parser/helper in this command.
            return Self(now: now, calendar: calendarProvider()).interpret(input, tasks: tasks)
        }
        let request = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else {
            return .response("Enter a task request and I’ll prepare a change for you to review.")
        }

        let result = parse(request, tasks: tasks)
        // A parser match only identifies a possible operation. Require a
        // capture grammar as well before a single new record is executable.
        if case let .proposal(proposal, _) = result, case .create = proposal.operations.first,
           !permitsSingleCapture(request) {
            return .response(Self.ambiguousCaptureResponse)
        }
        guard Self.isConversationalRequest(request) else { return result }
        switch result {
        case .todayQuery, .taskSearch, .nextActionRequest, .focusedTaskQuestion,
             .recommendationFollowUp(.details), .response:
            return result
        default:
            return .response(Self.unsupportedResponse)
        }
    }

    private func permitsSingleCapture(_ request: String) -> Bool {
        let words = Self.normalizedCommand(request)
        // Explicit list/task and reminder commands describe the destination.
        // A title may itself describe writing or research.
        if ["add task:", "add a task ", "create a task ", "create task ", "remind me to ",
            "don't forget to ", "do not forget to "].contains(where: words.hasPrefix)
            || listTaskText(from: request) != nil { return true }
        if words.hasPrefix("add ") {
            let title = String(words.dropFirst(4))
            if title.hasPrefix("\"") || title.hasSuffix(" to my shopping list") { return true }
            // Shorthand Add takes a list item, not instructions about another
            // document or a request to produce an answer for the speaker.
            let parts = title.split(separator: " ")
            guard let first = parts.first, parts.count <= 12,
                  !parts.contains(where: { ["to", "for", "into", "about", "explaining", "why", "how", "whether"].contains($0) })
            else { return false }
            if parts.last == "task" { return true }
            return !["a", "an", "another", "some", "more", "your", "explanations", "examples", "details"].contains(first)
        }
        var action = words
        for prefix in ["i need to ", "i have to "] where action.hasPrefix(prefix) {
            action = String(action.dropFirst(prefix.count))
            break
        }
        // Only admit an ordinary action with an object. Open-ended verbs
        // such as create, get, write or find have no implicit task authority.
        let tokens = action.split(separator: " ")
        guard let verb = tokens.first, tokens.count >= 2, tokens.count <= 12,
              !tokens.contains(where: { ["whether", "why", "what", "how", "if", "and", "then", "but"].contains($0) })
        else { return false }
        guard action.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?;:")) == nil else { return false }
        if action.hasPrefix("check in with ") || action.hasPrefix("pick up ") { return true }
        if verb == "take" { return action.hasPrefix("take out ") || action.hasSuffix(" out") }
        if verb == "call", ["me", "this", "that", "it"].contains(tokens[1]) { return false }
        if ["clean", "sort", "organize"].contains(verb) {
            // These verbs also request editing prose or arranging information.
            let physicalObjects: Set<Substring> = ["kitchen", "bathroom", "room", "bedroom", "house",
                "car", "laundry", "dishes", "garage", "closet", "shelves", "desk", "workbench", "tools", "files"]
            return tokens.last.map(physicalObjects.contains) == true
        }
        if words.hasPrefix("i have to review the ") || words.hasPrefix("i need to review the ") { return true }
        return ["buy", "call", "fold", "wash", "pay", "water"].contains(verb)
    }

    /// An otherwise plausible task phrase does not grant execution authority
    /// when the user is asking a question or requesting explanatory content.
    static func isConversationalRequest(_ text: String) -> Bool {
        let request = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if request.contains("?") || request.contains("？") {
            // Fully consumed strict quoted captures may contain a literal
            // question mark in the title; trailing question clauses are invalid.
            if !request.hasPrefix("add \"") { return true }
        }
        let words = request.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let interrogative = #"^(?:(?:can|could|would|should|did|do) (?:you|i|we)|(?:what|why|how|whether) (?:is|are|do|does|can|should))\b"#
        let explanation = #"^(?:i (?:need|want|have) to )?(?:know|understand|learn|discuss|explain)\b"#
        // Bare writing requests can ask the assistant to generate prose.
        // Explicit task capture ("Add write ...") remains deterministic.
        let writing = #"^(?:please )?(?:write|compose|draft)\b"#
        let alternatives = words.contains(" or ") && !words.hasPrefix("add ") && !words.hasPrefix("create task ")
        return [interrogative, explanation, writing].contains { words.range(of: $0, options: .regularExpression) != nil }
            || alternatives
    }

    private func parse(_ request: String, tasks: [LifeTask]) -> ConversationInterpretation {
        if let capture = StrictTaskCaptureParser().interpret(request, tasks: tasks, now: now(), calendar: calendar) {
            return capture
        }

        if let triage = Self.inboxTriageRequest(from: request) { return triage }
        let normalizedRequest = Self.normalizedCommand(request)
        switch normalizedRequest {
        case "status", "give me a status", "what's my status", "what is my status":
            return .todayQuery(.status)
        case "show all my tasks", "full status", "show my entire backlog":
            return .todayQuery(.fullInventory)
        case "what's next", "what is next", "what should i work on next", "what should i do next",
             "what can i do now", "what can i do right now", "what should i do", "what should i work on",
             "give me something to do", "what do i do next", "suggest a task", "suggest my next task":
            return .nextActionRequest
        case "skip this suggestion", "skip this", "give me another one", "give me another",
             "another suggestion", "what else can i do", "not that one":
            return .recommendationFollowUp(.skip)
        case "reset skipped tasks", "reset suggestions":
            return .recommendationFollowUp(.reset)
        case _ where Self.suggestionCompletionCommands.contains(normalizedRequest):
            return .recommendationFollowUp(.complete)
        case "show me details about that", "show details about that", "show details for this suggestion",
             "details about that":
            return .recommendationFollowUp(.details)
        case "what do i need to do today", "what do i need to do today?", "what's today", "what is today", "what's left for today", "what is left for today":
            return .todayQuery(.today)
        case "what's overdue", "what is overdue":
            return .todayQuery(.overdue)
        case "what's urgent", "what is urgent":
            return .todayQuery(.urgent)
        case "what's waiting", "what is waiting", "what am i waiting on":
            return .todayQuery(.waiting)
        case "what was i working on":
            return .focusedTaskQuestion
        case "why", "why this task", "why this one":
            return .nextActionRequest
        case "let's continue where i left off", "lets continue where i left off", "continue where i left off":
            return .focusedTaskRecovery
        case _ where Self.unqualifiedCompletionCommands.contains(normalizedRequest):
            return .finishFocusedTaskRequest
        case "pause", "later":
            return .pause
        case "continue":
            return .resume
        default:
            break
        }

        if normalizedRequest == "anything quick" || normalizedRequest == "anything quick i can do" || normalizedRequest == "give me something quick" {
            return .response("How much time do you have? Say, for example, “What can I do in 15 minutes?” I won’t change your saved availability for this question.")
        }
        if let minutes = quickRequestMinutes(normalizedRequest) {
            return .todayQuery(.quick(minutes: minutes))
        }

        if let organization = organizationQuery(from: normalizedRequest) {
            return .response(organizationResponse(for: organization, tasks: tasks))
        }
        if normalizedRequest == "what needs review" || normalizedRequest == "show review" {
            return .response(reviewResponse(tasks: tasks))
        }

        if let reference = text(after: "show details for ", in: request)
            ?? text(after: "details for ", in: request)
            ?? text(after: "show task ", in: request) {
            return .taskSearch(.details(cleanTaskReference(reference)))
        }
        if let reference = text(after: "did i ", in: normalizedRequest) {
            return .taskSearch(.details(cleanTaskReference(reference)))
        }
        if let query = taskSearchQuery(from: normalizedRequest) {
            return .taskSearch(query)
        }
        if normalizedRequest.hasPrefix("break ") && normalizedRequest.contains(" into smaller tasks") {
            return .response("Please name the subtasks you want to create. For example, say “Add first task and second task under the project”. I won’t invent a project breakdown.")
        }

        if let project = projectCreationRequest(from: request) {
            return .proposal(
                ConversationProposal(sourceText: request, operations: [.createProject(title: project.title, subtasks: project.subtasks)]),
                introduction: "I’ll create this project structure for your review."
            )
        }
        if let addition = projectSubtaskRequest(from: request) {
            return targetInterpretation(
                reference: addition.parent,
                tasks: tasks,
                source: request,
                missingMessage: "I couldn’t find a project named \(sentenceReference(addition.parent)).",
                makeOperation: { parent in
                    .createSubtasks(parentID: parent.id, parentTitle: parent.title, expectedModifiedAt: parent.modifiedAt, titles: addition.titles)
                },
                introduction: "I found this project. Review the new subtasks before applying them."
            )
        }
        let projectMoves = projectMoveRequests(from: request)
        if let fallback = projectMoves.first {
            let matchingMoves = projectMoves.filter {
                !resolve(reference: $0.task, in: tasks).candidates.isEmpty &&
                    !resolve(reference: $0.parent, in: tasks).candidates.isEmpty
            }
            guard matchingMoves.count <= 1 else {
                return .response("Multiple project-move interpretations match these titles. Please use more specific task and project references. No changes were made.")
            }
            let move = matchingMoves.first ?? fallback
            if let change = organizationChangeRequest(from: request),
               !resolveOrganizationReference(change.reference, in: tasks).candidates.isEmpty {
                let projectTask = resolve(reference: move.task, in: tasks)
                let parent = resolve(reference: move.parent, in: tasks)
                if !projectTask.candidates.isEmpty, !parent.candidates.isEmpty {
                    return .response("This could change organization or project membership. Please use “Put <full task title> in Inbox/Now/Later” for organization, or quote the project title in “Move <task> under \"<project>\"”. No changes were made.")
                }
                return organizationChangeInterpretation(change, tasks: tasks, source: request)
            }
            return relationshipInterpretation(
                taskReference: move.task,
                relatedReference: move.parent,
                tasks: tasks,
                source: request,
                introduction: "I found these tasks. Review the project membership change before applying it.",
                operation: { task, parent in
                    .moveToParent(taskID: task.id, title: task.title, parentID: parent.id, parentTitle: parent.title, expectedModifiedAt: task.modifiedAt)
                }
            )
        }
        if let reference = text(after: "remove ", in: request), normalizedRequest.hasSuffix(" from its project") {
            let cleaned = cleanTaskReference(String(reference.dropLast(" from its project".count)))
            return targetInterpretation(
                reference: cleaned, tasks: tasks, source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(cleaned)).",
                makeOperation: { .moveToParent(taskID: $0.id, title: $0.title, parentID: nil, parentTitle: nil, expectedModifiedAt: $0.modifiedAt) },
                introduction: "I found this task. Review removing it from its project before applying it."
            )
        }
        if let dependency = dependencyRequest(from: request) {
            return relationshipInterpretation(
                taskReference: dependency.task,
                relatedReference: dependency.prerequisite,
                tasks: tasks,
                source: request,
                introduction: "I found these tasks. Review the prerequisite change before applying it.",
                operation: { task, prerequisite in
                    var dependencies = task.dependencyIDs
                    if dependency.remove { dependencies.removeAll { $0 == prerequisite.id } }
                    else if !dependencies.contains(prerequisite.id) { dependencies.append(prerequisite.id) }
                    let referenceIDs = Set(task.dependencyIDs + [prerequisite.id])
                    let references = tasks.filter { referenceIDs.contains($0.id) }.map(DependencyPrecondition.init)
                    return .setDependenciesGuarded(taskID: task.id, title: task.title, dependencyIDs: dependencies, expectedReferences: references, expectedModifiedAt: task.modifiedAt)
                }
            )
        }
        if let change = organizationChangeRequest(from: request) {
            return organizationChangeInterpretation(change, tasks: tasks, source: request)
        }

        if normalizedRequest.hasPrefix("move ") && normalizedRequest.contains(" to ") {
            return .response("Please say whether you want to change the deadline or scheduled start. I won’t guess between them.")
        }
        if let response = existingTaskIntentResponse(for: normalizedRequest) {
            return .response(response)
        }

        if let locationResponse = unsupportedLocationContextResponse(for: request) {
            return .response(locationResponse)
        }
        if let capacity = informalCapacityUpdate(from: request) ?? capacityUpdate(from: request) {
            return .capacityUpdate(capacity.update, response: capacity.response)
        }

        if let update = dateUpdateRequest(from: request) {
            return dateUpdateInterpretation(update, tasks: tasks, source: request)
        }
        if let update = scheduledStartUpdateRequest(from: request) {
            return scheduledStartUpdateInterpretation(update, tasks: tasks, source: request)
        }
        if let reference = text(after: "remove the deadline from ", in: request) ?? text(after: "remove deadline from ", in: request) {
            let cleaned = cleanTaskReference(reference)
            return targetInterpretation(
                reference: cleaned, tasks: tasks, source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(cleaned)).",
                makeOperation: { .setDeadline(taskID: $0.id, title: $0.title, deadline: nil, expectedDeadline: $0.dueDate, expectedModifiedAt: $0.modifiedAt) },
                introduction: "I found this task. Review the deadline removal before applying it."
            )
        }
        if let reference = text(after: "clear the scheduled start for ", in: request) ?? text(after: "clear scheduled start for ", in: request) {
            let cleaned = cleanTaskReference(reference)
            return targetInterpretation(
                reference: cleaned, tasks: tasks, source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(cleaned)).",
                makeOperation: { .setScheduledStart(taskID: $0.id, title: $0.title, scheduledStart: nil, expectedScheduledStart: $0.scheduledStart, expectedModifiedAt: $0.modifiedAt) },
                introduction: "I found this task. Review the scheduled-start removal before applying it."
            )
        }
        if let status = statusRequest(from: request) {
            return targetInterpretation(
                reference: status.reference, tasks: tasks, source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(status.reference)).",
                makeOperation: { .setStatus(taskID: $0.id, title: $0.title, status: status.status, expectedStatus: $0.status, expectedModifiedAt: $0.modifiedAt) },
                clarificationIntent: .setStatus(status.status),
                introduction: "I found this task. Review the status change before applying it."
            )
        }
        if let rename = renameRequest(from: request) {
            return targetInterpretation(
                reference: rename.reference, tasks: tasks, source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(rename.reference)).",
                makeOperation: { .rename(taskID: $0.id, title: $0.title, newTitle: rename.newTitle, expectedModifiedAt: $0.modifiedAt) },
                introduction: "I found this task. Review the rename before applying it."
            )
        }
        if let reference = text(after: "end recurrence for ", in: request) ?? text(after: "stop repeating ", in: request) {
            let cleaned = cleanTaskReference(reference)
            return targetInterpretation(
                reference: cleaned, tasks: tasks, source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(cleaned)).",
                makeOperation: { .endRecurrence(taskID: $0.id, title: $0.title, expectedModifiedAt: $0.modifiedAt) },
                introduction: "I found this recurring task. Review ending future recurrence before applying it."
            )
        }

        if normalizedRequest == "add task:" { return .response("Please enter a title after “Add task:”.") }
        if let taskText = text(after: "add task:", in: request)
            ?? text(after: "add a task to ", in: request)
            ?? text(after: "add ", in: request) {
            let withoutListName = removeShoppingListSuffix(from: taskText)
            return createInterpretation(from: withoutListName, source: request, introduction: "I’ll create these task changes for your review.")
        }
        if request.lowercased().hasPrefix("remind me ") {
            if let timed = timedReminderInterpretation(request, tasks: tasks) {
                return timed
            }
            if request.lowercased().contains(" in ") || request.lowercased().contains(" tomorrow ") || request.lowercased().contains(" every ") {
                return .response("I couldn’t understand that reminder time. Use “in 45 minutes”, “tomorrow at 9 AM”, or “every Monday at 8 AM”. No task or notification was changed.")
            }
        }
        if let taskText = text(after: "remind me to ", in: request) {
            return createInterpretation(
                from: taskText,
                source: request,
                introduction: "I’ll create an unscheduled task. No notification will be scheduled."
            )
        }
        if let taskText = text(after: "i need to ", in: request) {
            return createInterpretation(from: taskText, source: request, introduction: "I’ll create these task changes for your review.")
        }
        if let taskText = text(after: "i have to ", in: request)
            ?? text(after: "don't forget to ", in: request)
            ?? text(after: "do not forget to ", in: request) {
            return createInterpretation(from: taskText, source: request, introduction: "I’ll create these task changes for your review.")
        }
        if let taskText = listTaskText(from: request) {
            return createInterpretation(from: taskText, source: request, introduction: "I’ll create these task changes for your review.")
        }
        if let taskText = text(after: "create a task to ", in: request)
            ?? text(after: "create a task ", in: request)
            ?? text(after: "create task to ", in: request)
            ?? text(after: "create task ", in: request)
            ?? text(after: "create ", in: request) {
            return createInterpretation(from: taskText, source: request, introduction: "I’ll create these task changes for your review.")
        }
        // Capacity changes are intentionally accepted only through the
        // explicit statement path above. A task title containing “15 minutes”
        // must never fall through into a persisted availability update.
        if let references = completionReferences(from: request) {
            return completionInterpretation(references: references, tasks: tasks, source: request)
        }
        if let reference = text(after: "reopen ", in: request) {
            let cleanedReference = cleanTaskReference(reference)
            return targetInterpretation(
                reference: cleanedReference,
                tasks: tasks,
                source: request,
                missingMessage: "I couldn’t find a completed task named \(sentenceReference(cleanedReference)).",
                makeOperation: { task in
                    .reopen(
                        taskID: task.id,
                        title: task.title,
                        expectedStatus: task.status,
                        expectedModifiedAt: task.modifiedAt
                    )
                },
                filter: { $0.status == .completed },
                clarificationIntent: .reopen,
                introduction: "I found this completed task. Review the reopening change before applying it."
            )
        }
        if let priorityRequest = priorityRequest(from: request) {
            return targetInterpretation(
                reference: priorityRequest.reference,
                tasks: tasks,
                source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(priorityRequest.reference)).",
                makeOperation: { task in
                    .updatePriority(
                        taskID: task.id,
                        title: task.title,
                        priority: priorityRequest.priority,
                        expectedPriority: task.priority,
                        expectedModifiedAt: task.modifiedAt
                    )
                },
                clarificationIntent: .setPriority(priorityRequest.priority),
                introduction: "I found this task. Review the priority change before applying it."
            )
        }
        if let reference = text(after: "delete ", in: request) {
            let cleanedReference = cleanTaskReference(reference)
            return targetInterpretation(
                reference: cleanedReference,
                tasks: tasks,
                source: request,
                missingMessage: "I couldn’t find a task named \(sentenceReference(cleanedReference)).",
                makeOperation: { task in .delete(taskID: task.id, title: task.title, expectedModifiedAt: task.modifiedAt) },
                introduction: "I found this task. Deletion requires explicit confirmation."
            )
        }

        if let drafts = informalTaskDrafts(from: request) {
            let operation: TaskOperation = drafts.count == 1 ? .create(draft: drafts[0]) : .createMany(drafts: drafts)
            return .proposal(
                ConversationProposal(sourceText: request, operations: [operation]),
                introduction: "I found possible tasks in that message. Review them before saving anything."
            )
        }

        return .response(Self.unsupportedResponse)
    }

    private func createInterpretation(
        from taskText: String,
        source: String,
        introduction: String
    ) -> ConversationInterpretation {
        guard !containsCaptureTiming(taskText) else {
            return .response("Please give an explicit supported date or reminder time. I won’t save a title that silently drops your timing request.")
        }
        let drafts = drafts(from: taskText)
        guard !drafts.isEmpty else {
            return .response("I couldn’t find a task to create. Please name the task explicitly.")
        }
        let operation: TaskOperation = drafts.count == 1 ? .create(draft: drafts[0]) : .createMany(drafts: drafts)
        return .proposal(ConversationProposal(sourceText: source, operations: [operation]), introduction: introduction)
    }

    private func taskSearchQuery(from request: String) -> TaskSearchQuery? {
        if request == "which tasks are blocked" || request == "show blocked tasks" { return .blocked }
        if request == "what can i do" || request == "show available tasks" { return .available }
        if request == "show my urgent tasks" { return .priority(.urgent) }
        if let project = text(after: "what's still open in ", in: request)
            ?? text(after: "what is still open in ", in: request)
            ?? text(after: "show me what's left in ", in: request) {
            return .openInProject(cleanTaskReference(project))
        }
        if let project = text(after: "what have i completed in ", in: request) {
            return .completedInProject(cleanTaskReference(project))
        }
        if let task = text(after: "what's blocking ", in: request)
            ?? text(after: "what is blocking ", in: request) {
            return .blockers(cleanTaskReference(task))
        }
        if let title = text(after: "find ", in: request) {
            // A delegated search or inquiry has no task reference. The shared
            // route can still recognize a bounded read-only ledger question.
            if ["out ", "me ", "information ", "an explanation "].contains(where: title.hasPrefix) { return nil }
            let withoutTasks = title.replacingOccurrences(of: " tasks", with: "", options: [.caseInsensitive])
            if withoutTasks.hasPrefix("my unfinished ") {
                let cleaned = cleanTaskReference(String(withoutTasks.dropFirst("my unfinished ".count)))
                return cleaned.isEmpty ? nil : .openTitle(cleaned)
            }
            if withoutTasks.hasPrefix("my completed ") {
                let cleaned = cleanTaskReference(String(withoutTasks.dropFirst("my completed ".count)))
                return cleaned.isEmpty ? nil : .titleWithStatus(cleaned, .completed)
            }
            let cleaned = cleanTaskReference(withoutTasks)
            return cleaned.isEmpty ? nil : .title(cleaned)
        }
        return nil
    }

    func requestsLedgerSummary(_ text: String) -> Bool {
        let request = Self.normalizedCommand(text)
        return organizationQuery(from: request) != nil || request == "what needs review" || request == "show review"
    }

    private func organizationQuery(from request: String) -> TaskOrganization? {
        switch request {
        case "show my inbox", "show inbox", "what's in inbox", "what is in inbox": .inbox
        case "show now", "what's in now", "what is in now": .now
        case "show later", "what's in later", "what is in later": .later
        default: nil
        }
    }

    private func organizationResponse(for organization: TaskOrganization, tasks: [LifeTask]) -> String {
        let matches = tasks
            .filter { $0.organization == organization && $0.isOpen }
            .sorted { lhs, rhs in
                if lhs.priority.sortOrder != rhs.priority.sortOrder { return lhs.priority.sortOrder < rhs.priority.sortOrder }
                return TaskOrdering.titleThenID(lhs, rhs)
            }
        guard !matches.isEmpty else { return "There are no open \(organization.displayName) tasks." }
        return "\(organization.displayName) tasks: \(matches.map(\.title).joined(separator: ", "))."
    }

    private func reviewResponse(tasks: [LifeTask]) -> String {
        let groups = OrganizationReviewPlanner(calendar: calendar).groups(tasks: tasks, now: now())
        let descriptions = groups.compactMap { group, tasks -> String? in
            guard !tasks.isEmpty else { return nil }
            return "\(group.rawValue): \(tasks.map(\.title).joined(separator: ", "))"
        }
        return descriptions.isEmpty ? "There are no organization conflicts to review." : descriptions.joined(separator: "\n")
    }

    private func projectCreationRequest(from request: String) -> (title: String, subtasks: [String])? {
        guard let value = text(after: "create a project called ", in: request)
                ?? text(after: "create project called ", in: request) else { return nil }
        let parts = value.components(separatedBy: " with ")
        let title = cleanTaskText(parts[0])
        guard !title.isEmpty else { return nil }
        let subtaskText = parts.dropFirst().joined(separator: " with ")
        let subtasks: [String]
        if subtaskText.contains(" and ") && !subtaskText.contains(",") {
            subtasks = subtaskText.components(separatedBy: " and ").map(cleanTaskText).filter { !$0.isEmpty }
        } else {
            subtasks = drafts(from: subtaskText).map(\.title)
        }
        return (title, subtasks)
    }

    private func projectMoveRequests(from request: String) -> [(task: String, parent: String)] {
        guard let remainder = text(after: "move ", in: request) else { return [] }
        var candidates: [(task: String, parent: String)] = []
        var start = remainder.startIndex
        // A delimiter can belong to either title. Resolve all bounded splits
        // against the current entities rather than assuming the first wins.
        while let range = remainder.range(of: " under ", options: .caseInsensitive, range: start..<remainder.endIndex) {
            let task = cleanTaskReference(String(remainder[..<range.lowerBound]))
            let parent = cleanTaskReference(String(remainder[range.upperBound...]))
            if !task.isEmpty, !parent.isEmpty { candidates.append((task, parent)) }
            start = range.upperBound
        }
        return candidates
    }

    private func projectSubtaskRequest(from request: String) -> (titles: [String], parent: String)? {
        guard let match = match("^add (.+?) under (.+)$", in: request) else { return nil }
        let parent = cleanTaskReference(match[2])
        let titles = drafts(from: match[1]).map(\.title)
        return parent.isEmpty || titles.isEmpty ? nil : (titles, parent)
    }

    private func dependencyRequest(from request: String) -> (task: String, prerequisite: String, remove: Bool)? {
        if let match = match("^make (.+?) depend on (.+)$", in: request) {
            return (cleanTaskReference(match[1]), cleanTaskReference(match[2]), false)
        }
        if let match = match("^remove (?:the )?dependency on (.+?) from (.+)$", in: request) {
            return (cleanTaskReference(match[2]), cleanTaskReference(match[1]), true)
        }
        return nil
    }

    private func organizationChangeRequest(from request: String) -> (reference: String, organization: TaskOrganization)? {
        guard let match = match("^(?:move|put) (.+) (?:to|in) (inbox|now|later)[.!?]?$", in: request),
              let organization = TaskOrganization(rawValue: match[2].lowercased()) else { return nil }
        let reference = match[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return reference.isEmpty ? nil : (reference, organization)
    }

    private func organizationChangeInterpretation(
        _ change: (reference: String, organization: TaskOrganization),
        tasks: [LifeTask],
        source: String
    ) -> ConversationInterpretation {
        switch resolveOrganizationReference(change.reference, in: tasks) {
        case let .matched(task):
            guard task.organization != change.organization else {
                return .response("\(task.title) is already in \(change.organization.displayName).")
            }
            let operation = TaskOperation.setOrganization(
                taskID: task.id,
                title: task.title,
                organization: change.organization,
                expectedOrganization: task.organization,
                expectedModifiedAt: task.modifiedAt
            )
            return .proposal(
                ConversationProposal(sourceText: source, operations: [operation]),
                introduction: "I found this task. Review the organization change before applying it."
            )
        case .missing:
            return .response("I couldn’t find a task named \(change.reference).")
        case let .ambiguous(matches):
            let candidates = matches.sorted { lhs, rhs in
                let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                return comparison == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : comparison == .orderedAscending
            }.map { ClarificationCandidate(task: $0) }
            guard candidates.count <= ConversationClarification.maximumCandidateCount else {
                return .response("I found \(candidates.count) matching tasks. Please use a more specific task title; I won’t choose from a partial list.")
            }
            return .clarification(ConversationClarification(sourceText: source, intent: .setOrganization(change.organization), candidates: candidates))
        }
    }

    /// Organization commands retain literal words and punctuation. The broader
    /// conversational morphology (washed -> wash, removing articles) can bind
    /// a different task before a literal partial match is even considered.
    private func resolveOrganizationReference(_ reference: String, in tasks: [LifeTask]) -> TaskMatch {
        let literal = literalNormalize(reference)
        guard !literal.isEmpty, !["it", "that", "that task", "the one", "one"].contains(literal) else { return .missing }
        let exact = tasks.filter { literalNormalize($0.title) == literal }
        if exact.count == 1 { return .matched(exact[0]) }
        if exact.count > 1 { return .ambiguous(exact) }
        let words = literal.split(separator: " ").map(String.init)
        let partial = tasks.filter {
            containsContiguousWords(words, in: literalNormalize($0.title).split(separator: " ").map(String.init))
        }
        if partial.count == 1 { return .matched(partial[0]) }
        return partial.isEmpty ? .missing : .ambiguous(partial)
    }

    private func relationshipInterpretation(
        taskReference: String,
        relatedReference: String,
        tasks: [LifeTask],
        source: String,
        introduction: String,
        operation: (LifeTask, LifeTask) -> TaskOperation
    ) -> ConversationInterpretation {
        let taskMatch = resolve(reference: taskReference, in: tasks)
        let relatedMatch = resolve(reference: relatedReference, in: tasks)
        guard case let .matched(task) = taskMatch, case let .matched(related) = relatedMatch else {
            if case let .ambiguous(matches) = taskMatch { return .response("I found multiple matching tasks: \(matches.map(\.title).joined(separator: ", ")). Please use a more specific title.") }
            if case let .ambiguous(matches) = relatedMatch { return .response("I found multiple matching tasks: \(matches.map(\.title).joined(separator: ", ")). Please use a more specific title.") }
            return .response("I couldn’t find both named tasks. No changes were made.")
        }
        return .proposal(ConversationProposal(sourceText: source, operations: [operation(task, related)]), introduction: introduction)
    }

    private func targetInterpretation(
        reference: String,
        tasks: [LifeTask],
        source: String,
        missingMessage: String,
        makeOperation: (LifeTask) -> TaskOperation,
        filter: (LifeTask) -> Bool = { _ in true },
        clarificationIntent: ClarificationIntent? = nil,
        introduction: String
    ) -> ConversationInterpretation {
        switch resolve(reference: reference, in: tasks.filter(filter)) {
        case let .matched(task):
            return .proposal(ConversationProposal(sourceText: source, operations: [makeOperation(task)]), introduction: introduction)
        case .missing:
            return .response(missingMessage)
        case let .ambiguous(matches):
            if let clarificationIntent {
                let candidates = matches
                    .sorted { lhs, rhs in
                        let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                        return comparison == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : comparison == .orderedAscending
                    }
                    .map { ClarificationCandidate(task: $0) }
                guard candidates.count <= ConversationClarification.maximumCandidateCount else {
                    return .response(
                        "I found \(candidates.count) matching tasks. Please use a more specific task title; I won’t choose from a partial list."
                    )
                }
                return .clarification(ConversationClarification(sourceText: source, intent: clarificationIntent, candidates: candidates))
            }
            return .response("I found multiple matching tasks: \(matches.map(\.title).joined(separator: ", ")). Please use a more specific title.")
        }
    }

    private func drafts(from text: String) -> [TaskDraft] {
        let trimmed = cleanTaskText(text)
        guard !trimmed.isEmpty else { return [] }

        let separators = CharacterSet(charactersIn: ",;\n")
        var candidates = trimmed.components(separatedBy: separators)
        if candidates.count == 1 {
            let andParts = trimmed.components(separatedBy: " and ")
            // “and” often belongs inside a single title. Split only when
            // every clause begins with a known independent task verb.
            if andParts.count >= 2 && andParts.allSatisfy(looksLikeIndependentTaskClause) {
                candidates = andParts
            }
        }

        var seenTitles = Set<String>()
        return candidates.compactMap { candidate in
            let title = cleanTaskText(candidate)
            guard !title.isEmpty else { return nil }
            let normalized = title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard seenTitles.insert(normalized).inserted else { return nil }
            return TaskDraft(title: title)
        }
    }

    private func completionReferences(from request: String) -> [String]? {
        let apostropheNormalized = request.replacingOccurrences(of: "’", with: "'")
        let didPrefix = "did "
        if apostropheNormalized.lowercased().hasPrefix(didPrefix) {
            // Do not route this through `match`: its sentence trimming would
            // turn a literal `Release!` reference into `Release`. Keep both
            // plausible meanings of a terminal “already” so a task actually
            // titled “Plan already” cannot be confused with “Plan”.
            let literal = cleanTaskReference(String(apostropheNormalized.dropFirst(didPrefix.count)))
            guard !literal.isEmpty else { return nil }
            var references = [literal]
            // A period or question mark is commonly sentence punctuation, but
            // may also belong to a title. Retain both variants and clarify if
            // each resolves to a different persisted task. Do not strip `!`:
            // it is a common meaningful suffix in short task titles.
            if let last = literal.last, last == "." || last == "?" {
                let withoutTerminal = cleanTaskReference(String(literal.dropLast()))
                if !withoutTerminal.isEmpty { references.append(withoutTerminal) }
            }
            for reference in references where reference.lowercased().hasSuffix(" already") {
                let withoutAlready = cleanTaskReference(String(reference.dropLast(" already".count)))
                if !withoutAlready.isEmpty { references.append(withoutAlready) }
            }
            var unique: [String] = []
            for reference in references where !unique.contains(reference) { unique.append(reference) }
            return unique
        }
        if let value = text(after: "i finished ", in: apostropheNormalized)
            ?? text(after: "i've already ", in: apostropheNormalized)
            ?? text(after: "i already ", in: apostropheNormalized)
            ?? text(after: "done with ", in: apostropheNormalized)
            ?? text(after: "completed ", in: apostropheNormalized) {
            let reference = cleanTaskReference(value)
            return reference.isEmpty ? nil : [reference]
        }
        if let match = match("^the (.+?) is (?:done|complete|completed)$", in: request) {
            let reference = cleanTaskReference(match[1])
            return reference.isEmpty ? nil : [reference]
        }
        guard let value = text(after: "mark ", in: request) else { return nil }
        let endings = [" as done", " done", " as complete", " complete", " as completed", " completed"]
        let cleanedValue = commandClause(value)
        let lowered = cleanedValue.lowercased()
        guard let ending = endings.first(where: { lowered.hasSuffix($0) }) else { return nil }
        let reference = cleanTaskReference(String(cleanedValue.dropLast(ending.count)))
        return reference.isEmpty ? nil : [reference]
    }

    /// Cheap grammar check before reading the ledger for the draft's first binding.
    func hasMutationReference(in text: String) -> Bool {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = Self.normalizedCommand(request)
        if Self.unqualifiedCompletionCommands.contains(command) || Self.suggestionCompletionCommands.contains(command)
            || completionReferences(from: request) != nil { return true }
        let reference: String?
        switch request.split(separator: " ").first?.lowercased() {
        case "rename": reference = renameRequest(from: request)?.reference
        case "delete": reference = self.text(after: "delete ", in: request)
        case "end", "stop": reference = self.text(after: "end recurrence for ", in: request) ?? self.text(after: "stop repeating ", in: request)
        case "add": return projectSubtaskRequest(from: request) != nil || (command.contains("|") && command.contains("project:"))
        case "make": reference = priorityRequest(from: request)?.reference ?? dependencyRequest(from: request)?.task
        case "reopen": reference = self.text(after: "reopen ", in: request)
        case "remove", "clear":
            if command.hasSuffix(" from its project") || dependencyRequest(from: request) != nil { return true }
            reference = ["remove the deadline from ", "remove deadline from ", "clear the scheduled start for ",
                         "clear scheduled start for "].compactMap { self.text(after: $0, in: request) }.first
        case "remind":
            reference = request.range(of: " to ", options: .caseInsensitive).map { String(request[$0.upperBound...]) }
        case "move", "put", "organize": reference = organizationChangeRequest(from: request)?.reference ?? projectMoveRequests(from: request).first?.task
        case "set", "schedule", "change":
            reference = dateUpdateRequest(from: request)?.reference ?? scheduledStartUpdateRequest(from: request)?.reference
                ?? statusRequest(from: request)?.reference ?? organizationChangeRequest(from: request)?.reference
        default: reference = statusRequest(from: request)?.reference
        }
        return reference != nil
    }

    private func completionInterpretation(
        references: [String],
        tasks: [LifeTask],
        source: String
    ) -> ConversationInterpretation {
        var matchesByID: [UUID: LifeTask] = [:]
        for reference in references {
            // Include completed occurrences in ambiguity handling. A recurring
            // source can share its title with its live successor; choosing the
            // intended occurrence must remain explicit and fail closed.
            switch resolve(reference: reference, in: tasks) {
            case let .matched(task): matchesByID[task.id] = task
            case let .ambiguous(matches):
                for task in matches { matchesByID[task.id] = task }
            case .missing: break
            }
        }
        let matches = matchesByID.values.sorted { lhs, rhs in
            let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            return comparison == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : comparison == .orderedAscending
        }
        guard !matches.isEmpty else {
            return .response("I couldn’t find an open task named \(sentenceReference(references.first ?? "that task")).")
        }
        if matches.count == 1, let task = matches.first {
            return .proposal(
                ConversationProposal(sourceText: source, operations: [
                    .complete(taskID: task.id, title: task.title, expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)
                ]),
                introduction: "I found this task. Review the completion change before applying it."
            )
        }
        guard matches.count <= ConversationClarification.maximumCandidateCount else {
            return .response("I found \(matches.count) matching tasks. Please use a more specific task title; I won’t choose from a partial list.")
        }
        return .clarification(ConversationClarification(sourceText: source, intent: .complete, candidates: matches.map(ClarificationCandidate.init)))
    }

    private func priorityRequest(from request: String) -> (reference: String, priority: TaskPriority)? {
        guard let value = text(after: "make ", in: request) else { return nil }
        let cleanedValue = commandClause(value)
        for priority in TaskPriority.allCases {
            let suffix = " \(priority.rawValue)"
            guard cleanedValue.lowercased().hasSuffix(suffix) else { continue }
            return (cleanTaskReference(String(cleanedValue.dropLast(suffix.count))), priority)
        }
        return nil
    }

    private func dateUpdateRequest(from request: String) -> (reference: String, date: Date?)? {
        guard let match = match("^(?:set|change) (?:the )?(.+?) deadline to (.+)$", in: request) else { return nil }
        guard let date = explicitDateTime(match[2]) else { return (cleanTaskReference(match[1]), nil) }
        return (cleanTaskReference(match[1]), date)
    }

    private func scheduledStartUpdateRequest(from request: String) -> (reference: String, date: Date?)? {
        let lowercased = request.lowercased()
        for prefix in ["schedule ", "set "] where lowercased.hasPrefix(prefix) {
            let remainder = String(request.dropFirst(prefix.count))
            for marker in [" to start ", " scheduled start to "] {
                guard let range = remainder.range(of: marker, options: [.caseInsensitive]) else { continue }
                let reference = cleanTaskReference(String(remainder[..<range.lowerBound]))
                let dateText = String(remainder[range.upperBound...])
                guard !reference.isEmpty else { return nil }
                return (reference, explicitDateTime(dateText))
            }
        }
        guard let match = match("^(?:schedule|set) (?:the )?(.+?) (?:to start|scheduled start to) (.+)$", in: request) else { return nil }
        guard let date = explicitDateTime(match[2]) else { return (cleanTaskReference(match[1]), nil) }
        return (cleanTaskReference(match[1]), date)
    }

    private func dateUpdateInterpretation(
        _ update: (reference: String, date: Date?),
        tasks: [LifeTask],
        source: String
    ) -> ConversationInterpretation {
        guard let date = update.date else {
            return .response("Please include an unambiguous time, such as “tomorrow at 2 PM” or “2026-10-20 at 2 PM”. No task was changed.")
        }
        return targetInterpretation(
            reference: update.reference,
            tasks: tasks,
            source: source,
            missingMessage: "I couldn’t find a task named \(sentenceReference(update.reference)).",
            makeOperation: { .setDeadline(taskID: $0.id, title: $0.title, deadline: date, expectedDeadline: $0.dueDate, expectedModifiedAt: $0.modifiedAt) },
            introduction: "I resolved the deadline to \(date.formatted(date: .abbreviated, time: .shortened)). Review it before applying it."
        )
    }

    private func scheduledStartUpdateInterpretation(
        _ update: (reference: String, date: Date?),
        tasks: [LifeTask],
        source: String
    ) -> ConversationInterpretation {
        guard let date = update.date else {
            return .response("Please include an unambiguous time, such as “tomorrow at 2 PM” or “2026-10-20 at 2 PM”. No task was changed.")
        }
        return targetInterpretation(
            reference: update.reference,
            tasks: tasks,
            source: source,
            missingMessage: "I couldn’t find a task named \(sentenceReference(update.reference)).",
            makeOperation: { .setScheduledStart(taskID: $0.id, title: $0.title, scheduledStart: date, expectedScheduledStart: $0.scheduledStart, expectedModifiedAt: $0.modifiedAt) },
            introduction: "I resolved the scheduled start to \(date.formatted(date: .abbreviated, time: .shortened)). Review it before applying it."
        )
    }

    private func statusRequest(from request: String) -> (reference: String, status: TaskStatus)? {
        if let match = match("^(?:mark (.+?) as|set (.+?) status to|set (.+?) to) (pending|in progress|waiting)$", in: request),
           let reference = match.dropFirst().dropLast().first(where: { !$0.isEmpty }),
           let rawStatus = match.last,
           let status = TaskStatus(rawValue: rawStatus.replacingOccurrences(of: " ", with: "")) ?? (rawStatus.lowercased() == "in progress" ? .inProgress : nil) {
            return (cleanTaskReference(reference), status)
        }
        if let reference = text(after: "start working on ", in: request) {
            return (cleanTaskReference(reference), .inProgress)
        }
        if let reference = text(after: "i should focus on ", in: request) {
            return (cleanTaskReference(reference), .inProgress)
        }
        if let reference = text(after: "i'm waiting on ", in: request) ?? text(after: "i am waiting on ", in: request) {
            return (cleanTaskReference(reference), .waiting)
        }
        if let reference = text(after: "cancel ", in: request) {
            return (cleanTaskReference(reference), .cancelled)
        }
        return nil
    }

    private func renameRequest(from request: String) -> (reference: String, newTitle: String)? {
        guard let match = match("^rename (.+?) to (.+)$", in: request) else { return nil }
        let reference = cleanTaskReference(match[1])
        let newTitle = cleanTaskText(match[2])
        guard !reference.isEmpty, !newTitle.isEmpty else { return nil }
        return (reference, newTitle)
    }

    private func explicitDateTime(_ text: String) -> Date? {
        let value = cleanTaskText(text)
        if let match = match("^tomorrow at ([0-9]{1,2}(?::[0-9]{2})? ?(?:AM|PM|am|pm))$", in: value),
           let time = parseTime(match[1]),
           let tomorrow = calendar.date(byAdding: .day, value: 1, to: now()) {
            var components = calendar.dateComponents([.year, .month, .day], from: tomorrow)
            components.calendar = calendar
            components.timeZone = calendar.timeZone
            components.hour = time.hour
            components.minute = time.minute
            components.second = 0
            return strictlyResolvedDate(components)
        }
        guard let match = match("^([0-9]{4}-[0-9]{2}-[0-9]{2}) at ([0-9]{1,2}(?::[0-9]{2})? ?(?:AM|PM|am|pm))$", in: value),
              let time = parseTime(match[2]) else { return nil }
        let parts = match[1].split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        components.hour = time.hour
        components.minute = time.minute
        components.second = 0
        guard let resolved = calendar.date(from: components) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: resolved)
        guard roundTrip.year == components.year,
              roundTrip.month == components.month,
              roundTrip.day == components.day,
              roundTrip.hour == components.hour,
              roundTrip.minute == components.minute else {
            return nil
        }
        return resolved
    }

    private func quickRequestMinutes(_ normalized: String) -> Int? {
        guard normalized.hasPrefix("what can i do in ") else {
            return nil
        }
        return durationMinutes(in: normalized)
    }

    private func timedReminderInterpretation(_ request: String, tasks: [LifeTask]) -> ConversationInterpretation? {
        let normalized = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = match("^remind me in ([0-9]+) minutes? to (.+)$", in: normalized, preservePunctuation: true),
           let minutes = Int(match[1]), minutes > 0 {
            return reminderProposal(title: match[2], draft: .relative(minutes: minutes), source: request, tasks: tasks)
        }
        if let match = match("^remind me tomorrow at ([0-9]{1,2}(?::[0-9]{2})? ?(?:AM|PM|am|pm)) to (.+)$", in: normalized, preservePunctuation: true),
           let time = parseTime(match[1]), let fireDate = tomorrow(at: time) {
            return reminderProposal(
                title: match[2],
                draft: .oneTime(fireDate: fireDate, timeZoneIdentifier: calendar.timeZone.identifier),
                source: request,
                tasks: tasks
            )
        }
        if let match = match("^remind me every ([A-Za-z ,]+) at ([0-9]{1,2}(?::[0-9]{2})? ?(?:AM|PM|am|pm)) to (.+)$", in: normalized, preservePunctuation: true),
           let weekdays = weekdays(match[1]), weekdays.count > 1, let time = parseTime(match[2]) {
            return reminderProposal(
                title: match[3],
                draft: .weekdays(weekdays: weekdays, time: time),
                source: request,
                tasks: tasks
            )
        }
        if let match = match("^remind me every ([A-Za-z]+) at ([0-9]{1,2}(?::[0-9]{2})? ?(?:AM|PM|am|pm)) to (.+)$", in: normalized, preservePunctuation: true),
           let weekday = weekday(match[1]), let time = parseTime(match[2]) {
            return reminderProposal(title: match[3], draft: .weekly(weekday: weekday, time: time), source: request, tasks: tasks)
        }
        if let match = match("^remind me daily at ([0-9]{1,2}(?::[0-9]{2})? ?(?:AM|PM|am|pm)) to (.+)$", in: normalized, preservePunctuation: true),
           let time = parseTime(match[1]) {
            return reminderProposal(title: match[2], draft: .daily(time: time), source: request, tasks: tasks)
        }
        return nil
    }

    private func reminderProposal(
        title: String,
        draft: ReminderScheduleDraft,
        source: String,
        tasks: [LifeTask]
    ) -> ConversationInterpretation {
        let cleanedTitle = cleanTaskReference(title)
        guard !cleanedTitle.isEmpty else {
            return .response("I couldn’t find a task for that reminder. No task or notification was changed.")
        }
        let reminder = ReminderDraft(schedule: draft)
        switch resolveReminderReference(cleanedTitle, in: tasks) {
        case let .matched(task):
            return .proposal(
                ConversationProposal(sourceText: source, operations: [
                    .setReminder(taskID: task.id, title: task.title, expectedModifiedAt: task.modifiedAt, reminder: reminder)
                ]),
                introduction: "I found this task. Review the local reminder before approval. Completing or cancelling the task cancels its pending reminder."
            )
        case .missing:
            // Literal identity resolution above must see all punctuation.
            // Only a genuinely new capture uses sentence-title cleanup.
            let newTitle = cleanTaskText(cleanedTitle)
            guard !newTitle.isEmpty else {
                return .response("I couldn’t find a task for that reminder. No task or notification was changed.")
            }
            return .proposal(
                ConversationProposal(sourceText: source, operations: [
                    .createWithReminder(draft: TaskDraft(title: newTitle), reminder: reminder)
                ]),
                introduction: "I’ll create this task and request a local reminder. Review the time before approval. Completing or cancelling the task cancels its pending reminder."
            )
        case let .ambiguous(matches):
            return .response("I found multiple matching tasks: \(matches.map(\.title).joined(separator: ", ")). Please use a more specific title. No notification was changed.")
        }
    }

    private func resolveReminderReference(_ reference: String, in tasks: [LifeTask]) -> TaskMatch {
        let literal = tasks.filter { literalNormalize($0.title) == literalNormalize(reference) }
        if literal.count == 1 { return .matched(literal[0]) }
        if literal.count > 1 { return .ambiguous(literal) }
        // A sentence-ending period/question mark may follow a meaningful title
        // suffix: “Release!.” must see “Release!” before a broader fallback can
        // strip both marks and select “Release”. Keep every plausible exact
        // candidate, refusing ambiguity rather than selecting a shorter title.
        var remainder = reference
        var alternatives = Set<String>()
        while let last = remainder.last, last == "." || last == "?" {
            remainder.removeLast()
            remainder = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty { alternatives.insert(literalNormalize(remainder)) }
        }
        let matches = tasks.filter { alternatives.contains(literalNormalize($0.title)) }
        if matches.count == 1 { return .matched(matches[0]) }
        if matches.count > 1 { return .ambiguous(matches) }
        return resolve(reference: reference, in: tasks)
    }

    private func match(_ pattern: String, in text: String, preservePunctuation: Bool = false) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let candidate = text.trimmingCharacters(in: preservePunctuation ? .whitespacesAndNewlines : CharacterSet(charactersIn: " .!?"))
        let range = NSRange(candidate.startIndex..., in: candidate)
        guard let result = expression.firstMatch(in: candidate, range: range), result.range.location == 0, result.range.length == range.length else {
            return nil
        }
        return (0..<result.numberOfRanges).compactMap { index in
            guard let range = Range(result.range(at: index), in: candidate) else { return nil }
            return String(candidate[range])
        }
    }

    private func parseTime(_ value: String) -> ReminderTime? {
        let normalized = value
            .uppercased()
            .replacingOccurrences(of: "(?<=[0-9])(?=AM|PM)", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = normalized.split(separator: " ")
        guard let clock = parts.first, let suffix = parts.last, suffix == "AM" || suffix == "PM" else { return nil }
        let clockParts = clock.split(separator: ":", maxSplits: 1).map(String.init)
        guard let rawHour = Int(clockParts[0]), (1...12).contains(rawHour) else { return nil }
        let minute = clockParts.count == 2 ? Int(clockParts[1]) : 0
        guard let minute, (0...59).contains(minute) else { return nil }
        let hour = rawHour == 12 ? 0 : rawHour
        return try? ReminderTime(hour: suffix == "PM" ? hour + 12 : hour, minute: minute)
    }

    private func tomorrow(at time: ReminderTime) -> Date? {
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now()) else { return nil }
        var components = calendar.dateComponents([.year, .month, .day], from: tomorrow)
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.hour = time.hour
        components.minute = time.minute
        components.second = 0
        return strictlyResolvedDate(components)
    }

    /// A nonexistent wall-clock time (for example a DST spring-forward gap)
    /// and repeated fall-back times are rejected rather than choosing an
    /// instant without the user's authorization, including half-hour repeats.
    private func strictlyResolvedDate(_ components: DateComponents) -> Date? {
        guard let resolved = calendar.date(from: components) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: resolved)
        guard roundTrip.year == components.year,
              roundTrip.month == components.month,
              roundTrip.day == components.day,
              roundTrip.hour == components.hour,
              roundTrip.minute == components.minute else { return nil }
        let zone = calendar.timeZone
        var offsets = Set((-2...2).map { zone.secondsFromGMT(for: resolved.addingTimeInterval(Double($0) * 86_400)) })
        var cursor = resolved.addingTimeInterval(-2 * 86_400)
        let end = resolved.addingTimeInterval(2 * 86_400)
        while let transition = zone.nextDaylightSavingTimeTransition(after: cursor), transition > cursor, transition <= end {
            offsets.insert(zone.secondsFromGMT(for: transition.addingTimeInterval(-1)))
            offsets.insert(zone.secondsFromGMT(for: transition))
            cursor = transition.addingTimeInterval(1)
        }
        let offset = zone.secondsFromGMT(for: resolved)
        for other in offsets where other != offset {
            let alternative = resolved.addingTimeInterval(Double(offset - other))
            if calendar.dateComponents([.year, .month, .day, .hour, .minute], from: alternative) == roundTrip { return nil }
        }
        return resolved
    }

    private func weekday(_ name: String) -> Int? {
        ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7][name.lowercased()]
    }

    private func weekdays(_ names: String) -> [Int]? {
        let normalized = names
            .lowercased()
            .replacingOccurrences(of: " and ", with: ",")
        let tokens = normalized
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty, tokens.allSatisfy({ weekday($0) != nil }) else { return nil }
        let values = tokens.compactMap(weekday)
        guard values.count > 1 else { return nil }
        return Array(Set(values)).sorted()
    }

    /// A sentence starting with "I need to" is often a mutation or question,
    /// not a capture request. Keep it out of the creation fallback unless it
    /// clearly names a new task.
    private func existingTaskIntentResponse(for normalizedRequest: String) -> String? {
        guard normalizedRequest.hasPrefix("i need to ") else { return nil }
        let remainder = String(normalizedRequest.dropFirst("i need to ".count))
        if remainder.hasPrefix("know what") && remainder.contains("overdue") {
            return "Ask “What’s overdue?” and I’ll show the current task list. No task was created."
        }
        let existingTaskVerbs = ["move ", "finish ", "change ", "schedule ", "set ", "mark ", "delete ", "remove ", "reopen ", "cancel ", "start "]
        guard existingTaskVerbs.contains(where: remainder.hasPrefix) else { return nil }
        if remainder.hasPrefix("move ") {
            return "Please say whether you want to change the deadline or scheduled start, and include an explicit time. I won’t create a task from that request."
        }
        return "Please name the existing task and use an explicit supported change. I won’t create a task from that request."
    }

    private func listTaskText(from request: String) -> String? {
        guard let match = match("^put (.+?) on (?:my )?(?:list|task list)$", in: request) else { return nil }
        return cleanTaskText(match[1])
    }

    private func looksLikeIndependentTaskClause(_ value: String) -> Bool {
        let first = cleanTaskText(value).lowercased().split(separator: " ").first.map(String.init) ?? ""
        return ["call", "clean", "take", "pick", "fold", "check", "wash", "review", "draft", "write", "buy", "email", "pay", "sort", "clear", "schedule", "gather", "water"].contains(first)
    }

    private func capacityUpdate(from request: String) -> (update: CapacityContextUpdate, response: String)? {
        let normalized = request.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        let clearCommands: [String: Set<CapacityRestriction>] = [
            "clear capacity restrictions": Set(CapacityRestriction.allCases),
            "clear physical energy": [.physicalEnergy],
            "clear mental capacity": [.mentalCapacity],
            "clear leaving home restriction": [.leavingHome],
            "clear interaction restriction": [.interaction],
            "clear available time": [.availableMinutes],
            "clear interruption restriction": [.interruptions]
        ]
        if let restrictions = clearCommands[normalized] {
            return (CapacityContextUpdate(clearedRestrictions: restrictions), "Cleared the requested capacity restrictions. Tasks, focus, and pause state were unchanged.")
        }
        var physicalEnergy: CapacityLevel?
        var mentalCapacity: CapacityLevel?
        var leavingHomePermitted: Bool?
        var interactionPermitted: Bool?
        var availableMinutes: Int?
        var interruptionLikely: Bool?
        var unrecognizedClauses: [String] = []
        var recognizedAny = false

        let clauses = normalized
            .replacingOccurrences(of: " but ", with: ",")
            .components(separatedBy: ",")
            .flatMap { $0.components(separatedBy: " and ") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for clause in clauses {
            if let minutes = explicitAvailableMinutes(in: clause) {
                availableMinutes = minutes
                recognizedAny = true
            } else if let level = CapacityLevel.allCases.first(where: {
                clause == "\($0.rawValue) physical energy" || clause == "i have \($0.rawValue) physical energy"
            }) {
                physicalEnergy = level
                recognizedAny = true
            } else if let level = CapacityLevel.allCases.first(where: {
                clause == "\($0.rawValue) mental capacity" || clause == "i have \($0.rawValue) mental capacity"
            }) {
                mentalCapacity = level
                recognizedAny = true
            } else if clause == "i'm mentally tired" || clause == "i am mentally tired" || clause == "mentally tired" {
                mentalCapacity = .low
                recognizedAny = true
            } else if clause == "i can do something simple mentally" || clause == "can do something simple mentally" {
                mentalCapacity = .low
                recognizedAny = true
            } else if clause == "i'm mentally fine" || clause == "i am mentally fine" || clause == "mentally fine" {
                mentalCapacity = .medium
                recognizedAny = true
            } else if clause == "i'm physically exhausted" || clause == "i am physically exhausted" || clause == "physically exhausted" {
                physicalEnergy = .low
                recognizedAny = true
            } else if clause == "i have plenty of energy" || clause == "plenty of energy" {
                physicalEnergy = .high
                recognizedAny = true
            } else if clause == "i can leave home" || clause == "can leave home" {
                leavingHomePermitted = true
                recognizedAny = true
            } else if [
                "i need to stay home", "need to stay home", "i can't leave home", "can't leave home",
                "i can't leave the house", "can't leave the house",
                "i can't leave the house today", "can't leave the house today"
            ].contains(clause) {
                leavingHomePermitted = false
                recognizedAny = true
            } else if clause == "cannot interact with anyone" || clause == "i cannot interact with anyone" || clause == "i can't interact with anyone today" || clause == "i can't interact with anyone" {
                interactionPermitted = false
                recognizedAny = true
            } else if clause == "i can interact with anyone" || clause == "can interact with anyone" {
                interactionPermitted = true
                recognizedAny = true
            } else if clause == "interruptions are likely" {
                interruptionLikely = true
                recognizedAny = true
            } else if clause == "i might get interrupted" || clause == "might get interrupted" {
                interruptionLikely = true
                recognizedAny = true
            } else if clause == "i don't want to deal with people" || clause == "don't want to deal with people" {
                interactionPermitted = false
                recognizedAny = true
            } else {
                unrecognizedClauses.append(clause)
            }
        }
        // Capacity context is persistent. A partly understood compound
        // statement must not silently alter only some of the user's limits.
        guard recognizedAny, unrecognizedClauses.isEmpty else { return nil }
        let response = "Updated your current capacity context. No tasks were changed."
        return (
            CapacityContextUpdate(
                physicalEnergy: physicalEnergy,
                mentalCapacity: mentalCapacity,
                leavingHomePermitted: leavingHomePermitted,
                interactionPermitted: interactionPermitted,
                availableMinutes: availableMinutes,
                interruptionLikely: interruptionLikely
            ),
            response
        )
    }

    /// A small, deliberately closed shorthand grammar for the common
    /// availability update. It does not recognize locations, and it refuses
    /// to persist a partial interpretation of a longer sentence.
    private func informalCapacityUpdate(from request: String) -> (update: CapacityContextUpdate, response: String)? {
        let normalized = request.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        let patterns = [
            "^(?:i have )?([0-9]+) (?:m|min|mins|minute|minutes) (?:and )?(?:my )?brain(?: is)? fried$",
            "^(?:my )?brain(?: is)? fried(?: and)? (?:i have )?([0-9]+) (?:m|min|mins|minute|minutes)$"
        ]
        for pattern in patterns {
            guard let values = match(pattern, in: normalized),
                  let minutes = Int(values[1]), minutes > 0 else { continue }
            return (
                CapacityContextUpdate(mentalCapacity: .low, availableMinutes: minutes),
                "Updated your available time and low mental capacity. No tasks were changed."
            )
        }
        return nil
    }

    private func unsupportedLocationContextResponse(for request: String) -> String? {
        let normalized = request.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        let mentionsNamedLocation = normalized.hasPrefix("home ") ||
            normalized.hasPrefix("at home ") || normalized.hasPrefix("i'm home ") ||
            normalized.hasPrefix("i am home ")
        guard mentionsNamedLocation,
              normalized.contains("brain fried") || normalized.contains(" min") || normalized.contains(" minute") else {
            return nil
        }
        return "I understood that you may be describing time and capacity, but named locations are not supported yet. I left your saved context unchanged."
    }

    /// Prefix-free capture accepts only simple imperative phrases and plain
    /// comma-separated lists. Interpretation only builds a typed proposal;
    /// the submission policy decides whether a single clear task can save.
    /// Multi-task lists retain review. Date, schedule, and location
    /// language deliberately remains outside this fallback: accepting it as a
    /// title would silently discard meaning we cannot safely resolve.
    private func informalTaskDrafts(from request: String) -> [TaskDraft]? {
        guard !containsUnsupportedTemporalIntent(request) else { return nil }
        let words = request.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return nil }
        let first = words[0].lowercased().trimmingCharacters(in: .punctuationCharacters)
        let starts = Set([
            "clean", "get", "sort", "call", "buy", "pick", "fold", "wash", "review", "write", "pay",
            "check", "take", "organize", "clear", "schedule", "gather", "water", "laundry"
        ])

        if first != "need" && first != "needs" {
            return simpleInformalTaskDrafts(from: request, starts: starts)
        }

        let positions = words.indices.filter { index in
            let word = words[index].lowercased().trimmingCharacters(in: .punctuationCharacters)
            return starts.contains(word)
        }
        // A bare "need laundry" is still ambiguous enough to leave to the
        // existing explicit capture path; this fallback exists for several
        // unpunctuated action phrases in one message.
        guard positions.count >= 2 else { return nil }
        // “buy a clean shirt” has an adjective that happens to be an action
        // word. Without an explicit separator, reject the whole capture
        // rather than proposing invented task boundaries.
        guard positions.dropFirst().allSatisfy({ index in
            guard index > words.startIndex else { return true }
            let preceding = words[index - 1].lowercased().trimmingCharacters(in: .punctuationCharacters)
            return !["a", "an", "the", "to"].contains(preceding)
        }) else { return nil }

        var drafts: [TaskDraft] = []
        var seen = Set<String>()
        for (offset, start) in positions.enumerated() {
            let end = offset + 1 < positions.count ? positions[offset + 1] : words.endIndex
            var phrase = Array(words[start..<end])
            while let first = phrase.first,
                  ["and", "then", "also", "maybe"].contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)) {
                phrase.removeFirst()
            }
            while let last = phrase.last,
                  ["done", "already", "and", "then", "also", "maybe"].contains(last.lowercased().trimmingCharacters(in: .punctuationCharacters)) {
                phrase.removeLast()
            }
            let title = cleanTaskText(phrase.joined(separator: " "))
            let key = title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard !title.isEmpty, seen.insert(key).inserted else { continue }
            drafts.append(TaskDraft(title: title))
        }
        return drafts.isEmpty ? nil : drafts
    }

    private func simpleInformalTaskDrafts(from request: String, starts: Set<String>) -> [TaskDraft]? {
        guard !containsUnsupportedTemporalIntent(request) else { return nil }

        let commaSeparated = request.components(separatedBy: ",")
        if commaSeparated.count >= 2 {
            let drafts = commaSeparated.compactMap { fragment -> TaskDraft? in
                let withoutConjunction = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "^and\\s+", with: "", options: .regularExpression)
                let title = cleanTaskText(withoutConjunction)
                let wordCount = title.split(whereSeparator: { $0.isWhitespace }).count
                guard !title.isEmpty, wordCount <= 6, isSimpleInformalListItem(title, starts: starts) else { return nil }
                return TaskDraft(title: title)
            }
            let unique = deduplicatedDrafts(drafts)
            return unique.count == commaSeparated.count ? unique : nil
        }

        let first = request.split(whereSeparator: { $0.isWhitespace }).first
            .map(String.init)?.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard let first, starts.contains(first) else { return nil }
        let title = cleanTaskText(request)
        let wordCount = title.split(whereSeparator: { $0.isWhitespace }).count
        guard !title.isEmpty, wordCount <= 8 else { return nil }
        return [TaskDraft(title: title)]
    }

    private func isSimpleInformalListItem(_ title: String, starts: Set<String>) -> Bool {
        let words = title.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = words.first else { return false }
        if starts.contains(first.trimmingCharacters(in: .punctuationCharacters)) { return true }
        // A bare comma list can be an ordinary household/errand brain-dump,
        // but it must not turn arbitrary prose into tasks. Keep this list
        // deliberately small until broader language understanding has an
        // explicit product design and validation path.
        let simpleNouns = ["laundry", "dishes", "groceries", "errands", "shopping", "cleaning", "bills"]
        return words.count <= 3 && simpleNouns.contains(first.trimmingCharacters(in: .punctuationCharacters))
    }

    private func containsUnsupportedTemporalIntent(_ request: String) -> Bool {
        let normalized = " \(request.lowercased()) "
        let temporalMarkers = [" tomorrow ", " today ", " tonight ", " next week ", " every ", " at ", " on ", " in "]
        return temporalMarkers.contains(where: normalized.contains)
    }

    /// Explicit capture must not silently drop timing, but ordinary phrasal
    /// verbs such as “turn on” and “check in” are still literal task titles.
    private func containsCaptureTiming(_ title: String) -> Bool {
        let pattern = "\\b(today|tomorrow|tonight|later|soon|every|next week|next month|next year)\\b|\\b(in|after|at|on)\\s+(?:[0-9]|a minute|an hour|half an hour|noon|midnight|monday|tuesday|wednesday|thursday|friday|saturday|sunday)"
        return title.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func deduplicatedDrafts(_ drafts: [TaskDraft]) -> [TaskDraft] {
        var seen = Set<String>()
        return drafts.filter { draft in
            let key = draft.title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return seen.insert(key).inserted
        }
    }

    private func durationMinutes(in request: String) -> Int? {
        if request.contains("half an hour") || request.contains("half hour") { return 30 }
        let pieces = request.split(whereSeparator: { !$0.isNumber })
        guard let value = pieces.first, let minutes = Int(value), minutes > 0,
              request.contains("minute") || request.hasSuffix(" min") else { return nil }
        return minutes
    }

    private func explicitAvailableMinutes(in clause: String) -> Int? {
        let value = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "i have half an hour" || value == "i have half hour" || value == "i have about half an hour" { return 30 }
        guard let match = match("^i have ([0-9]+) minutes?$", in: value),
              let minutes = Int(match[1]), minutes > 0 else { return nil }
        return minutes
    }

    private func resolve(reference: String, in tasks: [LifeTask]) -> TaskMatch {
        let literalReference = literalNormalize(reference)
        guard !literalReference.isEmpty else { return .missing }
        // Weak pronouns are only safe through the explicit focused-task path.
        guard !["it", "that", "that task", "the one", "one"].contains(literalReference) else { return .missing }
        let exact = tasks.filter { literalNormalize($0.title) == literalReference }
        if exact.count == 1, let task = exact.first { return .matched(task) }
        if exact.count > 1 { return .ambiguous(exact) }

        let friendlyReference = sentenceReference(reference)
        let friendlyExact = tasks.filter { literalNormalize($0.title) == literalNormalize(friendlyReference) }
        if friendlyExact.count == 1 { return .matched(friendlyExact[0]) }
        if friendlyExact.count > 1 { return .ambiguous(friendlyExact) }

        let normalizedReference = normalizedVariant(reference)
        guard !normalizedReference.isEmpty else { return .missing }
        let variantExact = tasks.filter { normalizedVariant($0.title) == normalizedReference }
        let literalWords = literalReference.split(separator: " ").map(String.init)
        let literalPartial = tasks.filter {
            containsContiguousWords(literalWords, in: literalNormalize($0.title).split(separator: " ").map(String.init))
        }
        if !variantExact.isEmpty {
            let candidateIDs = Set((literalPartial + variantExact).map(\.id))
            let candidates = tasks.filter { candidateIDs.contains($0.id) }
            if candidates.count == 1 { return .matched(candidates[0]) }
            return .ambiguous(candidates)
        }
        let referenceWords = normalizedReference.split(separator: " ").map(String.init)
        let partial = tasks.filter { task in
            let titleWords = normalizedVariant(task.title).split(separator: " ").map(String.init)
            return containsContiguousWords(referenceWords, in: titleWords)
        }
        if partial.count == 1, let task = partial.first { return .matched(task) }
        return partial.isEmpty ? .missing : .ambiguous(partial)
    }

    private func containsContiguousWords(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        return haystack.indices.contains { index in
            guard index + needle.count <= haystack.count else { return false }
            return Array(haystack[index..<(index + needle.count)]) == needle
        }
    }

    private func text(after prefix: String, in text: String) -> String? {
        guard text.lowercased().hasPrefix(prefix) else { return nil }
        return String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func removeShoppingListSuffix(from text: String) -> String {
        let suffix = " to my shopping list"
        let cleanedText = cleanTaskText(text)
        guard cleanedText.lowercased().hasSuffix(suffix) else { return cleanedText }
        return String(cleanedText.dropLast(suffix.count))
    }

    private func cleanTaskReference(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Friendly fallback and missing-reference prose only; never the input to
    /// literal identity matching.
    private func sentenceReference(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " .!?\t\n"))
    }

    /// Remove sentence punctuation after a command suffix without removing
    /// punctuation from the beginning of the task title inside that command.
    private func commandClause(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = result.last, ".!?".contains(last) { result.removeLast() }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cleanTaskText(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.lowercased().hasPrefix("and ") { result.removeFirst(4) }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " .!?\t\n"))
    }

    private func literalNormalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
    }

    private func normalizedVariant(_ text: String) -> String {
        let words = cleanTaskReference(text)
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: .punctuationCharacters)
            .joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !["the", "a", "an"].contains($0) }
            .map { word in
                [
                    "cleaned": "clean", "washing": "wash", "washed": "wash",
                    "took": "take", "taken": "take", "folded": "fold",
                    "reviewed": "review", "checked": "check", "called": "call"
                ][word] ?? word
            }
        return words.joined(separator: " ")
    }
}

private enum TaskMatch {
    case matched(LifeTask)
    case missing
    case ambiguous([LifeTask])

    var candidates: [LifeTask] {
        switch self {
        case let .matched(task): [task]
        case .missing: []
        case let .ambiguous(tasks): tasks
        }
    }
}
