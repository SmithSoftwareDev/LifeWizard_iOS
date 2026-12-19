import Foundation

enum ConversationPageError: Error, Equatable {
    case invalidHistory, invalidLimit, staleCursor
}

/// Shared display/read order; identity is not derived from content or date alone.
enum ConversationTimeline {
    static func precedes(_ lhs: ConversationMessage, _ rhs: ConversationMessage) -> Bool {
        lhs.createdAt == rhs.createdAt ? lhs.id.uuidString < rhs.id.uuidString : lhs.createdAt < rhs.createdAt
    }
    static func ordered(_ messages: [ConversationMessage]) throws -> [ConversationMessage] {
        guard Set(messages.map(\.id)).count == messages.count,
              messages.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite }) else {
            throw ConversationPageError.invalidHistory
        }
        return messages.sorted(by: precedes)
    }
}

/// A read position, never an approval/recovery receipt or mutation capability.
struct ConversationHistoryCursor: Codable, Equatable, Sendable {
    let version: Int
    let scopeID: UUID
    let snapshotID: UUID
    let createdAt: Date
    let messageID: UUID

    init(scopeID: UUID, snapshotID: UUID, message: ConversationMessage) {
        version = 1; self.scopeID = scopeID; self.snapshotID = snapshotID
        createdAt = message.createdAt; messageID = message.id
    }
    func validate() throws {
        guard version == 1, createdAt.timeIntervalSinceReferenceDate.isFinite else { throw ConversationPageError.staleCursor }
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 4_096 else { throw ConversationPageError.staleCursor }
        let cursor = try JSONDecoder().decode(Self.self, from: data)
        try cursor.validate()
        return cursor
    }
}

struct ConversationHistoryPage: Equatable {
    let messages: [ConversationMessage] // Ascending display order, latest page first.
    let older: ConversationHistoryCursor?
}

/// Future storage adapters must pin a coherent snapshot/generation. No fallback
/// is added to ConversationRepository that would disguise full reads as paging.
/// The current pure snapshot below is a reference contract, NOT bounded disk I/O.
protocol ConversationHistoryPageReading {
    func page(before cursor: ConversationHistoryCursor?, limit: Int) throws -> ConversationHistoryPage
}

/// O(N logN) initial full snapshot, O(logN + limit) per subsequent page. Retains
/// ALL history in memory. No live SwiftData/UI adapter or persisted format added.
struct ConversationHistoryReadSnapshot: ConversationHistoryPageReading {
    let scopeID: UUID
    let snapshotID: UUID
    private let ordered: [ConversationMessage]

    init(scopeID: UUID, messages: [ConversationMessage]) throws {
        self.scopeID = scopeID; snapshotID = UUID()
        ordered = try ConversationTimeline.ordered(messages)
    }
    func page(before cursor: ConversationHistoryCursor? = nil, limit: Int = 120) throws -> ConversationHistoryPage {
        guard (1...2_000).contains(limit) else { throw ConversationPageError.invalidLimit }
        var end = ordered.count
        if let cursor {
            try cursor.validate()
            guard cursor.scopeID == scopeID, cursor.snapshotID == snapshotID else { throw ConversationPageError.staleCursor }
            var low = 0, high = ordered.count
            while low < high {
                let middle = low + (high-low)/2, message = ordered[middle]
                let before = message.createdAt == cursor.createdAt ? message.id.uuidString < cursor.messageID.uuidString : message.createdAt < cursor.createdAt
                if before { low = middle+1 } else { high = middle }
            }
            guard low < ordered.count, ordered[low].id == cursor.messageID,
                  ordered[low].createdAt == cursor.createdAt else { throw ConversationPageError.staleCursor }
            end = low
        }
        let start = max(0,end-limit)
        let messages = Array(ordered[start..<end])
        let older = start > 0 ? ConversationHistoryCursor(scopeID:scopeID,snapshotID:snapshotID,message:ordered[start]) : nil
        return ConversationHistoryPage(messages:messages,older:older)
    }
}
