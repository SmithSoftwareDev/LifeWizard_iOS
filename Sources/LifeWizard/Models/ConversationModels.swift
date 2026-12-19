import Foundation

enum ConversationRole: String, Codable, Sendable {
    case user
    case assistant
}

/// Navigation only, never task identity metadata or mutation authority.
/// Present records fail closed; missing/null CapacityContext keys remain legacy-compatible.
struct InboxTriageSession: Codable, Equatable, Sendable {
    static let maximumVisitedCount = 256
    let version: Int
    let id: UUID
    let currentTaskID: UUID
    let visitedTaskIDs: [UUID]

    init(id: UUID = UUID(), currentTaskID: UUID, visitedTaskIDs: [UUID]) throws {
        guard (1...Self.maximumVisitedCount).contains(visitedTaskIDs.count),
              Set(visitedTaskIDs).count == visitedTaskIDs.count,
              visitedTaskIDs.contains(currentTaskID) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid guided Inbox navigation state."))
        }
        version = 1
        self.id = id
        self.currentTaskID = currentTaskID
        self.visitedTaskIDs = visitedTaskIDs
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, id, currentTaskID, visitedTaskIDs
    }

    private struct RecordKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: RecordKey.self)
        guard Set(record.allKeys.map(\.stringValue)) == Set(CodingKeys.allCases.map(\.rawValue)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unexpected or missing guided Inbox fields."))
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .version) == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unsupported guided Inbox version.")
        }
        try self.init(id: values.decode(UUID.self, forKey: .id),
                      currentTaskID: values.decode(UUID.self, forKey: .currentTaskID),
                      visitedTaskIDs: values.decode([UUID].self, forKey: .visitedTaskIDs))
    }
}

struct CapacityContext: Codable, Equatable, Sendable {
    var physicalEnergy: CapacityLevel?
    var mentalCapacity: CapacityLevel?
    var leavingHomePermitted: Bool?
    var interactionPermitted: Bool?
    var availableMinutes: Int?
    var interruptionLikely: Bool?
    var isPaused: Bool
    /// A task becomes focused only after an explicit start or selection. A
    /// recommendation alone never changes it.
    var focusedTaskID: UUID?
    /// A bounded, typed request for more information. This lives in the
    /// existing session blob so it survives relaunch without changing the
    /// SwiftData schema. It never represents approval to mutate a task.
    var activeClarification: ConversationClarification?
    var guidedInboxSession: InboxTriageSession?

    init(
        physicalEnergy: CapacityLevel? = nil,
        mentalCapacity: CapacityLevel? = nil,
        leavingHomePermitted: Bool? = nil,
        interactionPermitted: Bool? = nil,
        availableMinutes: Int? = nil,
        interruptionLikely: Bool? = nil,
        isPaused: Bool = false,
        focusedTaskID: UUID? = nil,
        activeClarification: ConversationClarification? = nil,
        guidedInboxSession: InboxTriageSession? = nil
    ) {
        self.physicalEnergy = physicalEnergy
        self.mentalCapacity = mentalCapacity
        self.leavingHomePermitted = leavingHomePermitted
        self.interactionPermitted = interactionPermitted
        self.availableMinutes = availableMinutes
        self.interruptionLikely = interruptionLikely
        self.isPaused = isPaused
        self.focusedTaskID = focusedTaskID
        self.activeClarification = activeClarification
        self.guidedInboxSession = guidedInboxSession
    }

    private enum CodingKeys: String, CodingKey {
        case physicalEnergy, mentalCapacity, leavingHomePermitted, interactionPermitted
        case availableMinutes, interruptionLikely, isPaused, focusedTaskID, activeClarification
        case guidedInboxSession
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        physicalEnergy = try values.decodeIfPresent(CapacityLevel.self, forKey: .physicalEnergy)
        mentalCapacity = try values.decodeIfPresent(CapacityLevel.self, forKey: .mentalCapacity)
        leavingHomePermitted = try values.decodeIfPresent(Bool.self, forKey: .leavingHomePermitted)
        interactionPermitted = try values.decodeIfPresent(Bool.self, forKey: .interactionPermitted)
        availableMinutes = try values.decodeIfPresent(Int.self, forKey: .availableMinutes)
        interruptionLikely = try values.decodeIfPresent(Bool.self, forKey: .interruptionLikely)
        isPaused = try values.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        focusedTaskID = try values.decodeIfPresent(UUID.self, forKey: .focusedTaskID)
        activeClarification = try values.decodeIfPresent(ConversationClarification.self, forKey: .activeClarification)
        guidedInboxSession = try values.decodeIfPresent(InboxTriageSession.self, forKey: .guidedInboxSession)
    }
}

/// The small set of task operations that M8 can safely resume after a user
/// selects one of explicitly displayed candidates. The selected task is
/// re-read and version-checked before this becomes a reviewable proposal.
enum ClarificationIntent: Codable, Equatable, Sendable {
    case complete
    case reopen
    case setPriority(TaskPriority)
    case setStatus(TaskStatus)
    case setOrganization(TaskOrganization)

    func operation(for task: LifeTask) -> TaskOperation {
        switch self {
        case .complete:
            .complete(taskID: task.id, title: task.title, expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)
        case .reopen:
            .reopen(taskID: task.id, title: task.title, expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)
        case let .setPriority(priority):
            .updatePriority(taskID: task.id, title: task.title, priority: priority, expectedPriority: task.priority, expectedModifiedAt: task.modifiedAt)
        case let .setStatus(status):
            .setStatus(taskID: task.id, title: task.title, status: status, expectedStatus: task.status, expectedModifiedAt: task.modifiedAt)
        case let .setOrganization(organization):
            .setOrganization(
                taskID: task.id,
                title: task.title,
                organization: organization,
                expectedOrganization: task.organization,
                expectedModifiedAt: task.modifiedAt
            )
        }
    }

    var previewVerb: String {
        switch self {
        case .complete: "mark complete"
        case .reopen: "reopen"
        case let .setPriority(priority): "set to \(priority.displayName) priority"
        case let .setStatus(status): "set to \(status.displayName)"
        case let .setOrganization(organization): "move to \(organization.displayName)"
        }
    }
}

struct ClarificationCandidate: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
    let modifiedAt: Date
    /// Optional, non-sensitive context makes duplicate titles distinguishable.
    /// It remains optional so older session blobs continue to decode.
    let detail: String?
    let recordDigest: String?

    init(task: LifeTask) {
        id = task.id
        title = task.title
        modifiedAt = task.modifiedAt
        recordDigest = try? DeletionApprovalSnapshot(task: task).digest
        if let dueDate = task.dueDate {
            detail = "Due \(dueDate.formatted(date: .abbreviated, time: .shortened))"
        } else {
            detail = task.status.displayName
        }
    }

    func matches(_ task: LifeTask) throws -> Bool {
        guard id == task.id, modifiedAt == task.modifiedAt, let recordDigest else { return false }
        return try recordDigest == DeletionApprovalSnapshot(task: task).digest
    }

    var presentationText: String {
        guard let detail, !detail.isEmpty else { return title }
        return "\(title) — \(detail)"
    }
}

/// A persisted, single-turn disambiguation. Candidate position is part of the
/// record so "second one" can never be resolved against a different list.
struct ConversationClarification: Codable, Equatable, Identifiable, Sendable {
    static let maximumCandidateCount = 10
    static let lifetime: TimeInterval = 24 * 60 * 60
    let id: UUID
    let sourceText: String
    let intent: ClarificationIntent
    let candidates: [ClarificationCandidate]
    let createdAt: Date

    init(
        id: UUID = UUID(),
        sourceText: String,
        intent: ClarificationIntent,
        candidates: [ClarificationCandidate],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sourceText = sourceText
        self.intent = intent
        self.candidates = candidates
        self.createdAt = createdAt
    }

    var prompt: String {
        let list = candidates.enumerated().map { "\($0.offset + 1). \($0.element.presentationText)" }.joined(separator: "\n")
        return "I found multiple matching tasks to \(intent.previewVerb):\n\(list)\nWhich one?"
    }

    var expiresAt: Date { createdAt.addingTimeInterval(Self.lifetime) }

    func isExpired(at date: Date) -> Bool { date >= expiresAt }

    enum Selection: Equatable {
        case candidate(ClarificationCandidate)
        case ambiguousTitle
        case invalid
    }

    /// Captures the clarification a user actually saw when beginning a typed
    /// reply. It is intentionally not persisted: candidate IDs and versions
    /// in the session remain the authority at submission time.
    var typedResponseExpectation: TypedClarificationExpectation {
        TypedClarificationExpectation(clarificationID: id, sourceText: sourceText, intent: intent, candidates: candidates)
    }

    func selection(for response: String) -> Selection {
        switch Self.numericSelection(from: response) {
        case let .valid(position):
            return candidate(at: position)
        case .invalidAttempt:
            return .invalid
        case .notNumeric:
            break
        }
        let normalized = Self.normalize(response)
        if let position = Self.ordinals[normalized] { return candidate(at: position) }
        let matches = candidates.filter { Self.normalize($0.title) == normalized }
        if matches.count == 1, let match = matches.first { return .candidate(match) }
        return matches.isEmpty ? .invalid : .ambiguousTitle
    }

    private func candidate(at position: Int) -> Selection {
        guard position > 0, candidates.indices.contains(position - 1) else { return .invalid }
        return .candidate(candidates[position - 1])
    }

    /// True when this input is a choice attempt for this exact displayed list,
    /// including rejected numeric forms. It keeps stale choice text out of the
    /// ordinary-command fallback.
    func isSelectionAttempt(_ response: String) -> Bool {
        if Self.isPositionalReply(response) { return true }
        let normalized = Self.normalize(response)
        return candidates.contains { Self.normalize($0.title) == normalized }
    }

    static func isPositionalReply(_ response: String) -> Bool {
        switch numericSelection(from: response) {
        case .valid, .invalidAttempt: true
        case .notNumeric: ordinals[normalize(response)] != nil
        }
    }

    private static let ordinals: [String: Int] = [
        "first": 1, "first one": 1, "one": 1,
        "second": 2, "second one": 2, "two": 2,
        "third": 3, "third one": 3, "three": 3,
        "fourth": 4, "fourth one": 4, "four": 4,
        "fifth": 5, "fifth one": 5, "five": 5,
        "sixth": 6, "six": 6, "seventh": 7, "seven": 7,
        "eighth": 8, "eight": 8, "ninth": 9, "nine": 9,
        "tenth": 10, "ten": 10
    ]

    private enum NumericSelection {
        case valid(Int)
        case invalidAttempt
        case notNumeric
    }

    private static func numericSelection(from response: String) -> NumericSelection {
        let original = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return .notNumeric }
        var value = original
        while let last = value.last, ".!?".contains(last) { value.removeLast() }
        guard !value.isEmpty else { return .notNumeric }

        let raw: Substring
        if value.lowercased().hasPrefix("number ") {
            raw = value.dropFirst("number ".count)
        } else {
            raw = Substring(value)
        }
        guard !raw.isEmpty else { return value.lowercased().hasPrefix("number") ? .invalidAttempt : .notNumeric }
        if raw.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }) {
            guard let number = Int(raw), number > 0 else { return .invalidAttempt }
            return .valid(number)
        }

        // Treat Unicode digits and malformed number-like input as invalid
        // numeric attempts, not as candidate titles after punctuation cleanup.
        // Only the ASCII-digit fast path above may yield a valid position.
        let numericCharacters = CharacterSet.decimalDigits
            .union(.punctuationCharacters)
            .union(.symbols)
            .union(.whitespaces)
        let isNumericLike = raw.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
            && raw.unicodeScalars.allSatisfy { numericCharacters.contains($0) }
        return isNumericLike || value.lowercased().hasPrefix("number ") ? .invalidAttempt : .notNumeric
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }
}

/// UI-only identity binding for a typed clarification response. The service
/// compares this ID with the persisted session before treating text as a
/// candidate choice, so a response composed for list A cannot select list B.
struct TypedClarificationExpectation: Codable, Equatable, Sendable {
    let clarificationID: UUID
    private let candidates: [ClarificationCandidate]

    private let sourceText: String
    private let intent: ClarificationIntent

    init(clarificationID: UUID, sourceText: String, intent: ClarificationIntent, candidates: [ClarificationCandidate]) {
        self.clarificationID = clarificationID
        self.sourceText = sourceText
        self.intent = intent
        self.candidates = candidates
    }

    /// Typed text is bound to the exact displayed intent and candidate list,
    /// not merely its UUID. Candidate snapshots carry task versions.
    func matches(_ active: ConversationClarification?) -> Bool {
        guard let active else { return false }
        return active.id == clarificationID && active.sourceText == sourceText
            && active.intent == intent && active.candidates == candidates
    }

    func isSelectionAttempt(_ response: String) -> Bool {
        ConversationClarification(
            id: clarificationID,
            sourceText: "",
            intent: .complete,
            candidates: candidates,
            createdAt: .distantPast
        ).isSelectionAttempt(response)
    }
}

enum CapacityRestriction: CaseIterable, Hashable, Sendable {
    case physicalEnergy, mentalCapacity, leavingHome, interaction, availableMinutes, interruptions
}

struct CapacityContextUpdate: Equatable, Sendable {
    var physicalEnergy: CapacityLevel?
    var mentalCapacity: CapacityLevel?
    var leavingHomePermitted: Bool?
    var interactionPermitted: Bool?
    var availableMinutes: Int?
    var interruptionLikely: Bool?
    var clearedRestrictions: Set<CapacityRestriction> = []

    func applying(to context: CapacityContext) -> CapacityContext {
        var updated = context
        for restriction in clearedRestrictions {
            switch restriction {
            case .physicalEnergy: updated.physicalEnergy = nil
            case .mentalCapacity: updated.mentalCapacity = nil
            case .leavingHome: updated.leavingHomePermitted = nil
            case .interaction: updated.interactionPermitted = nil
            case .availableMinutes: updated.availableMinutes = nil
            case .interruptions: updated.interruptionLikely = nil
            }
        }
        if let physicalEnergy { updated.physicalEnergy = physicalEnergy }
        if let mentalCapacity { updated.mentalCapacity = mentalCapacity }
        if let leavingHomePermitted { updated.leavingHomePermitted = leavingHomePermitted }
        if let interactionPermitted { updated.interactionPermitted = interactionPermitted }
        if let availableMinutes { updated.availableMinutes = availableMinutes }
        if let interruptionLikely { updated.interruptionLikely = interruptionLikely }
        return updated
    }
}

enum ConversationProposalStatus: String, Codable, Sendable {
    case pending
    /// Persisted before task mutations so an interrupted approval cannot be
    /// replayed automatically after restart.
    case executing
    case approved
    case cancelled
    case rejected
    case partiallyCompleted

    var displayName: String {
        switch self {
        case .pending: "Awaiting approval"
        case .executing: "Approval interrupted — verify task changes"
        case .approved: "Approved"
        case .cancelled: "Cancelled"
        case .rejected: "Could not apply"
        case .partiallyCompleted: "Partially completed"
        }
    }
}

/// Only user intent participates in approval concurrency, never scheduling status.
struct ReminderIntentSnapshot: Codable, Equatable, Sendable {
    let id: UUID
    let taskID: UUID
    let updatedAt: Date
    let schedule: ReminderSchedule
    let isEnabled: Bool

    init(_ reminder: LocalReminder) {
        id = reminder.id
        taskID = reminder.taskID
        updatedAt = reminder.updatedAt
        schedule = reminder.schedule
        isEnabled = reminder.isEnabled
    }
}

enum ReminderIntentExpectation: Codable, Equatable, Sendable {
    case absent
    case present(ReminderIntentSnapshot)

    init(_ reminder: LocalReminder?) {
        if let reminder { self = .present(ReminderIntentSnapshot(reminder)) }
        else { self = .absent }
    }
}

struct DependencyPrecondition: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let modifiedAt: Date

    init(task: LifeTask) {
        id = task.id
        title = task.title
        modifiedAt = task.modifiedAt
    }
}

enum TaskOperation: Codable, Equatable, Sendable {
    case create(draft: TaskDraft)
    case createMany(drafts: [TaskDraft])
    case complete(taskID: UUID, title: String, expectedStatus: TaskStatus, expectedModifiedAt: Date)
    case reopen(taskID: UUID, title: String, expectedStatus: TaskStatus, expectedModifiedAt: Date)
    case updatePriority(taskID: UUID, title: String, priority: TaskPriority, expectedPriority: TaskPriority, expectedModifiedAt: Date)
    case setDeadline(taskID: UUID, title: String, deadline: Date?, expectedDeadline: Date?, expectedModifiedAt: Date)
    case setScheduledStart(taskID: UUID, title: String, scheduledStart: Date?, expectedScheduledStart: Date?, expectedModifiedAt: Date)
    case setStatus(taskID: UUID, title: String, status: TaskStatus, expectedStatus: TaskStatus, expectedModifiedAt: Date)
    case setOrganization(taskID: UUID, title: String, organization: TaskOrganization, expectedOrganization: TaskOrganization, expectedModifiedAt: Date)
    case rename(taskID: UUID, title: String, newTitle: String, expectedModifiedAt: Date)
    case endRecurrence(taskID: UUID, title: String, expectedModifiedAt: Date)
    case delete(taskID: UUID, title: String, expectedModifiedAt: Date)
    case createWithReminder(draft: TaskDraft, reminder: ReminderDraft)
    case setReminder(taskID: UUID, title: String, expectedModifiedAt: Date, reminder: ReminderDraft)
    // Keep setReminder's historical encoding intact. Legacy approvals have no
    // trustworthy precondition and are rejected; new proposals use this case.
    case setReminderGuarded(taskID: UUID, title: String, expectedModifiedAt: Date, expectedReminder: ReminderIntentExpectation, reminder: ReminderDraft)
    case createProject(title: String, subtasks: [String])
    case createSubtasks(parentID: UUID, parentTitle: String, expectedModifiedAt: Date, titles: [String])
    case moveToParent(taskID: UUID, title: String, parentID: UUID?, parentTitle: String?, expectedModifiedAt: Date)
    case setDependencies(taskID: UUID, title: String, dependencyIDs: [UUID], dependencyTitles: [String], expectedModifiedAt: Date)
    // Historical setDependencies remains decodable but lacks related-task guards.
    case setDependenciesGuarded(taskID: UUID, title: String, dependencyIDs: [UUID], expectedReferences: [DependencyPrecondition], expectedModifiedAt: Date)

    /// Primary record a draft seeks to change. Even review-only operations
    /// need this binding if an edit turns them into an immediate command.
    var mutationTarget: NamedCompletionTarget? {
        switch self {
        case let .complete(id, _, _, version), let .reopen(id, _, _, version),
             let .rename(id, _, _, version), let .updatePriority(id, _, _, _, version),
             let .setDeadline(id, _, _, _, version), let .setScheduledStart(id, _, _, _, version),
             let .setStatus(id, _, _, _, version), let .setOrganization(id, _, _, _, version),
             let .setReminder(id, _, version, _), let .setReminderGuarded(id, _, version, _, _),
             let .endRecurrence(id, _, version), let .delete(id, _, version),
             let .createSubtasks(id, _, version, _), let .moveToParent(id, _, _, _, version),
             let .setDependencies(id, _, _, _, version), let .setDependenciesGuarded(id, _, _, _, version):
            NamedCompletionTarget(id: id, modifiedAt: version)
        default: nil
        }
    }

    var preview: String {
        switch self {
        case let .create(draft):
            draft.creationPreview(projectTitle: nil)
        case let .createMany(drafts):
            "Create \(drafts.count) tasks: \(drafts.map(\.title).joined(separator: ", "))"
        case let .complete(_, title, _, _):
            "Mark \(title) complete"
        case let .reopen(_, title, _, _):
            "Reopen \(title)"
        case let .updatePriority(_, title, priority, _, _):
            "Set \(title) to \(priority.displayName) priority"
        case let .setDeadline(_, title, deadline, _, _):
            deadline.map { "Set \(title)'s deadline to \($0.proposalDateDescription)" } ?? "Remove the deadline from \(title)"
        case let .setScheduledStart(_, title, scheduledStart, _, _):
            scheduledStart.map { "Schedule \(title) to start at \($0.proposalDateDescription)" } ?? "Clear the scheduled start for \(title)"
        case let .setStatus(_, title, status, _, _):
            "Set \(title) to \(status.displayName)"
        case let .setOrganization(_, title, organization, _, _):
            "Move \(title) to \(organization.displayName)"
        case let .rename(_, title, newTitle, _):
            "Rename \(title) to \(newTitle)"
        case let .endRecurrence(_, title, _):
            "End future recurrence for \(title)"
        case let .delete(_, title, _):
            "Delete \(title)"
        case let .createWithReminder(draft, reminder):
            "Create \(draft.title) and schedule \(reminder.preview)"
        case let .setReminder(_, title, _, reminder):
            "Schedule \(reminder.preview) for \(title)"
        case let .setReminderGuarded(_, title, _, _, reminder):
            "Schedule \(reminder.preview) for \(title)"
        case let .createProject(title, subtasks):
            "Create project \(title) with \(subtasks.count) subtask\(subtasks.count == 1 ? "" : "s"): \(subtasks.joined(separator: ", "))"
        case let .createSubtasks(_, parentTitle, _, titles):
            "Add \(titles.count) subtask\(titles.count == 1 ? "" : "s") under \(parentTitle): \(titles.joined(separator: ", "))"
        case let .moveToParent(_, title, _, parentTitle, _):
            parentTitle.map { "Move \(title) under \($0)" } ?? "Remove \(title) from its project"
        case let .setDependencies(_, title, _, dependencyTitles, _):
            dependencyTitles.isEmpty ? "Update prerequisites for \(title)" : "Set prerequisites for \(title): \(dependencyTitles.joined(separator: ", "))"
        case let .setDependenciesGuarded(_, title, ids, references, _):
            ids.isEmpty ? "Remove all prerequisites from \(title)" : "Set prerequisites for \(title): \(ids.map { id in references.first { $0.id == id }?.title ?? "Unavailable prerequisite" }.joined(separator: ", "))"
        }
    }

    var requiresDeletionConfirmation: Bool {
        if case .delete = self { return true }
        return false
    }

    /// Existing operation encodings stay unchanged. Every terminal status,
    /// including directly persisted setStatus(.completed), uses the same guard.
    var terminalAction: (taskID: UUID, title: String, expectedStatus: TaskStatus, expectedModifiedAt: Date, resultingStatus: TaskStatus)? {
        switch self {
        case let .complete(id, title, expectedStatus, version):
            return (id, title, expectedStatus, version, .completed)
        case let .setStatus(id, title, status, expectedStatus, version) where !status.isOpen:
            return (id, title, expectedStatus, version, status)
        default:
            return nil
        }
    }
}

private extension Date {
    var proposalDateDescription: String {
        formatted(date: .abbreviated, time: .shortened)
    }
}

extension ReminderDraft {
    var preview: String {
        switch schedule {
        case let .relative(minutes): "a reminder in \(minutes) minutes"
        case let .oneTime(date, _): "a reminder at \(date.formatted(date: .abbreviated, time: .shortened))"
        case let .daily(time): "a daily reminder at \(time.hour):\(String(format: "%02d", time.minute))"
        case let .weekly(weekday, time): "a weekly reminder on weekday \(weekday) at \(time.hour):\(String(format: "%02d", time.minute))"
        case let .weekdays(weekdays, time): "a weekly reminder on \(weekdays.count) weekdays at \(time.hour):\(String(format: "%02d", time.minute))"
        }
    }
}

/// Additive proposal-blob metadata, not a SwiftData property or a clarification.
struct CreationParentPrecondition: Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let modifiedAt: Date

    init(task: LifeTask) {
        id = task.id
        title = task.title
        modifiedAt = task.modifiedAt
    }
}

/// A configuration precondition, never a forecast of an immutable successor
/// date. Stored only in the existing proposal blob, not in the SwiftData schema.
struct TerminalEffectSnapshot: Codable, Equatable, Sendable {
    let version: Int
    let taskID: UUID
    let title: String
    let status: TaskStatus
    let resultingStatus: TaskStatus
    let recurrence: TaskRecurrence?
    let scheduledStart: Date?
    let dueDate: Date?
    let recurrenceSeriesID: UUID?
    let recurrenceAnchorDate: Date?
    let recurrenceOccurrenceDate: Date?
    let isRecurrenceSeriesActive: Bool?
    let hasAdvancedRecurrence: Bool?
    let series: RecurrenceSeriesState?

    init(task: LifeTask, resultingStatus: TaskStatus, series: RecurrenceSeriesState?) {
        version = 1
        taskID = task.id
        title = task.title
        status = task.status
        self.resultingStatus = resultingStatus
        recurrence = task.recurrence
        scheduledStart = task.scheduledStart
        dueDate = task.dueDate
        recurrenceSeriesID = task.recurrenceSeriesID
        recurrenceAnchorDate = task.recurrenceAnchorDate
        recurrenceOccurrenceDate = task.recurrenceOccurrenceDate
        isRecurrenceSeriesActive = task.isRecurrenceSeriesActive
        hasAdvancedRecurrence = task.hasAdvancedRecurrence
        self.series = series
    }

    private enum CodingKeys: String, CodingKey {
        case version, taskID, title, status, resultingStatus, recurrence, scheduledStart, dueDate
        case recurrenceSeriesID, recurrenceAnchorDate, recurrenceOccurrenceDate
        case isRecurrenceSeriesActive, hasAdvancedRecurrence, series
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try values.decode(Int.self, forKey: .version)
        guard decodedVersion == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values, debugDescription: "Unsupported terminal precondition version")
        }
        version = decodedVersion
        taskID = try values.decode(UUID.self, forKey: .taskID)
        title = try values.decode(String.self, forKey: .title)
        status = try values.decode(TaskStatus.self, forKey: .status)
        let terminalStatus = try values.decode(TaskStatus.self, forKey: .resultingStatus)
        guard !terminalStatus.isOpen else {
            throw DecodingError.dataCorruptedError(forKey: .resultingStatus, in: values, debugDescription: "Expected a terminal status")
        }
        resultingStatus = terminalStatus
        // Nullable values are required keys. Missing fields must not silently
        // become authority for a non-recurring or unconsumed interpretation.
        recurrence = try values.decode(TaskRecurrence?.self, forKey: .recurrence)
        scheduledStart = try values.decode(Date?.self, forKey: .scheduledStart)
        dueDate = try values.decode(Date?.self, forKey: .dueDate)
        recurrenceSeriesID = try values.decode(UUID?.self, forKey: .recurrenceSeriesID)
        recurrenceAnchorDate = try values.decode(Date?.self, forKey: .recurrenceAnchorDate)
        recurrenceOccurrenceDate = try values.decode(Date?.self, forKey: .recurrenceOccurrenceDate)
        isRecurrenceSeriesActive = try values.decode(Bool?.self, forKey: .isRecurrenceSeriesActive)
        hasAdvancedRecurrence = try values.decode(Bool?.self, forKey: .hasAdvancedRecurrence)
        series = try values.decode(RecurrenceSeriesState?.self, forKey: .series)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(taskID, forKey: .taskID)
        try values.encode(title, forKey: .title)
        try values.encode(status, forKey: .status)
        try values.encode(resultingStatus, forKey: .resultingStatus)
        try values.encode(recurrence, forKey: .recurrence)
        try values.encode(scheduledStart, forKey: .scheduledStart)
        try values.encode(dueDate, forKey: .dueDate)
        try values.encode(recurrenceSeriesID, forKey: .recurrenceSeriesID)
        try values.encode(recurrenceAnchorDate, forKey: .recurrenceAnchorDate)
        try values.encode(recurrenceOccurrenceDate, forKey: .recurrenceOccurrenceDate)
        try values.encode(isRecurrenceSeriesActive, forKey: .isRecurrenceSeriesActive)
        try values.encode(hasAdvancedRecurrence, forKey: .hasAdvancedRecurrence)
        try values.encode(series, forKey: .series)
    }

    var mayAdvanceRecurrence: Bool {
        status.isOpen && recurrence != nil && hasAdvancedRecurrence == false &&
            isRecurrenceSeriesActive == true && series?.isActive == true
    }
}

/// Deletion is irreversible at this boundary. A timestamp alone cannot bind
/// approval to the displayed record. Store a digest, not another copy of notes.
/// A future encoding change may conservatively require resubmission; it must
/// never silently upgrade a historical approval to current task authority.
struct DeletionApprovalSnapshot: Codable, Equatable, Sendable {
    let version: Int
    let taskID: UUID
    let digest: String

    private struct FingerprintInput: Encodable {
        let draft: TaskDraft
        let createdAt: Date
        let modifiedAt: Date
        let completedAt: Date?
        let hasAdvancedRecurrence: Bool?
    }

    init(task: LifeTask) throws {
        version = 1
        taskID = task.id
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Draft contains all editable and series identity fields. Include the
        // non-draft provenance too; do not alter LifeTask's persistence schema.
        let input = FingerprintInput(draft: task.draft, createdAt: task.createdAt,
                                     modifiedAt: task.modifiedAt, completedAt: task.completedAt,
                                     hasAdvancedRecurrence: task.hasAdvancedRecurrence)
        digest = TaskConversationDigest.sha256(try encoder.encode(input))
    }
}

struct NamedCompletionTarget: Equatable, Codable, Sendable {
    let id: UUID
    let modifiedAt: Date
    var recordDigest: String? = nil

    static func bound(to task: LifeTask) throws -> Self {
        try Self(id: task.id, modifiedAt: task.modifiedAt,
                 recordDigest: DeletionApprovalSnapshot(task: task).digest)
    }
}

enum NamedCompletionAuthority: Equatable {
    case direct
    case draft(NamedCompletionTarget?)
    case newReminderDraft

    func requiresReview(for operation: TaskOperation, currentTarget: NamedCompletionTarget?) -> Bool {
        switch self {
        case .direct: return false
        case let .draft(bound?): return bound.recordDigest == nil || bound != currentTarget
        case .draft(nil), .newReminderDraft:
            if case .createWithReminder = operation { return self != .newReminderDraft }
            return operation.mutationTarget != nil
        }
    }
}

struct ConversationProposal: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceText: String
    let createdAt: Date
    var status: ConversationProposalStatus
    var operations: [TaskOperation]
    var creationParent: CreationParentPrecondition?
    var namedCompletionTarget: NamedCompletionTarget?
    var terminalEffect: TerminalEffectSnapshot?
    var deletionSnapshot: DeletionApprovalSnapshot?

    init(
        id: UUID = UUID(),
        sourceText: String,
        createdAt: Date = Date(),
        status: ConversationProposalStatus = .pending,
        operations: [TaskOperation],
        creationParent: CreationParentPrecondition? = nil,
        terminalEffect: TerminalEffectSnapshot? = nil,
        deletionSnapshot: DeletionApprovalSnapshot? = nil
    ) {
        self.id = id
        self.sourceText = sourceText
        self.createdAt = createdAt
        self.status = status
        self.operations = operations
        self.creationParent = creationParent
        self.terminalEffect = terminalEffect
        self.deletionSnapshot = deletionSnapshot
    }

    func preview(for operation: TaskOperation) -> String {
        if case .delete = operation, deletionSnapshot == nil {
            return operation.preview + "\nPlease resubmit this saved deletion request; its task snapshot was not captured."
        }
        if let _ = operation.terminalAction {
            guard let terminalEffect else {
                return operation.preview + "\nPlease resubmit this saved request before approval; its recurrence effects were not captured."
            }
            if terminalEffect.mayAdvanceRecurrence {
                return operation.preview + "\nThis change may create the next recurring occurrence using approval time. Its date is not fixed by this preview."
            }
        }
        guard case let .create(draft) = operation else { return operation.preview }
        let title = creationParent.flatMap { $0.id == draft.parentTaskID ? $0.title : nil }
        return draft.creationPreview(projectTitle: title)
    }

    var requiresDeletionConfirmation: Bool {
        operations.contains(where: \.requiresDeletionConfirmation)
    }
}

private extension TaskDraft {
    func creationPreview(projectTitle: String?) -> String {
        var lines = ["Create \(title)", "Organization: \(organization.displayName)", "Priority: \(priority.displayName)"]
        if status != .pending { lines.append("Status: \(status.displayName)") }
        if let estimatedDurationMinutes { lines.append("Duration: \(estimatedDurationMinutes) minutes") }
        if let dueDate { lines.append("Deadline: \(captureDateDescription(dueDate))") }
        if let scheduledStart { lines.append("Scheduled start: \(captureDateDescription(scheduledStart))") }
        if let parentTaskID { lines.append("Project: \(projectTitle ?? parentTaskID.uuidString)") }
        if let taskDescription { lines.append("Description: \(taskDescription)") }
        if let notes { lines.append("Notes: \(notes)") }
        if !dependencyIDs.isEmpty { lines.append("Prerequisites: \(dependencyIDs.map(\.uuidString).joined(separator: ", "))") }
        if let recurrence { lines.append("Recurrence: every \(recurrence.interval) \(recurrence.frequency.rawValue) interval(s)") }
        if let physicalEffort { lines.append("Physical effort: \(physicalEffort.displayName)") }
        if let mentalEffort { lines.append("Mental effort: \(mentalEffort.displayName)") }
        if let requiresLeavingHome { lines.append("Requires leaving home: \(requiresLeavingHome ? "Yes" : "No")") }
        if let requiresInteraction { lines.append("Requires interaction: \(requiresInteraction ? "Yes" : "No")") }
        if let isInterruptible { lines.append("Interruptible: \(isInterruptible ? "Yes" : "No")") }
        lines.append("Reminder: None")
        return lines.joined(separator: "\n")
    }

    func captureDateDescription(_ date: Date) -> String {
        let absolute = ISO8601DateFormatter().string(from: date)
        return "\(date.formatted(date: .abbreviated, time: .shortened)) [\(TimeZone.current.identifier); \(absolute)]"
    }
}

struct ConversationMessage: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let role: ConversationRole
    var content: String
    let createdAt: Date
    var proposal: ConversationProposal?

    // Optional provenance: legacy messages decode and display as literal text.
    var localModelReply: Bool? = nil
    var rendersMarkdown: Bool { role == .assistant && localModelReply == true }

    init(
        id: UUID = UUID(),
        role: ConversationRole,
        content: String,
        createdAt: Date = Date(),
        proposal: ConversationProposal? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
        self.proposal = proposal
    }
}

enum ConversationError: Error, LocalizedError, Equatable {
    case emptyMessage
    case proposalNotFound
    case proposalNotPending
    case approvalOutcomeNeedsRecovery
    case confirmationMessageNotSaved
    case submissionNeedsRecovery
    case submissionIdentityAlreadyUsed

    var errorDescription: String? {
        switch self {
        case .emptyMessage: "Enter a request before sending it."
        case .submissionIdentityAlreadyUsed: "This submission identity already exists. Inspect its saved result; it will not be executed again."
        case .proposalNotFound: "This proposal is no longer available."
        case .proposalNotPending: "This proposal has already been handled."
        case .approvalOutcomeNeedsRecovery: "Approval was interrupted after changes may have been applied. Verify the task state; this proposal will not run again automatically."
        case .confirmationMessageNotSaved: "The approved change was saved, but its confirmation message could not be stored."
        case .submissionNeedsRecovery: "Your request may have been saved, but its result could not be refreshed. Reload and inspect the task before sending another change. This saved request cannot run again."
        }
    }
}
