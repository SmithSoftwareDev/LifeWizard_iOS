import Foundation

struct TaskBatchSaveResult: Equatable {
    var created: [LifeTask]
    var skippedDuplicateTitles: [String]
}

extension Notification.Name {
    static let lifeWizardTasksDidChange = Notification.Name("LifeWizardTasksDidChange")
}

@MainActor
final class TaskService {
    private let repository: any TaskRepository
    private var recurrenceEngine: RecurrenceEngine
    private var mutationHandler: (() -> Void)?

    init(repository: any TaskRepository, recurrenceEngine: RecurrenceEngine = RecurrenceEngine()) {
        self.repository = repository
        self.recurrenceEngine = recurrenceEngine
    }

    func setMutationHandler(_ handler: @escaping () -> Void) {
        mutationHandler = handler
    }

    func allTasks() throws -> [LifeTask] { try repository.fetchTasks() }

    /// Read-only authority for thread/session consumers. Absence is distinct
    /// from ambiguous or unreadable storage, which must propagate as an error.
    func uniqueTask(id: UUID) throws -> LifeTask? {
        let matches = try repository.fetchTasks().filter { $0.id == id }
        guard matches.count <= 1 else { throw TaskRepositoryError.invalidStoredData }
        return matches.first
    }

    func unambiguousTasksByID() throws -> [UUID: LifeTask] {
        Dictionary(grouping: try repository.fetchTasks(), by: \.id)
            .compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    /// Read the real series record; unlike mutation-time legacy adoption, this
    /// accessor must never synthesize lifecycle state or a comparison timestamp.
    func terminalEffectSnapshot(for task: LifeTask, resultingStatus: TaskStatus) throws -> TerminalEffectSnapshot {
        let current = try authoritativeTask(matching: task)
        guard current.status.isOpen, !resultingStatus.isOpen else {
            throw ConversationExecutionError.terminalStateUnavailable
        }
        var series: RecurrenceSeriesState?
        if current.recurrence != nil || current.recurrenceSeriesID != nil {
            guard let id = current.recurrenceSeriesID,
                  let stored = try repository.fetchRecurrenceSeries(id: id), stored.id == id,
                  current.recurrenceAnchorDate != nil, current.recurrenceOccurrenceDate != nil,
                  current.isRecurrenceSeriesActive != nil, current.hasAdvancedRecurrence != nil else {
                throw ConversationExecutionError.terminalStateUnavailable
            }
            series = stored
        }
        return TerminalEffectSnapshot(task: current, resultingStatus: resultingStatus, series: series)
    }

    func create(draft: TaskDraft, at date: Date = Date(), willAttemptWrite: (() throws -> Void)? = nil) throws -> LifeTask {
        var task = try LifeTask(id: draft.id, draft: draft, createdAt: date)
        let series = try configureRecurrence(for: &task, replacing: nil, existingSeries: nil, at: date)
        try validateGraph(replacing: [], adding: [task], requireStrictGraph: task.parentTaskID != nil || !task.dependencyIDs.isEmpty)
        try willAttemptWrite?()
        try repository.save([task], recurrenceSeries: series)
        notifyMutation()
        return task
    }

    func update(_ task: LifeTask, from draft: TaskDraft, at date: Date = Date(), confirmLegacyAdvancement: Bool = false,
                willAttemptWrite: (() throws -> Void)? = nil) throws -> LifeTask {
        let current = try authoritativeTask(matching: task)
        var updated = current
        var authoritativeDraft = draft
        // Series fields are service-owned. A stale editor may change user
        // fields, but it may never revive or replace a recurrence lifecycle.
        authoritativeDraft.recurrenceSeriesID = current.recurrenceSeriesID
        authoritativeDraft.recurrenceAnchorDate = current.recurrenceAnchorDate
        authoritativeDraft.recurrenceOccurrenceDate = current.recurrenceOccurrenceDate
        authoritativeDraft.isRecurrenceSeriesActive = current.isRecurrenceSeriesActive
        try updated.update(from: authoritativeDraft, at: date)
        let existingSeries = try seriesState(for: current, at: date)
        let series = try configureRecurrence(
            for: &updated,
            replacing: current,
            existingSeries: existingSeries,
            at: date
        )
        try validateGraph(replacing: [current], adding: [updated])
        let saved = try persist(updated, replacing: current, recurrenceSeries: series, at: date,
            confirmLegacyAdvancement: confirmLegacyAdvancement, willAttemptWrite: willAttemptWrite)
        notifyMutation()
        return saved
    }

    func setStatus(_ status: TaskStatus, for task: LifeTask, at date: Date = Date(), confirmLegacyAdvancement: Bool = false,
                   willAttemptWrite: (() throws -> Void)? = nil) throws -> LifeTask {
        let current = try authoritativeTask(matching: task)
        var updated = current
        updated.setStatus(status, at: date)
        try validateGraph(replacing: [current], adding: [updated])
        let saved = try persist(
            updated,
            replacing: current,
            recurrenceSeries: try seriesState(for: current, at: date),
            at: date,
            confirmLegacyAdvancement: confirmLegacyAdvancement,
            willAttemptWrite: willAttemptWrite
        )
        notifyMutation()
        return saved
    }

    /// Changes only a task's planning location. The caller snapshot remains an
    /// optimistic-concurrency guard; no draft reconstruction can reset other
    /// fields such as recurrence, reminders, or graph relationships.
    func setOrganization(_ organization: TaskOrganization, for task: LifeTask, at date: Date = Date(),
                         willAttemptWrite: (() throws -> Void)? = nil) throws -> LifeTask {
        let current = try authoritativeTask(matching: task)
        guard current.organization != organization else { return current }
        var updated = current
        updated.organization = organization
        updated.modifiedAt = date
        try validateGraph(replacing: [current], adding: [updated])
        // Planning-location changes must not enter the recurrence persistence
        // path. That path may infer legacy advancement provenance or materialize
        // series state; this operation is deliberately limited to the copied
        // authoritative task row and its modified timestamp.
        try willAttemptWrite?()
        try repository.save(updated)
        notifyMutation()
        return updated
    }

    func endRecurrence(for task: LifeTask, at date: Date = Date()) throws -> LifeTask {
        let current = try authoritativeTask(matching: task)
        guard let seriesID = current.recurrenceSeriesID else {
            throw ConversationExecutionError.notRecurring(current.title)
        }
        var updated = current
        updated.isRecurrenceSeriesActive = false
        updated.modifiedAt = date
        let ended = RecurrenceSeriesState(id: seriesID, isActive: false, modifiedAt: date)
        try repository.save([updated], recurrenceSeries: ended)
        notifyMutation()
        return updated
    }

    func delete(_ task: LifeTask) throws {
        let current = try authoritativeTask(matching: task)
        // A canonical UUID graph drops duplicate rows. Deletion must inspect
        // every retained reference, even on an otherwise corrupt source row.
        let rows = try repository.fetchTasks()
        let references = (children: rows.filter { $0.parentTaskID == current.id },
                          dependents: rows.filter { $0.dependencyIDs.contains(current.id) })
        if !references.children.isEmpty { throw TaskGraphError.referencedByChildren(references.children.count) }
        if !references.dependents.isEmpty { throw TaskGraphError.referencedByDependencies(references.dependents.count) }
        try repository.delete(id: task.id)
        notifyMutation()
    }

    func saveReviewedDrafts(_ drafts: [TaskDraft], at date: Date = Date(),
                            willAttemptWrite: (() throws -> Void)? = nil) throws -> TaskBatchSaveResult {
        let existingOpenTitles = Set(try repository.fetchTasks().filter(\.isOpen).map(\.normalizedTitle))
        var knownTitles = existingOpenTitles
        var prepared: [(task: LifeTask, series: RecurrenceSeriesState?)] = []
        var skipped: [String] = []

        // Validate all non-duplicates before saving any of them, so a bad
        // recurring draft cannot leave a misleading, partially saved batch.
        for draft in drafts {
            var task = try LifeTask(id: draft.id, draft: draft, createdAt: date)
            if knownTitles.contains(task.normalizedTitle) {
                skipped.append(task.title)
                continue
            }
            let series = try configureRecurrence(for: &task, replacing: nil, existingSeries: nil, at: date)
            prepared.append((task, series))
            knownTitles.insert(task.normalizedTitle)
        }

        try validateGraph(
            replacing: [],
            adding: prepared.map(\.task),
            requireStrictGraph: prepared.contains { $0.task.parentTaskID != nil || !$0.task.dependencyIDs.isEmpty }
        )

        try willAttemptWrite?()
        try repository.saveBatch(
            prepared.map(\.task),
            recurrenceSeries: prepared.compactMap(\.series)
        )
        if !prepared.isEmpty { notifyMutation() }
        return TaskBatchSaveResult(created: prepared.map(\.task), skippedDuplicateTitles: skipped)
    }

    func createProject(title: String, subtaskTitles: [String], at date: Date = Date()) throws -> [LifeTask] {
        let existingTitles = Set(try repository.fetchTasks().filter(\.isOpen).map(\.normalizedTitle))
        var proposedTitles = Set<String>()
        for value in [title] + subtaskTitles {
            let normalized = value.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard proposedTitles.insert(normalized).inserted, !existingTitles.contains(normalized) else {
                throw TaskGraphError.duplicateOpenTitle
            }
        }
        let projectDraft = TaskDraft(title: title)
        let project = try LifeTask(id: projectDraft.id, draft: projectDraft, createdAt: date)
        let children = try subtaskTitles.map { title in
            let draft = TaskDraft(title: title, parentTaskID: project.id)
            return try LifeTask(id: draft.id, draft: draft, createdAt: date)
        }
        let all = [project] + children
        try validateGraph(replacing: [], adding: all, requireStrictGraph: true)
        try repository.saveBatch(all, recurrenceSeries: [])
        notifyMutation()
        return all
    }

    func createSubtasks(for parent: LifeTask, titles: [String], at date: Date = Date()) throws -> [LifeTask] {
        let currentParent = try authoritativeTask(matching: parent)
        let existingTitles = Set(try repository.fetchTasks().filter(\.isOpen).map(\.normalizedTitle))
        var proposedTitles = Set<String>()
        for title in titles {
            let normalized = title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard !normalized.isEmpty, proposedTitles.insert(normalized).inserted, !existingTitles.contains(normalized) else {
                throw TaskGraphError.duplicateOpenTitle
            }
        }
        let tasks = try titles.map { title in
            let draft = TaskDraft(title: title, parentTaskID: currentParent.id)
            return try LifeTask(id: draft.id, draft: draft, createdAt: date)
        }
        try validateGraph(replacing: [], adding: tasks, requireStrictGraph: true)
        try repository.saveBatch(tasks, recurrenceSeries: [])
        notifyMutation()
        return tasks
    }

    func move(_ task: LifeTask, toParent parentID: UUID?, at date: Date = Date()) throws -> LifeTask {
        var draft = task.draft
        draft.parentTaskID = parentID
        return try update(task, from: draft, at: date)
    }

    func setDependencies(_ dependencies: [UUID], for task: LifeTask, at date: Date = Date()) throws -> LifeTask {
        var draft = task.draft
        draft.dependencyIDs = dependencies
        return try update(task, from: draft, at: date)
    }

    func projectProgress(for taskID: UUID) throws -> ProjectProgress {
        TaskGraph(tasks: try repository.fetchTasks()).progress(for: taskID)
    }

    func blockers(for taskID: UUID) throws -> [LifeTask] {
        let tasks = try repository.fetchTasks()
        guard let task = tasks.first(where: { $0.id == taskID }) else { throw TaskRepositoryError.taskNotFound }
        return TaskGraph(tasks: tasks).blockers(for: task).compactMap {
            if case let .prerequisite(blocker) = $0 { return blocker }
            return nil
        }
    }

    private func notifyMutation() {
        mutationHandler?()
        NotificationCenter.default.post(name: .lifeWizardTasksDidChange, object: self)
    }

    private func authoritativeTask(matching snapshot: LifeTask) throws -> LifeTask {
        let current = try repository.fetchUniqueTask(id: snapshot.id)
        // A first-match adapter cannot establish authority if stored identities
        // are ambiguous. Reject only this target, preserving safe edits beside
        // unrelated historical corruption. Retain the exact read's error path.
        // A clock value is not a unique revision: two saves may share it.
        // Editors already carry the complete authoritative snapshot, so reject
        // a changed record even when its modification timestamp collides.
        guard current == snapshot else { throw TaskRepositoryError.staleTask }
        return current
    }

    private func persist(
        _ updated: LifeTask,
        replacing current: LifeTask,
        recurrenceSeries: RecurrenceSeriesState?,
        at date: Date,
        confirmLegacyAdvancement: Bool = false,
        willAttemptWrite: (() throws -> Void)? = nil
    ) throws -> LifeTask {
        var savedTask = updated
        if current.status == .completed, updated.status == .completed {
            savedTask.completedAt = current.completedAt
        }
        // Do not infer eligibility from missing successor records. They may
        // have been deleted. A legacy terminal source or a later sibling only
        // justifies the conservative consumed state, never a fresh entitlement.
        if savedTask.hasAdvancedRecurrence == nil, current.recurrenceSeriesID != nil {
            let laterSibling = try repository.fetchTasks().contains { candidate in
                candidate.id != current.id && candidate.recurrenceSeriesID == current.recurrenceSeriesID &&
                candidate.recurrenceOccurrenceDate.map { $0 > (current.recurrenceOccurrenceDate ?? .distantFuture) } == true
            }
            if !current.status.isOpen || laterSibling { savedTask.hasAdvancedRecurrence = true }
        }
        let reachesTerminalState = current.status.isOpen && !savedTask.status.isOpen
        if reachesTerminalState, recurrenceSeries?.isActive == true,
           savedTask.isRecurrenceSeriesActive == true, savedTask.hasAdvancedRecurrence != true {
            guard savedTask.recurrence != nil, savedTask.recurrenceAnchorDate != nil,
                  savedTask.recurrenceOccurrenceDate != nil,
                  savedTask.scheduledStart != nil || savedTask.dueDate != nil else {
                throw RecurrenceError.missingSchedule
            }
        }
        if reachesTerminalState,
           let recurrenceSeries,
           recurrenceSeries.isActive,
           savedTask.isRecurrenceSeriesActive == true,
           savedTask.recurrenceAnchorDate != nil,
           savedTask.recurrenceOccurrenceDate != nil,
           savedTask.hasAdvancedRecurrence != true {
            guard savedTask.hasAdvancedRecurrence == false || confirmLegacyAdvancement else {
                throw RecurrenceError.unknownAdvancementHistory
            }
            guard let successor = try recurrenceEngine.successor(
                for: savedTask,
                terminalDate: date,
                isSeriesActive: recurrenceSeries.isActive
            ) else { throw RecurrenceError.missingSchedule }
            savedTask.hasAdvancedRecurrence = true
            // Keep the earlier same-date duplicate guard as defense for
            // malformed legacy series. Durable per-source provenance is the
            // primary entitlement check and survives deleted successors.
            let existing = try repository.fetchTasks()
            let successorAlreadyExists = existing.contains { candidate in
                candidate.id != current.id &&
                    candidate.recurrenceSeriesID == successor.recurrenceSeriesID &&
                    candidate.recurrenceOccurrenceDate == successor.recurrenceOccurrenceDate
            }
            if successorAlreadyExists {
                try willAttemptWrite?()
                try repository.save([savedTask], recurrenceSeries: recurrenceSeries)
            } else {
                try validateGraph(replacing: [current], adding: [savedTask, successor])
                try willAttemptWrite?()
                try repository.save([savedTask, successor], recurrenceSeries: recurrenceSeries)
            }
        } else {
            try willAttemptWrite?()
            try repository.save([savedTask], recurrenceSeries: recurrenceSeries)
        }
        return savedTask
    }

    private func validateGraph(
        replacing originals: [LifeTask],
        adding replacements: [LifeTask],
        requireStrictGraph: Bool = false
    ) throws {
        let stored = try repository.fetchTasks()
        let identities = Dictionary(grouping: stored, by: \.id)
        for replacement in replacements {
            // Existing edges must remain unambiguous for a write that retains
            // them. Removing a corrupt edge is still a supported repair.
            let endpoints = replacement.dependencyIDs + (replacement.parentTaskID.map { [$0] } ?? [])
            for endpoint in Set(endpoints) where identities[endpoint, default: []].count > 1 {
                throw TaskGraphError.duplicateTaskID
            }
        }
        let removed = Set(originals.map(\.id))
        let added = Set(replacements.map(\.id))
        // The global historical duplicate issue cannot describe a NEW identity
        // collision. Check additions explicitly before subtracting issue sets.
        guard added.count == replacements.count,
              added.intersection(Set(stored.map(\.id))).subtracting(removed).isEmpty else {
            throw TaskGraphError.duplicateTaskID
        }
        let baselineIssues = TaskGraph(tasks: stored).integrityIssues()
        var all = stored
        all.removeAll { removed.contains($0.id) }
        all.append(contentsOf: replacements)
        let candidate = TaskGraph(tasks: all)
        let candidateIssues = candidate.integrityIssues()
        if requireStrictGraph {
            guard candidateIssues.isEmpty else { throw candidateIssues.sorted(by: { $0.sortKey < $1.sortKey }).first!.error }
            return
        }
        let introduced = candidateIssues.subtracting(baselineIssues)
        if let issue = introduced.sorted(by: { $0.sortKey < $1.sortKey }).first {
            throw issue.error
        }

        // An edit may preserve historical corruption elsewhere, but it may not
        // change parent/dependency fields while leaving that task malformed.
        for original in originals {
            guard let replacement = replacements.first(where: { $0.id == original.id }) else { continue }
            let changedRelationships = original.parentTaskID != replacement.parentTaskID || original.dependencyIDs != replacement.dependencyIDs
            guard changedRelationships else { continue }
            if let issue = candidateIssues.first(where: { $0.taskID == replacement.id }) {
                throw issue.error
            }
        }
    }

    private func seriesState(for task: LifeTask, at date: Date) throws -> RecurrenceSeriesState? {
        guard let seriesID = task.recurrenceSeriesID else { return nil }
        if let stored = try repository.fetchRecurrenceSeries(id: seriesID) { return stored }
        // The first M5 revision persisted occurrence metadata before a
        // separate series record existed. Adopt active series once; an ended
        // series is never inferred active from a stale task snapshot.
        guard task.isRecurrenceSeriesActive == true else { return nil }
        return RecurrenceSeriesState(id: seriesID, isActive: true, modifiedAt: date)
    }

    private func configureRecurrence(
        for task: inout LifeTask,
        replacing existing: LifeTask?,
        existingSeries: RecurrenceSeriesState?,
        at date: Date
    ) throws -> RecurrenceSeriesState? {
        // Check before clearing recurrence metadata: removing both the rule
        // and the final date in one draft must not implicitly end an active
        // series. The separate end-series operation remains authoritative.
        if task.scheduledStart == nil, task.dueDate == nil,
           (existingSeries?.isActive ?? existing?.isRecurrenceSeriesActive) == true {
            throw RecurrenceError.cannotRemoveActiveSchedule
        }
        guard task.recurrence != nil else {
            let terminated = existingSeries.map { RecurrenceSeriesState(id: $0.id, isActive: false, modifiedAt: date) }
            try recurrenceEngine.establishSeries(for: &task)
            return terminated
        }

        guard let schedule = task.scheduledStart ?? task.dueDate else {
            if existing == nil { throw TaskValidationError.recurrenceNeedsSchedule }
            if (existingSeries?.isActive ?? existing?.isRecurrenceSeriesActive) == true {
                throw RecurrenceError.cannotRemoveActiveSchedule
            }
            // A pre-M5 row can carry recurrence metadata without an anchor.
            // Keep it inert rather than inventing a schedule or deleting data.
            return existingSeries
        }

        guard let existing else {
            try recurrenceEngine.establishSeries(for: &task)
            task.hasAdvancedRecurrence = false
            guard let seriesID = task.recurrenceSeriesID else { return nil }
            return RecurrenceSeriesState(id: seriesID, isActive: true, modifiedAt: date)
        }

        if existingSeries?.isActive == false {
            task.recurrenceSeriesID = existing.recurrenceSeriesID
            task.recurrenceAnchorDate = existing.recurrenceAnchorDate
            task.recurrenceOccurrenceDate = existing.recurrenceOccurrenceDate
            task.isRecurrenceSeriesActive = false
            return existingSeries
        }

        let scheduleChanged = existing.scheduledStart != task.scheduledStart ||
            existing.dueDate != task.dueDate || existing.recurrence != task.recurrence
        if scheduleChanged {
            task.recurrenceAnchorDate = schedule
            task.recurrenceOccurrenceDate = schedule
        }
        try recurrenceEngine.establishSeries(for: &task)
        // An explicit first schedule on an inert, never-established task is a
        // new series. An existing series with nil provenance remains unknown.
        if existing.recurrenceSeriesID == nil, task.hasAdvancedRecurrence == nil {
            task.hasAdvancedRecurrence = false
        }
        guard let seriesID = task.recurrenceSeriesID else { return existingSeries }
        task.isRecurrenceSeriesActive = true
        return RecurrenceSeriesState(id: seriesID, isActive: true, modifiedAt: existingSeries?.modifiedAt ?? date)
    }
}
