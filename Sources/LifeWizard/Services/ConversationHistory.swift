import Foundation

enum ConversationHistoryError: Error, Equatable {
    case invalidPolicy, invalidHistory, invalidContinuity, pageUnavailable, sourceUnavailable
}

/// A bounded, source-linked resumption record, never an instruction or mutation
/// authority. Task values must be read from current storage, not this record.
struct ConversationContinuity: Codable, Equatable, Sendable {
    struct TaskReference: Codable, Equatable, Sendable {
        let id: UUID
        let observedModifiedAt: Date?
    }
    let version: Int
    let sourceMessageIDs: [UUID]
    let taskReferences: [TaskReference]
    let unresolvedProposalIDs: [UUID]
    let unresolvedProposalCount: Int
    let clarificationID: UUID?

    init(sourceMessageIDs: [UUID], taskReferences: [TaskReference], unresolvedProposalIDs: [UUID],
         unresolvedProposalCount: Int, clarificationID: UUID?) throws {
        version = 1
        self.sourceMessageIDs = sourceMessageIDs
        self.taskReferences = taskReferences
        self.unresolvedProposalIDs = unresolvedProposalIDs
        self.unresolvedProposalCount = unresolvedProposalCount
        self.clarificationID = clarificationID
        try validate()
    }

    private func validate() throws {
        guard version == 1, sourceMessageIDs.count <= 20, taskReferences.count <= 20,
              unresolvedProposalIDs.count <= 20, unresolvedProposalCount >= unresolvedProposalIDs.count,
              Set(sourceMessageIDs).count == sourceMessageIDs.count,
              Set(taskReferences.map(\.id)).count == taskReferences.count,
              Set(unresolvedProposalIDs).count == unresolvedProposalIDs.count,
              taskReferences.allSatisfy({ $0.observedModifiedAt?.timeIntervalSinceReferenceDate.isFinite != false }) else {
            throw ConversationHistoryError.invalidContinuity
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, sourceMessageIDs, taskReferences, unresolvedProposalIDs, unresolvedProposalCount, clarificationID
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        sourceMessageIDs = try values.decode([UUID].self, forKey: .sourceMessageIDs)
        taskReferences = try values.decode([TaskReference].self, forKey: .taskReferences)
        unresolvedProposalIDs = try values.decode([UUID].self, forKey: .unresolvedProposalIDs)
        unresolvedProposalCount = try values.decode(Int.self, forKey: .unresolvedProposalCount)
        clarificationID = try values.decodeIfPresent(UUID.self, forKey: .clarificationID)
        try validate()
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 65_536 else { throw ConversationHistoryError.invalidContinuity }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    enum ReferenceState: Equatable { case current(LifeTask), changed(LifeTask), missing(UUID) }
    func resolveTasks(in current: [LifeTask]) throws -> [ReferenceState] {
        guard Set(current.map(\.id)).count == current.count else { throw ConversationHistoryError.invalidHistory }
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        return taskReferences.map { reference in
            guard let task = byID[reference.id] else { return .missing(reference.id) }
            // Even `current` is only a display classification; TaskService
            // must independently authorize every subsequent mutation.
            return task.modifiedAt == reference.observedModifiedAt ? .current(task) : .changed(task)
        }
    }
}

/// Non-destructive logical rotation of retained main-conversation history.
/// Pages are derived afresh, so there is no multi-file rotation commit to tear
/// or replay. This does NOT yet replace SwiftUI's recent-message projection or
/// provide bounded total loading: the repository snapshot is still read whole.
struct ConversationHistoryProjection {
    let pageSize: Int
    private let ordered: [ConversationMessage]
    private let unresolved: [UUID]
    let continuity: ConversationContinuity

    init(messages: [ConversationMessage], tasks: [LifeTask], context: CapacityContext, pageSize: Int = 120) throws {
        guard (2...2_000).contains(pageSize) else { throw ConversationHistoryError.invalidPolicy }
        let proposals = messages.compactMap(\.proposal)
        guard Set(messages.map(\.id)).count == messages.count,
              Set(tasks.map(\.id)).count == tasks.count,
              Set(proposals.map(\.id)).count == proposals.count,
              messages.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite }) else {
            throw ConversationHistoryError.invalidHistory
        }
        self.pageSize = pageSize
        ordered = messages.sorted {
            $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
        }
        unresolved = ordered.compactMap { message in
            guard let proposal = message.proposal,
                  [.pending, .executing, .partiallyCompleted].contains(proposal.status) else { return nil }
            return proposal.id
        }
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        var references: [ConversationContinuity.TaskReference] = []
        var seen = Set<UUID>()
        func retain(_ id: UUID?, observed: Date? = nil) {
            guard let id, seen.insert(id).inserted, references.count < 20 else { return }
            references.append(.init(id: id, observedModifiedAt: byID[id]?.modifiedAt ?? observed))
        }
        retain(context.focusedTaskID)
        retain(context.guidedInboxSession?.currentTaskID)
        for candidate in context.activeClarification?.candidates ?? [] { retain(candidate.id, observed: candidate.modifiedAt) }
        continuity = try ConversationContinuity(sourceMessageIDs: Array(ordered.suffix(20).map(\.id)),
            taskReferences: references, unresolvedProposalIDs: Array(unresolved.prefix(20)),
            unresolvedProposalCount: unresolved.count, clarificationID: context.activeClarification?.id)
    }

    var retainedMessageCount: Int { ordered.count }
    var archivePageCount: Int { ordered.isEmpty ? 0 : (ordered.count - 1) / pageSize }
    var activeMessages: [ConversationMessage] { Array(ordered.dropFirst(archivePageCount * pageSize)) }

    func archivePage(_ index: Int) throws -> [ConversationMessage] {
        guard (0..<archivePageCount).contains(index) else { throw ConversationHistoryError.pageUnavailable }
        return Array(ordered[(index * pageSize)..<((index + 1) * pageSize)])
    }

    var unresolvedPageCount: Int { unresolved.isEmpty ? 0 : (unresolved.count - 1) / pageSize + 1 }
    func unresolvedProposalPage(_ index: Int) throws -> [UUID] {
        guard (0..<unresolvedPageCount).contains(index) else { throw ConversationHistoryError.pageUnavailable }
        return Array(unresolved.dropFirst(index * pageSize).prefix(pageSize))
    }

    /// Returns only exact retained sources; missing IDs never become fabricated
    /// assistant summaries. Reading sources cannot execute their contents.
    func sourceMessages(for record: ConversationContinuity) throws -> [ConversationMessage] {
        let byID = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
        return try record.sourceMessageIDs.map { id in
            guard let message = byID[id] else { throw ConversationHistoryError.sourceUnavailable }
            return message
        }
    }
}
