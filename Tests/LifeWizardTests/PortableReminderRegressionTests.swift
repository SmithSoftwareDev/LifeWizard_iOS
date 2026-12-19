import Foundation
import XCTest
@testable import LifeWizard

private enum ReminderFixtureError: Error {
    case unavailable
}

/// Foundation-only regression coverage for durable reminder intent and native
/// reconciliation. Production ReminderService and ReminderSchedulePlanner own
/// all scheduling decisions; these fixtures only model storage and the native
/// notification boundary.
@MainActor
final class PortableReminderRegressionTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 60_000_000)

    func testPrivacyScrubsTitleBearingRequestWhenTaskReadFails() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000101", title: "Private client call")
        let reminder = try makeDailyReminder(taskID: task.id, hour: 8)
        let tasks = ReminderTestTaskRepository(tasks: [task])
        tasks.failReads = true
        let reminders = ReminderTestReminderRepository(reminders: [reminder])
        let center = ReminderTestNotificationCenter()
        let titled = try XCTUnwrap(ReminderSchedulePlanner().requests(
            for: reminder, taskTitle: task.title, includeTaskTitle: true, now: now
        ).first)
        center.pendingIdentifiers = [titled.identifier, "unrelated.notification"]
        center.requestsByIdentifier[titled.identifier] = titled
        let service = ReminderService(repository: reminders, taskRepository: tasks, notificationCenter: center)

        let outcome = await service.reconcile(now: now)

        XCTAssertTrue(outcome.privacyVerified)
        XCTAssertFalse(center.pendingIdentifiers.contains(titled.identifier))
        XCTAssertTrue(center.pendingIdentifiers.contains("unrelated.notification"))
        XCTAssertEqual(reminders.reminders, [reminder])
    }

    func testUnverifiableOrUnremovableRequestIsNotReportedAsPrivacyClean() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000102", title: "Unverifiable")
        var reminder = try makeDailyReminder(taskID: task.id, hour: 8)
        reminder.isEnabled = false
        reminder.status = .disabled
        let identifier = ReminderSchedulePlanner().requestIdentifier(reminderID: reminder.id)
        let center = ReminderTestNotificationCenter()
        center.pendingIdentifiers = [identifier, "unrelated.notification"]
        center.ignoredRemovalIdentifiers = [identifier]
        let service = ReminderService(
            repository: ReminderTestReminderRepository(reminders: [reminder]),
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let outcome = await service.reconcile(now: now)

        XCTAssertFalse(outcome.privacyVerified)
        XCTAssertFalse(outcome.verifiedAbsentReminderIDs.contains(reminder.id))
        XCTAssertTrue(center.pendingIdentifiers.contains(identifier))
        XCTAssertTrue(center.pendingIdentifiers.contains("unrelated.notification"))
    }

    func testPartialWeekdaySchedulingStaysFailedUntilEveryRequestIsVerified() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000103", title: "Weekday planning")
        let reminder = LocalReminder(
            id: uuid("00000000-0000-0000-0000-000000000203"),
            taskID: task.id,
            schedule: .weekdays(weekdays: [2, 4], time: try ReminderTime(hour: 8, minute: 0)),
            updatedAt: now
        )
        let reminders = ReminderTestReminderRepository(reminders: [reminder])
        let center = ReminderTestNotificationCenter()
        center.failOnAddAttempt = 2
        let service = ReminderService(
            repository: reminders,
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let first = await service.reconcile(now: now)
        XCTAssertFalse(first.taskRemindersVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .failed)
        XCTAssertEqual(center.pendingIdentifiers.count, 1)

        center.failOnAddAttempt = nil
        let recovered = await service.reconcile(now: now.addingTimeInterval(1))
        XCTAssertTrue(recovered.taskRemindersVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .scheduled)
        XCTAssertEqual(center.pendingIdentifiers.count, 2)
    }

    func testLateObsoleteNativeAddConvergesOnNewerReminderIntent() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000104", title: "Updated daily reminder")
        let initial = try makeDailyReminder(taskID: task.id, hour: 8)
        let reminders = ReminderTestReminderRepository(reminders: [initial])
        let center = ReminderTestNotificationCenter()
        center.suspendNextAdd = true
        let service = ReminderService(
            repository: reminders,
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let running = Task { await service.reconcile(now: now) }
        defer { center.resumeSuspendedAdd() }
        await center.waitForSuspendedAdd()
        let updated = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))),
            at: now.addingTimeInterval(1)
        )
        center.resumeSuspendedAdd()
        let outcome = await running.value

        let expected = try XCTUnwrap(ReminderSchedulePlanner().requests(
            for: updated, taskTitle: task.title, includeTaskTitle: false, now: now.addingTimeInterval(2)
        ).first)
        XCTAssertTrue(outcome.isSettled)
        XCTAssertEqual(try service.reminder(for: task.id)?.schedule, updated.schedule)
        XCTAssertEqual(center.requestsByIdentifier[expected.identifier], expected)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .scheduled)
    }

    func testLateFailedGenerationCannotOverwriteNewerReminderIntent() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000105", title: "Generation race")
        let initial = try makeDailyReminder(taskID: task.id, hour: 8)
        let reminders = ReminderTestReminderRepository(reminders: [initial])
        let center = ReminderTestNotificationCenter()
        center.suspendNextAdd = true
        center.failSuspendedAddAfterResume = true
        let service = ReminderService(
            repository: reminders,
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let running = Task { await service.reconcile(now: now) }
        defer { center.resumeSuspendedAdd() }
        await center.waitForSuspendedAdd()
        let updated = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 10, minute: 0))),
            at: now.addingTimeInterval(1)
        )
        center.resumeSuspendedAdd()
        _ = await running.value

        let persisted = try XCTUnwrap(service.reminder(for: task.id))
        XCTAssertEqual(persisted.schedule, updated.schedule)
        XCTAssertEqual(persisted.status, .scheduled)
        XCTAssertNil(persisted.lastSchedulingError)
    }

    func testOverlappingReconciliationWaitsForVerifiedCurrentPass() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000110", title: "Coalesced editor verification")
        let reminder = try makeDailyReminder(taskID: task.id, hour: 8)
        let center = ReminderTestNotificationCenter()
        center.suspendNextAdd = true
        let service = ReminderService(
            repository: ReminderTestReminderRepository(reminders: [reminder]),
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let first = Task { await service.reconcile(now: now) }
        defer { center.resumeSuspendedAdd() }
        await center.waitForSuspendedAdd()
        let second = Task { await service.reconcile(now: now.addingTimeInterval(1)) }
        // Give the second MainActor task a turn while the first pass remains
        // suspended. The old behavior returned `.stillProcessing` here.
        await Task.yield()
        center.resumeSuspendedAdd()

        let firstOutcome = await first.value
        let secondOutcome = await second.value
        XCTAssertTrue(firstOutcome.isSettled)
        XCTAssertTrue(secondOutcome.isSettled)
        XCTAssertTrue(secondOutcome.taskRemindersVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .scheduled)
    }

    func testNativeFailureChangesOnlyDerivedStatusNotDurableIntent() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000106", title: "Durable intent")
        let reminder = try makeDailyReminder(taskID: task.id, hour: 8)
        let reminders = ReminderTestReminderRepository(reminders: [reminder])
        let center = ReminderTestNotificationCenter()
        center.failOnAddAttempt = 1
        let service = ReminderService(
            repository: reminders,
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let outcome = await service.reconcile(now: now)
        let persisted = try XCTUnwrap(service.reminder(for: task.id))

        XCTAssertFalse(outcome.taskRemindersVerified)
        XCTAssertEqual(persisted.status, .failed)
        XCTAssertEqual(persisted.schedule, reminder.schedule)
        XCTAssertEqual(persisted.isEnabled, reminder.isEnabled)
        XCTAssertEqual(persisted.updatedAt, reminder.updatedAt)
    }

    func testAuthorizationAndCapacityFailuresRecoverWithoutFalseSuccess() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000107", title: "Capacity retry")
        let reminder = try makeDailyReminder(taskID: task.id, hour: 8)
        let reminders = ReminderTestReminderRepository(reminders: [reminder])
        let center = ReminderTestNotificationCenter()
        center.authorization = .denied
        let service = ReminderService(
            repository: reminders,
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center
        )

        let denied = await service.reconcile(now: now)
        XCTAssertFalse(denied.taskRemindersVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .pendingPermission)
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)

        center.authorization = .authorized
        center.pendingIdentifiers = Set((0..<64).map { "other.\($0)" })
        let full = await service.reconcile(now: now.addingTimeInterval(1))
        XCTAssertFalse(full.taskRemindersVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .failed)
        XCTAssertEqual(center.addedRequests.count, 0)

        center.pendingIdentifiers = []
        let recovered = await service.reconcile(now: now.addingTimeInterval(2))
        XCTAssertTrue(recovered.taskRemindersVerified)
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .scheduled)
        XCTAssertEqual(center.pendingIdentifiers.count, 1)
    }

    func testEditorRejectsChangedOrDeletedIntentAfterSuspendedAuthorization() async throws {
        for scenario in ["changed", "deleted"] {
            let task = try makeTask("00000000-0000-0000-0000-000000000108", title: "Editor race \(scenario)")
            let original = try makeDailyReminder(taskID: task.id, hour: 8)
            let reminders = ReminderTestReminderRepository(reminders: [original])
            let center = ReminderTestNotificationCenter()
            center.authorization = .notDetermined
            center.suspendNextAuthorization = true
            let service = ReminderService(
                repository: reminders,
                taskRepository: ReminderTestTaskRepository(tasks: [task]),
                notificationCenter: center
            )

            let running = Task {
                try await service.saveEditorReminder(
                    taskID: task.id,
                    draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 9, minute: 0))),
                    expectedReminder: .present(ReminderIntentSnapshot(original)),
                    at: now.addingTimeInterval(2)
                )
            }
            defer { center.resumeSuspendedAuthorization() }
            await center.waitForSuspendedAuthorization()
            if scenario == "changed" {
                _ = try service.saveReminder(
                    taskID: task.id,
                    draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 10, minute: 0))),
                    at: now.addingTimeInterval(1)
                )
            } else {
                try reminders.delete(id: original.id)
            }
            let expected = try service.reminder(for: task.id)
            center.resumeSuspendedAuthorization()
            do {
                _ = try await running.value
                XCTFail("A stale editor operation must not write: \(scenario)")
            } catch {
                XCTAssertEqual(error as? ReminderValidationError, .staleIntent)
            }
            XCTAssertEqual(try service.reminder(for: task.id), expected)
            XCTAssertTrue(center.addedRequests.isEmpty)
        }
    }

    func testDisabledDeletedAndOrphanedRemindersAreRemoved() async throws {
        let task = try makeTask("00000000-0000-0000-0000-000000000109", title: "Cleanup reminder")
        let taskRepository = ReminderTestTaskRepository(tasks: [task])
        let reminders = ReminderTestReminderRepository(reminders: [])
        let center = ReminderTestNotificationCenter()
        let service = ReminderService(repository: reminders, taskRepository: taskRepository, notificationCenter: center)
        let enabled = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now
        )
        _ = await service.reconcile(now: now)
        let identifier = ReminderSchedulePlanner().requestIdentifier(reminderID: enabled.id)
        XCTAssertTrue(center.pendingIdentifiers.contains(identifier))

        _ = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(isEnabled: false, schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now.addingTimeInterval(1)
        )
        _ = await service.reconcile(now: now.addingTimeInterval(1))
        XCTAssertFalse(center.pendingIdentifiers.contains(identifier))

        _ = try service.saveReminder(
            taskID: task.id,
            draft: ReminderDraft(schedule: .daily(time: try ReminderTime(hour: 8, minute: 0))),
            at: now.addingTimeInterval(2)
        )
        _ = await service.reconcile(now: now.addingTimeInterval(2))
        taskRepository.tasks = []
        _ = await service.reconcile(now: now.addingTimeInterval(3))
        XCTAssertEqual(try service.reminder(for: task.id)?.status, .cancelled)
        XCTAssertFalse(center.pendingIdentifiers.contains(identifier))

        center.pendingIdentifiers.insert("\(ReminderSchedulePlanner.namespace).orphaned")
        _ = await service.reconcile(now: now.addingTimeInterval(4))
        XCTAssertFalse(center.pendingIdentifiers.contains("\(ReminderSchedulePlanner.namespace).orphaned"))
    }

    func testDatedScriptureMorningHorizonIncludesExactVersesAndPreservesOtherReminders() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 10, hour: 7))!
        let task = try makeTask("00000000-0000-0000-0000-000000000120", title: "Keep task reminder")
        let reminder = try makeDailyReminder(taskID: task.id, hour: 8)
        let settings = DailyReviewSettings(
            morningEnabled: true,
            morningTime: try ReminderTime(hour: 9, minute: 0),
            eveningEnabled: true,
            eveningTime: try ReminderTime(hour: 18, minute: 0)
        )
        let center = ReminderTestNotificationCenter()
        let scripture = try KJVScriptureService()
        let service = ReminderService(
            repository: ReminderTestReminderRepository(reminders: [reminder], settings: settings),
            taskRepository: ReminderTestTaskRepository(tasks: [task]),
            notificationCenter: center,
            scriptureProvider: scripture
        )

        let outcome = await service.reconcile(now: now)

        XCTAssertTrue(outcome.reviewsVerified)
        XCTAssertTrue(outcome.taskRemindersVerified)
        let dated = center.addedRequests.filter { $0.identifier.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix) }
        XCTAssertEqual(dated.count, ReminderSchedulePlanner.scriptureHorizonDays)
        XCTAssertNil(center.requestsByIdentifier[ReminderSchedulePlanner.morningReviewIdentifier])
        XCTAssertNotNil(center.requestsByIdentifier[ReminderSchedulePlanner.eveningReviewIdentifier])
        XCTAssertNotNil(center.requestsByIdentifier[ReminderSchedulePlanner().requestIdentifier(reminderID: reminder.id)])
        for request in dated {
            guard case let .calendar(components, repeats) = request.trigger else {
                return XCTFail("Expected a calendar trigger")
            }
            XCTAssertFalse(repeats)
            let date = calendar.date(from: DateComponents(
                timeZone: calendar.timeZone,
                year: components.year,
                month: components.month,
                day: components.day,
                hour: components.hour,
                minute: components.minute
            ))!
            let expected = try scripture.scripture(for: date, calendar: calendar)
            XCTAssertEqual(request.identifier, ReminderSchedulePlanner.morningScriptureIdentifierPrefix + expected.localDateKey)
            XCTAssertEqual(request.title, "LifeWizard — Daily Scripture")
            XCTAssertEqual(request.body, "“\(expected.verse.text)”\n\(expected.verse.reference.displayName) — KJV")
        }
    }

    func testScriptureMorningReviewsRespectPermissionAndCapacityThenRecover() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 10, hour: 7))!
        let settings = DailyReviewSettings(morningEnabled: true, morningTime: try ReminderTime(hour: 9, minute: 0))
        let center = ReminderTestNotificationCenter()
        center.authorization = .denied
        let service = ReminderService(
            repository: ReminderTestReminderRepository(reminders: [], settings: settings),
            taskRepository: ReminderTestTaskRepository(tasks: []),
            notificationCenter: center,
            scriptureProvider: try KJVScriptureService()
        )

        let denied = await service.reconcile(now: now)
        XCTAssertFalse(denied.reviewsVerified)
        XCTAssertTrue(center.pendingIdentifiers.isEmpty)

        center.authorization = .authorized
        center.pendingIdentifiers = Set((0..<64).map { "other.\($0)" })
        let full = await service.reconcile(now: now.addingTimeInterval(1))
        XCTAssertFalse(full.reviewsVerified)
        XCTAssertTrue(center.addedRequests.isEmpty)

        center.pendingIdentifiers = []
        let recovered = await service.reconcile(now: now.addingTimeInterval(2))
        XCTAssertTrue(recovered.reviewsVerified)
        XCTAssertEqual(center.pendingIdentifiers.filter { $0.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix) }.count, ReminderSchedulePlanner.scriptureHorizonDays)
    }

    func testScriptureReviewReplacementRemovesLegacyRequestAndCanReturnToGenericMorningReview() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 10, hour: 7))!
        let enabled = DailyReviewSettings(morningEnabled: true, morningTime: try ReminderTime(hour: 9, minute: 0))
        let center = ReminderTestNotificationCenter()
        center.pendingIdentifiers = [ReminderSchedulePlanner.morningReviewIdentifier]
        let service = ReminderService(
            repository: ReminderTestReminderRepository(reminders: [], settings: enabled),
            taskRepository: ReminderTestTaskRepository(tasks: []),
            notificationCenter: center,
            scriptureProvider: try KJVScriptureService()
        )

        let first = await service.reconcile(now: now)
        XCTAssertTrue(first.reviewsVerified)
        XCTAssertFalse(center.pendingIdentifiers.contains(ReminderSchedulePlanner.morningReviewIdentifier))
        XCTAssertEqual(center.pendingIdentifiers.filter { $0.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix) }.count, ReminderSchedulePlanner.scriptureHorizonDays)

        let genericSettings = DailyReviewSettings(
            morningEnabled: true,
            morningTime: try ReminderTime(hour: 9, minute: 0),
            dailyScriptureEnabled: false
        )
        _ = try await service.updateReviewSettings(genericSettings)
        let generic = await service.reconcile(now: now.addingTimeInterval(1))
        XCTAssertTrue(generic.reviewsVerified)
        XCTAssertTrue(center.pendingIdentifiers.contains(ReminderSchedulePlanner.morningReviewIdentifier))
        XCTAssertFalse(center.pendingIdentifiers.contains { $0.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix) })
    }

    func testScriptureReviewPartialAddRecoversWithoutTouchingTaskData() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 10, hour: 7))!
        let task = try makeTask("00000000-0000-0000-0000-000000000121", title: "Unchanged task")
        let tasks = ReminderTestTaskRepository(tasks: [task])
        let center = ReminderTestNotificationCenter()
        center.failOnAddAttempt = 3
        let service = ReminderService(
            repository: ReminderTestReminderRepository(reminders: [], settings: DailyReviewSettings(morningEnabled: true, morningTime: try ReminderTime(hour: 9, minute: 0))),
            taskRepository: tasks,
            notificationCenter: center,
            scriptureProvider: try KJVScriptureService()
        )

        let failed = await service.reconcile(now: now)
        XCTAssertFalse(failed.reviewsVerified)
        XCTAssertEqual(tasks.tasks, [task])
        center.failOnAddAttempt = nil
        let recovered = await service.reconcile(now: now.addingTimeInterval(1))
        XCTAssertTrue(recovered.reviewsVerified)
        XCTAssertEqual(tasks.tasks, [task])
        XCTAssertEqual(center.pendingIdentifiers.filter { $0.hasPrefix(ReminderSchedulePlanner.morningScriptureIdentifierPrefix) }.count, ReminderSchedulePlanner.scriptureHorizonDays)
    }

    private func makeTask(_ id: String, title: String) throws -> LifeTask {
        try LifeTask(id: uuid(id), draft: TaskDraft(id: uuid(id), title: title), createdAt: now)
    }

    private func makeDailyReminder(taskID: UUID, hour: Int) throws -> LocalReminder {
        LocalReminder(taskID: taskID, schedule: .daily(time: try ReminderTime(hour: hour, minute: 0)), updatedAt: now)
    }

    private func uuid(_ value: String) -> UUID {
        UUID(uuidString: value)!
    }
}

private enum ReminderTestStorageError: Error {
    case unavailable
}

@MainActor
private final class ReminderTestTaskRepository: TaskRepository {
    var tasks: [LifeTask]
    var failReads = false

    init(tasks: [LifeTask]) {
        self.tasks = tasks
    }

    func fetchTasks() throws -> [LifeTask] {
        if failReads { throw ReminderTestStorageError.unavailable }
        return tasks
    }

    func fetchTask(id: UUID) throws -> LifeTask {
        if failReads { throw ReminderTestStorageError.unavailable }
        guard let task = tasks.first(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        return task
    }

    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? { nil }

    func save(_ task: LifeTask) throws { replace(task) }
    func save(_ tasks: [LifeTask]) throws {
        for task in tasks { replace(task) }
    }
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        for task in tasks { replace(task) }
    }
    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        for task in tasks { replace(task) }
    }

    func delete(id: UUID) throws {
        guard tasks.contains(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        tasks.removeAll { $0.id == id }
    }

    private func replace(_ task: LifeTask) {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) { tasks[index] = task }
        else { tasks.append(task) }
    }
}

@MainActor
final class ReminderTestReminderRepository: ReminderRepository {
    var reminders: [LocalReminder]
    var settings: DailyReviewSettings
    var failWrites = false

    init(reminders: [LocalReminder], settings: DailyReviewSettings = DailyReviewSettings()) {
        self.reminders = reminders
        self.settings = settings
    }

    func fetchReminders() throws -> [LocalReminder] { reminders }

    func save(_ reminder: LocalReminder) throws {
        if failWrites { throw ReminderFixtureError.unavailable }
        if let index = reminders.firstIndex(where: { $0.id == reminder.id }) { reminders[index] = reminder }
        else { reminders.append(reminder) }
    }

    func delete(id: UUID) throws { reminders.removeAll { $0.id == id } }
    func delete(taskID: UUID) throws { reminders.removeAll { $0.taskID == taskID } }
    func fetchSettings() throws -> DailyReviewSettings { settings }
    func saveSettings(_ settings: DailyReviewSettings) throws { self.settings = settings }
}

@MainActor
final class ReminderTestNotificationCenter: LocalNotificationCenterClient {
    var authorization: NotificationAuthorization = .authorized
    var pendingIdentifiers: Set<String> = []
    var requestsByIdentifier: [String: PlannedNotificationRequest] = [:]
    var addedRequests: [PlannedNotificationRequest] = []
    var failOnAddAttempt: Int?
    var ignoredRemovalIdentifiers: Set<String> = []
    var suspendNextAdd = false
    var failSuspendedAddAfterResume = false
    var suspendNextAuthorization = false
    private var addAttempts = 0
    private var didSuspendAdd = false
    private var didSuspendAuthorization = false
    private var suspendedAdd: CheckedContinuation<Void, Never>?
    private var addStarted: CheckedContinuation<Void, Never>?
    private var suspendedAuthorization: CheckedContinuation<Void, Never>?
    private var authorizationStarted: CheckedContinuation<Void, Never>?

    func authorizationStatus() async -> NotificationAuthorization { authorization }

    func requestAuthorization() async throws -> NotificationAuthorization {
        if suspendNextAuthorization {
            suspendNextAuthorization = false
            didSuspendAuthorization = true
            authorizationStarted?.resume()
            authorizationStarted = nil
            await withCheckedContinuation { suspendedAuthorization = $0 }
        }
        authorization = .authorized
        return authorization
    }

    func pendingRequestIdentifiers() async -> Set<String> { pendingIdentifiers }

    func pendingRequests() async -> [PlannedNotificationRequest] {
        Array(requestsByIdentifier.values)
    }

    func add(_ request: PlannedNotificationRequest) async throws {
        addAttempts += 1
        if suspendNextAdd {
            suspendNextAdd = false
            didSuspendAdd = true
            addStarted?.resume()
            addStarted = nil
            await withCheckedContinuation { suspendedAdd = $0 }
            if failSuspendedAddAfterResume {
                failSuspendedAddAfterResume = false
                throw ReminderTestStorageError.unavailable
            }
        }
        if failOnAddAttempt == addAttempts { throw ReminderTestStorageError.unavailable }
        addedRequests.append(request)
        pendingIdentifiers.insert(request.identifier)
        requestsByIdentifier[request.identifier] = request
    }

    func removePendingRequests(withIdentifiers identifiers: [String]) {
        let removable = identifiers.filter { !ignoredRemovalIdentifiers.contains($0) }
        pendingIdentifiers.subtract(removable)
        for identifier in removable { requestsByIdentifier.removeValue(forKey: identifier) }
    }

    func waitForSuspendedAdd() async {
        if didSuspendAdd { return }
        await withCheckedContinuation { addStarted = $0 }
    }

    func resumeSuspendedAdd() {
        suspendedAdd?.resume()
        suspendedAdd = nil
    }

    func waitForSuspendedAuthorization() async {
        if didSuspendAuthorization { return }
        await withCheckedContinuation { authorizationStarted = $0 }
    }

    func resumeSuspendedAuthorization() {
        suspendedAuthorization?.resume()
        suspendedAuthorization = nil
    }
}
