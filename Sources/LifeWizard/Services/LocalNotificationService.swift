import Foundation

struct NotificationCalendarComponents: Codable, Equatable, Sendable {
    var year: Int?
    var month: Int?
    var day: Int?
    var weekday: Int?
    var hour: Int?
    var minute: Int?
    var second: Int?
    var timeZoneIdentifier: String?
}

enum NotificationTriggerPlan: Codable, Equatable, Sendable {
    case calendar(NotificationCalendarComponents, repeats: Bool)
}

struct PlannedNotificationRequest: Codable, Equatable, Sendable {
    var identifier: String
    var title: String
    var body: String
    var trigger: NotificationTriggerPlan
}

/// Native acceptance and durable reminder intent are separate facts. A caller
/// that overlaps another reconciliation must keep its UI pending rather than
/// treating a returned call as proof that its generation was observed.
struct ReminderReconciliationOutcome: Equatable, Sendable {
    var isSettled: Bool
    var privacyVerified: Bool
    var reviewsVerified: Bool
    var taskRemindersVerified: Bool
    var errorDescription: String?
    /// Reminder rows whose entire native identifier set was observed absent.
    var verifiedAbsentReminderIDs: Set<UUID>

    init(
        isSettled: Bool,
        privacyVerified: Bool,
        reviewsVerified: Bool = true,
        taskRemindersVerified: Bool = true,
        errorDescription: String?,
        verifiedAbsentReminderIDs: Set<UUID> = []
    ) {
        self.isSettled = isSettled
        self.privacyVerified = privacyVerified
        self.reviewsVerified = reviewsVerified
        self.taskRemindersVerified = taskRemindersVerified
        self.errorDescription = errorDescription
        self.verifiedAbsentReminderIDs = verifiedAbsentReminderIDs
    }

    static let stillProcessing = Self(isSettled: false, privacyVerified: false, reviewsVerified: false, taskRemindersVerified: false, errorDescription: "Reminder reconciliation is still processing.")
}

@MainActor
protocol LocalNotificationCenterClient: AnyObject {
    func authorizationStatus() async -> NotificationAuthorization
    func requestAuthorization() async throws -> NotificationAuthorization
    func pendingRequestIdentifiers() async -> Set<String>
    /// Normalized snapshots for LifeWizard-owned request comparison. Clients
    /// may omit trigger types LifeWizard does not create.
    func pendingRequests() async -> [PlannedNotificationRequest]
    func add(_ request: PlannedNotificationRequest) async throws
    func removePendingRequests(withIdentifiers identifiers: [String])
}

struct ReminderSchedulePlanner {
    static let namespace = "org.smithsoftware.lifewizard.reminder"
    /// Kept as an owned legacy identifier so upgrading from the static morning
    /// review safely removes it before dated scripture notifications are used.
    static let morningReviewIdentifier = "org.smithsoftware.lifewizard.review.morning"
    static let morningScriptureIdentifierPrefix = "org.smithsoftware.lifewizard.review.morning.scripture."
    static let eveningReviewIdentifier = "org.smithsoftware.lifewizard.review.evening"
    static let scriptureHorizonDays = 7

    func requests(
        for reminder: LocalReminder,
        taskTitle: String,
        includeTaskTitle: Bool,
        now: Date,
        calendar: Calendar = .current
    ) throws -> [PlannedNotificationRequest] {
        let body = includeTaskTitle ? taskTitle : "Open LifeWizard to review your task."
        let title = includeTaskTitle ? "LifeWizard: \(taskTitle)" : "LifeWizard reminder"
        switch reminder.schedule {
        case let .oneTime(fireDate, timeZoneIdentifier):
            guard fireDate > now else { throw ReminderValidationError.pastFireDate }
            var components = calendar.dateComponents(in: TimeZone(identifier: timeZoneIdentifier) ?? .current, from: fireDate)
            components.calendar = calendar
            return [PlannedNotificationRequest(
                identifier: requestIdentifier(reminderID: reminder.id),
                title: title,
                body: body,
                trigger: .calendar(
                    NotificationCalendarComponents(
                        year: components.year,
                        month: components.month,
                        day: components.day,
                        weekday: nil,
                        hour: components.hour,
                        minute: components.minute,
                        second: components.second,
                        timeZoneIdentifier: timeZoneIdentifier
                    ),
                    repeats: false
                )
            )]
        case let .daily(time):
            return [repeatingRequest(
                identifier: requestIdentifier(reminderID: reminder.id),
                title: title,
                body: body,
                weekday: nil,
                time: time
            )]
        case let .weekly(weekday, time):
            return [repeatingRequest(
                identifier: requestIdentifier(reminderID: reminder.id),
                title: title,
                body: body,
                weekday: weekday,
                time: time
            )]
        case let .weekdays(weekdays, time):
            return weekdays.sorted().map {
                repeatingRequest(
                    identifier: requestIdentifier(reminderID: reminder.id, suffix: "weekday\($0)"),
                    title: title,
                    body: body,
                    weekday: $0,
                    time: time
                )
            }
        }
    }

    func reviewRequests(
        settings: DailyReviewSettings,
        scriptureProvider: (any DailyScriptureProviding)?,
        now: Date,
        calendar: Calendar = .current
    ) throws -> [PlannedNotificationRequest] {
        var requests: [PlannedNotificationRequest] = []
        if settings.morningEnabled {
            if settings.dailyScriptureEnabled {
                guard let scriptureProvider else { throw ReminderReconciliationError.scriptureUnavailable }
                requests.append(contentsOf: try morningScriptureRequests(
                    time: settings.morningTime,
                    scriptureProvider: scriptureProvider,
                    now: now,
                    calendar: calendar
                ))
            } else {
                requests.append(repeatingRequest(
                    identifier: Self.morningReviewIdentifier,
                    title: "LifeWizard",
                    body: "Open LifeWizard to review your tasks.",
                    weekday: nil,
                    time: settings.morningTime
                ))
            }
        }
        if settings.eveningEnabled {
            requests.append(repeatingRequest(
                identifier: Self.eveningReviewIdentifier,
                title: "LifeWizard",
                body: "Open LifeWizard to review your tasks.",
                weekday: nil,
                time: settings.eveningTime
            ))
        }
        return requests
    }

    static func isReviewIdentifier(_ identifier: String) -> Bool {
        identifier == morningReviewIdentifier ||
            identifier == eveningReviewIdentifier ||
            identifier.hasPrefix(morningScriptureIdentifierPrefix)
    }

    private func morningScriptureRequests(
        time: ReminderTime,
        scriptureProvider: any DailyScriptureProviding,
        now: Date,
        calendar calendarSnapshot: Calendar
    ) throws -> [PlannedNotificationRequest] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = calendarSnapshot.timeZone
        let today = calendar.startOfDay(for: now)
        let firstFireDate = try resolvedMorningDate(on: today, time: time, calendar: calendar)
        let firstDay = firstFireDate > now
            ? today
            : try nextLocalDay(after: today, calendar: calendar)

        var requests: [PlannedNotificationRequest] = []
        for offset in 0..<Self.scriptureHorizonDays {
            let localDay: Date
            if offset == 0 {
                localDay = firstDay
            } else {
                guard let advanced = calendar.date(byAdding: .day, value: offset, to: firstDay) else {
                    throw ReminderReconciliationError.invalidReviewTime
                }
                localDay = advanced
            }
            let fireDate = try resolvedMorningDate(on: localDay, time: time, calendar: calendar)
            let scripture = try scriptureProvider.scripture(for: localDay, calendar: calendar)
            let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            requests.append(PlannedNotificationRequest(
                identifier: Self.morningScriptureIdentifierPrefix + scripture.localDateKey,
                title: "LifeWizard — Daily Scripture",
                body: "“\(scripture.verse.text)”\n\(scripture.verse.reference.displayName) — KJV",
                trigger: .calendar(
                    NotificationCalendarComponents(
                        year: components.year,
                        month: components.month,
                        day: components.day,
                        weekday: nil,
                        hour: components.hour,
                        minute: components.minute,
                        second: nil,
                        timeZoneIdentifier: calendar.timeZone.identifier
                    ),
                    repeats: false
                )
            ))
        }
        return requests
    }

    private func nextLocalDay(after date: Date, calendar: Calendar) throws -> Date {
        guard let next = calendar.date(byAdding: .day, value: 1, to: date) else {
            throw ReminderReconciliationError.invalidReviewTime
        }
        return next
    }

    private func resolvedMorningDate(on day: Date, time: ReminderTime, calendar: Calendar) throws -> Date {
        let localDay = calendar.dateComponents([.year, .month, .day], from: day)
        guard let start = calendar.date(from: localDay),
              let resolved = calendar.nextDate(
                after: start.addingTimeInterval(-1),
                matching: DateComponents(hour: time.hour, minute: time.minute),
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
              ) else {
            throw ReminderReconciliationError.invalidReviewTime
        }
        let resolvedDay = calendar.dateComponents([.year, .month, .day], from: resolved)
        guard resolvedDay.year == localDay.year, resolvedDay.month == localDay.month, resolvedDay.day == localDay.day else {
            throw ReminderReconciliationError.invalidReviewTime
        }
        return resolved
    }

    func requestIdentifier(reminderID: UUID, suffix: String? = nil) -> String {
        let base = "\(Self.namespace).\(reminderID.uuidString.lowercased())"
        return suffix.map { "\(base).\($0)" } ?? base
    }

    private func repeatingRequest(
        identifier: String,
        title: String,
        body: String,
        weekday: Int?,
        time: ReminderTime
    ) -> PlannedNotificationRequest {
        PlannedNotificationRequest(
            identifier: identifier,
            title: title,
            body: body,
            trigger: .calendar(
                NotificationCalendarComponents(
                    year: nil,
                    month: nil,
                    day: nil,
                    weekday: weekday,
                    hour: time.hour,
                    minute: time.minute,
                    second: nil,
                    timeZoneIdentifier: nil
                ),
                repeats: true
            )
        )
    }
}

@MainActor
final class ReminderService {
    private let repository: any ReminderRepository
    private let taskRepository: any TaskRepository
    private let notificationCenter: any LocalNotificationCenterClient
    private let planner: ReminderSchedulePlanner
    private let scriptureProvider: (any DailyScriptureProviding)?
    private var isReconciling = false
    private var reconciliationRequested = false
    /// Callers such as the editor need the result of the current authoritative
    /// pass, not a transient "still processing" placeholder. Requests that
    /// arrive while native work is suspended are coalesced into that pass (or
    /// its required follow-up pass) and resume with its final outcome.
    private var reconciliationWaiters: [CheckedContinuation<ReminderReconciliationOutcome, Never>] = []
    private var reconciliationGeneration = 0
    private var reviewRequestsNeedReplacement = false
    private(set) var lastReconciliationError: String?
    private(set) var lastReconciliationOutcome = ReminderReconciliationOutcome(isSettled: true, privacyVerified: true, errorDescription: nil)

    init(
        repository: any ReminderRepository,
        taskRepository: any TaskRepository,
        notificationCenter: any LocalNotificationCenterClient,
        planner: ReminderSchedulePlanner = ReminderSchedulePlanner(),
        scriptureProvider: (any DailyScriptureProviding)? = nil
    ) {
        self.repository = repository
        self.taskRepository = taskRepository
        self.notificationCenter = notificationCenter
        self.planner = planner
        self.scriptureProvider = scriptureProvider ?? (try? KJVScriptureService())
    }

    func reminders() throws -> [LocalReminder] { try repository.fetchReminders() }

    func reviewSettings() throws -> DailyReviewSettings { try repository.fetchSettings() }

    func reminder(for taskID: UUID) throws -> LocalReminder? {
        try repository.fetchReminders().first { $0.taskID == taskID }
    }

    /// The editor's task write has already committed. Authorization may suspend;
    /// validate independent reminder intent only after the final await, directly
    /// before its synchronous write. Nil draft explicitly means disable.
    func saveEditorReminder(
        taskID: UUID,
        draft: ReminderDraft?,
        expectedReminder: ReminderIntentExpectation,
        at date: Date = Date()
    ) async throws -> LocalReminder? {
        if let draft, draft.isEnabled {
            if await authorizationStatus() == .notDetermined {
                _ = try await requestAuthorization()
            }
        }
        try Task.checkCancellation()
        _ = try taskRepository.fetchUniqueTask(id: taskID)
        guard ReminderIntentExpectation(try reminder(for: taskID)) == expectedReminder else {
            throw ReminderValidationError.staleIntent
        }
        // No await between the guard and either write on the main actor.
        if let draft { return try saveReminder(taskID: taskID, draft: draft, at: date) }
        return try persistDisabledReminder(taskID: taskID, at: date)
    }

    func saveReminder(taskID: UUID, draft: ReminderDraft, at date: Date = Date()) throws -> LocalReminder {
        _ = try taskRepository.fetchUniqueTask(id: taskID)
        let schedule = try draft.schedule.resolve(at: date)
        var reminder = try reminder(for: taskID) ?? LocalReminder(taskID: taskID, schedule: schedule)
        reminder.isEnabled = draft.isEnabled
        reminder.schedule = schedule
        reminder.status = draft.isEnabled ? .requested : .disabled
        reminder.lastSchedulingError = nil
        reminder.scheduledFingerprint = nil
        reminder.updatedAt = date
        try repository.save(reminder)
        markReminderStateChanged()
        return reminder
    }

    @discardableResult
    func disableReminder(taskID: UUID, at date: Date = Date()) async throws -> LocalReminder? {
        try persistDisabledReminder(taskID: taskID, at: date)
    }

    private func persistDisabledReminder(taskID: UUID, at date: Date) throws -> LocalReminder? {
        _ = try taskRepository.fetchUniqueTask(id: taskID)
        guard var reminder = try reminder(for: taskID) else { return nil }
        notificationCenter.removePendingRequests(withIdentifiers: requestIdentifiers(for: reminder))
        reminder.isEnabled = false
        reminder.status = .disabled
        reminder.lastSchedulingError = nil
        reminder.scheduledFingerprint = nil
        reminder.updatedAt = date
        try repository.save(reminder)
        markReminderStateChanged()
        return reminder
    }

    func removeReminder(taskID: UUID) async throws {
        guard let reminder = try reminder(for: taskID) else { return }
        _ = try taskRepository.fetchUniqueTask(id: taskID)
        notificationCenter.removePendingRequests(withIdentifiers: requestIdentifiers(for: reminder))
        try repository.delete(id: reminder.id)
        markReminderStateChanged()
    }

    func requestAuthorization() async throws -> NotificationAuthorization {
        try await notificationCenter.requestAuthorization()
    }

    func authorizationStatus() async -> NotificationAuthorization {
        await notificationCenter.authorizationStatus()
    }

    /// Fetches fresh task and reminder state for every pass. Callers never pass
    /// snapshots: a storage error therefore cannot be mistaken for no tasks.
    @discardableResult
    func reconcile(now: Date = Date()) async -> ReminderReconciliationOutcome {
        reconciliationGeneration &+= 1
        reconciliationRequested = true
        if isReconciling {
            return await withCheckedContinuation { continuation in
                reconciliationWaiters.append(continuation)
            }
        }
        isReconciling = true
        var passDate = now
        while reconciliationRequested {
            reconciliationRequested = false
            let passGeneration = reconciliationGeneration
            lastReconciliationOutcome = await reconcileCurrentState(now: passDate, generation: passGeneration)
            // A request received while awaiting the notification center gets a
            // new pass with a current timestamp and fresh authoritative data.
            passDate = Date()
        }
        isReconciling = false
        let outcome = lastReconciliationOutcome
        let waiters = reconciliationWaiters
        reconciliationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: outcome)
        }
        return outcome
    }

    private func reconcileCurrentState(now: Date, generation: Int) async -> ReminderReconciliationOutcome {
        var privacyVerified = false
        var taskRemindersVerified = true
        do {
            // Privacy cleanup is deliberately independent of task/reminder
            // reads: a temporary task-store failure must not preserve an
            // already queued title-bearing notification.
            let settings: DailyReviewSettings
            do {
                settings = try repository.fetchSettings()
            } catch {
                let verified = await scrubUnsafeTaskRequests(includeTaskTitles: nil, generation: generation)
                lastReconciliationError = error.localizedDescription
                return ReminderReconciliationOutcome(isSettled: verified, privacyVerified: verified, reviewsVerified: false, taskRemindersVerified: false, errorDescription: error.localizedDescription)
            }
            privacyVerified = await scrubUnsafeTaskRequests(includeTaskTitles: settings.includeTaskTitles, generation: generation)
            guard isCurrent(generation) else { return .stillProcessing }
            let tasks = try taskRepository.fetchTasks()
            guard Set(tasks.map(\.id)).count == tasks.count else {
                throw TaskRepositoryError.invalidStoredData
            }
            let reminders = try repository.fetchReminders()
            let authorization = await notificationCenter.authorizationStatus()
            guard isCurrent(generation) else { return .stillProcessing }
            var pending = await notificationCenter.pendingRequestIdentifiers()
            var pendingRequests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
            guard isCurrent(generation) else { return .stillProcessing }
            let tasksByID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
            var desiredRequests: [(reminder: LocalReminder, requests: [PlannedNotificationRequest], fingerprint: String)] = []
            var desiredReminderIdentifiers = Set<String>()
            var identifiersToRemove = Set<String>()

            for index in reminders.indices {
                var reminder = reminders[index]
                let ownedIdentifiers = Set(requestIdentifiers(for: reminder))
                guard reminder.isEnabled else {
                    identifiersToRemove.formUnion(ownedIdentifiers)
                    notificationCenter.removePendingRequests(withIdentifiers: Array(ownedIdentifiers.intersection(pending)))
                    pending.subtract(ownedIdentifiers)
                    if reminder.status != .disabled || reminder.scheduledFingerprint != nil {
                        reminder.status = .disabled
                        reminder.lastSchedulingError = nil
                        reminder.scheduledFingerprint = nil
                        try saveDerivedState(for: reminder, status: .disabled, fingerprint: nil, error: nil, generation: generation)
                    }
                    continue
                }
                guard let task = tasksByID[reminder.taskID], task.status != .completed, task.status != .cancelled else {
                    identifiersToRemove.formUnion(ownedIdentifiers)
                    notificationCenter.removePendingRequests(withIdentifiers: Array(ownedIdentifiers.intersection(pending)))
                    pending.subtract(ownedIdentifiers)
                    reminder.status = .cancelled
                    reminder.lastSchedulingError = nil
                    reminder.scheduledFingerprint = nil
                    try saveDerivedState(for: reminder, status: .cancelled, fingerprint: nil, error: nil, generation: generation)
                    continue
                }
                if case let .oneTime(fireDate, _) = reminder.schedule, fireDate <= now {
                    identifiersToRemove.formUnion(ownedIdentifiers)
                    notificationCenter.removePendingRequests(withIdentifiers: Array(ownedIdentifiers.intersection(pending)))
                    pending.subtract(ownedIdentifiers)
                    reminder.status = .expired
                    reminder.lastSchedulingError = "The one-time reminder time has elapsed."
                    reminder.scheduledFingerprint = nil
                    try saveDerivedState(for: reminder, status: .expired, fingerprint: nil, error: "The one-time reminder time has elapsed.", generation: generation)
                    continue
                }
                let requests: [PlannedNotificationRequest]
                do {
                    requests = try planner.requests(
                        for: reminder,
                        taskTitle: task.title,
                        includeTaskTitle: settings.includeTaskTitles,
                        now: now
                    )
                } catch {
                    taskRemindersVerified = false
                    reminder.status = .failed
                    reminder.lastSchedulingError = error.localizedDescription
                    reminder.scheduledFingerprint = nil
                    try saveDerivedState(for: reminder, status: .failed, fingerprint: nil, error: error.localizedDescription, generation: generation)
                    continue
                }
                let fingerprint = try requestFingerprint(requests)
                desiredReminderIdentifiers.formUnion(requests.map(\.identifier))
                // Privacy is enforced before authorization is considered.
                // If title sharing was disabled during a terminated process,
                // an old title-bearing request must not remain pending merely
                // because generic replacement cannot run yet.
                if !settings.includeTaskTitles {
                    let generic = Dictionary(uniqueKeysWithValues: requests.map { ($0.identifier, $0) })
                    let incompatible = ownedIdentifiers.filter { identifier in
                        guard let existing = pendingRequests[identifier], let desired = generic[identifier] else { return true }
                        return existing.title != desired.title || existing.body != desired.body
                    }
                    identifiersToRemove.formUnion(incompatible)
                    notificationCenter.removePendingRequests(withIdentifiers: Array(incompatible))
                    pending.subtract(incompatible)
                }
                guard authorization.canSchedule else {
                    taskRemindersVerified = false
                    if reminder.status != .pendingPermission {
                        reminder.status = .pendingPermission
                        reminder.lastSchedulingError = "Notifications are not authorized."
                        reminder.scheduledFingerprint = nil
                        try saveDerivedState(for: reminder, status: .pendingPermission, fingerprint: nil, error: "Notifications are not authorized.", generation: generation)
                    }
                    continue
                }
                desiredRequests.append((reminder, requests, fingerprint))
            }

            // A request for a deleted reminder has no record from which to
            // derive IDs. The reserved namespace belongs solely to this
            // subsystem, so cleaning it cannot touch other notifications.
            let orphaned = pending.filter {
                $0.hasPrefix(ReminderSchedulePlanner.namespace + ".") && !desiredReminderIdentifiers.contains($0)
            }
            identifiersToRemove.formUnion(orphaned)
            notificationCenter.removePendingRequests(withIdentifiers: Array(orphaned))
            pending.subtract(orphaned)

            for desired in desiredRequests {
                let desiredIDs = Set(desired.requests.map(\.identifier))
                let obsoleteIDs = Set(requestIdentifiers(for: desired.reminder)).subtracting(desiredIDs).intersection(pending)
                identifiersToRemove.formUnion(obsoleteIDs)
                notificationCenter.removePendingRequests(withIdentifiers: Array(obsoleteIDs))
                pending.subtract(obsoleteIDs)
            }
            // Re-read after removal before considering system capacity. The
            // native center owns actual replacement/removal timing.
            pending = await notificationCenter.pendingRequestIdentifiers()
            guard isCurrent(generation) else { return .stillProcessing }
            // The UserNotifications API has no completion callback for
            // removal. Confirm once more before deciding capacity or adding a
            // replacement, so stale requests do not crowd out the update.
            let stillPendingAfterRemoval = identifiersToRemove.intersection(pending)
            if !stillPendingAfterRemoval.isEmpty {
                notificationCenter.removePendingRequests(withIdentifiers: Array(stillPendingAfterRemoval))
                pending = await notificationCenter.pendingRequestIdentifiers()
                guard isCurrent(generation) else { return .stillProcessing }
            }

            if authorization.canSchedule {
                for desired in desiredRequests {
                    var reminder = desired.reminder
                    let desiredIDs = Set(desired.requests.map(\.identifier))
                    if reminder.status == .scheduled,
                       reminder.scheduledFingerprint == desired.fingerprint,
                       desiredIDs.isSubset(of: pending),
                       desired.requests.allSatisfy({ pendingRequests[$0.identifier] == $0 }) {
                        continue
                    }
                    let additionsNeeded = desiredIDs.subtracting(pending).count
                    guard max(0, 64 - pending.count) >= additionsNeeded else {
                        taskRemindersVerified = false
                        reminder.status = .failed
                        reminder.lastSchedulingError = "iOS has no remaining pending-notification capacity."
                        reminder.scheduledFingerprint = nil
                        try saveDerivedState(for: reminder, status: .failed, fingerprint: nil, error: "iOS has no remaining pending-notification capacity.", generation: generation)
                        continue
                    }
                    do {
                        // Adding a request with the same identifier is the
                        // system-supported replacement path. Do not remove a
                        // desired request before replacing it.
                        for request in desired.requests {
                            guard isCurrent(generation) else { return .stillProcessing }
                            try await notificationCenter.add(request)
                            // An in-flight native add cannot be cancelled atomically,
                            // but it must not authorize further obsolete weekday adds.
                            guard isCurrent(generation) else { return .stillProcessing }
                        }
                        pending = await notificationCenter.pendingRequestIdentifiers()
                        pendingRequests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
                        guard isCurrent(generation) else { return .stillProcessing }
                        guard desiredIDs.isSubset(of: pending), desired.requests.allSatisfy({ pendingRequests[$0.identifier] == $0 }) else {
                            throw ReminderReconciliationError.partialScheduling
                        }
                        reminder.status = .scheduled
                        reminder.lastSchedulingError = nil
                        reminder.scheduledFingerprint = desired.fingerprint
                    } catch {
                        taskRemindersVerified = false
                        reminder.status = .failed
                        reminder.lastSchedulingError = error.localizedDescription
                        reminder.scheduledFingerprint = nil
                    }
                    guard isCurrent(generation) else { return .stillProcessing }
                    try saveDerivedState(for: reminder, status: reminder.status, fingerprint: reminder.scheduledFingerprint, error: reminder.lastSchedulingError, generation: generation)
                }
            }
            let reviewsVerified = try await reconcileReviews(
                authorization: authorization,
                settings: settings,
                now: now,
                generation: generation
            )
            guard isCurrent(generation) else { return .stillProcessing }
            // Removal APIs have no completion result. A successful call or a
            // persisted .disabled flag does not establish native absence.
            let finalIDs = await notificationCenter.pendingRequestIdentifiers()
            let finalRequests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
            guard isCurrent(generation) else { return .stillProcessing }
            let removedIDs = identifiersToRemove.subtracting(desiredReminderIdentifiers)
            let verifiedAbsentReminderIDs = Set(reminders.filter { reminder in
                let owned = Set(requestIdentifiers(for: reminder))
                return owned.isSubset(of: removedIDs) && owned.isDisjoint(with: finalIDs)
            }.map(\.id))
            if !removedIDs.isDisjoint(with: finalIDs) || !desiredRequests.allSatisfy({ desired in
                desired.requests.allSatisfy { finalIDs.contains($0.identifier) && finalRequests[$0.identifier] == $0 }
            }) {
                taskRemindersVerified = false
            }
            if !privacyVerified { lastReconciliationError = "Privacy cleanup could not be verified." }
            else if !taskRemindersVerified { lastReconciliationError = "One or more task reminders could not be verified or scheduled." }
            else if !reviewsVerified { lastReconciliationError = "Daily review notifications could not be verified." }
            else { lastReconciliationError = nil }
            return ReminderReconciliationOutcome(isSettled: true, privacyVerified: privacyVerified, reviewsVerified: reviewsVerified, taskRemindersVerified: taskRemindersVerified, errorDescription: lastReconciliationError, verifiedAbsentReminderIDs: verifiedAbsentReminderIDs)
        } catch {
            // Do not touch pending notifications if storage cannot provide an
            // authoritative task snapshot. A later lifecycle or mutation pass
            // retries with current state.
            lastReconciliationError = error.localizedDescription
            return ReminderReconciliationOutcome(isSettled: true, privacyVerified: privacyVerified, reviewsVerified: false, taskRemindersVerified: false, errorDescription: error.localizedDescription)
        }
    }

    @discardableResult
    func updateReviewSettings(_ settings: DailyReviewSettings) async throws -> ReminderReconciliationOutcome {
        try repository.saveSettings(settings)
        // This must happen before any fallible read or native await so a
        // suspended older pass cannot restore title-bearing content.
        markReminderStateChanged()
        reviewRequestsNeedReplacement = true
        let generation = reconciliationGeneration
        let privacyVerified = await scrubUnsafeTaskRequests(includeTaskTitles: settings.includeTaskTitles, generation: generation)
        guard isCurrent(generation) else { return .stillProcessing }
        return ReminderReconciliationOutcome(isSettled: privacyVerified, privacyVerified: privacyVerified, errorDescription: privacyVerified ? nil : "Privacy cleanup is pending verification.")
    }

    private func reconcileReviews(
        authorization: NotificationAuthorization,
        settings: DailyReviewSettings,
        now: Date,
        generation: Int
    ) async throws -> Bool {
        let desired = try planner.reviewRequests(
            settings: settings,
            scriptureProvider: scriptureProvider,
            now: now
        )
        let replaceExisting = reviewRequestsNeedReplacement
        let desiredIDs = Set(desired.map(\.identifier))
        var currentPending = await notificationCenter.pendingRequestIdentifiers()
        guard isCurrent(generation) else { return false }
        let obsoleteReviewIDs = currentPending.filter {
            ReminderSchedulePlanner.isReviewIdentifier($0) && !desiredIDs.contains($0)
        }
        notificationCenter.removePendingRequests(withIdentifiers: Array(obsoleteReviewIDs))
        currentPending = await notificationCenter.pendingRequestIdentifiers()
        guard isCurrent(generation) else { return false }
        guard authorization.canSchedule else {
            if !desired.isEmpty { throw ReminderReconciliationError.permissionRequired }
            return !currentPending.contains(where: ReminderSchedulePlanner.isReviewIdentifier)
        }
        var currentRequests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
        guard isCurrent(generation) else { return false }
        let requestsToAdd = desired.filter { replaceExisting || currentRequests[$0.identifier] != $0 }
        let newIdentifiers = Set(requestsToAdd.map(\.identifier)).subtracting(currentPending)
        guard currentPending.count + newIdentifiers.count <= 64 else {
            throw ReminderReconciliationError.reviewCapacity
        }
        for request in requestsToAdd {
            try await notificationCenter.add(request)
            currentPending = await notificationCenter.pendingRequestIdentifiers()
            currentRequests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
            guard isCurrent(generation) else { return false }
            guard currentRequests[request.identifier] == request else { throw ReminderReconciliationError.partialScheduling }
        }
        currentPending = await notificationCenter.pendingRequestIdentifiers()
        currentRequests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
        guard isCurrent(generation) else { return false }
        guard desired.allSatisfy({ currentPending.contains($0.identifier) && currentRequests[$0.identifier] == $0 }),
              !currentPending.contains(where: { ReminderSchedulePlanner.isReviewIdentifier($0) && !desiredIDs.contains($0) }) else {
            throw ReminderReconciliationError.partialScheduling
        }
        reviewRequestsNeedReplacement = false
        return true
    }

    private func requestFingerprint(_ requests: [PlannedNotificationRequest]) throws -> String {
        let sorted = requests.sorted { $0.identifier < $1.identifier }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(sorted), as: UTF8.self)
    }

    private func markReminderStateChanged() {
        reconciliationGeneration &+= 1
        reconciliationRequested = true
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == reconciliationGeneration
    }

    private func saveDerivedState(
        for snapshot: LocalReminder,
        status: ReminderSchedulingStatus,
        fingerprint: String?,
        error: String?,
        generation: Int
    ) throws {
        guard isCurrent(generation),
              var current = try repository.fetchReminders().first(where: { $0.id == snapshot.id }),
              current.id == snapshot.id,
              current.taskID == snapshot.taskID,
              current.isEnabled == snapshot.isEnabled,
              current.schedule == snapshot.schedule else { return }
        current.status = status
        current.scheduledFingerprint = fingerprint
        current.lastSchedulingError = error
        // `updatedAt` denotes user intent, never a generated scheduling pass.
        try repository.save(current)
    }

    private func scrubUnsafeTaskRequests(includeTaskTitles: Bool?, generation: Int) async -> Bool {
        let identifiers = await notificationCenter.pendingRequestIdentifiers()
        guard isCurrent(generation) else { return false }
        let requests = Dictionary(uniqueKeysWithValues: await notificationCenter.pendingRequests().map { ($0.identifier, $0) })
        guard isCurrent(generation) else { return false }
        guard includeTaskTitles != true else { return true }
        let unsafe = Set(identifiers.filter { identifier in
            guard identifier.hasPrefix(ReminderSchedulePlanner.namespace + ".") else { return false }
            guard let request = requests[identifier] else { return true }
            return request.title != "LifeWizard reminder" || request.body != "Open LifeWizard to review your task."
        })
        guard !unsafe.isEmpty else { return true }
        notificationCenter.removePendingRequests(withIdentifiers: Array(unsafe))
        let remaining = await notificationCenter.pendingRequestIdentifiers()
        guard isCurrent(generation) else { return false }
        if !unsafe.intersection(remaining).isEmpty {
            notificationCenter.removePendingRequests(withIdentifiers: Array(unsafe.intersection(remaining)))
            let final = await notificationCenter.pendingRequestIdentifiers()
            guard isCurrent(generation) else { return false }
            return unsafe.intersection(final).isEmpty
        }
        return true
    }

    private func requestIdentifiers(for reminder: LocalReminder) -> [String] {
        // A reminder can be changed between one request and several weekday
        // requests. Remove every identifier this reminder could have owned so
        // an edit never leaves an obsolete pending notification behind.
        [planner.requestIdentifier(reminderID: reminder.id)] + (1...7).map {
            planner.requestIdentifier(reminderID: reminder.id, suffix: "weekday\($0)")
        }
    }
}

private enum ReminderReconciliationError: Error, LocalizedError {
    case partialScheduling
    case reviewCapacity
    case permissionRequired
    case scriptureUnavailable
    case invalidReviewTime

    var errorDescription: String? {
        switch self {
        case .partialScheduling: "iOS accepted only part of this reminder schedule. It will be retried."
        case .reviewCapacity: "iOS has no remaining pending-notification capacity for a daily review."
        case .permissionRequired: "Notifications are not authorized for enabled daily reviews."
        case .scriptureUnavailable: "The bundled daily scripture could not be loaded. Morning scripture was not scheduled."
        case .invalidReviewTime: "The daily review time could not be resolved in the current time zone."
        }
    }
}
