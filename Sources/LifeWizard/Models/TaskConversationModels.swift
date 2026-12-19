import Foundation

/// A durable, task-scoped transcript. The authoritative task remains in
/// SwiftData; this store only retains discussion associated with its UUID.
struct TaskConversationThread: Codable, Equatable, Identifiable, Sendable {
    static let currentFormatVersion = 1

    let taskID: UUID
    var taskTitleAtLastUpdate: String
    let createdAt: Date
    var updatedAt: Date
    var progressSummary: String?
    var messages: [TaskConversationMessage]

    var id: UUID { taskID }
}

struct TaskConversationMessage: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }

    let id: UUID
    enum Origin: String, Codable, Sendable { case ledger, localModel, retained }
    var origin: Origin? = nil
    /// Set only when a prepared local-model reply is later persisted by Retry.
    var originallyGeneratedAt: Date?
    let role: Role
    let content: String
    let createdAt: Date

    var isRoutineSaveAcknowledgment: Bool {
        role == .assistant && content == AbstainingTaskGuidanceProvider.acknowledgment
    }

    init(id: UUID = UUID(), role: Role, content: String, createdAt: Date = Date()) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
    }
}

enum TaskConversationStoreError: Error, LocalizedError, Equatable {
    case invalidStoredData
    case emptyMessage
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .invalidStoredData: "A saved task conversation could not be read."
        case .emptyMessage: "Enter a message before sending it."
        case let .storage(message): "Task conversation storage error: \(message)"
        }
    }
}

/// Guidance is deliberately separate from task mutation and task interpretation.
/// A provider can assist a thread later, but it never receives repository access.
protocol TaskGuidanceProviding: Sendable {
    func response(to message: String, thread: TaskConversationThread) -> String
}

struct AbstainingTaskGuidanceProvider: TaskGuidanceProviding {
    static let acknowledgment = "I saved that in this task conversation. LifeWizard does not provide specialized guidance for this task yet."

    func response(to message: String, thread: TaskConversationThread) -> String {
        Self.acknowledgment
    }
}
extension LifeTask {
    var threadLedgerSummary: String {
        var fields = ["\(title) — \(status.displayName), \(priority.displayName) priority, \(organization.displayName)."]
        fields.append("Details: " + (taskDescription ?? "None"))
        fields.append("Notes: " + (notes ?? "None"))
        fields.append("Deadline: " + (dueDate?.formatted(date: .abbreviated, time: .shortened) ?? "None"))
        if status == .completed { fields.append(threadCompletionTime) }
        if let scheduledStart { fields.append("Scheduled start: \(scheduledStart.formatted())") }
        if let estimatedDurationMinutes { fields.append("Estimated duration: \(estimatedDurationMinutes) minutes") }
        return fields.joined(separator: "\n")
    }

    var threadCompletionTime: String {
        guard let completedAt else { return "This task has no recorded completion time." }
        return "Recorded completion time: " + completedAt.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Resolve the subject separately from the requested fact. A named reference
/// can resolve to this session's task only. Other titles are scope evidence.
enum TaskThreadInquiry: Equatable {
    case current, namedCurrent, other, global, unresolved, discussion

    enum Field: Equatable {
        case summary, title, status, priority, details, notes, organization
        case deadline, overdue, dependencies, completionTime, scheduledStart, duration
    }

    private static let field = #"(?:name|title|status|completion status|completion time|completion date|priority|details|description|notes?|organization|deadline|due date|scheduled start|estimated duration|eta|dependencies|prerequisites)"#
    private static let state = #"(?:completed?|done|finished|open|pending|waiting|cancelled|scheduled|blocked|overdue)"#

    private static let fieldVocabulary = try! NSRegularExpression(pattern:
        #"\b(?:"# + field + #"|due(?! to\b)|deadlines|dependenc(?:y|ies)|prerequisites?|blockers?|overdue|blocked|urgent|urgency|filed|organized|completion (?:history|timestamps?)|finish (?:date|time))\b"#)
    private static let fieldSeparator = "(?:,? and |, )"
    private static let bareCompoundHeading = try! NSRegularExpression(pattern:
        #"^[^,;.!?]+? "# + field + "(?:" + fieldSeparator + field + ")+$")
    private static let clauseBoundary = try! NSRegularExpression(pattern:
        #"[,;.!?]|\s+(?:and|or|but|then|if|because|while)\s+"#)
    private static let possessiveField = try! NSRegularExpression(pattern: #"'s "# + field + #"\b"#)
    private static let dueQualifier = #"(?:today|tonight|tomorrow|(?:this|next|on|at|by) [^,;.!?]+)"#
    private static let timeQuestion = #"(?:when|(?:at |on )?(?:what|which) (?:time|date|day|month|year))"#
    private static let completionEvent = #"(?:finish(?:ed|ing)?|complet(?:e|ed|ing|ion)|done|(?:wrap|wrapped) up|(?:check|checked|sign|signed) off)"#
    private static let completionVocabulary = try! NSRegularExpression(pattern: #"\b"# + completionEvent + #"\b"#)
    private static let temporalVocabulary = try! NSRegularExpression(pattern:
        #"\b(?:"# + timeQuestion + #"|how long ago|how long (?:has|had) it been since|yesterday|last (?:time|night|week|month|year)|timestamp)\b"#)
    private static let retrospectiveQuestion = try! NSRegularExpression(pattern:
        #"^(?:"# + timeQuestion + #" (?:did|was|were|had|has|have)|how long ago|how long (?:has|had) it been since)\b"#)
    private static let personalHistory = try! NSRegularExpression(pattern:
        #"\b(?:(?:did|have|had) (?:i|we)|(?:when|since) (?:i|we))\b"#)
    private static let completionPredicate = try! NSRegularExpression(pattern:
        #"^(?:(?:has|had) .+? been|(?:is|was) .+?) (?:completed|finished|done)\b"#)
    private static let stateVocabulary = try! NSRegularExpression(pattern: #"\b"# + state + #"\b"#)
    private static let questionStart = try! NSRegularExpression(pattern:
        #"^(?:why|what|which|whose|when|where|who|how|is|are|was|were|has|have|had|do|does|did|can|could|would|should|will|any|show|list|tell me|give me|remind me|explain (?:why|whether|when|what|how))\b"#)

    // Capture subjects and field lists separately. Whole matches may answer
    // a question. A factual clause with unparsed text can establish scope,
    // but it cannot authorize a partial answer.
    private static let subjectRules: [NSRegularExpression] = {
        let fields = "(?<fields>" + field + "(?:" + fieldSeparator + field + ")*)"
        let forms = [
            #"^(?:(?:what is|what are|what's|show(?: me)?|tell me|give me) )?(?:(?:the|my|its|any) )?"# + fields + #"(?: (?:of|for|on|about) (?<subject>.+))?$"#,
            #"^(?:(?:what is|what are|what's|show(?: me)?) )?(?<subject>.+?)'s "# + fields + "$",
            #"^what "# + field + #" (?:is|are) (?:recorded (?:on|for) |saved (?:on|for) )?(?<subject>.+)$"#,
            #"^(?:is|was|has) (?<subject>.+?) (?:been |still |already )?(?<predicate>"# + state + #")(?: yet| now)?(?<completionQuestion>,? and if so[,]? when)?$"#,
            #"^(?:is|was|will) (?<subject>.+?) (?:be )?due(?: (?<qualifier>"# + dueQualifier + "))?$",
            #"^(?<subject>.+?) due (?<qualifier>"# + dueQualifier + ")$",
            #"^(?<completionTime>"# + timeQuestion + #") (?:did|have|had) (?:i|we|you|they) (?:already )?"# + completionEvent + #" (?<subject>.+)$"#,
            #"^(?<completionTime>"# + timeQuestion + #") (?:was|were|has|had|is) (?<subject>.+?) (?:already )?(?:been )?(?:marked (?:as )?)?"# + completionEvent + "$",
            #"^(?<completionTime>"# + timeQuestion + #") did (?:i|we|you|they) mark (?<subject>.+?) (?:as )?(?:done|complete|completed)$"#,
            #"^(?:i|we|you|they) "# + completionEvent + #" (?<subject>.+?) (?<completionTime>"# + timeQuestion + ")$",
            #"^(?:what|which) (?:is )?(?:blocking|holding up) (?<subject>.+)$"#,
            #"^(?:where|how) is (?<subject>.+?) (?:organized|filed)$"#,
            #"^(?:what is|what's) (?<subject>.+?) called$"#,
            #"^when is (?<subject>.+?) (?:due|scheduled)(?: for)?$"#,
            #"^(?:what|which) (?:organization|list) (?:does|is) (?<subject>.+?) (?:belong to|in)$"#,
            #"^(?:did i|have i) (?:already )?(?:complete|finish|completed|finished) (?<subject>.+?)(?: yet)?$"#,
            #"^(?:does|did|has) (?<subject>.+?) (?:have|got) (?:any |a |an |the )?"# + field
                + #"(?<predicate>(?: (?:or|and) (?:any |a |an |the )?"# + field + ")+)?$",
            #"^(?:do i have|are there) (?:any )?"# + field + #" (?:on|for|about) (?<subject>.+)$"#,
            #"^how urgent is (?<subject>.+?)(?: now)?$"#,
            #"^when (?:do i need to|do i have to|must i|should i) (?:finish|complete) (?<subject>.+)$"#,
            #"^how (?:high|low) is (?<subject>its) priority$"#,
            #"^how (?:high|low) is (?<subject>.+?)'s priority$"#
        ]
        return forms.map { try! NSRegularExpression(pattern: $0) }
    }()

    static func normalize(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func questionText(_ request: String) -> String {
        normalize(request).trimmingCharacters(in: CharacterSet(charactersIn: "?! ."))
            .replacingOccurrences(of: #"^(?:(?:can|could|would) you )?(?:please )?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(when|where|how|who)'s "#, with: "$1 is ", options: .regularExpression)
    }

    static func isInquiry(_ request: String) -> Bool {
        isInquiry(request, text: questionText(request))
    }

    private static func isInquiry(_ request: String, text: String) -> Bool {
        request.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
            || questionStart.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private struct SubjectMatch {
        let subject: String?
        let fields: [Field]
    }

    private static func matchSubject(in text: String) -> SubjectMatch? {
        let range = NSRange(text.startIndex..., in: text)
        for rule in subjectRules {
            guard let match = rule.firstMatch(in: text, range: range) else { continue }
            let subject = Range(match.range(withName: "subject"), in: text)
            let predicate = Range(match.range(withName: "predicate"), in: text)
            let remainder = subject.map { text[..<$0.lowerBound] + text[$0.upperBound...] }
                .map { $0.split(separator: " ").joined(separator: " ") } ?? text

            var fields: [Field] = [.summary]
            if let qualifier = Range(match.range(withName: "qualifier"), in: text),
               clauseBoundary.firstMatch(in: text, range: NSRange(qualifier, in: text)) != nil {
                fields = []
            } else if let fieldList = Range(match.range(withName: "fields"), in: text) {
                fields = resolveFields(String(text[fieldList]))
            } else if let predicate, text[predicate] == "overdue" {
                fields = [.overdue]
            } else if let predicate, text[predicate] == "blocked" {
                fields = [.dependencies]
            } else if let predicate, text[predicate].hasPrefix(" and ") || text[predicate].hasPrefix(" or ") {
                fields = []
            } else if Range(match.range(withName: "completionQuestion"), in: text) != nil {
                fields = predicate.map { ["completed", "complete", "done", "finished"].contains(text[$0]) } == true
                    ? [.summary, .completionTime] : []
            } else if Range(match.range(withName: "completionTime"), in: text) != nil {
                fields = [.completionTime]
            } else if remainder.range(of: #"\b(?:blocking|holding up|dependencies|prerequisites)\b"#, options: .regularExpression) != nil {
                fields = [.dependencies]
            } else if remainder.range(of: #"^(?:(?:is|was|will) )?(?:be )?due\b"#, options: .regularExpression) != nil {
                fields = [.deadline]
            }
            return SubjectMatch(subject: subject.map { String(text[$0]) }, fields: fields)
        }
        return nil
    }

    private static func resolveFields(_ list: String) -> [Field] {
        let entries = list.replacingOccurrences(of: ", and ", with: " and ")
            .replacingOccurrences(of: ", ", with: " and ").components(separatedBy: " and ")
        var fields: [Field] = []
        for entry in entries {
            let field: Field
            switch entry {
            case "completion time", "completion date": field = .completionTime
            case "prerequisites", "dependencies": field = .dependencies
            case "eta": return []
            default: field = entries.count == 1 ? .summary : fieldInList(entry)
            }
            if !fields.contains(field) { fields.append(field) }
        }
        return fields
    }

    private static func fieldInList(_ name: String) -> Field {
        switch name {
        case "title", "name": return .title
        case "status", "completion status": return .status
        case "priority": return .priority
        case "details", "description": return .details
        case "notes", "note": return .notes
        case "organization": return .organization
        case "deadline", "due date": return .deadline
        case "scheduled start": return .scheduledStart
        case "estimated duration": return .duration
        default: return .summary
        }
    }

    static func parse(_ request: String, task: LifeTask,
                      mentionsLedgerTitle: (String) throws -> Bool) rethrows -> (scope: Self, fields: [Field]) {
        let text = questionText(request)
        let interpreter = OfflineTaskInterpreter()
        let route = ConversationRequestRoute.classify(text, tasks: [task], interpreter: interpreter).offline
        switch route {
        case .todayQuery where text != "status", .nextActionRequest: return (.global, [])
        case .taskSearch(.details), .taskSearch(.blockers): break
        case .taskSearch: return (.global, [])
        default: if interpreter.requestsLedgerSummary(text) { return (.global, []) }
        }

        func subjectScope(_ subject: String) -> Self {
            if ["it", "its", "this", "this one", "the task", "this task", "current task", "the current task"].contains(subject) {
                return .current
            }
            if ["that", "that one", "that task", "which task"].contains(subject) { return .unresolved }
            return subject == normalize(task.title) ? .namedCurrent : .other
        }
        if let match = matchSubject(in: text) {
            let scope = match.subject.map(subjectScope) ?? .current
            return (match.fields.isEmpty && scope != .other ? .unresolved : scope, match.fields)
        }

        // A compound request can contain a clear factual clause followed by
        // text we cannot resolve. Keep that evidence even without a question mark.
        for boundary in clauseBoundary.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(boundary.range, in: text),
                  let match = matchSubject(in: String(text[..<range.lowerBound])) else { continue }
            let scope = match.subject.map(subjectScope)
            return (scope == .other ? .other : .unresolved, [])
        }
        let range = NSRange(text.startIndex..., in: text)
        if case let .taskSearch(.details(subject)) = route {
            return (subjectScope(normalize(subject)), [.summary])
        }
        for prefix in ["show ", "show me ", "tell me about ", "what do i have recorded for "] where text.hasPrefix(prefix) {
            let scope = subjectScope(String(text.dropFirst(prefix.count)))
            if scope != .other { return (scope, [.summary]) }
        }
        switch route {
        case .focusedTaskQuestion, .recommendationFollowUp(.details), .response(IntentValidator.unresolvedQuery):
            return (.unresolved, [])
        default: break
        }
        return (try hasUnresolvedLedgerIntent(request, text: text, mentionsLedgerTitle: mentionsLedgerTitle)
                ? .unresolved : .discussion, [])
    }

    private static func hasUnresolvedLedgerIntent(_ request: String, text: String,
                                                  mentionsLedgerTitle: (String) throws -> Bool) rethrows -> Bool {
        // Field vocabulary can signal a ledger question without supplying a
        // usable subject or grammar. Such a question needs clarification.
        // Permit general definitions and advice when they lack record cues.
        let range = NSRange(text.startIndex..., in: text)
        let question = isInquiry(request, text: text)
        let mentionsRecord = text.range(of: #"\b(?:tasks?|it|its|my|our|their|recorded|saved|logged|tracked|ledger|this one|that one)\b"#,
                                        options: .regularExpression) != nil
        let refersToTask = text.range(of: #"\b(?:this task|the current task|my tasks|other task)\b"#,
                                      options: .regularExpression) != nil
        let asksForAdvice = text.range(of: #"^(?:what (?:should|could|would)|how (?:can|could|should|would|do) i|what .+? (?:would|might|should) i)\b"#,
                                       options: .regularExpression) != nil
        let asksForDefinition = text.range(of: #"^(?:explain (?:what|how) |what is (?:a|an) |what does .+ mean$)"#,
                                          options: .regularExpression) != nil
        let mentionsField = fieldVocabulary.firstMatch(in: text, range: range) != nil
            || (mentionsRecord && stateVocabulary.firstMatch(in: text, range: range) != nil)
        let hasFactualForm = possessiveField.firstMatch(in: text, range: range) != nil
            || completionPredicate.firstMatch(in: text, range: range) != nil
            || (questionStart.firstMatch(in: text, range: range) == nil && bareCompoundHeading.firstMatch(in: text, range: range) != nil)
        let asksForDiscussion = asksForAdvice || asksForDefinition
        if hasFactualForm && !asksForDiscussion { return true }
        if (refersToTask || mentionsField || (mentionsRecord && text.hasPrefix("remind me "))),
           question || (mentionsRecord && text.hasPrefix("explain ")) {
            if !asksForDiscussion || (mentionsField && mentionsRecord) { return true }
        }

        // These cues survive unsupported grammar. They can block inference or
        // implicit notes, but cannot identify a field or expand thread scope.
        let temporal = temporalVocabulary.firstMatch(in: text, range: range) != nil
        let completion = completionVocabulary.firstMatch(in: text, range: range) != nil
        let retrospective = retrospectiveQuestion.firstMatch(in: text, range: range) != nil
        let personal = personalHistory.firstMatch(in: text, range: range) != nil
        if temporal && (mentionsRecord || personal) && (question || completion) { return true }
        if asksForDiscussion && !(completion && temporal) { return false }
        guard retrospective || mentionsField || (completion && (temporal || question)) else { return false }
        return try mentionsLedgerTitle(text)
    }
}

/// Shared by fresh Send and by an explicit retry of a prepared response.
/// Other rows can establish scope, disambiguate a name or compute dependency
/// state. No sibling content is returned.
enum TaskThreadResponse {
    case discussion, note, guidance(String), ledger(String)

    @MainActor
    static func resolve(_ request: String, task: LifeTask, service: TaskService) throws -> Self {
        let text = TaskThreadInquiry.normalize(request)
        if text.hasPrefix("note:") || text.hasPrefix("save a note:") { return .note }
        let inquiry = try TaskThreadInquiry.parse(request, task: task) { text in
            try service.allTasks().contains { record in
                let title = NSRegularExpression.escapedPattern(for: TaskThreadInquiry.normalize(record.title))
                // Match a literal title at word boundaries. A partial match
                // is never enough evidence to read facts from that record.
                return !title.isEmpty && text.range(of: #"(?<![\p{L}\p{N}_])"# + title + #"(?![\p{L}\p{N}_])"#,
                                                     options: .regularExpression) != nil
            }
        }
        switch inquiry.scope {
        case .discussion: return .discussion
        case .global, .other:
            return .guidance("Ask in the main conversation for the task ledger. Your message is still here.")
        case .unresolved:
            return .guidance("Which fact about this task do you need? Your message is still here.")
        case .namedCurrent:
            let title = TaskThreadInquiry.normalize(task.title)
            let matches = try service.allTasks().filter { TaskThreadInquiry.normalize($0.title) == title }
            guard matches.count == 1, matches.first?.id == task.id else {
                return .guidance("That title does not identify a single task. Ask about ‘this task’ to use the open conversation.")
            }
        case .current: break
        }
        let answers = try inquiry.fields.map { field in
            switch field {
            case .summary: return task.threadLedgerSummary
            case .title: return "Title: " + task.title
            case .status: return "Status: " + task.status.displayName
            case .priority: return task.priority.displayName + " priority"
            case .details: return "Details: " + (task.taskDescription ?? "None")
            case .notes: return "Notes: " + (task.notes ?? "None")
            case .organization: return "Organization: " + task.organization.displayName
            case .scheduledStart:
                guard let start = task.scheduledStart else { return "This task has no recorded scheduled start." }
                return "Scheduled start: " + start.formatted(date: .abbreviated, time: .shortened)
            case .duration:
                guard let minutes = task.estimatedDurationMinutes else { return "This task has no recorded estimated duration." }
                return "Estimated duration: \(minutes) minutes"
            case .dependencies:
                let graph = TaskGraph(tasks: try service.allTasks())
                guard !graph.hasDuplicateIDs else { throw TaskGraphError.duplicateTaskID }
                return graph.hasUnresolvedDependencies(task)
                    ? "This task has an unresolved prerequisite." : "This task has no unresolved prerequisites."
            case .deadline:
                guard let due = task.dueDate else { return "This task has no recorded deadline." }
                return "Recorded deadline: " + due.formatted(date: .abbreviated, time: .shortened)
            case .overdue:
                guard let due = task.dueDate else { return "This task has no recorded deadline." }
                return task.isOpen && due <= Date() ? "This task is overdue." : "This task is not overdue."
            case .completionTime: return task.threadCompletionTime
            }
        }
        return .ledger(answers.joined(separator: "\n"))
    }
}
