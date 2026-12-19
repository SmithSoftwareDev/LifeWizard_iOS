import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class OneActionLoopTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 70_000_000)

    func testSelectsOneRealTaskUsingDeterministicUrgencyOrdering() throws {
        let overdue = try task("00000000-0000-0000-0000-000000000301", "Overdue inbox", due: now.addingTimeInterval(-60))
        let nowTask = try task("00000000-0000-0000-0000-000000000302", "Now task", organization: .now)
        let loop = makeLoop(tasks: [nowTask, overdue])

        let snapshot = try loop.reload(at: now)

        XCTAssertEqual(recommended(snapshot).id, overdue.id)
        XCTAssertTrue(recommendedExplanation(snapshot).contains("deadline has passed"))
    }

    func testExcludesCompletedBlockedWaitingFutureLaterAndIncompatibleTasks() throws {
        let prerequisite = try task("00000000-0000-0000-0000-000000000303", "Unfinished prerequisite")
        let blocked = try task("00000000-0000-0000-0000-000000000304", "Blocked", dependencies: [prerequisite.id])
        let completed = try task("00000000-0000-0000-0000-000000000305", "Completed", status: .completed)
        let waiting = try task("00000000-0000-0000-0000-000000000306", "Waiting", status: .waiting)
        let future = try task("00000000-0000-0000-0000-000000000307", "Future", scheduled: now.addingTimeInterval(3600))
        let later = try task("00000000-0000-0000-0000-000000000308", "Later", organization: .later)
        let incompatible = try task("00000000-0000-0000-0000-000000000309", "Too long", duration: 30)
        let eligible = try task("00000000-0000-0000-0000-000000000310", "Fits now", duration: 10)
        let loop = makeLoop(
            tasks: [prerequisite, blocked, completed, waiting, future, later, incompatible, eligible],
            context: CapacityContext(availableMinutes: 10)
        )

        XCTAssertEqual(recommended(try loop.reload(at: now)).id, eligible.id)
    }

    func testSkipIsTemporaryAndDoesNotMutateTaskOrFocus() throws {
        let first = try task("00000000-0000-0000-0000-000000000311", "First", organization: .now)
        let second = try task("00000000-0000-0000-0000-000000000312", "Second")
        let context = CapacityContext(focusedTaskID: first.id)
        let repository = OneActionTaskRepository(tasks: [first, second])
        let sessions = OneActionConversationRepository(session: context)
        let loop = OneActionLoop(taskService: TaskService(repository: repository), conversationRepository: sessions)
        let displayed = recommended(try loop.reload(at: now))

        let afterSkip = try loop.skip(displayed: displayed, at: now)

        XCTAssertEqual(recommended(afterSkip).id, second.id)
        XCTAssertEqual(repository.tasks, [first, second])
        XCTAssertEqual(sessions.session, context)
    }

    func testSkipExhaustionDoesNotCycleAndResetRestoresSelection() throws {
        let only = try task("00000000-0000-0000-0000-000000000313", "Only task")
        let loop = makeLoop(tasks: [only])
        let displayed = recommended(try loop.reload(at: now))

        let exhausted = try loop.skip(displayed: displayed, at: now)
        XCTAssertEqual(exhausted.recommendation, .skippedExhausted)

        let restored = try loop.resetSkipped(at: now)
        XCTAssertEqual(recommended(restored).id, only.id)
    }

    func testFailurePresentationKeepsAnExplicitReloadPathAfterAlertDismissal() {
        let loadingFailure = TodayPresentationState.failed(.loading("Task storage is unavailable."))
        XCTAssertFalse(loadingFailure.isLoading)
        XCTAssertTrue(loadingFailure.showsReload)
        XCTAssertEqual(TodayPresentationFailure.loading("Task storage is unavailable.").title, "Couldn’t Load Today")

        let actionFailure = TodayPresentationState.failed(.action("The task changed."))
        XCTAssertFalse(actionFailure.isLoading)
        XCTAssertTrue(actionFailure.showsReload)
        XCTAssertEqual(TodayPresentationFailure.action("The task changed.").title, "Couldn’t Update Task")
    }

    func testSkippingProjectChildSelectsAnotherConcreteActionInsteadOfProject() throws {
        let project = try task("00000000-0000-0000-0000-000000000328", "Project", organization: .now)
        let child = try task(
            "00000000-0000-0000-0000-000000000329",
            "Project child",
            priority: .high,
            parentID: project.id
        )
        let alternative = try task("00000000-0000-0000-0000-000000000330", "Alternative")
        let loop = makeLoop(tasks: [project, child, alternative])
        let displayed = recommended(try loop.reload(at: now))
        XCTAssertEqual(displayed.id, child.id)

        let replacement = try loop.skip(displayed: displayed, at: now)

        XCTAssertEqual(recommended(replacement).id, alternative.id)
    }

    func testSkippingOnlyProjectChildExhaustsInsteadOfPromotingProjectAndResetRestoresChild() throws {
        let project = try task("00000000-0000-0000-0000-000000000331", "Project", organization: .now)
        let child = try task(
            "00000000-0000-0000-0000-000000000332",
            "Only project child",
            parentID: project.id
        )
        let loop = makeLoop(tasks: [project, child])
        let displayed = recommended(try loop.reload(at: now))
        XCTAssertEqual(displayed.id, child.id)

        XCTAssertEqual(try loop.skip(displayed: displayed, at: now).recommendation, .skippedExhausted)
        XCTAssertEqual(recommended(try loop.resetSkipped(at: now)).id, child.id)
    }

    func testProjectRemainsEligibleWhenItsOnlyChildIsGenuinelyIneligible() throws {
        let project = try task("00000000-0000-0000-0000-000000000339", "Project")
        let futureChild = try task(
            "00000000-0000-0000-0000-000000000340",
            "Future child",
            scheduled: now.addingTimeInterval(60),
            parentID: project.id
        )
        let loop = makeLoop(tasks: [project, futureChild])

        XCTAssertEqual(recommended(try loop.reload(at: now)).id, project.id)
    }

    func testDeadlineBoundaryRefreshesAndChangesUrgencyOrdering() throws {
        let deadline = now.addingTimeInterval(300)
        let dueSoon = try task("00000000-0000-0000-0000-000000000333", "Due soon", due: deadline)
        let urgent = try task("00000000-0000-0000-0000-000000000334", "Urgent", priority: .urgent)
        let selector = NextActionSelector()
        let planner = TodayRefreshPlanner(calendar: utcCalendar)

        XCTAssertEqual(selectedID(selector.select(from: [dueSoon, urgent], using: CapacityContext(), now: now)), urgent.id)
        XCTAssertEqual(planner.nextRefresh(after: now, tasks: [dueSoon, urgent]), deadline)
        XCTAssertEqual(selectedID(selector.select(from: [dueSoon, urgent], using: CapacityContext(), now: deadline)), dueSoon.id)
    }

    func testUnscheduledInboxRecommendationCannotShowAnAllClear() throws {
        let inbox = try task("00000000-0000-0000-0000-000000000323", "Inbox task")
        let snapshot = try makeLoop(tasks: [inbox]).reload(at: now)

        XCTAssertEqual(recommended(snapshot).id, inbox.id)
        XCTAssertTrue(snapshot.plan.overdue.isEmpty)
        XCTAssertTrue(snapshot.plan.dueToday.isEmpty)
        XCTAssertTrue(snapshot.plan.scheduledNow.isEmpty)
        XCTAssertTrue(snapshot.plan.urgentUndated.isEmpty)
        XCTAssertTrue(snapshot.plan.waiting.isEmpty)
        XCTAssertFalse(snapshot.showsNothingNeedsAttention)
    }

    func testEmptyTodayStateRequiresNoOpenActiveTask() throws {
        let completed = try task("00000000-0000-0000-0000-000000000324", "Completed task", status: .completed)
        let empty = try makeLoop(tasks: [completed]).reload(at: now)
        XCTAssertTrue(empty.showsNothingNeedsAttention)

        let unknownDuration = try task("00000000-0000-0000-0000-000000000325", "Unknown duration")
        let noFit = try makeLoop(
            tasks: [unknownDuration],
            context: CapacityContext(availableMinutes: 10)
        ).reload(at: now)
        XCTAssertFalse(noFit.showsNothingNeedsAttention)
    }

    func testCompleteIsExactlyOnceAndRefreshesFromAuthoritativeTaskState() throws {
        let task = try self.task("00000000-0000-0000-0000-000000000314", "Complete once")
        let repository = OneActionTaskRepository(tasks: [task])
        let loop = OneActionLoop(
            taskService: TaskService(repository: repository),
            conversationRepository: OneActionConversationRepository()
        )
        let displayed = recommended(try loop.reload(at: now))

        guard case let .reloaded(after) = try loop.complete(displayed: displayed, at: now.addingTimeInterval(1)) else {
            return XCTFail("A successful completion should reload Today.")
        }
        XCTAssertEqual(repository.tasks.first?.status, .completed)
        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(2))) { error in
            XCTAssertEqual(error as? OneActionLoopError, .staleRecommendation)
        }
        XCTAssertEqual(repository.tasks.filter { $0.status == .completed }.count, 1)
        if case let .task(recommended, _) = after.recommendation {
            XCTAssertNotEqual(recommended.id, displayed.id)
        }
    }

    func testCompleteUsesTaskServiceRecurrenceSafeguards() throws {
        let calendar = utcCalendar
        let repository = OneActionTaskRepository(tasks: [])
        let service = TaskService(repository: repository, recurrenceEngine: RecurrenceEngine(calendar: calendar))
        let recurring = try service.create(
            draft: TaskDraft(
                title: "Daily recurring task",
                scheduledStart: now,
                recurrence: TaskRecurrence(frequency: .daily, interval: 1)
            ),
            at: now
        )
        let loop = OneActionLoop(taskService: service, conversationRepository: OneActionConversationRepository())

        _ = try loop.complete(displayed: recommended(try loop.reload(at: now)), at: now.addingTimeInterval(1))

        XCTAssertEqual(repository.tasks.count, 2)
        XCTAssertEqual(try repository.fetchTask(id: recurring.id).status, .completed)
        XCTAssertEqual(try repository.fetchTask(id: recurring.id).hasAdvancedRecurrence, true)
    }

    func testStaleAndDeletedDisplayedTasksAreRejectedWithoutMutation() throws {
        let original = try task("00000000-0000-0000-0000-000000000315", "Changing task")
        let repository = OneActionTaskRepository(tasks: [original])
        let loop = OneActionLoop(
            taskService: TaskService(repository: repository),
            conversationRepository: OneActionConversationRepository()
        )
        let displayed = recommended(try loop.reload(at: now))
        var changed = original
        var draft = changed.draft
        draft.title = "Changed task"
        try changed.update(from: draft, at: now.addingTimeInterval(1))
        repository.tasks = [changed]

        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(2))) { error in
            XCTAssertEqual(error as? OneActionLoopError, .staleRecommendation)
        }
        XCTAssertEqual(repository.tasks, [changed])

        repository.tasks = []
        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(3))) { error in
            XCTAssertEqual(error as? OneActionLoopError, .taskMissing)
        }
    }

    func testDeletedRecommendationCannotCompleteAReplacementTask() throws {
        let first = try task("00000000-0000-0000-0000-000000000326", "Original", organization: .now)
        let replacement = try task("00000000-0000-0000-0000-000000000327", "Replacement")
        let repository = OneActionTaskRepository(tasks: [first, replacement])
        let loop = OneActionLoop(
            taskService: TaskService(repository: repository),
            conversationRepository: OneActionConversationRepository()
        )
        let displayed = recommended(try loop.reload(at: now))
        XCTAssertEqual(displayed.id, first.id)

        repository.tasks = [replacement]
        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(1))) { error in
            XCTAssertEqual(error as? OneActionLoopError, .taskMissing)
        }
        XCTAssertEqual(repository.tasks, [replacement])
        XCTAssertEqual(repository.tasks.first?.status, .pending)
    }

    func testTaskAndContextReadFailuresDoNotReturnARecommendation() throws {
        let task = try self.task("00000000-0000-0000-0000-000000000316", "Read failure")
        let tasks = OneActionTaskRepository(tasks: [task])
        let sessions = OneActionConversationRepository()
        let loop = OneActionLoop(taskService: TaskService(repository: tasks), conversationRepository: sessions)
        _ = try loop.reload(at: now)

        tasks.failTaskReads = true
        XCTAssertThrowsError(try loop.reload(at: now))
        tasks.failTaskReads = false
        sessions.failSessionReads = true
        XCTAssertThrowsError(try loop.reload(at: now))
    }

    func testPostCommitRefreshFailureReturnsNeedsReloadWithoutReplay() throws {
        let task = try self.task("00000000-0000-0000-0000-000000000317", "Refresh failure")
        let repository = OneActionTaskRepository(tasks: [task])
        let loop = OneActionLoop(
            taskService: TaskService(repository: repository),
            conversationRepository: OneActionConversationRepository()
        )
        let displayed = recommended(try loop.reload(at: now))
        repository.failTaskReadsAfterNextCommit = true

        guard case .needsReload = try loop.complete(displayed: displayed, at: now.addingTimeInterval(1)) else {
            return XCTFail("A post-commit read failure must require an explicit reload.")
        }
        XCTAssertEqual(repository.tasks.first?.status, .completed)
        XCTAssertTrue(repository.failTaskReads, "The read fault must be armed by the committed write, not an incidental read count.")
        repository.failTaskReads = false
        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(2)))
        XCTAssertEqual(repository.tasks.filter { $0.status == .completed }.count, 1)
    }

    func testContextChangeResetsLocalSkipCycle() throws {
        let first = try task("00000000-0000-0000-0000-000000000318", "First task", organization: .now)
        let second = try task("00000000-0000-0000-0000-000000000319", "Second task")
        let sessions = OneActionConversationRepository()
        let loop = OneActionLoop(
            taskService: TaskService(repository: OneActionTaskRepository(tasks: [first, second])),
            conversationRepository: sessions
        )
        let displayed = recommended(try loop.reload(at: now))
        XCTAssertEqual(recommended(try loop.skip(displayed: displayed, at: now)).id, second.id)

        sessions.session.interruptionLikely = false
        XCTAssertEqual(recommended(try loop.reload(at: now)).id, first.id)
    }

    func testClarificationAndGuidedInboxChangesDoNotResetLocalSkipCycle() throws {
        let first = try task("00000000-0000-0000-0000-000000000335", "First task", organization: .now)
        let second = try task("00000000-0000-0000-0000-000000000336", "Second task")
        let sessions = OneActionConversationRepository()
        let loop = OneActionLoop(
            taskService: TaskService(repository: OneActionTaskRepository(tasks: [first, second])),
            conversationRepository: sessions
        )
        let displayed = recommended(try loop.reload(at: now))
        XCTAssertEqual(recommended(try loop.skip(displayed: displayed, at: now)).id, second.id)

        sessions.session.activeClarification = ConversationClarification(
            sourceText: "Complete first task",
            intent: .complete,
            candidates: [ClarificationCandidate(task: first)],
            createdAt: now
        )
        XCTAssertEqual(recommended(try loop.reload(at: now)).id, second.id)

        sessions.session.guidedInboxSession = try InboxTriageSession(
            currentTaskID: second.id,
            visitedTaskIDs: [second.id]
        )
        XCTAssertEqual(recommended(try loop.reload(at: now)).id, second.id)
    }

    func testCompleteClearsFocusedTaskUsingTheExistingSession() throws {
        let task = try self.task("00000000-0000-0000-0000-000000000337", "Focused task")
        let sessions = OneActionConversationRepository(session: CapacityContext(focusedTaskID: task.id))
        let loop = OneActionLoop(
            taskService: TaskService(repository: OneActionTaskRepository(tasks: [task])),
            conversationRepository: sessions
        )
        let displayed = recommended(try loop.reload(at: now))

        guard case .reloaded = try loop.complete(displayed: displayed, at: now.addingTimeInterval(1)) else {
            return XCTFail("Completion with a writable focused-task session should reload Today.")
        }
        XCTAssertNil(sessions.session.focusedTaskID)
    }

    func testFocusSaveFailureAfterCompletionRequiresReloadAndCannotReplay() throws {
        let task = try self.task("00000000-0000-0000-0000-000000000338", "Focused task")
        let tasks = OneActionTaskRepository(tasks: [task])
        let sessions = OneActionConversationRepository(session: CapacityContext(focusedTaskID: task.id))
        let loop = OneActionLoop(taskService: TaskService(repository: tasks), conversationRepository: sessions)
        let displayed = recommended(try loop.reload(at: now))
        sessions.failSessionSaves = true

        guard case let .needsReload(message) = try loop.complete(displayed: displayed, at: now.addingTimeInterval(1)) else {
            return XCTFail("A post-write focus-save failure must require an explicit reload.")
        }
        XCTAssertTrue(message.contains("completion was saved"))
        XCTAssertEqual(tasks.tasks.first?.status, .completed)
        XCTAssertEqual(sessions.session.focusedTaskID, task.id)

        sessions.failSessionSaves = false
        XCTAssertThrowsError(try loop.complete(displayed: displayed, at: now.addingTimeInterval(2)))
        XCTAssertEqual(tasks.tasks.filter { $0.status == .completed }.count, 1)
    }

    func testDetailsRereadsCurrentTaskAndUsesExistingProjectAndBlockerData() throws {
        let project = try task("00000000-0000-0000-0000-000000000320", "Project")
        let prerequisite = try task("00000000-0000-0000-0000-000000000321", "Prerequisite")
        let childID = UUID(uuidString: "00000000-0000-0000-0000-000000000322")!
        let child = try LifeTask(
            id: childID,
            draft: TaskDraft(
                id: childID,
                title: "Original child title",
                taskDescription: "Current description",
                notes: "Private notes",
                parentTaskID: project.id,
                dependencyIDs: [prerequisite.id]
            ),
            createdAt: now
        )
        let repository = OneActionTaskRepository(tasks: [project, prerequisite, child])
        let loop = OneActionLoop(
            taskService: TaskService(repository: repository),
            conversationRepository: OneActionConversationRepository()
        )
        var revised = child
        var draft = revised.draft
        draft.title = "Current child title"
        try revised.update(from: draft, at: now.addingTimeInterval(1))
        repository.tasks = [project, prerequisite, revised]

        let details = try loop.details(for: child)

        XCTAssertEqual(details.task.title, "Current child title")
        XCTAssertEqual(details.projectTitle, project.title)
        XCTAssertEqual(details.blockers, [.prerequisite(prerequisite)])
        XCTAssertEqual(details.task.taskDescription, "Current description")
        XCTAssertEqual(details.task.notes, "Private notes")
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeLoop(tasks: [LifeTask], context: CapacityContext = CapacityContext()) -> OneActionLoop {
        OneActionLoop(
            taskService: TaskService(repository: OneActionTaskRepository(tasks: tasks)),
            conversationRepository: OneActionConversationRepository(session: context)
        )
    }

    private func task(
        _ id: String,
        _ title: String,
        status: TaskStatus = .pending,
        organization: TaskOrganization = .inbox,
        due: Date? = nil,
        scheduled: Date? = nil,
        duration: Int? = nil,
        priority: TaskPriority = .normal,
        parentID: UUID? = nil,
        dependencies: [UUID] = []
    ) throws -> LifeTask {
        let identifier = UUID(uuidString: id)!
        return try LifeTask(
            id: identifier,
            draft: TaskDraft(
                id: identifier,
                title: title,
                status: status,
                dueDate: due,
                scheduledStart: scheduled,
                priority: priority,
                organization: organization,
                parentTaskID: parentID,
                dependencyIDs: dependencies,
                estimatedDurationMinutes: duration
            ),
            createdAt: now
        )
    }

    private func recommended(_ snapshot: OneActionLoopSnapshot) -> LifeTask {
        guard case let .task(task, _) = snapshot.recommendation else {
            XCTFail("Expected one actionable recommendation, got \(snapshot.recommendation)")
            fatalError("Missing recommendation")
        }
        return task
    }

    private func recommendedExplanation(_ snapshot: OneActionLoopSnapshot) -> String {
        guard case let .task(_, explanation) = snapshot.recommendation else { return "" }
        return explanation
    }

    private func selectedID(_ selection: NextActionSelection) -> UUID {
        guard case let .task(task, _) = selection else {
            XCTFail("Expected a concrete selection, got \(selection)")
            fatalError("Missing selection")
        }
        return task.id
    }
}

private enum OneActionTestStorageError: Error {
    case unavailable
}

@MainActor
private final class OneActionTaskRepository: TaskRepository {
    var tasks: [LifeTask]
    var series: [UUID: RecurrenceSeriesState] = [:]
    var failTaskReads = false
    var failTaskReadsAfterNextCommit = false
    var failFetchTasksOnCall: Int?
    private(set) var fetchTasksCount = 0

    init(tasks: [LifeTask]) {
        self.tasks = tasks
    }

    func fetchTasks() throws -> [LifeTask] {
        fetchTasksCount += 1
        if failTaskReads || failFetchTasksOnCall == fetchTasksCount { throw OneActionTestStorageError.unavailable }
        return tasks
    }

    func fetchTask(id: UUID) throws -> LifeTask {
        if failTaskReads { throw OneActionTestStorageError.unavailable }
        guard let task = tasks.first(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        return task
    }

    func fetchRecurrenceSeries(id: UUID) throws -> RecurrenceSeriesState? {
        if failTaskReads { throw OneActionTestStorageError.unavailable }
        return series[id]
    }

    func save(_ task: LifeTask) throws { try saveBatch([task], recurrenceSeries: []) }
    func save(_ tasks: [LifeTask]) throws { try saveBatch(tasks, recurrenceSeries: []) }
    func save(_ tasks: [LifeTask], recurrenceSeries: RecurrenceSeriesState?) throws {
        try saveBatch(tasks, recurrenceSeries: recurrenceSeries.map { [$0] } ?? [])
    }

    func saveBatch(_ tasks: [LifeTask], recurrenceSeries: [RecurrenceSeriesState]) throws {
        var nextTasks = self.tasks
        var nextSeries = series
        for task in tasks {
            if let index = nextTasks.firstIndex(where: { $0.id == task.id }) { nextTasks[index] = task }
            else { nextTasks.append(task) }
        }
        for state in recurrenceSeries { nextSeries[state.id] = state }
        self.tasks = nextTasks
        series = nextSeries
        if failTaskReadsAfterNextCommit {
            failTaskReadsAfterNextCommit = false
            failTaskReads = true
        }
    }

    func delete(id: UUID) throws {
        guard tasks.contains(where: { $0.id == id }) else { throw TaskRepositoryError.taskNotFound }
        tasks.removeAll { $0.id == id }
    }
}

@MainActor
private final class OneActionConversationRepository: ConversationRepository {
    var messages: [ConversationMessage] = []
    var session: CapacityContext
    var failSessionReads = false
    var failSessionSaves = false

    init(session: CapacityContext = CapacityContext()) {
        self.session = session
    }

    func fetchMessages() throws -> [ConversationMessage] { messages }
    func save(_ message: ConversationMessage) throws {
        if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index] = message }
        else { messages.append(message) }
    }
    func save(_ message: ConversationMessage, session: CapacityContext) throws {
        try save(message)
        self.session = session
    }
    func deleteAll() throws { messages = [] }
    func deleteAll(session: CapacityContext) throws {
        messages = []
        self.session = session
    }
    func fetchSession() throws -> CapacityContext {
        if failSessionReads { throw OneActionTestStorageError.unavailable }
        return session
    }
    func saveSession(_ context: CapacityContext) throws {
        if failSessionSaves { throw OneActionTestStorageError.unavailable }
        session = context
    }
}
