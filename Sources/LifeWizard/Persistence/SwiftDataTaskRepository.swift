import Foundation
import SwiftData

@Model
final class PersistedTask {
    @Attribute(.unique) var id: UUID
    var title: String
    var taskDescription: String?
    var createdAt: Date
    var modifiedAt: Date
    var statusRawValue: String
    var dueDate: Date?
    var scheduledStart: Date?
    var priorityRawValue: String
    /// Nil is the M8 representation and is interpreted as Inbox without
    /// writing the row during read/migration.
    var organizationRawValue: String?
    var recurrenceData: Data?
    var completedAt: Date?
    var notes: String?
    var parentTaskID: UUID?
    var dependencyIDsData: Data?
    var estimatedDurationMinutes: Int?
    var physicalEffortRawValue: String?
    var mentalEffortRawValue: String?
    var requiresLeavingHome: Bool?
    var requiresInteraction: Bool?
    var isInterruptible: Bool?
    var recurrenceSeriesID: UUID?
    var recurrenceAnchorDate: Date?
    var recurrenceOccurrenceDate: Date?
    var isRecurrenceSeriesActive: Bool?
    var hasAdvancedRecurrence: Bool?

    init(task: LifeTask) throws {
        id = task.id
        title = task.title
        taskDescription = task.taskDescription
        createdAt = task.createdAt
        modifiedAt = task.modifiedAt
        statusRawValue = task.status.rawValue
        dueDate = task.dueDate
        scheduledStart = task.scheduledStart
        priorityRawValue = task.priority.rawValue
        organizationRawValue = task.organization == .inbox ? nil : task.organization.rawValue
        recurrenceData = try task.recurrence.map { try JSONEncoder().encode($0) }
        completedAt = task.completedAt
        notes = task.notes
        parentTaskID = task.parentTaskID
        dependencyIDsData = try JSONEncoder().encode(task.dependencyIDs)
        estimatedDurationMinutes = task.estimatedDurationMinutes
        physicalEffortRawValue = task.physicalEffort?.rawValue
        mentalEffortRawValue = task.mentalEffort?.rawValue
        requiresLeavingHome = task.requiresLeavingHome
        requiresInteraction = task.requiresInteraction
        isInterruptible = task.isInterruptible
        recurrenceSeriesID = task.recurrenceSeriesID
        recurrenceAnchorDate = task.recurrenceAnchorDate
        recurrenceOccurrenceDate = task.recurrenceOccurrenceDate
        isRecurrenceSeriesActive = task.isRecurrenceSeriesActive
        hasAdvancedRecurrence = task.hasAdvancedRecurrence
    }

    func replace(with task: LifeTask) throws {
        title = task.title
        taskDescription = task.taskDescription
        modifiedAt = task.modifiedAt
        statusRawValue = task.status.rawValue
        dueDate = task.dueDate
        scheduledStart = task.scheduledStart
        priorityRawValue = task.priority.rawValue
        organizationRawValue = task.organization == .inbox ? nil : task.organization.rawValue
        recurrenceData = try task.recurrence.map { try JSONEncoder().encode($0) }
        completedAt = task.completedAt
        notes = task.notes
        parentTaskID = task.parentTaskID
        dependencyIDsData = try JSONEncoder().encode(task.dependencyIDs)
        estimatedDurationMinutes = task.estimatedDurationMinutes
        physicalEffortRawValue = task.physicalEffort?.rawValue
        mentalEffortRawValue = task.mentalEffort?.rawValue
        requiresLeavingHome = task.requiresLeavingHome
        requiresInteraction = task.requiresInteraction
        isInterruptible = task.isInterruptible
        recurrenceSeriesID = task.recurrenceSeriesID
        recurrenceAnchorDate = task.recurrenceAnchorDate
        recurrenceOccurrenceDate = task.recurrenceOccurrenceDate
        isRecurrenceSeriesActive = task.isRecurrenceSeriesActive
        hasAdvancedRecurrence = task.hasAdvancedRecurrence
    }

    func task() throws -> LifeTask {
        guard let status = TaskStatus(rawValue: statusRawValue),
              let priority = TaskPriority(rawValue: priorityRawValue) else {
            throw TaskRepositoryError.invalidStoredData
        }
        return try makeTask(
            status: status,
            priority: priority,
            organization: try decodeOrganization(organizationRawValue),
            physicalEffort: try decodeCapacityLevel(physicalEffortRawValue),
            mentalEffort: try decodeCapacityLevel(mentalEffortRawValue)
        )
    }

    private func makeTask(
        status: TaskStatus,
        priority: TaskPriority,
        organization: TaskOrganization,
        physicalEffort: CapacityLevel?,
        mentalEffort: CapacityLevel?
    ) throws -> LifeTask {
        let recurrence = try recurrenceData.map { try JSONDecoder().decode(TaskRecurrence.self, from: $0) }
        let dependencies = try dependencyIDsData.map { try JSONDecoder().decode([UUID].self, from: $0) } ?? []
        var task = try LifeTask(
            id: id,
            draft: TaskDraft(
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
                dependencyIDs: dependencies,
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
            ),
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            completedAt: completedAt,
            recurrenceSeriesID: recurrenceSeriesID,
            recurrenceAnchorDate: recurrenceAnchorDate,
            recurrenceOccurrenceDate: recurrenceOccurrenceDate,
            isRecurrenceSeriesActive: isRecurrenceSeriesActive,
            hasAdvancedRecurrence: hasAdvancedRecurrence
        )
        // The initializer supplies a timestamp for newly created completed
        // tasks. A legacy row with no recorded completion must remain unknown.
        if status == .completed { task.completedAt = completedAt }
        return task
    }

    private func decodeCapacityLevel(_ rawValue: String?) throws -> CapacityLevel? {
        guard let rawValue else { return nil }
        guard let level = CapacityLevel(rawValue: rawValue) else {
            throw TaskRepositoryError.invalidStoredData
        }
        return level
    }

    private func decodeOrganization(_ rawValue: String?) throws -> TaskOrganization {
        guard let rawValue else { return .inbox }
        guard let organization = TaskOrganization(rawValue: rawValue) else {
            throw TaskRepositoryError.invalidStoredData
        }
        return organization
    }
}

/// Series state is stored separately from individual occurrences so an old
/// occurrence snapshot can never reactivate a series that was explicitly
/// ended. It is additive schema data; existing task rows remain readable.
@Model
final class PersistedRecurrenceSeries {
    @Attribute(.unique) var id: UUID
    var isActive: Bool
    var modifiedAt: Date

    init(state: RecurrenceSeriesState) {
        id = state.id
        isActive = state.isActive
        modifiedAt = state.modifiedAt
    }

    func replace(with state: RecurrenceSeriesState) {
        isActive = state.isActive
        modifiedAt = state.modifiedAt
    }

    func state() -> RecurrenceSeriesState {
        RecurrenceSeriesState(id: id, isActive: isActive, modifiedAt: modifiedAt)
    }
}

@Model
final class PersistedConversationMessage {
    @Attribute(.unique) var id: UUID
    var roleRawValue: String
    var content: String
    var createdAt: Date
    var proposalData: Data?

    init(message: ConversationMessage) throws {
        id = message.id
        roleRawValue = message.rendersMarkdown ? "assistant.localModel" : message.role.rawValue
        content = message.content
        createdAt = message.createdAt
        proposalData = try message.proposal.map { try JSONEncoder().encode($0) }
    }

    func replace(with message: ConversationMessage) throws {
        roleRawValue = message.rendersMarkdown ? "assistant.localModel" : message.role.rawValue
        content = message.content
        createdAt = message.createdAt
        proposalData = try message.proposal.map { try JSONEncoder().encode($0) }
    }

    func message() throws -> ConversationMessage {
        let localReply = roleRawValue == "assistant.localModel"
        guard !localReply || proposalData == nil,
              let role = localReply ? ConversationRole.assistant : ConversationRole(rawValue: roleRawValue) else {
            throw ConversationRepositoryError.invalidStoredData
        }
        var message = ConversationMessage(
            id: id,
            role: role,
            content: content,
            createdAt: createdAt,
            proposal: try proposalData.map { try JSONDecoder().decode(ConversationProposal.self, from: $0) }
        )
        if localReply { message.localModelReply = true }
        return message
    }
}

@Model
final class PersistedConversationSession {
    @Attribute(.unique) var id: String
    var contextData: Data

    init(context: CapacityContext) throws {
        id = "current"
        contextData = try JSONEncoder().encode(context)
    }

    func replace(with context: CapacityContext) throws {
        contextData = try JSONEncoder().encode(context)
    }

    func context() throws -> CapacityContext {
        try JSONDecoder().decode(CapacityContext.self, from: contextData)
    }
}

@Model
final class PersistedLocalReminder {
    @Attribute(.unique) var id: UUID
    var taskID: UUID
    var isEnabled: Bool
    var scheduleData: Data
    var statusRawValue: String
    var lastSchedulingError: String?
    var scheduledFingerprint: String?
    var updatedAt: Date

    init(reminder: LocalReminder) throws {
        id = reminder.id
        taskID = reminder.taskID
        isEnabled = reminder.isEnabled
        scheduleData = try JSONEncoder().encode(reminder.schedule)
        statusRawValue = reminder.status.rawValue
        lastSchedulingError = reminder.lastSchedulingError
        scheduledFingerprint = reminder.scheduledFingerprint
        updatedAt = reminder.updatedAt
    }

    func replace(with reminder: LocalReminder) throws {
        taskID = reminder.taskID
        isEnabled = reminder.isEnabled
        scheduleData = try JSONEncoder().encode(reminder.schedule)
        statusRawValue = reminder.status.rawValue
        lastSchedulingError = reminder.lastSchedulingError
        scheduledFingerprint = reminder.scheduledFingerprint
        updatedAt = reminder.updatedAt
    }

    func reminder() throws -> LocalReminder {
        guard let status = ReminderSchedulingStatus(rawValue: statusRawValue) else {
            throw ReminderRepositoryError.invalidStoredData
        }
        return LocalReminder(
            id: id,
            taskID: taskID,
            isEnabled: isEnabled,
            schedule: try JSONDecoder().decode(ReminderSchedule.self, from: scheduleData),
            status: status,
            lastSchedulingError: lastSchedulingError,
            scheduledFingerprint: scheduledFingerprint,
            updatedAt: updatedAt
        )
    }
}

@Model
final class PersistedReminderSettings {
    @Attribute(.unique) var id: String
    var settingsData: Data

    init(settings: DailyReviewSettings) throws {
        id = "local-reminder-settings"
        settingsData = try JSONEncoder().encode(settings)
    }

    func replace(with settings: DailyReviewSettings) throws {
        settingsData = try JSONEncoder().encode(settings)
    }

    func settings() throws -> DailyReviewSettings {
        try JSONDecoder().decode(DailyReviewSettings.self, from: settingsData)
    }
}

@MainActor
final class SwiftDataTaskRepository: TaskRepository {
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func fetchTasks() throws -> [LifeTask] {
        do {
            let records = try context.fetch(FetchDescriptor<PersistedTask>())
            return try records
                .map { try $0.task() }
                .sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                    return TaskOrdering.titleThenID($0, $1)
                }
        } catch let error as TaskRepositoryError {
            throw error
        } catch {
            throw TaskRepositoryError.storage(error.localizedDescription)
        }
    }

    func fetchTask(id: UUID) throws -> LifeTask {
        do {
            let descriptor = FetchDescriptor<PersistedTask>(predicate: #Predicate { $0.id == id })
            guard let record = try context.fetch(descriptor).first else {
                throw TaskRepositoryError.taskNotFound
            }
            return try record.task()
        } catch let error as TaskRepositoryError {
            throw error
        } catch {
            throw TaskRepositoryError.storage(error.localizedDescription)
        }
    }

    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? {
        do {
            let descriptor = FetchDescriptor<PersistedRecurrenceSeries>(predicate: #Predicate { $0.id == id })
            return try context.fetch(descriptor).first?.state()
        } catch {
            throw TaskRepositoryError.storage(error.localizedDescription)
        }
    }

    func save(_ task: LifeTask) throws {
        try save([task])
    }

    func save(_ tasks: [LifeTask]) throws {
        try saveBatch(tasks, recurrenceSeries: [])
    }

    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }

    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        do {
            for task in tasks {
                let taskID = task.id
                let descriptor = FetchDescriptor<PersistedTask>(predicate: #Predicate { $0.id == taskID })
                if let record = try context.fetch(descriptor).first {
                    try record.replace(with: task)
                } else {
                    context.insert(try PersistedTask(task: task))
                }
            }
            for series in recurrenceSeries {
                let seriesID = series.id
                let descriptor = FetchDescriptor<PersistedRecurrenceSeries>(predicate: #Predicate { $0.id == seriesID })
                if let record = try context.fetch(descriptor).first {
                    record.replace(with: series)
                } else {
                    context.insert(PersistedRecurrenceSeries(state: series))
                }
            }
            try context.save()
        } catch let error as TaskRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw TaskRepositoryError.storage(error.localizedDescription)
        }
    }

    func delete(id: UUID) throws {
        do {
            let descriptor = FetchDescriptor<PersistedTask>(predicate: #Predicate { $0.id == id })
            guard let record = try context.fetch(descriptor).first else {
                throw TaskRepositoryError.taskNotFound
            }
            context.delete(record)
            try context.save()
        } catch let error as TaskRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw TaskRepositoryError.storage(error.localizedDescription)
        }
    }
}

@MainActor
final class SwiftDataConversationRepository: ConversationRepository {
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func fetchMessages() throws -> [ConversationMessage] {
        do {
            return try context.fetch(FetchDescriptor<PersistedConversationMessage>())
                .map { try $0.message() }
                .sorted { $0.createdAt < $1.createdAt }
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] {
        do {
            var descriptor = FetchDescriptor<PersistedConversationMessage>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
            descriptor.fetchLimit = max(0, limit)
            return try context.fetch(descriptor)
                .map { try $0.message() }
                .sorted { $0.createdAt < $1.createdAt }
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func save(_ message: ConversationMessage) throws {
        do {
            let messageID = message.id
            let descriptor = FetchDescriptor<PersistedConversationMessage>(predicate: #Predicate { $0.id == messageID })
            if let record = try context.fetch(descriptor).first {
                try record.replace(with: message)
            } else {
                context.insert(try PersistedConversationMessage(message: message))
            }
            try context.save()
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        do {
            let messageID = message.id
            let messageDescriptor = FetchDescriptor<PersistedConversationMessage>(predicate: #Predicate { $0.id == messageID })
            if let record = try context.fetch(messageDescriptor).first {
                try record.replace(with: message)
            } else {
                context.insert(try PersistedConversationMessage(message: message))
            }

            let sessionDescriptor = FetchDescriptor<PersistedConversationSession>(predicate: #Predicate { $0.id == "current" })
            if let record = try context.fetch(sessionDescriptor).first {
                try record.replace(with: session)
            } else {
                context.insert(try PersistedConversationSession(context: session))
            }
            try context.save()
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func deleteAll() throws {
        do {
            for record in try context.fetch(FetchDescriptor<PersistedConversationMessage>()) {
                context.delete(record)
            }
            try context.save()
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func deleteAll(session: CapacityContext) throws {
        do {
            for record in try context.fetch(FetchDescriptor<PersistedConversationMessage>()) {
                context.delete(record)
            }
            let descriptor = FetchDescriptor<PersistedConversationSession>(predicate: #Predicate { $0.id == "current" })
            if let record = try context.fetch(descriptor).first {
                try record.replace(with: session)
            } else {
                context.insert(try PersistedConversationSession(context: session))
            }
            try context.save()
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func fetchSession() throws -> CapacityContext {
        do {
            let descriptor = FetchDescriptor<PersistedConversationSession>(predicate: #Predicate { $0.id == "current" })
            guard let record = try context.fetch(descriptor).first else { return CapacityContext() }
            return try record.context()
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }

    func saveSession(_ session: CapacityContext) throws {
        do {
            let descriptor = FetchDescriptor<PersistedConversationSession>(predicate: #Predicate { $0.id == "current" })
            if let record = try context.fetch(descriptor).first {
                try record.replace(with: session)
            } else {
                context.insert(try PersistedConversationSession(context: session))
            }
            try context.save()
        } catch let error as ConversationRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ConversationRepositoryError.storage(error.localizedDescription)
        }
    }
}

@MainActor
final class SwiftDataReminderRepository: ReminderRepository {
    private let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    func fetchReminders() throws -> [LocalReminder] {
        do {
            return try context.fetch(FetchDescriptor<PersistedLocalReminder>())
                .map { try $0.reminder() }
                .sorted { $0.updatedAt > $1.updatedAt }
        } catch let error as ReminderRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ReminderRepositoryError.storage(error.localizedDescription)
        }
    }

    func save(_ reminder: LocalReminder) throws {
        do {
            let reminderID = reminder.id
            let descriptor = FetchDescriptor<PersistedLocalReminder>(predicate: #Predicate { $0.id == reminderID })
            if let record = try context.fetch(descriptor).first {
                try record.replace(with: reminder)
            } else {
                context.insert(try PersistedLocalReminder(reminder: reminder))
            }
            try context.save()
        } catch let error as ReminderRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ReminderRepositoryError.storage(error.localizedDescription)
        }
    }

    func delete(id: UUID) throws {
        do {
            let reminderID = id
            let descriptor = FetchDescriptor<PersistedLocalReminder>(predicate: #Predicate { $0.id == reminderID })
            if let record = try context.fetch(descriptor).first {
                context.delete(record)
                try context.save()
            }
        } catch {
            context.rollback()
            throw ReminderRepositoryError.storage(error.localizedDescription)
        }
    }

    func delete(taskID: UUID) throws {
        do {
            let matchingTaskID = taskID
            let descriptor = FetchDescriptor<PersistedLocalReminder>(predicate: #Predicate { $0.taskID == matchingTaskID })
            for record in try context.fetch(descriptor) {
                context.delete(record)
            }
            try context.save()
        } catch {
            context.rollback()
            throw ReminderRepositoryError.storage(error.localizedDescription)
        }
    }

    func fetchSettings() throws -> DailyReviewSettings {
        do {
            let descriptor = FetchDescriptor<PersistedReminderSettings>(predicate: #Predicate { $0.id == "local-reminder-settings" })
            return try context.fetch(descriptor).first?.settings() ?? DailyReviewSettings()
        } catch let error as ReminderRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ReminderRepositoryError.storage(error.localizedDescription)
        }
    }

    func saveSettings(_ settings: DailyReviewSettings) throws {
        do {
            let descriptor = FetchDescriptor<PersistedReminderSettings>(predicate: #Predicate { $0.id == "local-reminder-settings" })
            if let record = try context.fetch(descriptor).first {
                try record.replace(with: settings)
            } else {
                context.insert(try PersistedReminderSettings(settings: settings))
            }
            try context.save()
        } catch let error as ReminderRepositoryError {
            context.rollback()
            throw error
        } catch {
            context.rollback()
            throw ReminderRepositoryError.storage(error.localizedDescription)
        }
    }
}

enum TaskModelContainer {
    // Keep CloudKit disabled even when Apple Intelligence is enabled. Any
    // future app-managed sync must use a separately consented storage boundary.
    static func make(isStoredInMemory: Bool = false, storeURL: URL? = nil) throws -> ModelContainer {
        if let storeURL {
            let configuration = ModelConfiguration(url: storeURL, cloudKitDatabase: .none)
            return try ModelContainer(
                for: PersistedTask.self,
                PersistedRecurrenceSeries.self,
                PersistedConversationMessage.self,
                PersistedConversationSession.self,
                PersistedLocalReminder.self,
                PersistedReminderSettings.self,
                configurations: configuration
            )
        }

        let configuration = ModelConfiguration(
            "LifeWizardTasks",
            isStoredInMemoryOnly: isStoredInMemory,
            cloudKitDatabase: .none
        )
        return try ModelContainer(
            for: PersistedTask.self,
            PersistedRecurrenceSeries.self,
            PersistedConversationMessage.self,
            PersistedConversationSession.self,
            PersistedLocalReminder.self,
            PersistedReminderSettings.self,
            configurations: configuration
        )
    }
}
