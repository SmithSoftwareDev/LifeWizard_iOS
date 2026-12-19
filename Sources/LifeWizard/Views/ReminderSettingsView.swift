import SwiftUI

struct ReminderSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    private let reminderService: ReminderService

    @State private var morningEnabled = false
    @State private var dailyScriptureEnabled = true
    @State private var eveningEnabled = false
    @State private var morningDate = Date()
    @State private var eveningDate = Date()
    @State private var includeTaskTitles = false
    @State private var errorMessage: String?
    @State private var settingsLoadError: String?
    @State private var isSaving = false

    init(reminderService: ReminderService) {
        self.reminderService = reminderService
        let settings: DailyReviewSettings
        let loadError: String?
        do {
            settings = try reminderService.reviewSettings()
            loadError = nil
        } catch {
            settings = DailyReviewSettings()
            loadError = error.localizedDescription
        }
        _morningEnabled = State(initialValue: settings.morningEnabled)
        _dailyScriptureEnabled = State(initialValue: settings.dailyScriptureEnabled)
        _eveningEnabled = State(initialValue: settings.eveningEnabled)
        _includeTaskTitles = State(initialValue: settings.includeTaskTitles)
        _morningDate = State(initialValue: Self.date(for: settings.morningTime))
        _eveningDate = State(initialValue: Self.date(for: settings.eveningTime))
        _settingsLoadError = State(initialValue: loadError)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let settingsLoadError {
                    Section("Settings unavailable") {
                        Text("Reminder settings could not be loaded. Existing privacy and review preferences will not be overwritten. \(settingsLoadError)")
                            .foregroundStyle(.red)
                        Button("Retry") { loadSettings() }
                    }
                }
                Section("Daily reviews") {
                    Toggle("Morning review", isOn: $morningEnabled)
                    if morningEnabled { DatePicker("Morning time", selection: $morningDate, displayedComponents: .hourAndMinute) }
                    Toggle("Include daily KJV scripture", isOn: $dailyScriptureEnabled)
                    Text("When enabled, the morning review contains that date’s offline King James Version verse. The verse is also available in More when morning notifications are off.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Toggle("Evening follow-up", isOn: $eveningEnabled)
                    if eveningEnabled { DatePicker("Evening time", selection: $eveningDate, displayedComponents: .hourAndMinute) }
                    Text("Evening reviews and morning reviews without scripture are generic and do not include task counts or task lists.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Lock screen privacy") {
                    Toggle("Include task titles in task reminders", isOn: $includeTaskTitles)
                    Text("Off by default. Conversation history, notes, and capacity context are never included.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Reminder Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(settingsLoadError != nil || isSaving)
                }
            }
        }
        .alert("Reminder settings error", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "Unknown error") }
    }

    private func save() {
        Task {
            guard !isSaving else { return }
            isSaving = true
            defer { isSaving = false }
            do {
                let settings = DailyReviewSettings(
                    morningEnabled: morningEnabled,
                    morningTime: try Self.time(from: morningDate),
                    dailyScriptureEnabled: dailyScriptureEnabled,
                    eveningEnabled: eveningEnabled,
                    eveningTime: try Self.time(from: eveningDate),
                    includeTaskTitles: includeTaskTitles
                )
                let saved = try await reminderService.updateReviewSettings(settings)
                let reconciliation = await reminderService.reconcile()
                if !saved.isSettled || !reconciliation.isSettled || !reconciliation.privacyVerified || !reconciliation.reviewsVerified {
                    let detail = reconciliation.errorDescription ?? saved.errorDescription ?? "Native notification requests have not yet been verified."
                    errorMessage = "Settings were saved, but daily-review notification scheduling or privacy cleanup is incomplete: \(detail) Retry after permissions or capacity are available."
                    return
                }
                if !reconciliation.taskRemindersVerified {
                    let detail = reconciliation.errorDescription ?? "One or more task reminders could not be verified or scheduled."
                    errorMessage = "Settings and daily reviews were saved and verified, but an unrelated task reminder needs attention: \(detail) Retry after permissions or capacity are available."
                    return
                }
                if let schedulingError = reminderService.lastReconciliationError {
                    errorMessage = "Settings were saved, but notification synchronization is incomplete: \(schedulingError) Retry after permissions or capacity are available."
                    return
                }
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadSettings() {
        do {
            let settings = try reminderService.reviewSettings()
            morningEnabled = settings.morningEnabled
            dailyScriptureEnabled = settings.dailyScriptureEnabled
            eveningEnabled = settings.eveningEnabled
            includeTaskTitles = settings.includeTaskTitles
            morningDate = Self.date(for: settings.morningTime)
            eveningDate = Self.date(for: settings.eveningTime)
            settingsLoadError = nil
        } catch {
            settingsLoadError = error.localizedDescription
        }
    }

    private static func time(from date: Date) throws -> ReminderTime {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return try ReminderTime(hour: components.hour ?? 0, minute: components.minute ?? 0)
    }

    private static func date(for time: ReminderTime) -> Date {
        Calendar.current.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: Date()) ?? Date()
    }
}
