import Foundation
import SwiftData
import XCTest
import CryptoKit
@testable import LifeWizard

/// This file is copied only into a temporary checkout at the M8 commit. It
/// must never be compiled beside an M9 model in the same test process.
@MainActor
final class HistoricalM8WriterTests: XCTestCase {
    func testWriteM8Fixture() throws {
        let storeURL = HistoricalFixtureEnvironment.storeURL
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let base = Date(timeIntervalSince1970: 1_704_067_200) // 2024-01-01 00:00:00 UTC
        let container = try TaskModelContainer.make(storeURL: storeURL)
        let context = ModelContext(container)
        let taskRepository = SwiftDataTaskRepository(context: context)
        let taskService = TaskService(repository: taskRepository)
        let conversationRepository = SwiftDataConversationRepository(context: context)
        let reminderRepository = SwiftDataReminderRepository(context: context)

        let project = try taskService.create(
            draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000101"),
                title: "Migration project",
                taskDescription: "Synthetic historical parent",
                priority: .high,
                notes: "Synthetic project note",
                estimatedDurationMinutes: 45,
                physicalEffort: .medium,
                mentalEffort: .high,
                requiresLeavingHome: false,
                requiresInteraction: false,
                isInterruptible: true
            ),
            at: base
        )
        let child = try taskService.create(
            draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000102"),
                title: "Draft report",
                dueDate: base.addingTimeInterval(86_400),
                priority: .urgent,
                parentTaskID: project.id,
                estimatedDurationMinutes: 20,
                physicalEffort: .low,
                mentalEffort: .high,
                requiresLeavingHome: false,
                requiresInteraction: false,
                isInterruptible: false
            ),
            at: base.addingTimeInterval(60)
        )
        let dependent = try taskService.create(
            draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000103"),
                title: "Send report",
                status: .waiting,
                scheduledStart: base.addingTimeInterval(7_200),
                priority: .normal,
                parentTaskID: project.id,
                dependencyIDs: [child.id],
                estimatedDurationMinutes: 10,
                physicalEffort: .low,
                mentalEffort: .medium,
                requiresLeavingHome: false,
                requiresInteraction: true,
                isInterruptible: true
            ),
            at: base.addingTimeInterval(120)
        )
        _ = try taskService.create(
            draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000104"),
                title: "Completed historical task",
                status: .completed,
                priority: .low,
                notes: "Synthetic completed task"
            ),
            at: base.addingTimeInterval(180)
        )

        let recurring = try taskService.create(
            draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000105"),
                title: "Daily series occurrence",
                scheduledStart: base.addingTimeInterval(3_600),
                recurrence: TaskRecurrence(frequency: .daily, interval: 1)
            ),
            at: base.addingTimeInterval(240)
        )
        _ = try taskService.setStatus(.completed, for: recurring, at: base.addingTimeInterval(3_660))

        let endedSeries = try taskService.create(
            draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000106"),
                title: "Ended weekly series",
                scheduledStart: base.addingTimeInterval(10_800),
                recurrence: TaskRecurrence(frequency: .weekly, interval: 2)
            ),
            at: base.addingTimeInterval(300)
        )
        _ = try taskService.endRecurrence(for: endedSeries, at: base.addingTimeInterval(360))

        let recurrenceScenario = ProcessInfo.processInfo.environment["LIFEWIZARD_RECURRENCE_FIXTURE"] == "1"
        if recurrenceScenario {
            let ambiguous = try taskService.create(draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000107"),
                title: "Legacy deleted successor", scheduledStart: base,
                recurrence: TaskRecurrence(frequency: .daily, interval: 1)
            ), at: base)
            let completed = try taskService.setStatus(.completed, for: ambiguous, at: base.addingTimeInterval(60))
            let child = try XCTUnwrap(taskService.allTasks().first { $0.id != ambiguous.id && $0.recurrenceSeriesID == ambiguous.recurrenceSeriesID })
            try taskService.delete(child)
            _ = try taskService.setStatus(.pending, for: completed, at: base.addingTimeInterval(120))
            _ = try taskService.create(draft: TaskDraft(
                id: id("00000000-0000-0000-0000-000000000108"),
                title: "Legacy first-time occurrence", scheduledStart: base,
                recurrence: TaskRecurrence(frequency: .weekly, interval: 2)
            ), at: base)
        }

        let enabledReminder = LocalReminder(
            id: id("00000000-0000-0000-0000-000000000201"),
            taskID: child.id,
            schedule: .oneTime(
                fireDate: base.addingTimeInterval(172_800),
                timeZoneIdentifier: "GMT"
            ),
            status: .scheduled,
            scheduledFingerprint: "synthetic-enabled-reminder",
            updatedAt: base.addingTimeInterval(420)
        )
        let disabledReminder = LocalReminder(
            id: id("00000000-0000-0000-0000-000000000202"),
            taskID: dependent.id,
            isEnabled: false,
            schedule: .daily(time: try ReminderTime(hour: 9, minute: 30)),
            status: .disabled,
            lastSchedulingError: "Synthetic disabled reminder",
            updatedAt: base.addingTimeInterval(480)
        )
        try reminderRepository.save(enabledReminder)
        try reminderRepository.save(disabledReminder)
        let reviewSettings = DailyReviewSettings(
            morningEnabled: true,
            morningTime: try ReminderTime(hour: 8, minute: 15),
            eveningEnabled: true,
            eveningTime: try ReminderTime(hour: 19, minute: 45),
            includeTaskTitles: false
        )
        try reminderRepository.saveSettings(reviewSettings)

        let clarification = ConversationClarification(
            id: id("00000000-0000-0000-0000-000000000301"),
            sourceText: "Mark report complete",
            intent: .complete,
            candidates: [ClarificationCandidate(task: child), ClarificationCandidate(task: dependent)],
            createdAt: base.addingTimeInterval(540)
        )
        let session = CapacityContext(
            physicalEnergy: .medium,
            mentalCapacity: .low,
            leavingHomePermitted: false,
            interactionPermitted: true,
            availableMinutes: 30,
            interruptionLikely: true,
            isPaused: false,
            focusedTaskID: child.id,
            activeClarification: clarification
        )
        let pendingProposal = ConversationProposal(
            id: id("00000000-0000-0000-0000-000000000401"),
            sourceText: "Make Draft report high priority",
            createdAt: base.addingTimeInterval(600),
            status: .pending,
            operations: [
                .updatePriority(
                    taskID: child.id,
                    title: child.title,
                    priority: .high,
                    expectedPriority: child.priority,
                    expectedModifiedAt: child.modifiedAt
                )
            ]
        )
        try conversationRepository.save(
            ConversationMessage(
                id: id("00000000-0000-0000-0000-000000000501"),
                role: .assistant,
                content: "Synthetic pending proposal",
                createdAt: base.addingTimeInterval(600),
                proposal: pendingProposal
            ),
            session: session
        )
        let executingProposal = ConversationProposal(
            id: id("00000000-0000-0000-0000-000000000402"),
            sourceText: "Synthetic interrupted completion",
            createdAt: base.addingTimeInterval(660),
            status: .executing,
            operations: [
                .complete(
                    taskID: dependent.id,
                    title: dependent.title,
                    expectedStatus: dependent.status,
                    expectedModifiedAt: dependent.modifiedAt
                )
            ]
        )
        try conversationRepository.save(
            ConversationMessage(
                id: id("00000000-0000-0000-0000-000000000502"),
                role: .assistant,
                content: "Synthetic executing checkpoint",
                createdAt: base.addingTimeInterval(660),
                proposal: executingProposal
            )
        )

        if recurrenceScenario {
            // Encoded by M8's real typed TaskDraft serializer, not handwritten
            // JSON or a destination-created compatibility approximation.
            try conversationRepository.save(ConversationMessage(
                id: id("00000000-0000-0000-0000-000000000503"), role: .assistant,
                content: "Synthetic draft proposal", createdAt: base.addingTimeInterval(720),
                proposal: ConversationProposal(
                    id: id("00000000-0000-0000-0000-000000000403"),
                    sourceText: "Add synthetic draft", createdAt: base.addingTimeInterval(720),
                    operations: [.create(draft: TaskDraft(id: id("00000000-0000-0000-0000-000000000109"), title: "Unapproved synthetic draft"))]
                )
            ))
        }

        let tasks = try taskService.allTasks().sorted { $0.id.uuidString < $1.id.uuidString }
        XCTAssertEqual(tasks.count, recurrenceScenario ? 9 : 7)
        XCTAssertTrue(tasks.contains { $0.id != recurring.id && $0.recurrenceSeriesID == recurring.recurrenceSeriesID && $0.status == .pending })
        var manifest = HistoricalMigrationManifest(
            schema: 1,
            sourceRevision: HistoricalFixtureEnvironment.sourceRevision,
            tasks: tasks.map(HistoricalTaskManifest.init),
            reminders: try reminderRepository.fetchReminders().sorted { $0.id.uuidString < $1.id.uuidString }.map(HistoricalReminderManifest.init),
            reviewSettings: HistoricalReviewSettingsManifest(reviewSettings),
            pendingProposalID: pendingProposal.id,
            executingProposalID: executingProposal.id,
            clarificationID: clarification.id,
            clarificationCandidateIDs: clarification.candidates.map(\.id),
            focusedTaskID: child.id,
            organizationMutationTaskID: child.id
        )
        if recurrenceScenario {
            manifest.pendingDraftProposalID = id("00000000-0000-0000-0000-000000000403")
            manifest.recurrenceProvenSourceID = recurring.id
            manifest.recurrenceAmbiguousSourceID = id("00000000-0000-0000-0000-000000000107")
            manifest.recurrenceFreshLegacyID = id("00000000-0000-0000-0000-000000000108")
            manifest.recurrenceSeries = try context.fetch(FetchDescriptor<PersistedRecurrenceSeries>()).map {
                HistoricalSeriesManifest(id: $0.id, isActive: $0.isActive, modifiedAt: $0.modifiedAt)
            }
            var hashes: [String: String] = [:]
            for record in try context.fetch(FetchDescriptor<PersistedConversationMessage>()) {
                if let data = record.proposalData { hashes[record.id.uuidString] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
            }
            let sessionRecord = try XCTUnwrap(context.fetch(FetchDescriptor<PersistedConversationSession>()).first)
            hashes["session"] = SHA256.hash(data: sessionRecord.contextData).map { String(format: "%02x", $0) }.joined()
            manifest.serializedBlobHashes = hashes
        }
        try HistoricalFixtureEnvironment.write(manifest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))
    }

    private func id(_ rawValue: String) -> UUID {
        UUID(uuidString: rawValue)!
    }
}

private extension HistoricalTaskManifest {
    init(_ task: LifeTask) {
        id = task.id
        title = task.title
        taskDescription = task.taskDescription
        createdAt = task.createdAt
        modifiedAt = task.modifiedAt
        status = task.status.rawValue
        priority = task.priority.rawValue
        dueDate = task.dueDate
        scheduledStart = task.scheduledStart
        completedAt = task.completedAt
        notes = task.notes
        parentTaskID = task.parentTaskID
        dependencyIDs = task.dependencyIDs
        estimatedDurationMinutes = task.estimatedDurationMinutes
        physicalEffort = task.physicalEffort?.rawValue
        mentalEffort = task.mentalEffort?.rawValue
        requiresLeavingHome = task.requiresLeavingHome
        requiresInteraction = task.requiresInteraction
        isInterruptible = task.isInterruptible
        recurrenceFrequency = task.recurrence?.frequency.rawValue
        recurrenceInterval = task.recurrence?.interval
        recurrenceSeriesID = task.recurrenceSeriesID
        recurrenceAnchorDate = task.recurrenceAnchorDate
        recurrenceOccurrenceDate = task.recurrenceOccurrenceDate
        isRecurrenceSeriesActive = task.isRecurrenceSeriesActive
    }
}

private extension HistoricalReminderManifest {
    init(_ reminder: LocalReminder) {
        id = reminder.id
        taskID = reminder.taskID
        isEnabled = reminder.isEnabled
        status = reminder.status.rawValue
        schedule = reminder.fixtureScheduleDescription
        lastSchedulingError = reminder.lastSchedulingError
        scheduledFingerprint = reminder.scheduledFingerprint
        updatedAt = reminder.updatedAt
    }
}

private extension HistoricalReviewSettingsManifest {
    init(_ settings: DailyReviewSettings) {
        morningEnabled = settings.morningEnabled
        morningHour = settings.morningTime.hour
        morningMinute = settings.morningTime.minute
        eveningEnabled = settings.eveningEnabled
        eveningHour = settings.eveningTime.hour
        eveningMinute = settings.eveningTime.minute
        includeTaskTitles = settings.includeTaskTitles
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
