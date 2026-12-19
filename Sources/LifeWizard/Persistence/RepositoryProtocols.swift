import Foundation

@MainActor
protocol TaskRepository {
    func fetchTasks() throws -> [LifeTask]
    func fetchTask(id: UUID) throws -> LifeTask
    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState?
    func save(_ task: LifeTask) throws
    func save(_ tasks: [LifeTask]) throws
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws
    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws
    func delete(id: UUID) throws
}

extension TaskRepository {
    /// Unique identity and coherent point/full-read evidence. This is a
    /// synchronous authority check, not a transaction across independent contexts.
    func fetchUniqueTask(id: UUID) throws -> LifeTask {
        let current = try fetchTask(id: id)
        let matches = try fetchTasks().filter { $0.id == id }
        guard matches.count == 1, matches[0] == current else {
            throw TaskRepositoryError.invalidStoredData
        }
        return current
    }
}

@MainActor
protocol ConversationRepository {
    func fetchMessages() throws -> [ConversationMessage]
    /// Exact unique identity, or nil. Ambiguous/duplicate matches must throw;
    /// callers use this evidence for recovery, never title/text similarity.
    func fetchMessage(id: UUID) throws -> ConversationMessage?
    /// A bounded result, not a promise of bounded storage I/O. Persistent
    /// adapters should query the total timestamp/UUID order directly.
    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage]
    func save(_ message: ConversationMessage) throws
    /// Persists an assistant message and session change together when the
    /// repository can provide that guarantee. Clarification transitions require
    /// this atomic pair; conformers must not fall back to independent writes.
    func save(_ message: ConversationMessage, session: CapacityContext) throws
    func deleteAll() throws
    func deleteAll(session: CapacityContext) throws
    func fetchSession() throws -> CapacityContext
    func saveSession(_ context: CapacityContext) throws
}

extension ConversationRepository {
    func fetchMessage(id: UUID) throws -> ConversationMessage? {
        let matches = try fetchMessages().filter { $0.id == id }
        guard matches.count <= 1 else { throw ConversationRepositoryError.invalidStoredData }
        return matches.first
    }

    func fetchRecentMessages(limit: Int) throws -> [ConversationMessage] {
        guard limit > 0 else { return [] }
        // Compatibility fallback: still a full storage read, not paged I/O.
        do { return Array(try ConversationTimeline.ordered(fetchMessages()).suffix(limit)) }
        catch { throw error is ConversationPageError ? ConversationRepositoryError.invalidStoredData : error }
    }
}

@MainActor
protocol ReminderRepository {
    func fetchReminders() throws -> [LocalReminder]
    func save(_ reminder: LocalReminder) throws
    func delete(id: UUID) throws
    func delete(taskID: UUID) throws
    func fetchSettings() throws -> DailyReviewSettings
    func saveSettings(_ settings: DailyReviewSettings) throws
}

enum TaskRepositoryError: Error, LocalizedError, Equatable {
    case taskNotFound
    case staleTask
    case invalidStoredData
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .taskNotFound: "The task could not be found."
        case .staleTask: "This task changed elsewhere. Reload it before saving again."
        case .invalidStoredData: "A saved task could not be read."
        case .storage(let message): "Task storage error: \(message)"
        }
    }
}

enum ConversationRepositoryError: Error, LocalizedError, Equatable {
    case invalidStoredData
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .invalidStoredData: "A saved conversation message could not be read."
        case .storage(let message): "Conversation storage error: \(message)"
        }
    }
}

enum ReminderRepositoryError: Error, LocalizedError, Equatable {
    case invalidStoredData
    case storage(String)

    var errorDescription: String? {
        switch self {
        case .invalidStoredData: "A saved reminder could not be read."
        case .storage(let message): "Reminder storage error: \(message)"
        }
    }
}
