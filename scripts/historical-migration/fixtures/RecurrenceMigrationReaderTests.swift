import Foundation
import SwiftData
import XCTest
import CryptoKit
@testable import LifeWizard

/// Compiled only against the recurrence correction; no M9 APIs are imported.
@MainActor
final class RecurrenceMigrationReaderTests: XCTestCase {
    func testReadM8AndApproveLegacyAdvancement() throws {
        let manifest = try HistoricalFixtureEnvironment.read()
        let store = try repositories()
        let service = store.taskService
        let before = try service.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }
        assertOriginalState(tasks: before, manifest: manifest)
        XCTAssertEqual(manifest.sourceRevision, HistoricalFixtureEnvironment.sourceRevision)
        XCTAssertTrue(before.allSatisfy { $0.hasAdvancedRecurrence == nil })
        try assertSeriesAndBlobs(store: store, manifest: manifest)
        assertConversationAndReminders(repository: store.conversationRepository, reminderRepository: store.reminderRepository, manifest: manifest)

        let conversation = ConversationService(taskService: service, repository: store.conversationRepository)
        XCTAssertThrowsError(try conversation.approve(proposalID: manifest.executingProposalID)) { error in
            XCTAssertEqual(error as? ConversationError, .proposalNotPending)
        }
        XCTAssertEqual(try service.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }, before)

        // M8-produced completed source with a surviving successor: consume
        // conservatively, then delete the successor and recomplete days later.
        let proven = try XCTUnwrap(before.first { $0.id == manifest.recurrenceProvenSourceID })
        let child = try XCTUnwrap(before.first { $0.id != proven.id && $0.recurrenceSeriesID == proven.recurrenceSeriesID })
        let reopened = try service.setStatus(.pending, for: proven, at: proven.modifiedAt.addingTimeInterval(86_400))
        XCTAssertEqual(reopened.hasAdvancedRecurrence, true)
        try service.delete(child)
        let terminal = try service.setStatus(.completed, for: reopened, at: proven.modifiedAt.addingTimeInterval(4 * 86_400))
        XCTAssertEqual(terminal.hasAdvancedRecurrence, true)
        XCTAssertEqual(try service.allTasks().count, before.count - 1)

        // Both a genuinely untouched old occurrence and an old reopened source
        // with a deleted successor have unknown history. Neither auto-advances.
        for taskID in [manifest.recurrenceAmbiguousSourceID, manifest.recurrenceFreshLegacyID] {
            let unknown = try XCTUnwrap(before.first { $0.id == taskID })
            XCTAssertThrowsError(try service.setStatus(.completed, for: unknown, at: unknown.modifiedAt)) { error in
                XCTAssertEqual(error as? RecurrenceError, .unknownAdvancementHistory)
            }
            XCTAssertEqual(try service.allTasks().first { $0.id == unknown.id }, unknown)
        }
        let unknown = try XCTUnwrap(before.first { $0.id == manifest.recurrenceAmbiguousSourceID })
        var approvedDraft = unknown.draft
        approvedDraft.status = .completed
        let approved = try service.update(unknown, from: approvedDraft, at: unknown.modifiedAt.addingTimeInterval(5 * 86_400), confirmLegacyAdvancement: true)
        XCTAssertEqual(approved.hasAdvancedRecurrence, true)
        let generated = try XCTUnwrap(service.allTasks().first { $0.id != unknown.id && $0.recurrenceSeriesID == unknown.recurrenceSeriesID })
        XCTAssertEqual(generated.hasAdvancedRecurrence, false)
        XCTAssertEqual(try service.allTasks().count, before.count)
        // Preserve an expected post-action task snapshot for the next process.
        let snapshot = try JSONEncoder().encode(service.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }.map { RestartTask(task: $0) })
        try snapshot.write(to: HistoricalFixtureEnvironment.manifestURL.deletingLastPathComponent().appendingPathComponent("recurrence-restart.json"), options: .atomic)
        try assertSeriesAndBlobs(store: store, manifest: manifest)
        assertConversationAndReminders(repository: store.conversationRepository, reminderRepository: store.reminderRepository, manifest: manifest)
    }

    func testReopenConsumedSourcesAndAdvanceIndependentSuccessor() throws {
        let manifest = try HistoricalFixtureEnvironment.read()
        let store = try repositories()
        let service = store.taskService
        let snapshotURL = HistoricalFixtureEnvironment.manifestURL.deletingLastPathComponent().appendingPathComponent("recurrence-restart.json")
        let expected = try JSONDecoder().decode([RestartTask].self, from: Data(contentsOf: snapshotURL))
        let before = try service.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }
        XCTAssertEqual(try JSONEncoder.sorted.encode(before.map { RestartTask(task: $0) }), try JSONEncoder.sorted.encode(expected))
        for taskID in [manifest.recurrenceProvenSourceID, manifest.recurrenceAmbiguousSourceID] {
            let consumed = try XCTUnwrap(service.allTasks().first { $0.id == taskID })
            XCTAssertEqual(consumed.hasAdvancedRecurrence, true)
            let reopened = try service.setStatus(.pending, for: consumed, at: consumed.modifiedAt.addingTimeInterval(10 * 86_400))
            let recompleted = try service.setStatus(.completed, for: reopened, at: reopened.modifiedAt.addingTimeInterval(60))
            XCTAssertEqual(recompleted.hasAdvancedRecurrence, true)
        }
        XCTAssertEqual(try service.allTasks().count, before.count)
        let freshChild = try XCTUnwrap(service.allTasks().first { $0.hasAdvancedRecurrence == false })
        let completedChild = try service.setStatus(.completed, for: freshChild, at: freshChild.scheduledStart!)
        XCTAssertEqual(completedChild.hasAdvancedRecurrence, true)
        XCTAssertEqual(try service.allTasks().count, before.count + 1)
        try assertSeriesAndBlobs(store: store, manifest: manifest)
        assertConversationAndReminders(repository: store.conversationRepository, reminderRepository: store.reminderRepository, manifest: manifest)
        // All historical tasks outside the explicitly changed sources/child
        // retain every persisted field, including their original modifiedAt.
        for original in manifest.tasks where original.id != manifest.recurrenceProvenSourceID && original.id != manifest.recurrenceAmbiguousSourceID {
            if let task = try service.allTasks().first(where: { $0.id == original.id }) {
                assertTask(task, matches: original)
            }
        }
    }

    private struct RestartTask: Codable {
        var id: UUID
        var draft: TaskDraft
        var createdAt: Date
        var modifiedAt: Date
        var completedAt: Date?
        var hasAdvancedRecurrence: Bool?
        init(task: LifeTask) {
            id = task.id
            draft = task.draft
            createdAt = task.createdAt
            modifiedAt = task.modifiedAt
            completedAt = task.completedAt
            hasAdvancedRecurrence = task.hasAdvancedRecurrence
        }
    }

    private func assertSeriesAndBlobs(store: Store, manifest: HistoricalMigrationManifest) throws {
        let series = try store.context.fetch(FetchDescriptor<PersistedRecurrenceSeries>())
        XCTAssertEqual(series.count, manifest.recurrenceSeries?.count)
        for expected in try XCTUnwrap(manifest.recurrenceSeries) {
            let actual = try XCTUnwrap(series.first { $0.id == expected.id })
            XCTAssertEqual(actual.isActive, expected.isActive)
            XCTAssertEqual(actual.modifiedAt, expected.modifiedAt)
        }
        var hashes: [String: String] = [:]
        for record in try store.context.fetch(FetchDescriptor<PersistedConversationMessage>()) {
            if let data = record.proposalData { hashes[record.id.uuidString] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        }
        let session = try XCTUnwrap(store.context.fetch(FetchDescriptor<PersistedConversationSession>()).first)
        hashes["session"] = SHA256.hash(data: session.contextData).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hashes, manifest.serializedBlobHashes)
    }

    private func repositories() throws -> Store {
        let container = try TaskModelContainer.make(storeURL: HistoricalFixtureEnvironment.storeURL)
        let context = ModelContext(container)
        return Store(
            container: container,
            context: context,
            taskService: TaskService(repository: SwiftDataTaskRepository(context: context)),
            conversationRepository: SwiftDataConversationRepository(context: context),
            reminderRepository: SwiftDataReminderRepository(context: context)
        )
    }

    private struct Store {
        let container: ModelContainer
        let context: ModelContext
        let taskService: TaskService
        let conversationRepository: SwiftDataConversationRepository
        let reminderRepository: SwiftDataReminderRepository
    }

    private func assertOriginalState(tasks: [LifeTask], manifest: HistoricalMigrationManifest) {
        XCTAssertEqual(tasks.count, manifest.tasks.count)
        for task in tasks {
            assertTask(task, matches: try! XCTUnwrap(manifest.tasks.first { $0.id == task.id }))
        }
    }

    private func assertTask(_ task: LifeTask, matches expected: HistoricalTaskManifest, ignoringModifiedAt: Bool = false) {
        XCTAssertEqual(task.id, expected.id)
        XCTAssertEqual(task.title, expected.title)
        XCTAssertEqual(task.taskDescription, expected.taskDescription)
        XCTAssertEqual(task.createdAt, expected.createdAt)
        if !ignoringModifiedAt { XCTAssertEqual(task.modifiedAt, expected.modifiedAt) }
        XCTAssertEqual(task.status.rawValue, expected.status)
        XCTAssertEqual(task.priority.rawValue, expected.priority)
        XCTAssertEqual(task.dueDate, expected.dueDate)
        XCTAssertEqual(task.scheduledStart, expected.scheduledStart)
        XCTAssertEqual(task.completedAt, expected.completedAt)
        XCTAssertEqual(task.notes, expected.notes)
        XCTAssertEqual(task.parentTaskID, expected.parentTaskID)
        XCTAssertEqual(task.dependencyIDs, expected.dependencyIDs)
        XCTAssertEqual(task.estimatedDurationMinutes, expected.estimatedDurationMinutes)
        XCTAssertEqual(task.physicalEffort?.rawValue, expected.physicalEffort)
        XCTAssertEqual(task.mentalEffort?.rawValue, expected.mentalEffort)
        XCTAssertEqual(task.requiresLeavingHome, expected.requiresLeavingHome)
        XCTAssertEqual(task.requiresInteraction, expected.requiresInteraction)
        XCTAssertEqual(task.isInterruptible, expected.isInterruptible)
        XCTAssertEqual(task.recurrence?.frequency.rawValue, expected.recurrenceFrequency)
        XCTAssertEqual(task.recurrence?.interval, expected.recurrenceInterval)
        XCTAssertEqual(task.recurrenceSeriesID, expected.recurrenceSeriesID)
        XCTAssertEqual(task.recurrenceAnchorDate, expected.recurrenceAnchorDate)
        XCTAssertEqual(task.recurrenceOccurrenceDate, expected.recurrenceOccurrenceDate)
        XCTAssertEqual(task.isRecurrenceSeriesActive, expected.isRecurrenceSeriesActive)
    }

    private func assertConversationAndReminders(
        repository: SwiftDataConversationRepository,
        reminderRepository: SwiftDataReminderRepository,
        manifest: HistoricalMigrationManifest
    ) {
        let messages = try! repository.fetchMessages()
        XCTAssertEqual(messages.count, 3)
        let draftProposal = messages.compactMap(\.proposal).first { $0.id == manifest.pendingDraftProposalID }
        XCTAssertEqual(draftProposal?.status, .pending)
        guard case let .create(draft) = draftProposal?.operations.first else {
            return XCTFail("The authentic M8 TaskDraft proposal did not decode")
        }
        XCTAssertEqual(draft.title, "Unapproved synthetic draft")
        let pending = messages.compactMap(\.proposal).first { $0.id == manifest.pendingProposalID }
        XCTAssertEqual(pending?.status, .pending)
        let executing = messages.compactMap(\.proposal).first { $0.id == manifest.executingProposalID }
        XCTAssertEqual(executing?.status, .executing, "Reading M8 state must not replay an interrupted proposal")
        let session = try! repository.fetchSession()
        XCTAssertEqual(session.focusedTaskID, manifest.focusedTaskID)
        XCTAssertEqual(session.activeClarification?.id, manifest.clarificationID)
        XCTAssertEqual(session.activeClarification?.candidates.map(\.id), manifest.clarificationCandidateIDs)

        let reminders = try! reminderRepository.fetchReminders().sorted { $0.id.uuidString < $1.id.uuidString }
        XCTAssertEqual(reminders.count, manifest.reminders.count)
        for reminder in reminders {
            let expected = try! XCTUnwrap(manifest.reminders.first { $0.id == reminder.id })
            XCTAssertEqual(reminder.taskID, expected.taskID)
            XCTAssertEqual(reminder.isEnabled, expected.isEnabled)
            XCTAssertEqual(reminder.status.rawValue, expected.status)
            XCTAssertEqual(reminder.fixtureScheduleDescription, expected.schedule)
            XCTAssertEqual(reminder.lastSchedulingError, expected.lastSchedulingError)
            XCTAssertEqual(reminder.scheduledFingerprint, expected.scheduledFingerprint)
            XCTAssertEqual(reminder.updatedAt, expected.updatedAt)
        }
        let settings = try! reminderRepository.fetchSettings()
        XCTAssertEqual(settings.morningEnabled, manifest.reviewSettings.morningEnabled)
        XCTAssertEqual(settings.morningTime.hour, manifest.reviewSettings.morningHour)
        XCTAssertEqual(settings.morningTime.minute, manifest.reviewSettings.morningMinute)
        XCTAssertEqual(settings.eveningEnabled, manifest.reviewSettings.eveningEnabled)
        XCTAssertEqual(settings.eveningTime.hour, manifest.reviewSettings.eveningHour)
        XCTAssertEqual(settings.eveningTime.minute, manifest.reviewSettings.eveningMinute)
        XCTAssertEqual(settings.includeTaskTitles, manifest.reviewSettings.includeTaskTitles)
    }
}

private extension LocalReminder {
    var fixtureScheduleDescription: String {
        switch schedule {
        case let .oneTime(fireDate, timeZoneIdentifier): "oneTime|\(fireDate.timeIntervalSince1970)|\(timeZoneIdentifier)"
        case let .daily(time): "daily|\(time.hour)|\(time.minute)"
        case let .weekly(weekday, time): "weekly|\(weekday)|\(time.hour)|\(time.minute)"
        case let .weekdays(weekdays, time): "weekdays|\(weekdays.map(String.init).joined(separator: ","))|\(time.hour)|\(time.minute)"
        }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

