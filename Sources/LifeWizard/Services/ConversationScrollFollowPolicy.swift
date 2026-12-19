import Foundation

/// Display ordering is separate from message content and submission authority.
struct ConversationScrollKey: Equatable, Hashable {
    let id: UUID
    let createdAt: Date

    init(_ message: ConversationMessage) {
        id = message.id
        createdAt = message.createdAt
    }

    func precedes(_ other: Self) -> Bool {
        createdAt == other.createdAt
            ? id.uuidString < other.id.uuidString
            : createdAt < other.createdAt
    }
}

enum ConversationScrollFollowPolicy {
    static func isAppend(previous: [ConversationScrollKey], current: [ConversationScrollKey]) -> Bool {
        guard !previous.isEmpty, !current.isEmpty,
              Set(previous.map(\.id)).count == previous.count,
              Set(current.map(\.id)).count == current.count,
              previous.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite }),
              current.allSatisfy({ $0.createdAt.timeIntervalSinceReferenceDate.isFinite }),
              zip(previous, previous.dropFirst()).allSatisfy({ $0.precedes($1) }),
              zip(current, current.dropFirst()).allSatisfy({ $0.precedes($1) }),
              let oldTail = previous.last,
              let tailIndex = current.firstIndex(of: oldTail),
              tailIndex < current.count - 1 else { return false }

        let retained = Array(current.prefix(through: tailIndex))
        guard retained.count <= previous.count,
              Array(previous.suffix(retained.count)) == retained else { return false }
        let oldIDs = Set(previous.map(\.id))
        return current.dropFirst(retained.count).allSatisfy { !oldIDs.contains($0.id) }
    }
}

/// Local history state. Attachment and request tokens do not carry write authority.
struct ConversationScrollState {
    enum Intent { case initial, following, latest }
    struct Request: Hashable {
        let token: UInt64
        let attachment: UInt64
        let target: UUID
        let history: [ConversationScrollKey]?
    }

    private(set) var attachment: UInt64 = 0
    private(set) var attached = false
    private(set) var followsLatest = false
    private(set) var positioned = false
    private(set) var interacting = false
    private(set) var pending: Request?
    private(set) var dispatched = false
    private(set) var intent: Intent?
    private var serial: UInt64 = 0
    private var interactionAtBottom: Bool?

    mutating func attach() -> UInt64 {
        attachment &+= 1
        attached = true
        pending = nil
        intent = positioned && followsLatest ? .following : (positioned ? nil : .initial)
        dispatched = false
        return attachment
    }

    mutating func detach() {
        attachment &+= 1
        attached = false
        pending = nil
        intent = nil
        dispatched = false
        interacting = false
        interactionAtBottom = nil
    }

    mutating func reset() {
        attachment &+= 1
        attached = false
        followsLatest = false
        positioned = false
        pending = nil
        intent = nil
        dispatched = false
        interacting = false
        interactionAtBottom = nil
    }

    mutating func beginInteraction() {
        interacting = true
        interactionAtBottom = nil
        positioned = true
        followsLatest = false
        pending = nil
        intent = nil
        dispatched = false
    }

    mutating func endInteraction() {
        interacting = false
        if let interactionAtBottom { followsLatest = interactionAtBottom }
        interactionAtBottom = nil
    }

    mutating func request(_ target: UUID, intent: Intent, history: [ConversationScrollKey]? = nil) -> Request? {
        guard attached, !interacting else { return nil }
        serial &+= 1
        let request = Request(token: serial, attachment: attachment, target: target, history: history)
        pending = request
        self.intent = intent
        dispatched = false
        return request
    }

    func permits(_ request: Request, currentTarget: UUID?, usableLayout: Bool,
                 currentHistory: [ConversationScrollKey]? = nil) -> Bool {
        attached && !interacting && usableLayout && pending == request &&
            request.attachment == attachment && request.target == currentTarget &&
            request.history == currentHistory
    }

    mutating func didDispatch(_ request: Request) {
        if pending == request, attached, request.attachment == attachment { dispatched = true }
    }

    mutating func expire(_ request: Request) {
        guard pending == request else { return }
        pending = nil
        dispatched = false
        intent = nil
        followsLatest = false
    }

    mutating func messagesChanged(previous: [ConversationScrollKey], current: [ConversationScrollKey]) -> Intent? {
        let appended = ConversationScrollFollowPolicy.isAppend(previous: previous, current: current)
        let oldIntent = intent
        let wasFollowing = followsLatest
        pending = nil
        dispatched = false
        intent = nil
        interactionAtBottom = nil
        guard attached, !interacting, !current.isEmpty else { return nil }
        if oldIntent == .latest && !previous.isEmpty && !appended { return nil }
        if !positioned { return oldIntent == .latest ? .latest : .initial }
        if appended && oldIntent == .latest { return .latest }
        if appended && wasFollowing { return .following }
        return nil
    }

    /// Distance is measured from the viewport bottom to the bottom marker.
    /// A nil distance means no reliable marker is visible.
    mutating func observe(distance: Double?, attachment observedAttachment: UInt64,
                          target: UUID?, requestToken: UInt64?, currentHistory: [ConversationScrollKey]? = nil) {
        guard attached, attachment == observedAttachment, let target else { return }
        let validDistance = distance.flatMap { $0.isFinite ? $0 : nil }
        if let pending {
            guard pending.target == target, pending.history == currentHistory else { return }
            if dispatched, requestToken == pending.token, let validDistance,
               validDistance <= 8 {
                positioned = true
                followsLatest = true
                self.pending = nil
                intent = nil
                dispatched = false
            }
            return
        }
        guard positioned, requestToken == nil else { return }
        if interacting {
            if let validDistance {
                if validDistance <= 8 { interactionAtBottom = true }
                else if validDistance > 24 { interactionAtBottom = false }
            } else {
                interactionAtBottom = false
            }
            return
        }
        if let validDistance {
            if validDistance <= 8 { followsLatest = true }
            else if validDistance > 24 { followsLatest = false }
        } else {
            followsLatest = false
        }
    }

    static func validTarget(_ keys: [ConversationScrollKey]) -> UUID? {
        guard Set(keys.map(\.id)).count == keys.count else { return nil }
        return keys.last?.id
    }
}
