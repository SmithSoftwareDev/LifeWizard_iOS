import Foundation

/// Read-only access to the bundled 1769 King James Version. The daily order
/// is canonical book, chapter, and verse order; it deliberately has no random
/// state, network dependency, or persisted selection state.
final class KJVScriptureService: DailyScriptureProviding {
    static let expectedBookCount = 66
    static let expectedChapterCount = 1_189
    static let expectedVerseCount = 31_102
    static let canonicalBookNames = [
        "Genesis", "Exodus", "Leviticus", "Numbers", "Deuteronomy", "Joshua", "Judges", "Ruth", "I Samuel", "II Samuel", "I Kings", "II Kings", "I Chronicles", "II Chronicles", "Ezra", "Nehemiah", "Esther", "Job", "Psalms", "Proverbs", "Ecclesiastes", "Song of Solomon", "Isaiah", "Jeremiah", "Lamentations", "Ezekiel", "Daniel", "Hosea", "Joel", "Amos", "Obadiah", "Jonah", "Micah", "Nahum", "Habakkuk", "Zephaniah", "Haggai", "Zechariah", "Malachi", "Matthew", "Mark", "Luke", "John", "Acts", "Romans", "I Corinthians", "II Corinthians", "Galatians", "Ephesians", "Philippians", "Colossians", "I Thessalonians", "II Thessalonians", "I Timothy", "II Timothy", "Titus", "Philemon", "Hebrews", "James", "I Peter", "II Peter", "I John", "II John", "III John", "Jude", "Revelation of John",
    ]

    private let versesByReference: [ScriptureReference: KJVVerse]
    private let chaptersByID: [String: ScriptureChapter]
    private let chaptersByBook: [String: [ScriptureChapter]]
    private let canonicalReferences: [ScriptureReference]
    let bookNames: [String]

    convenience init(bundle: Bundle = .module) throws {
        guard let url = bundle.url(forResource: "KJV1769", withExtension: "json") else {
            throw ScriptureCorpusError.resourceMissing
        }
        guard let data = try? Data(contentsOf: url) else {
            throw ScriptureCorpusError.unreadableResource
        }
        try self.init(data: data)
    }

    init(data: Data) throws {
        guard let corpus = try? JSONDecoder().decode(ResourceCorpus.self, from: data) else {
            throw ScriptureCorpusError.unreadableResource
        }
        guard corpus.books.map(\.name) == Self.canonicalBookNames else { throw ScriptureCorpusError.invalidCorpus }

        var references: [ScriptureReference] = []
        var verses: [ScriptureReference: KJVVerse] = [:]
        var chapters: [String: ScriptureChapter] = [:]
        var chaptersByBook: [String: [ScriptureChapter]] = [:]
        var chapterCount = 0

        for book in corpus.books {
            guard !book.name.isEmpty, !book.chapters.isEmpty else { throw ScriptureCorpusError.invalidCorpus }
            var bookChapters: [ScriptureChapter] = []
            for (chapterIndex, chapter) in book.chapters.enumerated() {
                guard chapter.chapter == chapterIndex + 1, !chapter.verses.isEmpty else { throw ScriptureCorpusError.invalidCorpus }
                chapterCount += 1
                var chapterVerses: [KJVVerse] = []
                for (verseIndex, verse) in chapter.verses.enumerated() {
                    guard verse.verse == verseIndex + 1,
                          !verse.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw ScriptureCorpusError.invalidCorpus
                    }
                    let reference = ScriptureReference(book: book.name, chapter: chapter.chapter, verse: verse.verse)
                    let value = KJVVerse(reference: reference, text: verse.text)
                    guard verses[reference] == nil else { throw ScriptureCorpusError.invalidCorpus }
                    references.append(reference)
                    verses[reference] = value
                    chapterVerses.append(value)
                }
                let chapterValue = ScriptureChapter(
                    book: book.name,
                    chapter: chapter.chapter,
                    verses: chapterVerses
                )
                chapters[Self.chapterID(book: book.name, chapter: chapter.chapter)] = chapterValue
                bookChapters.append(chapterValue)
            }
            chaptersByBook[book.name] = bookChapters
        }

        guard corpus.books.count == Self.expectedBookCount,
              chapterCount == Self.expectedChapterCount,
              references.count == Self.expectedVerseCount,
              Set(references).count == references.count else {
            throw ScriptureCorpusError.invalidCorpus
        }
        self.bookNames = corpus.books.map(\.name)
        self.canonicalReferences = references
        self.versesByReference = verses
        self.chaptersByID = chapters
        self.chaptersByBook = chaptersByBook
    }

    /// The full KJV is the selection pool. It is a 31,102-day cycle, so no
    /// reference repeats in any rolling 365-day period or before exhaustion.
    var selectionPool: [ScriptureReference] { canonicalReferences }

    func scripture(for date: Date, calendar: Calendar = .current) throws -> DailyScripture {
        let calendar = Self.gregorianCalendar(timeZone: calendar.timeZone)
        let dateKey = try Self.localDateKey(for: date, calendar: calendar)
        let index = try Self.dayOffset(for: date, calendar: calendar).positiveModulo(canonicalReferences.count)
        let reference = canonicalReferences[index]
        guard let verse = versesByReference[reference] else { throw ScriptureCorpusError.invalidCorpus }
        return DailyScripture(localDateKey: dateKey, verse: verse)
    }

    func verse(at reference: ScriptureReference) throws -> KJVVerse {
        guard let verse = versesByReference[reference] else { throw ScriptureCorpusError.referenceNotFound(reference) }
        return verse
    }

    func chapter(containing reference: ScriptureReference) throws -> ScriptureChapter {
        guard let chapter = chaptersByID[Self.chapterID(book: reference.book, chapter: reference.chapter)] else {
            throw ScriptureCorpusError.referenceNotFound(reference)
        }
        return chapter
    }

    func chapters(in book: String) throws -> [ScriptureChapter] {
        guard let chapters = chaptersByBook[book] else {
            throw ScriptureCorpusError.referenceNotFound(ScriptureReference(book: book, chapter: 1, verse: 1))
        }
        return chapters
    }

    static func localDateKey(for date: Date, calendar: Calendar = .current) throws -> String {
        let calendar = gregorianCalendar(timeZone: calendar.timeZone)
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year, let month = components.month, let day = components.day else {
            throw ScriptureCorpusError.invalidCorpus
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func dayOffset(for date: Date, calendar: Calendar) throws -> Int {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let localDate = calendar.date(from: components),
              let epoch = calendar.date(from: DateComponents(year: 2000, month: 1, day: 1)),
              let days = calendar.dateComponents([.day], from: epoch, to: localDate).day else {
            throw ScriptureCorpusError.invalidCorpus
        }
        return days
    }

    private static func gregorianCalendar(timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    private static func chapterID(book: String, chapter: Int) -> String { "\(book)|\(chapter)" }

    private struct ResourceCorpus: Decodable {
        let books: [ResourceBook]
    }

    private struct ResourceBook: Decodable {
        let name: String
        let chapters: [ResourceChapter]
    }

    private struct ResourceChapter: Decodable {
        let chapter: Int
        let verses: [ResourceVerse]
    }

    private struct ResourceVerse: Decodable {
        let verse: Int
        let text: String
    }
}

private extension Int {
    func positiveModulo(_ divisor: Int) -> Int {
        let result = self % divisor
        return result >= 0 ? result : result + divisor
    }
}
