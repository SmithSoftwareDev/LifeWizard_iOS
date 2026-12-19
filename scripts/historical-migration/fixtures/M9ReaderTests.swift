import Foundation
import SwiftData
import XCTest
import CryptoKit
@testable import LifeWizard

/// This file is copied only into a temporary checkout at the exact M9 source
/// revision. Each XCTest invocation is a separate process.
@MainActor
final class HistoricalM9ReaderTests: XCTestCase {
    func testReadM8FixtureAndPersistOrganization() throws {
        let manifest = try HistoricalFixtureEnvironment.read()
        XCTAssertEqual(manifest.schema, 1)
        let store = try repositories()
        let taskService = store.taskService
        let conversationRepository = store.conversationRepository
        let reminderRepository = store.reminderRepository
        let tasks = try taskService.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }
        assertOriginalState(tasks: tasks, manifest: manifest)
        try assertSeriesAndBlobs(context: store.context, manifest: manifest)
        assertConversationAndReminders(
            repository: conversationRepository,
            reminderRepository: reminderRepository,
            manifest: manifest
        )

        let original = try XCTUnwrap(tasks.first { $0.id == manifest.organizationMutationTaskID })
        XCTAssertEqual(original.organization, .inbox)
        let mutationDate = Date(timeIntervalSince1970: 1_704_240_000)
        let moved = try taskService.setOrganization(.now, for: original, at: mutationDate)
        XCTAssertEqual(moved.organization, .now)
        XCTAssertEqual(moved.modifiedAt, mutationDate)
        XCTAssertEqual(moved.title, original.title)
        XCTAssertEqual(moved.recurrenceSeriesID, original.recurrenceSeriesID)
        XCTAssertEqual(moved.dependencyIDs, original.dependencyIDs)
        var expected = original
        expected.organization = .now
        expected.modifiedAt = mutationDate
        XCTAssertEqual(moved, expected, "Organization may change only location and modifiedAt")
        let legacyID = try XCTUnwrap(manifest.recurrenceFreshLegacyID)
        let legacyOccurrence = try XCTUnwrap(tasks.first { $0.id == legacyID })
        let organizedOccurrence = try taskService.setOrganization(.now, for: legacyOccurrence, at: mutationDate)
        var expectedOccurrence = legacyOccurrence
        expectedOccurrence.organization = .now
        expectedOccurrence.modifiedAt = mutationDate
        XCTAssertEqual(organizedOccurrence, expectedOccurrence, "Organizing an authentic M8 occurrence must not infer advancement history")
        try assertSeriesAndBlobs(context: store.context, manifest: manifest)
    }

    func testReopenMigratedStoreAfterOrganizationEdit() throws {
        let manifest = try HistoricalFixtureEnvironment.read()
        let store = try repositories()
        let taskService = store.taskService
        let conversationRepository = store.conversationRepository
        let reminderRepository = store.reminderRepository
        let tasks = try taskService.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }
        XCTAssertEqual(tasks.count, manifest.tasks.count)
        try assertSeriesAndBlobs(context: store.context, manifest: manifest)
        let changed = try XCTUnwrap(tasks.first { $0.id == manifest.organizationMutationTaskID })
        XCTAssertEqual(changed.organization, .now)
        XCTAssertEqual(changed.modifiedAt, Date(timeIntervalSince1970: 1_704_240_000))
        assertTask(changed, matches: try XCTUnwrap(manifest.tasks.first { $0.id == changed.id }), ignoringModifiedAt: true)
        let legacyID = try XCTUnwrap(manifest.recurrenceFreshLegacyID)
        for task in tasks where task.id != changed.id {
            let wasOrganized = task.id == legacyID
            XCTAssertEqual(task.organization, wasOrganized ? .now : .inbox)
            if wasOrganized { XCTAssertEqual(task.modifiedAt, changed.modifiedAt) }
            assertTask(task, matches: try XCTUnwrap(manifest.tasks.first { $0.id == task.id }), ignoringModifiedAt: wasOrganized)
        }
        assertConversationAndReminders(
            repository: conversationRepository,
            reminderRepository: reminderRepository,
            manifest: manifest
        )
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
            XCTAssertEqual(task.organization, .inbox, "M8 rows must map to Inbox without a write")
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
        XCTAssertNil(task.hasAdvancedRecurrence, "Reading or organizing M8 records must not infer advancement provenance")
    }

    private func assertSeriesAndBlobs(context: ModelContext, manifest: HistoricalMigrationManifest) throws {
        let expectedSeries = try XCTUnwrap(manifest.recurrenceSeries)
        let series = try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>())
        XCTAssertEqual(series.count, expectedSeries.count)
        for expected in expectedSeries {
            let actual = try XCTUnwrap(series.first { $0.id == expected.id })
            XCTAssertEqual(actual.isActive, expected.isActive)
            XCTAssertEqual(actual.modifiedAt, expected.modifiedAt)
        }
        var hashes: [String: String] = [:]
        for record in try context.fetch(FetchDescriptor<PersistedConversationMessage>()) {
            if let data = record.proposalData { hashes[record.id.uuidString] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        }
        let session = try XCTUnwrap(context.fetch(FetchDescriptor<PersistedConversationSession>()).first)
        hashes["session"] = SHA256.hash(data: session.contextData).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hashes, manifest.serializedBlobHashes)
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
        XCTAssertEqual(draft.organization, .inbox)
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
