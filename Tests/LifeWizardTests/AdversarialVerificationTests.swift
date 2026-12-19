import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class AdversarialVerificationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 31_000)
    private func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "03100000-0000-4000-8000-%012x", n))!
    }
    private func task(_ n: Int, title: String? = nil) throws -> LifeTask {
        try LifeTask(id: id(n), draft: TaskDraft(id: id(n), title: title ?? "Synthetic \(n)"), createdAt: now)
    }

    func testAmbiguousTaskIdentityCannotAuthorizeIndependentEditorMutation() throws {
        let original = try task(1), other = try task(1, title: "Conflicting synthetic row")
        for reversed in [false, true] {
            for operation in 0..<4 {
                let rows = reversed ? [other, original] : [original, other]
                let repository = PortableTaskRepository(tasks: rows)
                let authority = TaskService(repository: repository)
                var notifications = 0
                authority.setMutationHandler { notifications += 1 }
                let selected = rows[0]
                switch operation {
                case 0:
                    var draft = selected.draft; draft.notes = "Synthetic changed note"
                    XCTAssertThrowsError(try authority.update(selected, from: draft, at: now))
                case 1: XCTAssertThrowsError(try authority.delete(selected))
                case 2: XCTAssertThrowsError(try authority.setStatus(.inProgress, for: selected, at: now))
                default: XCTAssertThrowsError(try authority.setOrganization(.later, for: selected, at: now))
                }
                XCTAssertEqual(repository.tasks, rows)
                XCTAssertEqual(repository.lastStagedTaskIDs, [])
                XCTAssertEqual(notifications, 0)
            }
        }
    }

    func testAmbiguousTaskIdentityCannotAuthorizeDurableProposal() throws {
        for reversed in [false, true] {
            let original = try task(1), duplicate = try task(1, title: "Conflicting synthetic row")
            let rows = reversed ? [duplicate, original] : [original, duplicate]
            let repository = PortableTaskRepository(tasks: rows), history = PortableConversationRepository()
            let target = rows[0]
            let proposal = ConversationProposal(id: id(10), sourceText: "Synthetic priority request", operations: [
                .updatePriority(taskID: target.id, title: target.title, priority: .urgent,
                                expectedPriority: target.priority, expectedModifiedAt: now)
            ])
            try history.save(ConversationMessage(id: id(11), role: .assistant, content: "Review", proposal: proposal))
            let service = ConversationService(taskService: TaskService(repository: repository), repository: history)
            XCTAssertThrowsError(try service.approve(proposalID: proposal.id, at: now))
            XCTAssertEqual(repository.tasks, rows)
            XCTAssertEqual(repository.lastStagedTaskIDs, [])
            XCTAssertEqual(history.messages.first?.proposal?.status, .executing)
            let after = history.messages
            XCTAssertThrowsError(try service.approve(proposalID: proposal.id))
            XCTAssertEqual(history.messages, after)
            XCTAssertEqual(repository.tasks, rows)
        }
    }

    func testUnrelatedCorruptIdentityDoesNotBlockUniqueTargetOrConfuseEqualTitles() throws {
        let first = try task(1, title: "Same synthetic title"), second = try task(2, title: first.title)
        let corrupt = try task(3), repeated = try task(3, title: "Different corrupt row")
        let repository = PortableTaskRepository(tasks: [first, second, corrupt, repeated])
        let authority = TaskService(repository: repository)
        let changed = try authority.setOrganization(.later, for: second, at: now)
        XCTAssertEqual(repository.tasks, [first, changed, corrupt, repeated])
        XCTAssertEqual(changed.id, second.id)
        XCTAssertEqual(changed.organization, .later)
    }

    func testHistoricalDuplicateCannotMaskNewIdentityCollisionInCreation() throws {
        let target = try task(1), corrupt = try task(3), repeated = try task(3, title: "Other corrupt row")
        for batch in [false, true] {
            let rows = [target, corrupt, repeated]
            let repository = PortableTaskRepository(tasks: rows), authority = TaskService(repository: repository)
            let collision = TaskDraft(id: target.id, title: "Synthetic replacement must not overwrite")
            if batch { XCTAssertThrowsError(try authority.saveReviewedDrafts([collision], at: now)) }
            else { XCTAssertThrowsError(try authority.create(draft: collision, at: now)) }
            XCTAssertEqual(repository.tasks, rows)
            XCTAssertEqual(repository.lastStagedTaskIDs, [])
        }
    }

    func testDuplicateNewBatchIdentitiesCannotHideBehindHistoricalCorruption() throws {
        let corrupt = try task(3), repeated = try task(3, title: "Other corrupt row")
        let rows = [corrupt, repeated], repository = PortableTaskRepository(tasks: [corrupt, repeated])
        let authority = TaskService(repository: repository)
        let drafts = [TaskDraft(id: id(1), title: "Synthetic Alpha"), TaskDraft(id: id(1), title: "Synthetic Beta")]
        XCTAssertThrowsError(try authority.saveReviewedDrafts(drafts, at: now))
        XCTAssertEqual(repository.tasks, rows)
        XCTAssertEqual(repository.lastStagedTaskIDs, [])
    }

    func testPendingReviewRejectsSourceThatBecomesAmbiguousAfterDisplay() throws {
        let tasks = PortableTaskRepository(tasks: []), history = PortableConversationRepository()
        let proposal = ConversationProposal(id: id(10), sourceText: "Synthetic", operations: [.create(draft: TaskDraft(title: "Synthetic Alpha"))])
        try history.save(ConversationMessage(id: id(11), role: .assistant, content: "Review", proposal: proposal))
        let review = PendingProposalReview(service: ConversationService(taskService: TaskService(repository: tasks), repository: history))
        review.load(); XCTAssertTrue(review.isLoaded)
        var replacement = proposal
        replacement.operations = [.create(draft: TaskDraft(title: "Synthetic Beta"))]
        try history.save(ConversationMessage(id: id(12), role: .assistant, content: "Other source", proposal: replacement))
        let messages = history.messages, saves = history.messageSaveAttempts
        review.approve(proposal.id); review.cancel(proposal.id)
        XCTAssertNotNil(review.errorMessage)
        XCTAssertTrue(tasks.tasks.isEmpty)
        XCTAssertEqual(history.messages, messages)
        XCTAssertEqual(history.messageSaveAttempts, saves)
    }

    /// Independent all-pairs reachability; neither frozen DFS nor sink elimination.
    private func expectedIssues(_ input: [LifeTask]) -> Set<TaskGraphIntegrityIssue> {
        var canonical: [UUID: LifeTask] = [:]
        for t in input { canonical[t.id] = t }
        let rows = canonical.values.sorted { $0.id.uuidString < $1.id.uuidString }
        let positions = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) })
        var result = Set<TaskGraphIntegrityIssue>()
        if rows.count != input.count { result.insert(.duplicateTaskID) }
        for parentMode in [false, true] {
            var reach = Array(repeating: Array(repeating: false, count: rows.count), count: rows.count)
            for (i, t) in rows.enumerated() {
                let edges = parentMode ? t.parentTaskID.map { [$0] } ?? [] : t.dependencyIDs
                for to in edges {
                    if let j = positions[to] { reach[i][j] = true }
                    else { result.insert(parentMode ? .missingParent(taskID: t.id, parentID: to) : .missingDependency(taskID: t.id, dependencyID: to)) }
                }
            }
            for k in rows.indices { for i in rows.indices { for j in rows.indices {
                reach[i][j] = reach[i][j] || (reach[i][k] && reach[k][j])
            } } }
            for i in rows.indices where rows.indices.contains(where: { reach[i][$0] && reach[$0][$0] }) {
                result.insert(parentMode ? .parentCycle(rows[i].id) : .dependencyCycle(rows[i].id))
            }
        }
        return result
    }

    func testSeededCorruptGraphsAgainstIndependentReachabilityAndReferenceDFS() throws {
        var seed: UInt64 = 0x03120261101
        func random(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(count))
        }
        for sample in 0..<100 {
            var rows = try (1...24).map { try task($0) }
            for i in rows.indices {
                rows[i].priority = [TaskPriority.normal, .high, .urgent][random(3)]
                if random(3) != 0 { rows[i].parentTaskID = id(random(27) + 1) }
                rows[i].dependencyIDs = (0..<random(5)).map { _ in id(random(27) + 1) }
                if i % 3 == 0 { rows[i].dependencyIDs += rows[i].dependencyIDs }
            }
            if sample % 2 == 0 { var last = rows[0]; last.parentTaskID = nil; rows.append(last) }
            let graph = TaskGraph(tasks: rows)
            XCTAssertEqual(graph.integrityIssues(), expectedIssues(rows), "seeded sample \(sample)")
            // Simple recursive reference only for small graphs; independent child ordering.
            var canonical: [UUID: LifeTask] = [:]
            for row in rows { canonical[row.id] = row }
            func children(_ parent: UUID) -> [LifeTask] {
                canonical.values.filter { $0.parentTaskID == parent }.sorted {
                    if $0.priority.sortOrder != $1.priority.sortOrder { return $0.priority.sortOrder < $1.priority.sortOrder }
                    let a = $0.title.lowercased(), b = $1.title.lowercased()
                    return a == b ? $0.id.uuidString < $1.id.uuidString : a < b
                }
            }
            var visited: Set<UUID> = [id(1)], expected: [(UUID, Int)] = []
            func walk(_ parent: UUID, depth: Int) {
                for child in children(parent) where visited.insert(child.id).inserted {
                    expected.append((child.id, depth)); walk(child.id, depth: depth + 1)
                }
            }
            walk(id(1), depth: 1)
            let actual = graph.descendants(of: id(1))
            XCTAssertEqual(actual.map { $0.task.id }, expected.map { $0.0 })
            XCTAssertEqual(actual.map(\.depth), expected.map { $0.1 })
        }
    }

    func testLargeDisconnectedChainsMarkEveryCyclePredecessorWithoutRecursion() throws {
        var rows = try (1...5_000).map { try task($0) }
        for i in 0..<4_999 { rows[i].dependencyIDs = [rows[i+1].id]; rows[i+1].parentTaskID = rows[i].id }
        rows += try (5_001...5_010).map { try task($0) }
        XCTAssertTrue(TaskGraph(tasks: rows).integrityIssues().isEmpty)
        XCTAssertEqual(TaskGraph(tasks: rows).descendants(of: id(1)).last?.depth, 4_999)
        rows[4_999].dependencyIDs = [id(4_998)]
        let expected = Set((1...5_000).map { TaskGraphIntegrityIssue.dependencyCycle(id($0)) })
        XCTAssertEqual(TaskGraph(tasks: rows).integrityIssues(), expected)
    }

    func testFixedSelfNestedCyclesMissingReferencesAndDuplicateBlockers() throws {
        var rows = try (1...9).map { try task($0) }
        rows[0].dependencyIDs = [id(1)]
        rows[1].dependencyIDs = [id(3)]; rows[2].dependencyIDs = [id(2)]
        rows[3].dependencyIDs = [id(2)]
        rows[4].dependencyIDs = [id(1), id(4)]
        rows[5].dependencyIDs = [id(7)]; rows[6].status = .completed
        rows[7].dependencyIDs = [id(99)]
        rows[8].dependencyIDs = [id(4), id(4)]
        let graph = TaskGraph(tasks: rows)
        XCTAssertEqual(graph.integrityIssues(), expectedIssues(rows))
        XCTAssertFalse(graph.hasUnresolvedDependencies(rows[5]))
        XCTAssertEqual(graph.blockers(for: rows[7]), [.missing(id(99))])
        XCTAssertEqual(graph.blockers(for: rows[8]), [.prerequisite(rows[3]), .prerequisite(rows[3])])
        XCTAssertEqual(graph.incomingReferences(to: id(4)).dependents.map(\.id), [id(5), id(9)])
    }

    func testRecommendationNeverPromotesSkippedProjectOrIneligibleTask() throws {
        var parent = try task(1); parent.priority = .urgent
        var child = try task(2); child.parentTaskID = parent.id; child.organization = .now
        var later = try task(3); later.organization = .later; later.priority = .urgent
        var blocked = try task(4); blocked.dependencyIDs = [id(999)]
        var future = try task(5); future.scheduledStart = now.addingTimeInterval(60)
        var terminal = try task(6); terminal.status = .completed
        var waiting = try task(7); waiting.status = .waiting
        let fallback = try task(8)
        let rows = [parent, child, later, blocked, future, terminal, waiting, fallback]
        let selector = NextActionSelector()
        guard case let .task(selected, _) = selector.select(from: rows, using: CapacityContext(), now: now) else { return XCTFail() }
        XCTAssertEqual(selected.id, child.id)
        guard case let .task(next, _) = selector.select(from: rows, using: CapacityContext(), now: now, excluding: [child.id]) else { return XCTFail() }
        XCTAssertEqual(next.id, fallback.id)
        XCTAssertEqual(rows[0], parent)
    }

    func testTiedHistoryPagesRetainPendingSourcesAtEveryBoundary() throws {
        let rows = (1...2_121).map { n in
            ConversationMessage(id: id(n), role: .assistant, content: "Synthetic \(n)", createdAt: now,
                proposal: n % 119 == 0 ? ConversationProposal(id: id(n+10_000), sourceText: "Synthetic", operations: []) : nil)
        }
        let history = PortableConversationRepository(); history.messages = rows.reversed()
        XCTAssertEqual(try history.fetchRecentMessages(limit: 120), Array(rows.suffix(120)))
        for size in [1, 120, 2_000] {
            let snapshot = try ConversationHistoryReadSnapshot(scopeID: id(9_000), messages: history.messages)
            var cursor: ConversationHistoryCursor?, pages: [[ConversationMessage]] = []
            repeat { let page = try snapshot.page(before: cursor, limit: size); pages.append(page.messages); cursor = page.older } while cursor != nil
            let flattened = pages.reversed().flatMap { $0 }
            XCTAssertEqual(flattened, rows)
            XCTAssertEqual(flattened.compactMap(\.proposal), rows.compactMap(\.proposal))
        }
        XCTAssertEqual(history.messages, rows.reversed())
    }

    func testAlteredCursorSerializationCannotCrossScopeSnapshotOrIdentity() throws {
        let rows = (1...121).map { ConversationMessage(id: id($0), role: .user, content: "Synthetic", createdAt: now) }
        let snapshot = try ConversationHistoryReadSnapshot(scopeID: id(9_000), messages: rows)
        let cursor = try XCTUnwrap(snapshot.page(limit: 120).older)
        let original = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cursor)) as! [String: Any]
        let edits: [(String, Any)] = [("version", 2), ("scopeID", id(9_001).uuidString), ("snapshotID", id(9_002).uuidString), ("messageID", id(8_888).uuidString), ("createdAt", 1)]
        for (key, value) in edits {
            var object = original; object[key] = value
            XCTAssertThrowsError(try snapshot.page(before: ConversationHistoryCursor.decode(JSONSerialization.data(withJSONObject: object)), limit: 120))
        }
        for data in [Data("{".utf8), Data(repeating: 32, count: 4_097)] { XCTAssertThrowsError(try ConversationHistoryCursor.decode(data)) }
        for limit in [0, -1, 2_001, Int.max] { XCTAssertThrowsError(try snapshot.page(limit: limit)) }
        XCTAssertEqual(try snapshot.page(limit: 120).messages, Array(rows.suffix(120)))
    }

    func testNonfiniteDatesAndDuplicateHistoryCannotBecomeReadSuccess() throws {
        let history = PortableConversationRepository()
        for timestamp in [Double.nan, .infinity, -.infinity] {
            history.messages = [ConversationMessage(id: id(1), role: .user, content: "Synthetic", createdAt: Date(timeIntervalSince1970: timestamp))]
            XCTAssertThrowsError(try history.fetchRecentMessages(limit: 120))
            XCTAssertThrowsError(try ConversationHistoryReadSnapshot(scopeID: id(99), messages: history.messages))
        }
        let message = ConversationMessage(id: id(1), role: .user, content: "Synthetic", createdAt: now)
        history.messages = [message, message]
        XCTAssertThrowsError(try history.fetchMessage(id: message.id))
        XCTAssertThrowsError(try history.fetchRecentMessages(limit: 120))
    }

    func testReceiptPhaseAndExactEvidenceMatrixCannotReplayDuringInspection() throws {
        for phase in [MainSubmissionReceipt.Phase.prepared, .started, .returned, .deletingHistory] {
            for match in 0..<4 {
                let dir = try canonicalTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: dir) }
                let tasks = PortableTaskRepository(tasks: []), history = PortableConversationRepository()
                let service = ConversationService(taskService: TaskService(repository: tasks), repository: history, submissionPolicy: .routineOnSubmission)
                let store = MainSubmissionReceiptStore(directory: dir, scopeID: id(20))
                var receipt = MainSubmissionReceipt(scopeID: id(20), attemptID: id(21), messageID: id(22), originalText: "  Add synthetic retained input\n", createdAt: now)
                receipt.phase = phase
                try store.replace(receipt, expecting: nil)
                if match == 1 { history.messages = [receipt.message] }
                if match == 2 { var wrong = receipt.message; wrong.content = "Different synthetic text"; history.messages = [wrong] }
                if match == 3 { history.failMessageReads = true }
                let session = MainSubmissionRecoverySession(service: service, receipts: store)
                for _ in 0..<3 { session.reload() }
                let expected: MainSubmissionEvidence = phase == .deletingHistory && match == 0 ? .idle
                    : match == 1 && phase != .prepared
                    ? .inputCommitted(processingReturned: phase == .returned || phase == .deletingHistory)
                    : match == 0 && phase == .prepared ? .definitelyUncommitted : .unknown
                XCTAssertEqual(session.evidence, expected)
                XCTAssertEqual(session.recoverableText, expected == .idle ? "" : receipt.originalText)
                if phase == .deletingHistory && match == 0 { XCTAssertNil(try store.read()) }
                else {
                    if phase == .deletingHistory && match == 1 { receipt.phase = .returned }
                    XCTAssertEqual(try store.read(), receipt)
                }
                XCTAssertTrue(tasks.tasks.isEmpty)
                XCTAssertEqual(history.messageSaveAttempts, 0)
                if expected != .definitelyUncommitted { XCTAssertThrowsError(try session.send()); XCTAssertTrue(tasks.tasks.isEmpty) }
            }
        }
    }
}
