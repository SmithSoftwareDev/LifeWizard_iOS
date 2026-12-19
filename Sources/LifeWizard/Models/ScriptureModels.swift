import Foundation

/// A stable, human-readable address in the bundled King James Version.
struct ScriptureReference: Codable, Equatable, Hashable, Sendable, Identifiable {
    let book: String
    let chapter: Int
    let verse: Int

    init(book: String, chapter: Int, verse: Int) {
        self.book = book
        self.chapter = chapter
        self.verse = verse
    }

    var id: String { "\(book)|\(chapter)|\(verse)" }
    var displayName: String { "\(book) \(chapter):\(verse)" }
}

struct KJVVerse: Codable, Equatable, Hashable, Sendable, Identifiable {
    let reference: ScriptureReference
    let text: String

    var id: String { reference.id }
}

struct ScriptureChapter: Equatable, Sendable, Identifiable {
    let book: String
    let chapter: Int
    let verses: [KJVVerse]

    var id: String { "\(book)|\(chapter)" }
    var displayName: String { "\(book) \(chapter)" }
}

struct DailyScripture: Equatable, Sendable {
    let localDateKey: String
    let verse: KJVVerse
}

enum ScriptureCorpusError: Error, LocalizedError, Equatable {
    case resourceMissing
    case unreadableResource
    case invalidCorpus
    case referenceNotFound(ScriptureReference)

    var errorDescription: String? {
        switch self {
        case .resourceMissing: "The bundled King James Bible resource is missing."
        case .unreadableResource: "The bundled King James Bible resource could not be read."
        case .invalidCorpus: "The bundled King James Bible resource failed its integrity checks."
        case let .referenceNotFound(reference): "The scripture reference \(reference.displayName) is unavailable."
        }
    }
}

/// The notification scheduler depends only on deterministic scripture lookup.
/// Tests may inject a fixed provider without replacing scheduling logic.
protocol DailyScriptureProviding: AnyObject {
    func scripture(for date: Date, calendar: Calendar) throws -> DailyScripture
}
