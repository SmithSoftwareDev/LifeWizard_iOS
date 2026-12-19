import Foundation

enum TaskStatus: String, CaseIterable, Codable, Hashable, Sendable {
    case pending
    case inProgress
    case completed
    case cancelled
    case waiting

    var isOpen: Bool {
        self != .completed && self != .cancelled
    }

    var displayName: String {
        switch self {
        case .pending: "Pending"
        case .inProgress: "In Progress"
        case .completed: "Completed"
        case .cancelled: "Cancelled"
        case .waiting: "Waiting"
        }
    }
}

enum TaskPriority: String, CaseIterable, Codable, Hashable, Sendable {
    case urgent
    case high
    case normal
    case low

    var displayName: String {
        rawValue.capitalized
    }

    var sortOrder: Int {
        switch self {
        case .urgent: 0
        case .high: 1
        case .normal: 2
        case .low: 3
        }
    }
}

/// A lightweight planning location. It is intentionally independent from
/// status, priority, reminders, scheduling, and focus.
enum TaskOrganization: String, CaseIterable, Codable, Hashable, Sendable {
    case inbox
    case now
    case later

    var displayName: String { rawValue.capitalized }
}

enum CapacityLevel: String, CaseIterable, Codable, Hashable, Sendable {
    case low
    case medium
    case high

    var displayName: String { rawValue.capitalized }

    var rank: Int {
        switch self {
        case .low: 0
        case .medium: 1
        case .high: 2
        }
    }
}

struct TaskRecurrence: Codable, Equatable, Hashable, Sendable {
    enum Frequency: String, CaseIterable, Codable, Hashable, Sendable {
        case daily
        case weekly
        case monthly

        var displayName: String {
            rawValue.capitalized
        }
    }

    var frequency: Frequency
    var interval: Int
}

/// Authoritative lifecycle state for a recurring series. Individual task rows
/// retain their own occurrence history, while this record controls whether any
/// later terminal update may create a successor.
struct RecurrenceSeriesState: Codable, Equatable, Hashable, Sendable {
    var id: UUID
    var isActive: Bool
    var modifiedAt: Date
}

struct TaskDraft: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var title: String
    var taskDescription: String?
    var status: TaskStatus
    var dueDate: Date?
    var scheduledStart: Date?
    var priority: TaskPriority
    var organization: TaskOrganization
    var recurrence: TaskRecurrence?
    var notes: String?
    var parentTaskID: UUID?
    var dependencyIDs: [UUID]
    var estimatedDurationMinutes: Int?
    var physicalEffort: CapacityLevel?
    var mentalEffort: CapacityLevel?
    var requiresLeavingHome: Bool?
    var requiresInteraction: Bool?
    var isInterruptible: Bool?
    var recurrenceSeriesID: UUID?
    var recurrenceAnchorDate: Date?
    var recurrenceOccurrenceDate: Date?
    var isRecurrenceSeriesActive: Bool?

    init(
        id: UUID = UUID(),
        title: String,
        taskDescription: String? = nil,
        status: TaskStatus = .pending,
        dueDate: Date? = nil,
        scheduledStart: Date? = nil,
        priority: TaskPriority = .normal,
        organization: TaskOrganization = .inbox,
        recurrence: TaskRecurrence? = nil,
        notes: String? = nil,
        parentTaskID: UUID? = nil,
        dependencyIDs: [UUID] = [],
        estimatedDurationMinutes: Int? = nil,
        physicalEffort: CapacityLevel? = nil,
        mentalEffort: CapacityLevel? = nil,
        requiresLeavingHome: Bool? = nil,
        requiresInteraction: Bool? = nil,
        isInterruptible: Bool? = nil,
        recurrenceSeriesID: UUID? = nil,
        recurrenceAnchorDate: Date? = nil,
        recurrenceOccurrenceDate: Date? = nil,
        isRecurrenceSeriesActive: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.taskDescription = taskDescription
        self.status = status
        self.dueDate = dueDate
        self.scheduledStart = scheduledStart
        self.priority = priority
        self.organization = organization
        self.recurrence = recurrence
        self.notes = notes
        self.parentTaskID = parentTaskID
        self.dependencyIDs = dependencyIDs
        self.estimatedDurationMinutes = estimatedDurationMinutes
        self.physicalEffort = physicalEffort
        self.mentalEffort = mentalEffort
        self.requiresLeavingHome = requiresLeavingHome
        self.requiresInteraction = requiresInteraction
        self.isInterruptible = isInterruptible
        self.recurrenceSeriesID = recurrenceSeriesID
        self.recurrenceAnchorDate = recurrenceAnchorDate
        self.recurrenceOccurrenceDate = recurrenceOccurrenceDate
        self.isRecurrenceSeriesActive = isRecurrenceSeriesActive
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, taskDescription, status, dueDate, scheduledStart, priority, organization, recurrence, notes
        case parentTaskID, dependencyIDs, estimatedDurationMinutes, physicalEffort, mentalEffort
        case requiresLeavingHome, requiresInteraction, isInterruptible, recurrenceSeriesID, recurrenceAnchorDate
        case recurrenceOccurrenceDate, isRecurrenceSeriesActive
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        taskDescription = try values.decodeIfPresent(String.self, forKey: .taskDescription)
        status = try values.decodeIfPresent(TaskStatus.self, forKey: .status) ?? .pending
        dueDate = try values.decodeIfPresent(Date.self, forKey: .dueDate)
        scheduledStart = try values.decodeIfPresent(Date.self, forKey: .scheduledStart)
        priority = try values.decodeIfPresent(TaskPriority.self, forKey: .priority) ?? .normal
        organization = try values.decodeIfPresent(TaskOrganization.self, forKey: .organization) ?? .inbox
        recurrence = try values.decodeIfPresent(TaskRecurrence.self, forKey: .recurrence)
        notes = try values.decodeIfPresent(String.self, forKey: .notes)
        parentTaskID = try values.decodeIfPresent(UUID.self, forKey: .parentTaskID)
        dependencyIDs = try values.decodeIfPresent([UUID].self, forKey: .dependencyIDs) ?? []
        estimatedDurationMinutes = try values.decodeIfPresent(Int.self, forKey: .estimatedDurationMinutes)
        physicalEffort = try values.decodeIfPresent(CapacityLevel.self, forKey: .physicalEffort)
        mentalEffort = try values.decodeIfPresent(CapacityLevel.self, forKey: .mentalEffort)
        requiresLeavingHome = try values.decodeIfPresent(Bool.self, forKey: .requiresLeavingHome)
        requiresInteraction = try values.decodeIfPresent(Bool.self, forKey: .requiresInteraction)
        isInterruptible = try values.decodeIfPresent(Bool.self, forKey: .isInterruptible)
        recurrenceSeriesID = try values.decodeIfPresent(UUID.self, forKey: .recurrenceSeriesID)
        recurrenceAnchorDate = try values.decodeIfPresent(Date.self, forKey: .recurrenceAnchorDate)
        recurrenceOccurrenceDate = try values.decodeIfPresent(Date.self, forKey: .recurrenceOccurrenceDate)
        isRecurrenceSeriesActive = try values.decodeIfPresent(Bool.self, forKey: .isRecurrenceSeriesActive)
    }
}

struct LifeTask: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var taskDescription: String?
    let createdAt: Date
    var modifiedAt: Date
    var status: TaskStatus
    var dueDate: Date?
    var scheduledStart: Date?
    var priority: TaskPriority
    var organization: TaskOrganization
    var recurrence: TaskRecurrence?
    var completedAt: Date?
    var notes: String?
    var parentTaskID: UUID?
    var dependencyIDs: [UUID]
    var estimatedDurationMinutes: Int?
    var physicalEffort: CapacityLevel?
    var mentalEffort: CapacityLevel?
    var requiresLeavingHome: Bool?
    var requiresInteraction: Bool?
    var isInterruptible: Bool?
    /// Nil for legacy recurrence metadata. M5 never advances those tasks until
    /// an explicit schedule establishes a series.
    var recurrenceSeriesID: UUID?
    var recurrenceAnchorDate: Date?
    var recurrenceOccurrenceDate: Date?
    var isRecurrenceSeriesActive: Bool?
    /// Service-owned provenance: nil is unknown legacy history, false is a
    /// fresh entitlement, true means this source must never advance again.
    /// Deliberately absent from TaskDraft and serialized proposals.
    var hasAdvancedRecurrence: Bool?

    init(
        id: UUID = UUID(),
        draft: TaskDraft,
        createdAt: Date = Date(),
        modifiedAt: Date? = nil,
        completedAt: Date? = nil,
        recurrenceSeriesID: UUID? = nil,
        recurrenceAnchorDate: Date? = nil,
        recurrenceOccurrenceDate: Date? = nil,
        isRecurrenceSeriesActive: Bool? = nil,
        hasAdvancedRecurrence: Bool? = nil
    ) throws {
        self.id = id
        self.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.taskDescription = Self.optionalText(draft.taskDescription)
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt ?? createdAt
        self.status = draft.status
        self.dueDate = draft.dueDate
        self.scheduledStart = draft.scheduledStart
        self.priority = draft.priority
        self.organization = draft.organization
        self.recurrence = draft.recurrence
        self.completedAt = draft.status == .completed ? (completedAt ?? createdAt) : nil
        self.notes = Self.optionalText(draft.notes)
        self.parentTaskID = draft.parentTaskID
        self.dependencyIDs = Array(Set(draft.dependencyIDs)).sorted { $0.uuidString < $1.uuidString }
        self.estimatedDurationMinutes = draft.estimatedDurationMinutes
        self.physicalEffort = draft.physicalEffort
        self.mentalEffort = draft.mentalEffort
        self.requiresLeavingHome = draft.requiresLeavingHome
        self.requiresInteraction = draft.requiresInteraction
        self.isInterruptible = draft.isInterruptible
        self.recurrenceSeriesID = recurrenceSeriesID ?? draft.recurrenceSeriesID
        self.recurrenceAnchorDate = recurrenceAnchorDate ?? draft.recurrenceAnchorDate
        self.recurrenceOccurrenceDate = recurrenceOccurrenceDate ?? draft.recurrenceOccurrenceDate
        self.isRecurrenceSeriesActive = isRecurrenceSeriesActive ?? draft.isRecurrenceSeriesActive
        self.hasAdvancedRecurrence = hasAdvancedRecurrence
        try validate()
    }

    var isOpen: Bool {
        status.isOpen
    }

    var draft: TaskDraft {
        TaskDraft(
            id: id,
            title: title,
            taskDescription: taskDescription,
            status: status,
            dueDate: dueDate,
            scheduledStart: scheduledStart,
            priority: priority,
            organization: organization,
            recurrence: recurrence,
            notes: notes,
            parentTaskID: parentTaskID,
            dependencyIDs: dependencyIDs,
            estimatedDurationMinutes: estimatedDurationMinutes,
            physicalEffort: physicalEffort,
            mentalEffort: mentalEffort,
            requiresLeavingHome: requiresLeavingHome,
            requiresInteraction: requiresInteraction,
            isInterruptible: isInterruptible,
            recurrenceSeriesID: recurrenceSeriesID,
            recurrenceAnchorDate: recurrenceAnchorDate,
            recurrenceOccurrenceDate: recurrenceOccurrenceDate,
            isRecurrenceSeriesActive: isRecurrenceSeriesActive
        )
    }

    mutating func update(from draft: TaskDraft, at date: Date = Date()) throws {
        let updated = try LifeTask(
            id: id,
            draft: draft,
            createdAt: createdAt,
            modifiedAt: date,
            completedAt: draft.status == .completed ? (completedAt ?? date) : nil,
            recurrenceSeriesID: draft.recurrenceSeriesID ?? recurrenceSeriesID,
            recurrenceAnchorDate: draft.recurrenceAnchorDate ?? recurrenceAnchorDate,
            recurrenceOccurrenceDate: draft.recurrenceOccurrenceDate ?? recurrenceOccurrenceDate,
            isRecurrenceSeriesActive: draft.isRecurrenceSeriesActive ?? isRecurrenceSeriesActive,
            hasAdvancedRecurrence: hasAdvancedRecurrence
        )
        self = updated
    }

    mutating func setStatus(_ newStatus: TaskStatus, at date: Date = Date()) {
        status = newStatus
        modifiedAt = date
        completedAt = newStatus == .completed ? date : nil
    }

    private mutating func validate() throws {
        guard !title.isEmpty else { throw TaskValidationError.emptyTitle }
        if let recurrence, recurrence.interval < 1 {
            throw TaskValidationError.invalidRecurrenceInterval
        }
        if let estimatedDurationMinutes, estimatedDurationMinutes < 1 {
            throw TaskValidationError.invalidEstimatedDuration
        }
        if parentTaskID == id { throw TaskValidationError.selfReferencingParent }
        if dependencyIDs.contains(id) { throw TaskValidationError.selfDependency }
    }

    private static func optionalText(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum TaskValidationError: Error, Equatable, LocalizedError {
    case emptyTitle
    case invalidRecurrenceInterval
    case invalidEstimatedDuration
    case selfReferencingParent
    case selfDependency
    case recurrenceNeedsSchedule

    var errorDescription: String? {
        switch self {
        case .emptyTitle: "A task needs a title."
        case .invalidRecurrenceInterval: "A recurrence interval must be at least one."
        case .invalidEstimatedDuration: "An estimated duration must be at least one minute."
        case .selfReferencingParent: "A task cannot be its own parent."
        case .selfDependency: "A task cannot depend on itself."
        case .recurrenceNeedsSchedule: "A recurring task needs a scheduled start or deadline."
        }
    }
}

extension LifeTask {
    var normalizedTitle: String {
        title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
