import Foundation
import XCTest
@testable import LifeWizard

@MainActor
final class HistoryAuditTests: XCTestCase {
    func message(_ n:Int, at time:Double = 100) -> ConversationMessage {
        ConversationMessage(id:UUID(uuidString:String(format:"03010000-0000-4000-8000-%012x",n))!,
            role:.user,content:"Synthetic \(n)",createdAt:Date(timeIntervalSince1970:time))
    }

    func testDefaultRecentUsesTotalTimestampUUIDOrderNotInputPermutation() throws {
        let repository = PortableConversationRepository()
        let a = message(1), b = message(2), c = message(3,at:101)
        for input in [[c,a,b],[b,c,a],[b,a,c]] {
            repository.messages = input
            XCTAssertEqual(try repository.fetchRecentMessages(limit:2),[b,c])
        }
    }

    func testExactLookupRejectsDuplicateIdentityAndRecentRejectsCorruption() throws {
        let repository = PortableConversationRepository(), original = message(1)
        repository.messages = [original,original]
        XCTAssertThrowsError(try repository.fetchMessage(id:original.id))
        XCTAssertThrowsError(try repository.fetchRecentMessages(limit:1))
        repository.messages = [message(1,at:.infinity)]
        XCTAssertThrowsError(try repository.fetchRecentMessages(limit:1))
    }

    func testRecoveryPreparationAndReadbackNeedNotLoadEntireTranscript() throws {
        let directory = try canonicalTestTemporaryDirectory().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:directory) }
        let repository = AuditPointRepository(), tasks = PortableTaskRepository(tasks:[])
        let service = ConversationService(taskService:TaskService(repository:tasks),repository:repository)
        let store = MainSubmissionReceiptStore(directory:directory,scopeID:UUID())
        let session = MainSubmissionRecoverySession(service:service,receipts:store)
        try session.prepareForComposer("Add synthetic Alpha")
        XCTAssertEqual(session.evidence,.definitelyUncommitted)
        var started = try XCTUnwrap(store.read()); let prepared = started
        started.phase = .started
        try store.replace(started,expecting:prepared)
        try repository.save(started.message)
        session.reload()
        XCTAssertEqual(session.evidence,.inputCommitted(processingReturned:false))
        repository.unreadable = true
        session.reload()
        XCTAssertEqual(session.evidence,.unknown)
        XCTAssertNil(session.draftForExplicitSubmission)
        XCTAssertEqual(session.recoverableText,"Add synthetic Alpha")
        XCTAssertEqual(repository.archiveReads,0)
        XCTAssertGreaterThan(repository.pointReads,0)
        XCTAssertTrue(tasks.tasks.isEmpty)
    }

    func testStableSnapshotPagingAllSizesTiesAndPendingSourcesWithoutLoss() throws {
        for count in [0,1,120,1_000,10_000] {
            var messages = (1...max(1,count)).prefix(count).map { message($0,at:Double($0/4)) }
            for i in messages.indices where i % 7 == 0 {
                messages[i].proposal = ConversationProposal(sourceText:"Synthetic pending",operations:[.create(draft:TaskDraft(title:"Sample \(i)"))])
            }
            let original = messages, scope = UUID()
            for sample in 0..<3 {
                let start = ProcessInfo.processInfo.systemUptime
                let snapshot = try ConversationHistoryReadSnapshot(scopeID:scope,messages:messages.reversed())
                let initialized = ProcessInfo.processInfo.systemUptime
                var cursor:ConversationHistoryCursor?, pages:[[ConversationMessage]] = [], reads = 0
                repeat {
                    let page = try snapshot.page(before:cursor,limit:120)
                    XCTAssertLessThanOrEqual(page.messages.count,120)
                    pages.append(page.messages); cursor = page.older; reads += 1
                } while cursor != nil
                let pageSeconds = ProcessInfo.processInfo.systemUptime-initialized
                let all = pages.reversed().flatMap { $0 }
                XCTAssertEqual(all,try ConversationTimeline.ordered(original))
                XCTAssertEqual(Set(all.map(\.id)).count,count)
                XCTAssertEqual(all.compactMap(\.proposal),original.compactMap(\.proposal))
                XCTAssertEqual(messages,original)
                print("LW030_HISTORY n=\(count) sample=\(sample) snapshotSeconds=\(initialized-start) pageSeconds=\(pageSeconds) pages=\(reads)")
            }
        }
    }

    func testInsertUpdateDeleteRequireNewSnapshotAndRejectStaleCursor() throws {
        let scope = UUID(), messages = (1...10).map { message($0) }
        let original = try ConversationHistoryReadSnapshot(scopeID:scope,messages:messages)
        let page = try original.page(limit:3), cursor = try XCTUnwrap(page.older)
        XCTAssertEqual(try ConversationHistoryCursor.decode(JSONEncoder().encode(cursor)),cursor)
        for change in 0..<3 {
            var current = messages
            if change == 0 { current.append(message(11)) }
            if change == 1 { current[0].content = "Updated synthetic value" }
            if change == 2 { current.remove(at:0) }
            let fresh = try ConversationHistoryReadSnapshot(scopeID:scope,messages:current)
            XCTAssertThrowsError(try fresh.page(before:cursor,limit:3))
            XCTAssertEqual(try original.page(limit:3),page)
        }
        let wrongScope = try ConversationHistoryReadSnapshot(scopeID:UUID(),messages:messages)
        XCTAssertThrowsError(try wrongScope.page(before:cursor,limit:3))
    }

    func testMalformedCursorAndInvalidSnapshotsDoNotAuthorizeEmptySuccess() throws {
        let snapshot = try ConversationHistoryReadSnapshot(scopeID:UUID(),messages:[message(1),message(2)])
        let cursor = try XCTUnwrap(snapshot.page(limit:1).older)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(cursor)) as? [String:Any])
        json["version"] = 2
        XCTAssertThrowsError(try ConversationHistoryCursor.decode(JSONSerialization.data(withJSONObject:json)))
        let invalid = try JSONDecoder().decode(ConversationHistoryCursor.self,from:JSONSerialization.data(withJSONObject:json))
        XCTAssertThrowsError(try snapshot.page(before:invalid,limit:1))
        XCTAssertThrowsError(try snapshot.page(limit:0))
        XCTAssertThrowsError(try snapshot.page(limit:2_001))
        XCTAssertThrowsError(try ConversationHistoryReadSnapshot(scopeID:UUID(),messages:[message(1),message(1)]))
        XCTAssertThrowsError(try ConversationHistoryReadSnapshot(scopeID:UUID(),messages:[message(1,at:.nan)]))
        XCTAssertThrowsError(try ConversationHistoryCursor.decode(Data(repeating:32,count:4_097)))
    }

    func testExactPointReadFailureAndWrongIdentityCannotBecomeAbsence() throws {
        let repository = AuditPointRepository()
        let service = ConversationService(taskService:TaskService(repository:PortableTaskRepository(tasks:[])),repository:repository)
        repository.unreadable = true
        XCTAssertThrowsError(try service.exactMessage(id:UUID()))
        repository.unreadable = false; repository.wrongIdentity = message(5)
        XCTAssertThrowsError(try service.exactMessage(id:message(1).id))
        XCTAssertEqual(repository.archiveReads,0)
    }

    func testArchiveAndPendingReadErrorsCannotBecomeEmptySuccessOrApproval() throws {
        let repository = PortableConversationRepository(), tasks = PortableTaskRepository(tasks:[])
        let service = ConversationService(taskService:TaskService(repository:tasks),repository:repository)
        let proposal = ConversationProposal(sourceText:"Synthetic pending",operations:[.create(draft:TaskDraft(title:"Alpha"))])
        let record = ConversationMessage(role:.assistant,content:"Review",proposal:proposal)
        try repository.save(record)
        repository.failReads = true
        XCTAssertThrowsError(try service.historyProjection())
        XCTAssertThrowsError(try repository.fetchRecentMessages(limit:120))
        let review = PendingProposalReview(service:service)
        review.load(); review.approve(proposal.id)
        XCTAssertFalse(review.isLoaded); XCTAssertNotNil(review.errorMessage)
        XCTAssertEqual(repository.messages,[record]); XCTAssertTrue(tasks.tasks.isEmpty)
        repository.failReads = false; review.load()
        XCTAssertEqual(review.messages,[record]); XCTAssertTrue(tasks.tasks.isEmpty)
    }
}

@MainActor
private final class AuditPointRepository: ConversationRepository {
    let base = PortableConversationRepository()
    var pointReads = 0, archiveReads = 0
    var unreadable = false
    var wrongIdentity: ConversationMessage?
    func fetchMessages() throws -> [ConversationMessage] {
        archiveReads += 1
        throw ConversationRepositoryError.storage("Archive must not be loaded for a point read")
    }
    func fetchMessage(id:UUID) throws -> ConversationMessage? {
        pointReads += 1
        if unreadable { throw ConversationRepositoryError.invalidStoredData }
        return wrongIdentity ?? base.messages.first { $0.id == id }
    }
    func save(_ message:ConversationMessage) throws { try base.save(message) }
    func save(_ message:ConversationMessage,session:CapacityContext) throws { try base.save(message,session:session) }
    func fetchSession() throws -> CapacityContext { try base.fetchSession() }
    func saveSession(_ session:CapacityContext) throws { try base.saveSession(session) }
    func deleteAll() throws { try base.deleteAll() }
    func deleteAll(session:CapacityContext) throws { try base.deleteAll(session:session) }
}
