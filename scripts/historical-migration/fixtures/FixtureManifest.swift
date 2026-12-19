import Foundation

/// A deliberately small, JSON-only description of synthetic M8 state. It is
/// written by the historical test process and read by the destination test
/// process; neither side reads the other revision's model objects.
struct HistoricalMigrationManifest: Codable {
    var schema: Int
    var sourceRevision: String
    var tasks: [HistoricalTaskManifest]
    var reminders: [HistoricalReminderManifest]
    var reviewSettings: HistoricalReviewSettingsManifest
    var pendingProposalID: UUID
    var executingProposalID: UUID
    var clarificationID: UUID
    var clarificationCandidateIDs: [UUID]
    var focusedTaskID: UUID
    var organizationMutationTaskID: UUID
    // Expanded history is emitted for recurrence and corrected M9 scenarios.
    var recurrenceProvenSourceID: UUID?
    var recurrenceAmbiguousSourceID: UUID?
    var recurrenceFreshLegacyID: UUID?
    var serializedBlobHashes: [String: String]?
    var recurrenceSeries: [HistoricalSeriesManifest]?
    var pendingDraftProposalID: UUID?
}

struct HistoricalSeriesManifest: Codable, Equatable {
    var id: UUID
    var isActive: Bool
    var modifiedAt: Date
}

struct HistoricalTaskManifest: Codable, Equatable {
    var id: UUID
    var title: String
    var taskDescription: String?
    var createdAt: Date
    var modifiedAt: Date
    var status: String
    var priority: String
    var dueDate: Date?
    var scheduledStart: Date?
    var completedAt: Date?
    var notes: String?
    var parentTaskID: UUID?
    var dependencyIDs: [UUID]
    var estimatedDurationMinutes: Int?
    var physicalEffort: String?
    var mentalEffort: String?
    var requiresLeavingHome: Bool?
    var requiresInteraction: Bool?
    var isInterruptible: Bool?
    var recurrenceFrequency: String?
    var recurrenceInterval: Int?
    var recurrenceSeriesID: UUID?
    var recurrenceAnchorDate: Date?
    var recurrenceOccurrenceDate: Date?
    var isRecurrenceSeriesActive: Bool?
}

struct HistoricalReminderManifest: Codable, Equatable {
    var id: UUID
    var taskID: UUID
    var isEnabled: Bool
    var status: String
    var schedule: String
    var lastSchedulingError: String?
    var scheduledFingerprint: String?
    var updatedAt: Date
}

struct HistoricalReviewSettingsManifest: Codable, Equatable {
    var morningEnabled: Bool
    var morningHour: Int
    var morningMinute: Int
    var eveningEnabled: Bool
    var eveningHour: Int
    var eveningMinute: Int
    var includeTaskTitles: Bool
}

enum HistoricalFixtureEnvironment {
    static var storeURL: URL {
        requiredURL(named: "LIFEWIZARD_FIXTURE_STORE_URL")
    }

    static var manifestURL: URL {
        requiredURL(named: "LIFEWIZARD_FIXTURE_MANIFEST_URL")
    }

    static var sourceRevision: String {
        guard let value = ProcessInfo.processInfo.environment["LIFEWIZARD_FIXTURE_SOURCE_SHA"], !value.isEmpty else {
            fatalError("LIFEWIZARD_FIXTURE_SOURCE_SHA is required")
        }
        return value
    }

    static func requiredURL(named name: String) -> URL {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
            fatalError("\(name) is required")
        }
        return URL(fileURLWithPath: value)
    }

    static func write(_ manifest: HistoricalMigrationManifest) throws {
        try FileManager.default.createDirectory(
            at: manifestURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }

    static func read() throws -> HistoricalMigrationManifest {
        try JSONDecoder().decode(HistoricalMigrationManifest.self, from: Data(contentsOf: manifestURL))
    }
}
