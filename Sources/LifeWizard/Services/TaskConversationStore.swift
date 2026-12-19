import Foundation

/// The only injectable boundary: tests still encode, replace and reopen real files.
struct TaskConversationIO {
    var read: (URL) throws -> Data?
    var replace: (Data, URL) throws -> Void

    static func live(_ manager: FileManager) -> Self {
        Self(read: { url in
            do { return try Data(contentsOf: url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }, replace: { data, url in
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
        })
    }
}

struct TaskConversationReceipt: Codable, Equatable {
    let taskID: UUID
    let attemptID: UUID
    let user: TaskConversationMessage
    let assistant: TaskConversationMessage
    let priorThreadFingerprint: String
    let priorMessagesFingerprint: String
    let priorMessageCount: Int
    let priorStoreExisted: Bool
    var sourceDraftID: UUID? = nil
}

enum TaskConversationOutcome: String { case committed, uncommitted, unknown }

struct TaskConversationRecovery {
    let receipt: TaskConversationReceipt
    let outcome: TaskConversationOutcome
    let thread: TaskConversationThread?
}

/// All supported operations, including reads and receipt cleanup, share this
/// process-wide lock across store instances and path aliases. No cross-process
/// or arbitrary external-file-edit guarantee is made.
struct TaskConversationStore {
    private static let ownership = NSRecursiveLock()
    private struct Envelope: Codable {
        let formatVersion: Int
        var threads: [TaskConversationThread]
    }
    private struct Journal: Codable {
        var formatVersion = 1
        var storeEstablished = false
        var attempts: [TaskConversationReceipt] = []
    }

    let fileURL: URL
    private let requestedFileURL: URL
    var journalURL: URL { fileURL.appendingPathExtension("recovery.json") }
    private let io: TaskConversationIO

    init(fileURL: URL, fileManager: FileManager = .default, io: TaskConversationIO? = nil) {
        self.requestedFileURL = fileURL
        self.fileURL = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        self.io = io ?? .live(fileManager)
    }

    static func applicationSupportURL(fileManager: FileManager = .default) throws -> URL {
        let base = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
        return base.appendingPathComponent("LifeWizardTaskConversations.json")
    }

    private func owned<T>(_ body: () throws -> T) rethrows -> T {
        Self.ownership.lock()
        defer { Self.ownership.unlock() }
        return try body()
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func fingerprint<T: Encodable>(_ value: T) throws -> String {
        TaskConversationDigest.sha256(try encode(value))
    }

    private func journal() throws -> Journal {
        let data = try io.read(journalURL)
        var value = try data.map { try JSONDecoder().decode(Journal.self, from: $0) } ?? Journal()
        let ids = value.attempts.flatMap { [$0.user.id, $0.assistant.id] }
        guard value.formatVersion == 1,
              value.storeEstablished || !value.attempts.contains(where: { $0.priorStoreExisted }),
              Set(value.attempts.map(\.taskID)).count == value.attempts.count,
              Set(value.attempts.map(\.attemptID)).count == value.attempts.count,
              Set(ids).count == ids.count,
              value.attempts.allSatisfy({ receipt in
                  receipt.user.role == .user && receipt.assistant.role == .assistant &&
                  !receipt.user.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  receipt.user.createdAt.timeIntervalSinceReferenceDate.isFinite &&
                  receipt.assistant.createdAt.timeIntervalSinceReferenceDate.isFinite &&
                  receipt.assistant.createdAt > receipt.user.createdAt && receipt.priorMessageCount >= 0 &&
                  [receipt.priorThreadFingerprint, receipt.priorMessagesFingerprint].allSatisfy {
                      $0.count == 64 && $0.allSatisfy { "0123456789abcdef".contains($0) }
                  }
              }) else { throw TaskConversationStoreError.invalidStoredData }
        // Record first observation of a legacy store, including read-only
        // archive paths, so later loss is never mistaken for an empty install.
        if !value.storeEstablished {
            let currentlyPresent = try io.read(fileURL) != nil
            if currentlyPresent {
                value.storeEstablished = true
                try saveJournal(value)
            }
        }
        return value
    }

    private func envelope(_ journal: Journal) throws -> Envelope {
        guard let data = try io.read(fileURL) else {
            guard !journal.storeEstablished else { throw TaskConversationStoreError.invalidStoredData }
            return Envelope(formatVersion: 1, threads: [])
        }
        let value = try JSONDecoder().decode(Envelope.self, from: data)
        let ids = value.threads.flatMap { $0.messages.map(\.id) }
        guard value.formatVersion == 1,
              Set(value.threads.map(\.taskID)).count == value.threads.count,
              Set(ids).count == ids.count else { throw TaskConversationStoreError.invalidStoredData }
        return value
    }

    private func saveJournal(_ journal: Journal) throws {
        try io.replace(encode(journal), journalURL)
    }

    private func saveEnvelope(_ envelope: Envelope, journal: inout Journal) throws {
        // Mark a previously existing store before touching it. A first-ever
        // failed creation is distinguishable from loss of an established file.
        if !journal.storeEstablished, try io.read(fileURL) != nil {
            journal.storeEstablished = true
            try saveJournal(journal)
        }
        try io.replace(encode(envelope), fileURL)
        if !journal.storeEstablished {
            journal.storeEstablished = true
            try saveJournal(journal)
        }
    }

    private func inspect(_ receipt: TaskConversationReceipt, in envelope: Envelope) throws -> TaskConversationRecovery {
        let thread = envelope.threads.first { $0.taskID == receipt.taskID }
        let occurrences = envelope.threads.flatMap { t in
            t.messages.filter { $0.id == receipt.user.id || $0.id == receipt.assistant.id }.map { (t.taskID, $0) }
        }
        var outcome = TaskConversationOutcome.unknown
        if occurrences.isEmpty {
            if (thread?.messages.count ?? 0) == receipt.priorMessageCount,
               try fingerprint(thread?.messages ?? []) == receipt.priorMessagesFingerprint,
               try fingerprint(thread) == receipt.priorThreadFingerprint { outcome = .uncommitted }
        } else if let thread, occurrences.count == 2,
                  occurrences.allSatisfy({ $0.0 == receipt.taskID }),
                  let index = thread.messages.firstIndex(where: { $0.id == receipt.user.id }),
                  index == receipt.priorMessageCount, thread.messages.count == index + 2,
                  thread.messages[index] == receipt.user, thread.messages[index + 1] == receipt.assistant,
                  thread.messages[index].content.utf8.elementsEqual(receipt.user.content.utf8),
                  thread.messages[index + 1].content.utf8.elementsEqual(receipt.assistant.content.utf8),
                  thread.progressSummary?.utf8.elementsEqual(receipt.user.content.utf8) == true, thread.updatedAt == receipt.user.createdAt,
                  try fingerprint(Array(thread.messages.prefix(index))) == receipt.priorMessagesFingerprint {
            outcome = .committed
        }
        return TaskConversationRecovery(receipt: receipt, outcome: outcome, thread: thread)
    }

    /// Conflict copies are inspectable text only. They have no receipt or
    /// execution authority. Preserve distinct generations even for equal text.
    struct ConflictDraft: Codable, Equatable, Identifiable {
        let id: UUID
        let text: String
    }

    private struct ConflictCopies: Codable {
        let taskID: UUID
        var drafts: [ConflictDraft]
    }

    private func draftsURL(_ taskID: UUID) throws -> URL {
        let url = requestedFileURL.appendingPathExtension(taskID.uuidString + ".drafts.json")
        try MainSubmissionReceiptStore.validatePath(url.pathComponents,
            fromFilesystemRoot: URL(fileURLWithPath: "/", isDirectory: true))
        return url
    }

    func ordinaryDrafts(for taskID: UUID) throws -> [ConflictDraft] {
        try owned {
            let url = try draftsURL(taskID)
            guard let data = try MainSubmissionRecoveryIO.disk.read(url) else { return [] }
            let saved = try JSONDecoder().decode(ConflictCopies.self, from: data)
            guard saved.taskID == taskID, Set(saved.drafts.map(\.id)).count == saved.drafts.count,
                  saved.drafts.allSatisfy({ !$0.text.isEmpty }) else {
                throw TaskConversationStoreError.invalidStoredData
            }
            return saved.drafts
        }
    }

    // Replace only the editor's previous generation. If another editor has
    // already edited it, the two edits fork into independent durable drafts.
    @discardableResult
    func replaceDraft(for taskID: UUID, previous: UUID?, with next: ConflictDraft?) throws -> [ConflictDraft] {
        try owned {
            let original = try ordinaryDrafts(for: taskID)
            if let next, let existing = original.first(where: { $0.id == next.id }) {
                guard next.text.utf8.elementsEqual(existing.text.utf8) else { throw TaskConversationStoreError.invalidStoredData }
                return original
            }
            var drafts = original.filter { $0.id != previous }
            if let next {
                drafts.append(next)
            }
            guard drafts != original else { return drafts }
            let data = try encode(ConflictCopies(taskID: taskID, drafts: drafts))
            guard data.count <= 65_536 else { throw UnsubmittedDraftError.storage }
            let url = try draftsURL(taskID)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            guard try MainSubmissionRecoveryIO.disk.read(url) == data else { throw UnsubmittedDraftError.storage }
            return drafts
        }
    }

    private func retireDraft(of receipt: TaskConversationReceipt) throws {
        if let id = receipt.sourceDraftID,
           let saved = try ordinaryDrafts(for: receipt.taskID).first(where: { $0.id == id }) {
            guard saved.text.utf8.elementsEqual(receipt.user.content.utf8) else {
                throw TaskConversationStoreError.invalidStoredData
            }
            try replaceDraft(for: receipt.taskID, previous: id, with: nil)
        }
    }

    @MainActor
    func conflictDrafts(for taskID: UUID, retaining draft: ConflictDraft? = nil) throws -> [ConflictDraft] {
        try owned {
            let url = requestedFileURL.appendingPathExtension(taskID.uuidString + ".conflicts.json")
            try MainSubmissionReceiptStore.validatePath(url.pathComponents,
                fromFilesystemRoot: URL(fileURLWithPath: "/", isDirectory: true))
            let disk = MainSubmissionRecoveryIO.disk
            var copies = try disk.read(url).map { try JSONDecoder().decode(ConflictCopies.self, from: $0) }
                ?? ConflictCopies(taskID: taskID, drafts: [])
            guard copies.taskID == taskID, Set(copies.drafts.map(\.id)).count == copies.drafts.count else {
                throw TaskConversationStoreError.invalidStoredData
            }
            if let draft {
                if let existing = copies.drafts.first(where: { $0.id == draft.id }) {
                    guard existing.text.utf8.elementsEqual(draft.text.utf8) else { throw TaskConversationStoreError.invalidStoredData }
                } else {
                    copies.drafts.append(draft)
                    let data = try encode(copies)
                    guard data.count <= 65_536 else {
                        throw TaskConversationStoreError.storage("Conflict draft storage is full. Copy your current draft before leaving.")
                    }
                    #if os(iOS)
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    #else
                    try data.write(to: url, options: .atomic)
                    #endif
                    guard try disk.read(url) == data else { throw TaskConversationStoreError.invalidStoredData }
                }
            }
            return copies.drafts
        }
    }

    func recovery(taskID: UUID) throws -> TaskConversationRecovery? {
        try owned {
            let j = try journal()
            guard let receipt = j.attempts.first(where: { $0.taskID == taskID }) else {
                _ = try envelope(j)
                return nil
            }
            do { return try inspect(receipt, in: envelope(j)) }
            catch {
                // A readable receipt must remain inspectable on relaunch even
                // while its transcript is unavailable or inconsistent.
                return TaskConversationRecovery(receipt: receipt, outcome: .unknown, thread: nil)
            }
        }
    }

    func matchesReceipt(_ lhs: TaskConversationReceipt, _ rhs: TaskConversationReceipt) throws -> Bool {
        try encode(lhs) == encode(rhs)
    }

    // A live observer may miss a replacement Retry and its acknowledgment.
    // Keep only bounded, disposable hashes of read-back-confirmed pairs.
    // Evict the oldest proof at capacity. NSCache can evict the newly
    // inserted proof instead, leaving observers blocked after a fresh Retry.
    @MainActor private static var acknowledgedPairs: [(key: NSString, digest: String)] = []
    private static let acknowledgmentLimit = 128

    private func acknowledgmentKey(_ receipt: TaskConversationReceipt) throws -> NSString {
        try fingerprint([fileURL.path, receipt.taskID.uuidString, receipt.user.id.uuidString]) as NSString
    }

    @MainActor
    func acknowledgeInSession(_ observed: TaskConversationReceipt) throws {
        let receipt = try acknowledgeCommitted(taskID: observed.taskID, attemptID: observed.attemptID)
        let digest = try fingerprint([receipt.user, receipt.assistant])
        let key = try acknowledgmentKey(receipt)
        Self.acknowledgedPairs.removeAll { $0.key == key }
        if Self.acknowledgedPairs.count == Self.acknowledgmentLimit {
            Self.acknowledgedPairs.removeFirst()
        }
        Self.acknowledgedPairs.append((key, digest))
    }

    @MainActor
    func hasAcknowledgedSuccessor(of receipt: TaskConversationReceipt) throws -> Bool {
        let key = try acknowledgmentKey(receipt)
        guard let digest = Self.acknowledgedPairs.first(where: { $0.key == key })?.digest else { return false }
        return try owned {
            let j = try journal()
            guard !j.attempts.contains(where: { $0.taskID == receipt.taskID }),
                  let thread = try envelope(j).threads.first(where: { $0.taskID == receipt.taskID }) else { return false }
            let index = receipt.priorMessageCount
            guard index < thread.messages.count - 1,
                  thread.messages[index].id == receipt.user.id,
                  thread.messages[index].content.utf8.elementsEqual(receipt.user.content.utf8),
                  try fingerprint(Array(thread.messages.prefix(index))) == receipt.priorMessagesFingerprint else { return false }
            return try fingerprint(Array(thread.messages[index...(index + 1)])) == digest
        }
    }

    // A copy may exist even when removing its journal entry failed. Record
    // proof of a successful Keep separately, and verify it against disk again
    // before letting another live composer leave recovery.
    @MainActor private static let keptReceipts: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 128
        return cache
    }()

    @MainActor
    func hasVerifiedKeep(of receipt: TaskConversationReceipt) throws -> Bool {
        guard let proof = Self.keptReceipts.object(forKey: try acknowledgmentKey(receipt)),
              try fingerprint(receipt) == proof as String else { return false }
        return try owned {
            let j = try journal()
            guard !j.attempts.contains(where: { $0.taskID == receipt.taskID }),
                  try inspect(receipt, in: envelope(j)).outcome == .uncommitted else { return false }
            return try conflictDrafts(for: receipt.taskID).contains {
                $0.id == receipt.user.id && $0.text.utf8.elementsEqual(receipt.user.content.utf8)
            }
        }
    }

    @MainActor
    func keepUnsentCopy(of receipt: TaskConversationReceipt) throws {
        try owned {
            var j = try journal()
            guard let current = j.attempts.first(where: { $0.taskID == receipt.taskID }),
                  try matchesReceipt(current, receipt),
                  try inspect(current, in: envelope(j)).outcome == .uncommitted else {
                throw TaskConversationStoreError.storage("Recovery changed. Check again.")
            }
            _ = try conflictDrafts(for: receipt.taskID, retaining: .init(id: receipt.user.id, text: receipt.user.content))
            try retireDraft(of: current)
            j.attempts.removeAll { $0.attemptID == current.attemptID }
            try saveJournal(j)
            Self.keptReceipts.setObject(try fingerprint(receipt) as NSString, forKey: try acknowledgmentKey(receipt))
        }
    }

    /// Only committed receipts are automatically cleaned. Unsaved/unknown text
    /// remains durable until an explicit retry atomically replaces its receipt.
    @discardableResult
    func acknowledgeCommitted(taskID: UUID, attemptID: UUID) throws -> TaskConversationReceipt {
        try owned {
            var j = try journal()
            guard let receipt = j.attempts.first(where: { $0.taskID == taskID }),
                  receipt.attemptID == attemptID,
                  try inspect(receipt, in: envelope(j)).outcome == .committed else {
                throw TaskConversationStoreError.storage("Recovery must be checked again.")
            }
            try retireDraft(of: receipt)
            j.attempts.removeAll { $0.attemptID == attemptID }
            try saveJournal(j)
            return receipt
        }
    }

    func submit(_ content: String, to task: LifeTask, replacingReceipt expectedReceipt: TaskConversationReceipt? = nil,
                guidance: any TaskGuidanceProviding = AbstainingTaskGuidanceProvider(),
                generatedReply: String? = nil, ledgerReply: String? = nil, origin: TaskConversationMessage.Origin? = nil, expectedThread: TaskConversationThread? = nil,
                newAttemptID: UUID = UUID(), sourceDraftID: UUID? = nil,
                now: Date = Date()) throws -> TaskConversationRecovery {
        try owned {
            let text = content
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TaskConversationStoreError.emptyMessage }
            guard now.timeIntervalSinceReferenceDate.isFinite, now.addingTimeInterval(0.001) > now else {
                throw TaskConversationStoreError.invalidStoredData
            }
            var j = try journal()
            var e = try envelope(j)
            let previous = j.attempts.first { $0.taskID == task.id }
            if let previous {
                guard let expectedReceipt, try matchesReceipt(previous, expectedReceipt),
                      previous.user.content.utf8.elementsEqual(content.utf8),
                      try inspect(previous, in: e).outcome == .uncommitted else {
                    throw TaskConversationStoreError.storage("An earlier message needs recovery. Check Again before sending.")
                }
            } else if expectedReceipt != nil {
                throw TaskConversationStoreError.storage("Recovery changed in another session. Reload before sending.")
            }
            if let previous {
                try retireDraft(of: previous)
            }
            if let sourceDraftID {
                guard previous == nil, let saved = try ordinaryDrafts(for: task.id).first(where: { $0.id == sourceDraftID }),
                      saved.text.utf8.elementsEqual(text.utf8) else { throw UnsubmittedDraftError.conflict }
            }
            let prior = e.threads.first { $0.taskID == task.id }
            if (generatedReply != nil || origin == .ledger), try fingerprint(prior) != fingerprint(expectedThread) {
                throw TaskConversationStoreError.storage("This conversation changed while Qwen was answering. Reload and try again.")
            }
            var thread = prior ?? TaskConversationThread(taskID: task.id, taskTitleAtLastUpdate: task.title,
                createdAt: now, updatedAt: now, progressSummary: nil, messages: [])
            let user = TaskConversationMessage(id: previous?.user.id ?? UUID(), role: .user, content: text, createdAt: now)
            thread.taskTitleAtLastUpdate = task.title
            thread.messages.append(user)
            thread.progressSummary = text
            // Only a conclusively absent pair can reach this point on Retry.
            // Refresh ledger replies from the caller's freshly read task UUID.
            // Older receipts have no origin; retain their exact bytes as historical.
            let replyOrigin: TaskConversationMessage.Origin? = ledgerReply != nil ? .ledger : previous.map { $0.assistant.origin ?? .retained } ?? origin
            let answer: String
            if replyOrigin == .ledger {
                guard let ledgerReply else { throw TaskConversationStoreError.storage("A fresh ledger answer is required.") }
                answer = ledgerReply
            } else {
                answer = previous?.assistant.content ?? generatedReply ?? guidance.response(to: text, thread: thread)
            }
            var assistant = TaskConversationMessage(role: .assistant, content: answer, createdAt: now.addingTimeInterval(0.001))
            assistant.origin = replyOrigin
            if replyOrigin == .localModel, let prepared = previous?.assistant {
                assistant.originallyGeneratedAt = prepared.originallyGeneratedAt ?? prepared.createdAt
            }
            let receipt = TaskConversationReceipt(taskID: task.id, attemptID: newAttemptID, user: user, assistant: assistant,
                priorThreadFingerprint: try fingerprint(prior),
                priorMessagesFingerprint: try fingerprint(prior?.messages ?? []), priorMessageCount: prior?.messages.count ?? 0,
                priorStoreExisted: j.storeEstablished, sourceDraftID: sourceDraftID)
            j.attempts.removeAll { $0.taskID == task.id }
            j.attempts.append(receipt)
            // No transcript mutation is permitted if preparation throws, even
            // if the journal's atomic replace committed before reporting error.
            try saveJournal(j)
            thread.messages.append(assistant)
            thread.updatedAt = now
            e.threads.removeAll { $0.taskID == task.id }
            e.threads.append(thread)
            do { try saveEnvelope(e, journal: &j) } catch {
                // The attempted pair remains in the journal for read-back.
            }
            do { return try inspect(receipt, in: envelope(try journal())) }
            catch { return TaskConversationRecovery(receipt: receipt, outcome: .unknown, thread: prior) }
        }
    }

    // Existing callers retain their synchronous API, using the same receipt path.
    func appendUserMessage(_ content: String, to task: LifeTask,
                           guidance: any TaskGuidanceProviding = AbstainingTaskGuidanceProvider(), now: Date = Date()) throws -> TaskConversationThread {
        let result = try submit(content, to: task, guidance: guidance, now: now)
        guard result.outcome == .committed, let thread = result.thread else {
            throw TaskConversationStoreError.storage("Message requires recovery.")
        }
        try acknowledgeCommitted(taskID: task.id, attemptID: result.receipt.attemptID)
        return thread
    }

    func retainedThread(taskID: UUID) throws -> TaskConversationThread? {
        try owned { try envelope(journal()).threads.first { $0.taskID == taskID } }
    }

    func allThreads() throws -> [TaskConversationThread] {
        try owned { try envelope(journal()).threads.sorted { $0.updatedAt > $1.updatedAt } }
    }

    func thread(for task: LifeTask, createIfNeeded: Bool = true, now: Date = Date()) throws -> TaskConversationThread? {
        try owned {
            var j = try journal()
            var e = try envelope(j)
            // Reading a renamed task while recovery is outstanding must not
            // change the absence fingerprint or write stale envelope data.
            if j.attempts.contains(where: { $0.taskID == task.id }) {
                return e.threads.first { $0.taskID == task.id }
            }
            if let index = e.threads.firstIndex(where: { $0.taskID == task.id }) {
                if e.threads[index].taskTitleAtLastUpdate != task.title {
                    e.threads[index].taskTitleAtLastUpdate = task.title
                    e.threads[index].updatedAt = now
                    try saveEnvelope(e, journal: &j)
                }
                return e.threads[index]
            }
            guard createIfNeeded else { return nil }
            let thread = TaskConversationThread(taskID: task.id, taskTitleAtLastUpdate: task.title,
                createdAt: now, updatedAt: now, progressSummary: nil, messages: [])
            e.threads.append(thread)
            try saveEnvelope(e, journal: &j)
            return thread
        }
    }

    func updateProgressSummary(_ summary: String?, for task: LifeTask, now: Date = Date()) throws -> TaskConversationThread {
        try owned {
            var j = try journal()
            var e = try envelope(j)
            guard !j.attempts.contains(where: { $0.taskID == task.id }) else {
                throw TaskConversationStoreError.storage("Check the outstanding message before updating its summary.")
            }
            var thread = e.threads.first { $0.taskID == task.id } ?? TaskConversationThread(taskID: task.id,
                taskTitleAtLastUpdate: task.title, createdAt: now, updatedAt: now, progressSummary: nil, messages: [])
            thread.taskTitleAtLastUpdate = task.title
            thread.progressSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            thread.updatedAt = now
            e.threads.removeAll { $0.taskID == task.id }
            e.threads.append(thread)
            try saveEnvelope(e, journal: &j)
            return thread
        }
    }
}

/// Portable SHA-256 for recovery fingerprints (no new package dependency).
/// Fingerprints detect conflicting readable state; they are not authentication.
enum TaskConversationDigest {
    static func sha256(_ data: Data) -> String {
        let k: [UInt32] = [
            0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
            0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
            0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
            0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
            0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
            0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
            0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
            0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2]
        func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        var bytes = Array(data)
        let length = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        bytes += (0..<8).reversed().map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) }
        var h: [UInt32] = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]
        for start in stride(from: 0, to: bytes.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 { for j in 0..<4 { w[i] = (w[i] << 8) | UInt32(bytes[start + i * 4 + j]) } }
            for i in 16..<64 {
                let x = w[i - 15], y = w[i - 2]
                w[i] = w[i - 16] &+ (rotate(x,7) ^ rotate(x,18) ^ (x >> 3)) &+ w[i - 7] &+ (rotate(y,17) ^ rotate(y,19) ^ (y >> 10))
            }
            var v = h
            for i in 0..<64 {
                let t1 = v[7] &+ (rotate(v[4],6) ^ rotate(v[4],11) ^ rotate(v[4],25)) &+ ((v[4] & v[5]) ^ (~v[4] & v[6])) &+ k[i] &+ w[i]
                let t2 = (rotate(v[0],2) ^ rotate(v[0],13) ^ rotate(v[0],22)) &+ ((v[0] & v[1]) ^ (v[0] & v[2]) ^ (v[1] & v[2]))
                v = [t1 &+ t2,v[0],v[1],v[2],v[3] &+ t1,v[4],v[5],v[6]]
            }
            for i in 0..<8 { h[i] = h[i] &+ v[i] }
        }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
