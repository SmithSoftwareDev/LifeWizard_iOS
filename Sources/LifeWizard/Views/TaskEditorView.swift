import SwiftUI

/// Keeps the editor's task-save boundary separate from the independently
/// fallible notification stage. An enabled reminder is not verified until its
/// authoritative intent and its native reconciliation have both succeeded.
enum ReminderEditorSchedulingDecision {
    static func isVerified(
        reminderRequested: Bool,
        taskID: UUID,
        reminder: LocalReminder?,
        outcome: ReminderReconciliationOutcome,
        expectedReminder: LocalReminder? = nil,
        taskStatus: TaskStatus = .pending,
        now: Date = Date()
    ) -> Bool {
        // `taskRemindersVerified` is a global aggregate. A failed reminder on
        // another task must not turn an ordinary edit of this task into a
        // false local verification failure. Privacy and settlement still gate
        // every result, and the edited task's own authoritative reminder row
        // below remains the evidence for its scheduling state.
        guard outcome.isSettled, outcome.privacyVerified else { return false }
        if let expectedReminder {
            guard let reminder,
                  ReminderIntentSnapshot(reminder) == ReminderIntentSnapshot(expectedReminder) else { return false }
        }
        guard let reminder else { return !reminderRequested && expectedReminder == nil }
        guard reminder.taskID == taskID, reminder.isEnabled == reminderRequested else { return false }
        if !reminderRequested { return reminder.status == .disabled }
        if !taskStatus.isOpen {
            return reminder.status == .cancelled && outcome.verifiedAbsentReminderIDs.contains(reminder.id)
        }
        if case let .oneTime(fireDate, _) = reminder.schedule, fireDate <= now {
            return reminder.status == .expired && outcome.verifiedAbsentReminderIDs.contains(reminder.id)
        }
        return reminder.status == .scheduled
    }

    static func lifecycleExplanation(reminder: LocalReminder?, taskStatus: TaskStatus) -> String? {
        guard let reminder, reminder.isEnabled else { return nil }
        if !taskStatus.isOpen, reminder.status == .cancelled {
            return "Task saved as \(taskStatus.displayName). Its pending reminder requests were verified absent. Reminder intent is retained."
        }
        if reminder.status == .expired {
            return "Task saved. Its one-time reminder has expired and pending requests were verified absent. This does not verify notification delivery."
        }
        return nil
    }
}

/// The task write is a single stage. Refresh and native reminder verification
/// can be retried after it commits, without executing the write closure again.
struct TaskEditorCommitState {
    private(set) var committedTask: LifeTask?

    mutating func commit(_ write: () throws -> LifeTask) throws -> LifeTask {
        if let committedTask { return committedTask }
        let saved = try write()
        committedTask = saved
        return saved
    }
}

struct TaskEditorView: View {
    @Environment(\.dismiss) private var dismiss

    private let task: LifeTask?
    private let onSave: (TaskDraft, Bool) throws -> LifeTask
    private let reminderService: ReminderService
    private let taskListNeedsRefresh: () -> Bool
    private let reloadTaskList: () -> Bool

    @State private var title: String
    @State private var taskDescription: String
    @State private var notes: String
    @State private var status: TaskStatus
    @State private var priority: TaskPriority
    @State private var hasDueDate: Bool
    @State private var dueDate: Date
    @State private var hasScheduledStart: Bool
    @State private var scheduledStart: Date
    @State private var hasRecurrence: Bool
    @State private var recurrenceFrequency: TaskRecurrence.Frequency
    @State private var recurrenceIntervalText: String
    @State private var estimatedDurationText: String
    @State private var physicalEffort: CapacityLevel?
    @State private var mentalEffort: CapacityLevel?
    @State private var requiresLeavingHome: Bool?
    @State private var requiresInteraction: Bool?
    @State private var isInterruptible: Bool?
    @State private var reminderEnabled: Bool
    @State private var reminderDate: Date
    @State private var reminderFrequency: ReminderEditorFrequency
    @State private var reminderWeekday: Int
    @State private var reminderWeekdays: Set<Int>
    @State private var reminderStatus: ReminderSchedulingStatus?
    @State private var notificationAuthorization: NotificationAuthorization?
    @State private var saveError: String?
    @State private var reminderLoadError: String?
    @State private var originalReminder: LocalReminder?
    @State private var confirmingRecurrenceChange = false
    @State private var confirmLegacyAdvancement = false
    @State private var draftID: UUID
    @State private var commitState = TaskEditorCommitState()
    @State private var isSaving = false
    @State private var reminderRetryRequired = false
    @State private var reminderIntentCommitted = false
    @State private var expectedReminder: LocalReminder?
    @State private var reminderCompletionMessage: String?
    @State private var reminderSaveTask: Task<Void, Never>?

    private var committedTask: LifeTask? { commitState.committedTask }

    init(
        task: LifeTask?,
        reminderService: ReminderService,
        taskListNeedsRefresh: @escaping () -> Bool = { false },
        reloadTaskList: @escaping () -> Bool = { true },
        onSave: @escaping (TaskDraft, Bool) throws -> LifeTask
    ) {
        self.task = task
        self.onSave = onSave
        self.reminderService = reminderService
        self.taskListNeedsRefresh = taskListNeedsRefresh
        self.reloadTaskList = reloadTaskList
        let draft = task?.draft ?? TaskDraft(title: "")
        _draftID = State(initialValue: task?.id ?? draft.id)
        _title = State(initialValue: draft.title)
        _taskDescription = State(initialValue: draft.taskDescription ?? "")
        _notes = State(initialValue: draft.notes ?? "")
        _status = State(initialValue: draft.status)
        _priority = State(initialValue: draft.priority)
        _hasDueDate = State(initialValue: draft.dueDate != nil)
        _dueDate = State(initialValue: draft.dueDate ?? Date())
        _hasScheduledStart = State(initialValue: draft.scheduledStart != nil)
        _scheduledStart = State(initialValue: draft.scheduledStart ?? Date())
        _hasRecurrence = State(initialValue: draft.recurrence != nil)
        _recurrenceFrequency = State(initialValue: draft.recurrence?.frequency ?? .daily)
        _recurrenceIntervalText = State(initialValue: draft.recurrence.map { String($0.interval) } ?? "1")
        _estimatedDurationText = State(initialValue: draft.estimatedDurationMinutes.map(String.init) ?? "")
        _physicalEffort = State(initialValue: draft.physicalEffort)
        _mentalEffort = State(initialValue: draft.mentalEffort)
        _requiresLeavingHome = State(initialValue: draft.requiresLeavingHome)
        _requiresInteraction = State(initialValue: draft.requiresInteraction)
        _isInterruptible = State(initialValue: draft.isInterruptible)
        let loadedReminder: LocalReminder?
        let loadError: String?
        if let task {
            do {
                loadedReminder = try reminderService.reminder(for: task.id)
                loadError = nil
            } catch {
                loadedReminder = nil
                loadError = error.localizedDescription
            }
        } else {
            loadedReminder = nil
            loadError = nil
        }
        let existingReminder = loadedReminder
        _reminderEnabled = State(initialValue: existingReminder?.isEnabled ?? false)
        _reminderFrequency = State(initialValue: ReminderEditorFrequency(schedule: existingReminder?.schedule))
        _reminderWeekday = State(initialValue: {
            if case let .weekly(weekday, _) = existingReminder?.schedule { return weekday }
            return Calendar.current.component(.weekday, from: Date())
        }())
        _reminderWeekdays = State(initialValue: {
            if case let .weekdays(weekdays, _) = existingReminder?.schedule { return Set(weekdays) }
            return [Calendar.current.component(.weekday, from: Date())]
        }())
        _reminderStatus = State(initialValue: existingReminder?.status)
        _reminderLoadError = State(initialValue: loadError)
        _originalReminder = State(initialValue: existingReminder)
        _reminderDate = State(initialValue: {
            switch existingReminder?.schedule {
            case let .oneTime(fireDate, _): return fireDate
            case let .daily(time), let .weekly(_, time), let .weekdays(_, time): return Self.date(for: time)
            case nil: return Date().addingTimeInterval(3_600)
            }
        }())
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                Section("Task") {
                    TextField("Title", text: $title)
                    TextField("Description (optional)", text: $taskDescription, axis: .vertical)
                        .lineLimit(2...5)
                }

                Section("Status") {
                    Picker("Status", selection: $status) {
                        ForEach(TaskStatus.allCases, id: \.self) { status in
                            Text(status.displayName).tag(status)
                        }
                    }
                    Picker("Priority", selection: $priority) {
                        ForEach(TaskPriority.allCases, id: \.self) { priority in
                            Text(priority.displayName).tag(priority)
                        }
                    }
                }

                Section("Timing") {
                    Toggle("Has deadline", isOn: $hasDueDate)
                    if hasDueDate {
                        DatePicker("Deadline", selection: $dueDate)
                    }
                    Toggle("Schedule a start", isOn: $hasScheduledStart)
                    if hasScheduledStart {
                        DatePicker("Start", selection: $scheduledStart)
                    }
                }

                Section("Recurrence") {
                    Toggle("Repeat task", isOn: $hasRecurrence)
                    if hasRecurrence {
                        Picker("Repeat", selection: $recurrenceFrequency) {
                            ForEach(TaskRecurrence.Frequency.allCases, id: \.self) { frequency in
                                Text(frequency.displayName).tag(frequency)
                            }
                        }
                        TextField("Every N intervals", text: $recurrenceIntervalText)
#if os(iOS)
                            .keyboardType(.numberPad)
#endif
                        Text("Completing or cancelling a fresh occurrence creates one next occurrence. Reopening it never creates another. Reminders are not copied; schedule edits do not rearm an occurrence that already advanced.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let task, task.hasAdvancedRecurrence == nil, task.isOpen, !status.isOpen,
                           task.isRecurrenceSeriesActive == true {
                            Toggle("Allow one next occurrence for this older task", isOn: $confirmLegacyAdvancement)
                            Text("Its history is unknown: a successor may already have been deleted. Enable this only if you want one next occurrence now. Otherwise end the series before completing it. This confirmation never rearms an occurrence known to have advanced.")
                                .font(.footnote)
                        }
                    }
                }

                Section("Notes") {
                    TextField("Notes (optional)", text: $notes, axis: .vertical)
                        .lineLimit(2...5)
                }

                Section("Suitability (optional)") {
                    TextField("Estimated minutes", text: $estimatedDurationText)
                    Picker("Physical effort", selection: $physicalEffort) {
                        Text("Unknown").tag(CapacityLevel?.none)
                        ForEach(CapacityLevel.allCases, id: \.self) { level in
                            Text(level.displayName).tag(Optional(level))
                        }
                    }
                    Picker("Mental effort", selection: $mentalEffort) {
                        Text("Unknown").tag(CapacityLevel?.none)
                        ForEach(CapacityLevel.allCases, id: \.self) { level in
                            Text(level.displayName).tag(Optional(level))
                        }
                    }
                    optionalBooleanPicker("Requires leaving home", selection: $requiresLeavingHome)
                    optionalBooleanPicker("Requires interaction", selection: $requiresInteraction)
                    optionalBooleanPicker("Interruptible", selection: $isInterruptible)
                }

                Section("Local reminder") {
                    if task == nil {
                        Text("Save this task first, then edit it to add a reminder.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        if let reminderLoadError {
                            Text("Existing reminder settings could not be loaded. Saving this task will leave its reminder unchanged. Retry after storage is available. \(reminderLoadError)")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        Toggle("Enable reminder", isOn: $reminderEnabled)
                            .disabled(reminderLoadError != nil)
                        if reminderEnabled {
                            Picker("Repeat", selection: $reminderFrequency) {
                                ForEach(ReminderEditorFrequency.allCases) { frequency in
                                    Text(frequency.title).tag(frequency)
                                }
                            }
                            switch reminderFrequency {
                            case .oneTime:
                                DatePicker("Reminder time", selection: $reminderDate)
                            case .daily:
                                DatePicker("Time", selection: $reminderDate, displayedComponents: .hourAndMinute)
                            case .weekly:
                                Picker("Day", selection: $reminderWeekday) {
                                    ForEach(1...7, id: \.self) { weekday in
                                        Text(Self.weekdayName(weekday)).tag(weekday)
                                    }
                                }
                                DatePicker("Time", selection: $reminderDate, displayedComponents: .hourAndMinute)
                            case .weekdays:
                                ForEach(1...7, id: \.self) { weekday in
                                    Toggle(Self.weekdayName(weekday), isOn: Binding(
                                        get: { reminderWeekdays.contains(weekday) },
                                        set: { enabled in
                                            if enabled { reminderWeekdays.insert(weekday) }
                                            else { reminderWeekdays.remove(weekday) }
                                        }
                                    ))
                                }
                                DatePicker("Time", selection: $reminderDate, displayedComponents: .hourAndMinute)
                            }
                            Text(reminderStatusText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                }
                .disabled(isSaving || committedTask != nil)
                if committedTask != nil {
                    Section("Task saved") {
                        Text("Task fields are saved. Retry finishes refresh and reminder verification without saving the task again.")
                        Button("Retry verification") { persist() }.disabled(isSaving)
                    }
                } else if reminderLoadError != nil {
                    Section {
                        Button("Reload reminder settings") { reloadReminder() }
                            .accessibilityHint("Keeps your task edits while reloading the unavailable reminder settings.")
                    }
                }
                if committedTask == nil, taskListNeedsRefresh() {
                    Section("Task list needs refresh") {
                        Button("Reload task list and keep edits") {
                            if !reloadTaskList() { saveError = "The task list could not be loaded. Your edits are still here." }
                        }
                    }
                }
            }
            .navigationTitle(task == nil ? "New Task" : "Edit Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(committedTask == nil ? "Cancel" : "Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(committedTask == nil ? "Save" : "Retry verification") { save() }
                    .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !hasValidDuration || !hasValidRecurrence || (hasRecurrence && !hasDueDate && !hasScheduledStart && !preservesInertLegacyRecurrence))
                }
            }
            .alert(
                committedTask == nil ? "Couldn’t Save Task" : "Task Saved — Verification Incomplete",
                isPresented: Binding(
                    get: { saveError != nil },
                    set: { if !$0 { saveError = nil } }
                )
            ) {
                Button("OK", role: .cancel) {
                    saveError = nil
                }
            } message: {
                Text(saveError ?? "Unknown error")
            }
            .alert("Update recurring task?", isPresented: $confirmingRecurrenceChange) {
                Button("Update schedule") { persist() }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This edits this occurrence’s schedule. If it already advanced, its existing successors and history are unchanged, and it cannot advance again.")
            }
            .alert("Task saved", isPresented: Binding(
                get: { reminderCompletionMessage != nil },
                set: { if !$0 { reminderCompletionMessage = nil } }
            )) {
                Button("Done") { dismiss() }
            } message: {
                Text(reminderCompletionMessage ?? "Task saved.")
            }
            .task {
                notificationAuthorization = await reminderService.authorizationStatus()
            }
            .onDisappear { reminderSaveTask?.cancel() }
        }
    }

    private var parsedDuration: Int? {
        Int(estimatedDurationText.trimmingCharacters(in: .whitespacesAndNewlines))
    }


    private var hasValidDuration: Bool {
        estimatedDurationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (parsedDuration ?? 0) > 0
    }

    private var recurrence: TaskRecurrence? {
        guard hasRecurrence, let interval = Int(recurrenceIntervalText.trimmingCharacters(in: .whitespacesAndNewlines)), interval > 0 else {
            return hasRecurrence ? nil : nil
        }
        return TaskRecurrence(frequency: recurrenceFrequency, interval: interval)
    }

    private var hasValidRecurrence: Bool {
        !hasRecurrence || recurrence != nil
    }

    private var preservesInertLegacyRecurrence: Bool {
        guard let task else { return false }
        return task.recurrence == recurrence && task.recurrenceSeriesID == nil &&
            task.dueDate == nil && task.scheduledStart == nil && task.isRecurrenceSeriesActive != true
    }

    private var reminderStatusText: String {
        let permission = notificationAuthorization ?? .notDetermined
        let status = reminderStatus?.rawValue ?? "requested"
        if permission == .denied {
            return "Notifications are denied. The task can be saved, but this reminder cannot deliver until permission is enabled in Settings."
        }
        return "Reminder status: \(status). Completing or cancelling the task removes pending reminder requests."
    }

    private func save() {
        if committedTask != nil { persist(); return }
        if recurrenceChangeAffectsFuture {
            confirmingRecurrenceChange = true
            return
        }
        persist()
    }

    private var recurrenceChangeAffectsFuture: Bool {
        guard let task, task.recurrence != nil else { return false }
        return task.recurrence != recurrence ||
            task.dueDate != (hasDueDate ? dueDate : nil) ||
            task.scheduledStart != (hasScheduledStart ? scheduledStart : nil)
    }

    private func persist() {
        guard !isSaving else { return }
        if let committedTask {
            finishCommittedSave(committedTask)
            return
        }
        isSaving = true
        let savedTask: LifeTask
        do {
            savedTask = try commitState.commit { try onSave(
                TaskDraft(
                    id: draftID,
                    title: title,
                    taskDescription: taskDescription,
                    status: status,
                    dueDate: hasDueDate ? dueDate : nil,
                    scheduledStart: hasScheduledStart ? scheduledStart : nil,
                    priority: priority,
                    organization: task?.organization ?? .inbox,
                    recurrence: recurrence,
                    notes: notes,
                    parentTaskID: task?.parentTaskID,
                    dependencyIDs: task?.dependencyIDs ?? [],
                    estimatedDurationMinutes: parsedDuration,
                    physicalEffort: physicalEffort,
                    mentalEffort: mentalEffort,
                    requiresLeavingHome: requiresLeavingHome,
                    requiresInteraction: requiresInteraction,
                    isInterruptible: isInterruptible,
                    recurrenceSeriesID: task?.recurrenceSeriesID,
                    recurrenceAnchorDate: task?.recurrenceAnchorDate,
                    recurrenceOccurrenceDate: task?.recurrenceOccurrenceDate,
                    isRecurrenceSeriesActive: task?.isRecurrenceSeriesActive
                ),
                confirmLegacyAdvancement
            ) }
        } catch {
            isSaving = false
            saveError = error.localizedDescription
            return
        }

        isSaving = false
        finishCommittedSave(savedTask)
    }

    private func finishCommittedSave(_ savedTask: LifeTask) {
        if taskListNeedsRefresh(), !reloadTaskList() {
            saveError = "The task was saved, but the task list could not be refreshed. Retry verification to reload without saving the task again."
            return
        }
        guard task != nil else {
            isSaving = false
            dismiss()
            return
        }
        // A failed reminder read is never treated as "no reminder". The task
        // write succeeded, but reminder intent is left untouched until it can
        // be read authoritatively.
        guard reminderLoadError == nil else {
            // Keep task edits committed and reminder intent untouched. Recovery
            // reads only; it must never write a guessed disabled reminder.
            reloadReminder()
            if reminderLoadError != nil {
                saveError = "The task was saved. Its reminder could not be loaded; retry verification when storage is available."
                return
            }
            retryReminder(for: savedTask)
            return
        }
        isSaving = false
        retryReminder(for: savedTask)
    }

    private func retryReminder(for committedTask: LifeTask) {
        guard !isSaving else { return }
        isSaving = true
        let intentAtOpen = ReminderIntentExpectation(originalReminder)
        reminderSaveTask = Task {
            defer { isSaving = false }
            do {
                if reminderChangeRequired && !reminderIntentCommitted {
                    let draft = reminderEnabled ? ReminderDraft(schedule: try reminderScheduleDraft()) : nil
                    expectedReminder = try await reminderService.saveEditorReminder(
                        taskID: committedTask.id,
                        draft: draft,
                        expectedReminder: intentAtOpen
                    )
                    reminderIntentCommitted = true
                    reminderStatus = expectedReminder?.status
                    notificationAuthorization = await reminderService.authorizationStatus()
                }
                // A task title can affect an opted-in notification preview.
                // Reconciliation updates that content without changing reminder
                // intent or prompting for permission during an ordinary edit.
                let outcome = await reminderService.reconcile()
                let authoritativeReminder = try reminderService.reminder(for: committedTask.id)
                reminderStatus = authoritativeReminder?.status
                let schedulingVerified = ReminderEditorSchedulingDecision.isVerified(
                    reminderRequested: reminderEnabled,
                    taskID: committedTask.id,
                    reminder: authoritativeReminder,
                    outcome: outcome,
                    expectedReminder: expectedReminder ?? originalReminder,
                    taskStatus: committedTask.status
                )
                guard schedulingVerified else {
                    reminderRetryRequired = true
                    saveError = "The task was saved, but its reminder update could not be verified. \(outcome.errorDescription ?? authoritativeReminder?.lastSchedulingError ?? "Retry after permission, notification capacity, or storage is available.")"
                    return
                }
                reminderRetryRequired = false
                if let explanation = ReminderEditorSchedulingDecision.lifecycleExplanation(reminder: authoritativeReminder, taskStatus: committedTask.status) {
                    reminderCompletionMessage = explanation
                } else {
                    dismiss()
                }
            } catch {
                reminderRetryRequired = true
                saveError = "The task was saved, but its reminder could not be updated: \(error.localizedDescription)"
            }
        }
    }

    private func reloadReminder() {
        guard let task else { return }
        do {
            let reminder = try reminderService.reminder(for: task.id)
            originalReminder = reminder
            reminderEnabled = reminder?.isEnabled ?? false
            reminderFrequency = ReminderEditorFrequency(schedule: reminder?.schedule)
            reminderStatus = reminder?.status
            switch reminder?.schedule {
            case let .oneTime(date, _): reminderDate = date
            case let .daily(time): reminderDate = Self.date(for: time)
            case let .weekly(day, time): reminderWeekday = day; reminderDate = Self.date(for: time)
            case let .weekdays(days, time): reminderWeekdays = Set(days); reminderDate = Self.date(for: time)
            case nil: break
            }
            reminderLoadError = nil
        } catch {
            reminderLoadError = error.localizedDescription
        }
    }

    private func reminderScheduleDraft() throws -> ReminderScheduleDraft {
        let time = try Self.time(from: reminderDate)
        switch reminderFrequency {
        case .oneTime:
            return .oneTime(fireDate: reminderDate, timeZoneIdentifier: TimeZone.current.identifier)
        case .daily:
            return .daily(time: time)
        case .weekly:
            return .weekly(weekday: reminderWeekday, time: time)
        case .weekdays:
            return .weekdays(weekdays: reminderWeekdays.sorted(), time: time)
        }
    }

    private var reminderChangeRequired: Bool {
        guard let originalReminder else { return reminderEnabled }
        guard originalReminder.isEnabled == reminderEnabled else { return true }
        guard reminderEnabled else { return false }
        return currentReminderSchedule != originalReminder.schedule
    }

    private var currentReminderSchedule: ReminderSchedule {
        let time = (try? Self.time(from: reminderDate)) ?? (try! ReminderTime(hour: 0, minute: 0))
        switch reminderFrequency {
        case .oneTime:
            let timeZoneIdentifier: String
            if case let .oneTime(_, storedTimeZone)? = originalReminder?.schedule {
                timeZoneIdentifier = storedTimeZone
            } else {
                timeZoneIdentifier = TimeZone.current.identifier
            }
            return .oneTime(fireDate: reminderDate, timeZoneIdentifier: timeZoneIdentifier)
        case .daily: return .daily(time: time)
        case .weekly: return .weekly(weekday: reminderWeekday, time: time)
        case .weekdays: return .weekdays(weekdays: reminderWeekdays.sorted(), time: time)
        }
    }

    private static func time(from date: Date) throws -> ReminderTime {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return try ReminderTime(hour: components.hour ?? 0, minute: components.minute ?? 0)
    }

    private static func date(for time: ReminderTime) -> Date {
        Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date()
    }

    private static func weekdayName(_ weekday: Int) -> String {
        Calendar.current.weekdaySymbols[weekday - 1]
    }

    @ViewBuilder
    private func optionalBooleanPicker(_ title: String, selection: Binding<Bool?>) -> some View {
        Picker(title, selection: selection) {
            Text("Unknown").tag(Bool?.none)
            Text("No").tag(Optional(false))
            Text("Yes").tag(Optional(true))
        }
    }
}

private enum ReminderEditorFrequency: String, CaseIterable, Identifiable {
    case oneTime
    case daily
    case weekly
    case weekdays

    var id: String { rawValue }

    var title: String {
        switch self {
        case .oneTime: "Does not repeat"
        case .daily: "Daily"
        case .weekly: "Weekly"
        case .weekdays: "Selected weekdays"
        }
    }

    init(schedule: ReminderSchedule?) {
        switch schedule {
        case .daily: self = .daily
        case .weekly: self = .weekly
        case .weekdays: self = .weekdays
        default: self = .oneTime
        }
    }
}
