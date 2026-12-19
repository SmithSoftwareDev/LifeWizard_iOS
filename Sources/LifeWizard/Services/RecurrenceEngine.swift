import Foundation

enum RecurrenceError: Error, LocalizedError, Equatable {
    case missingSchedule
    case invalidCalculation
    case offGridOccurrence
    case unknownAdvancementHistory
    case cannotRemoveActiveSchedule
    case ambiguousSecondaryMonthlyAnchor

    var errorDescription: String? {
        switch self {
        case .missingSchedule:
            "A recurring task needs a scheduled start or deadline."
        case .invalidCalculation:
            "This recurrence cannot be calculated safely. Use a positive interval and Gregorian or ISO calendar dates in years 1–9999."
        case .offGridOccurrence:
            "The saved occurrence does not match its recurrence anchor. Review its schedule before continuing."
        case .unknownAdvancementHistory:
            "This older occurrence may already have created a successor that was deleted. No changes were saved. Open the task editor and explicitly allow one next occurrence when completing it, or end the series first."
        case .cannotRemoveActiveSchedule:
            "Keep a deadline or scheduled start for this active series. End the series explicitly before removing its final date."
        case .ambiguousSecondaryMonthlyAnchor:
            "This monthly occurrence has a second date whose original day may have been clamped. No changes were saved. End the series, or explicitly review and reset this occurrence’s dates before completing it."
        }
    }
}

/// Calendar-anchored recurrence logic. The anchor is never moved when an
/// occurrence is finished late; the first scheduled occurrence after the
/// completion moment becomes the successor. This deliberately skips missed
/// occurrences instead of fabricating historical work.
struct RecurrenceEngine {
    var calendar: Calendar

    init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    mutating func establishSeries(for task: inout LifeTask) throws {
        guard task.recurrence != nil else {
            task.recurrenceSeriesID = nil
            task.recurrenceAnchorDate = nil
            task.recurrenceOccurrenceDate = nil
            task.isRecurrenceSeriesActive = nil
            return
        }

        guard let anchor = task.scheduledStart ?? task.dueDate else {
            throw RecurrenceError.missingSchedule
        }
        // Reject impossible intervals before any task or series is saved.
        _ = try advance(anchor, recurrence: task.recurrence!, intervals: 1)

        if task.recurrenceSeriesID == nil {
            task.recurrenceSeriesID = UUID()
            task.recurrenceAnchorDate = anchor
            task.recurrenceOccurrenceDate = anchor
            task.isRecurrenceSeriesActive = true
            task.hasAdvancedRecurrence = task.hasAdvancedRecurrence ?? false
        }
    }

    func successor(
        for occurrence: LifeTask,
        terminalDate: Date,
        isSeriesActive: Bool = true
    ) throws -> LifeTask? {
        guard let recurrence = occurrence.recurrence,
              let seriesID = occurrence.recurrenceSeriesID,
              let anchor = occurrence.recurrenceAnchorDate,
              let occurrenceDate = occurrence.recurrenceOccurrenceDate,
              occurrence.hasAdvancedRecurrence != true,
              occurrence.isRecurrenceSeriesActive == true,
              isSeriesActive else {
            return nil
        }

        let schedule = try nextOccurrence(
            after: occurrenceDate,
            anchor: anchor,
            recurrence: recurrence,
            notBefore: terminalDate
        )
        let next = schedule.date
        let currentCycle = try cycleIndex(of: occurrenceDate, anchoredAt: anchor, recurrence: recurrence)
        let elapsedIntervals = schedule.cycle - currentCycle
        if recurrence.frequency == .monthly, currentCycle > 0 {
            // Only the primary anchor is persisted. A secondary day of 28–30
            // may already be a clamped 29th/30th/31st, even in a later month.
            // Never infer its original day from history or from the primary
            // anchor. Days 1–27 cannot be produced by month-end clamping;
            // day 31 is likewise unambiguous. The anchor occurrence itself
            // carries the dates explicitly supplied at creation/schedule edit.
            var secondaryDates: [Date] = []
            // Two distinct dates can clamp to the very same instant. Equality
            // with occurrenceDate is therefore not proof of a shared anchor.
            if let due = occurrence.dueDate, occurrence.scheduledStart != nil || due != occurrenceDate {
                secondaryDates.append(due)
            }
            if let start = occurrence.scheduledStart, start != occurrenceDate { secondaryDates.append(start) }
            for date in secondaryDates {
                if (28...30).contains(calendar.component(.day, from: date)) {
                    throw RecurrenceError.ambiguousSecondaryMonthlyAnchor
                }
            }
        }
        var draft = occurrence.draft
        draft.status = .pending
        draft.dueDate = try occurrence.dueDate.map {
            $0 == occurrenceDate ? next : try advance($0, recurrence: recurrence, intervals: elapsedIntervals)
        }
        draft.scheduledStart = try occurrence.scheduledStart.map {
            $0 == occurrenceDate ? next : try advance($0, recurrence: recurrence, intervals: elapsedIntervals)
        }
        draft.recurrenceSeriesID = seriesID
        draft.recurrenceAnchorDate = anchor
        draft.recurrenceOccurrenceDate = next
        draft.isRecurrenceSeriesActive = true
        return try LifeTask(
            draft: draft,
            createdAt: terminalDate,
            modifiedAt: terminalDate,
            recurrenceSeriesID: seriesID,
            recurrenceAnchorDate: anchor,
            recurrenceOccurrenceDate: next,
            isRecurrenceSeriesActive: true,
            hasAdvancedRecurrence: false
        )
    }

    func nextOccurrence(
        after occurrence: Date,
        anchor: Date,
        recurrence: TaskRecurrence,
        notBefore date: Date
    ) throws -> (date: Date, cycle: Int) {
        try validate(date: occurrence)
        try validate(date: date)
        return try firstCycle(after: max(occurrence, date), anchor: anchor, recurrence: recurrence)
    }

    /// Checked, strictly advancing calendar arithmetic. Bounding the supported
    /// calendar range before invoking Foundation also avoids passing extreme
    /// integer values through its calendar implementation.
    func advance(_ date: Date, recurrence: TaskRecurrence, intervals: Int) throws -> Date {
        try validate(date: date)
        guard recurrence.interval > 0, intervals > 0 else { throw RecurrenceError.invalidCalculation }
        let (amount, overflow) = recurrence.interval.multipliedReportingOverflow(by: intervals)
        guard !overflow else { throw RecurrenceError.invalidCalculation }
        let component: Calendar.Component
        switch recurrence.frequency {
        case .daily: component = .day
        case .weekly: component = .weekOfYear
        case .monthly: component = .month
        }
        let limit = try upperDate()
        guard let remaining = calendar.dateComponents([component], from: date, to: limit).value(for: component),
              amount <= remaining else { throw RecurrenceError.invalidCalculation }
        let result: Date
        if recurrence.frequency == .monthly {
            result = try monthlyAdvance(date, months: amount)
        } else {
            guard let calculated = calendar.date(byAdding: component, value: amount, to: date) else {
                throw RecurrenceError.invalidCalculation
            }
            result = calculated
        }
        try validate(date: result)
        guard result > date else { throw RecurrenceError.invalidCalculation }
        return result
    }

    private func cycleIndex(of occurrence: Date, anchoredAt anchor: Date, recurrence: TaskRecurrence) throws -> Int {
        if occurrence == anchor { return 0 }
        guard occurrence > anchor else { throw RecurrenceError.offGridOccurrence }
        let previousInstant = Date(timeIntervalSinceReferenceDate: occurrence.timeIntervalSinceReferenceDate.nextDown)
        let result = try firstCycle(after: previousInstant, anchor: anchor, recurrence: recurrence)
        guard result.date == occurrence else { throw RecurrenceError.offGridOccurrence }
        return result.cycle
    }

    private func firstCycle(after threshold: Date, anchor: Date, recurrence: TaskRecurrence) throws -> (date: Date, cycle: Int) {
        try validate(date: anchor)
        guard recurrence.interval > 0 else { throw RecurrenceError.invalidCalculation }
        var low = 0
        var high = 1
        // Within the supported Gregorian/ISO calendar range, anchor-derived
        // positive daily/weekly/monthly dates are strictly monotonic. An
        // unrepresentable probe brackets the upper limit; binary search can
        // still find the last valid portion without an arbitrary cycle cap.
        while let candidate = try? advance(anchor, recurrence: recurrence, intervals: high), candidate <= threshold {
            low = high
            let (doubled, overflow) = high.multipliedReportingOverflow(by: 2)
            guard !overflow else { throw RecurrenceError.invalidCalculation }
            high = doubled
        }
        while high - low > 1 {
            let middle = low + (high - low) / 2
            if let candidate = try? advance(anchor, recurrence: recurrence, intervals: middle), candidate <= threshold {
                low = middle
            } else {
                high = middle
            }
        }
        let result = try advance(anchor, recurrence: recurrence, intervals: high)
        guard result > threshold else { throw RecurrenceError.invalidCalculation }
        return (result, high)
    }

    private func validate(date: Date) throws {
        guard calendar.identifier == .gregorian || calendar.identifier == .iso8601,
              date.timeIntervalSinceReferenceDate.isFinite,
              calendar.component(.era, from: date) == 1,
              (1...9999).contains(calendar.component(.year, from: date)) else {
            throw RecurrenceError.invalidCalculation
        }
    }

    private func upperDate() throws -> Date {
        guard let date = calendar.date(from: DateComponents(era: 1, year: 9999, month: 12, day: 31, hour: 23, minute: 59, second: 59)) else {
            throw RecurrenceError.invalidCalculation
        }
        return date
    }

    private func monthlyAdvance(_ date: Date, months: Int) throws -> Date {
        let original = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond, .timeZone], from: date)
        var firstOfMonth = DateComponents()
        firstOfMonth.year = original.year
        firstOfMonth.month = original.month
        firstOfMonth.day = 1
        firstOfMonth.hour = original.hour
        firstOfMonth.minute = original.minute
        firstOfMonth.second = original.second
        firstOfMonth.nanosecond = original.nanosecond
        firstOfMonth.timeZone = original.timeZone
        guard let first = calendar.date(from: firstOfMonth),
              let targetMonth = calendar.date(byAdding: .month, value: months, to: first),
              let range = calendar.range(of: .day, in: .month, for: targetMonth) else {
            throw RecurrenceError.invalidCalculation
        }
        var target = calendar.dateComponents([.year, .month, .hour, .minute, .second, .nanosecond, .timeZone], from: targetMonth)
        target.day = min(original.day ?? 1, range.count)
        guard let result = calendar.date(from: target) else { throw RecurrenceError.invalidCalculation }
        return result
    }
}
