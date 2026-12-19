import SwiftUI

/// A local Bible browser. This is deliberately separate from the daily
/// rotation so every bundled reference remains available on device.
struct ScriptureLibraryView: View {
    private let scriptureService: KJVScriptureService?

    init(scriptureService: KJVScriptureService? = try? KJVScriptureService()) {
        self.scriptureService = scriptureService
    }

    var body: some View {
        Group {
            if let scriptureService {
                List(scriptureService.bookNames, id: \.self) { book in
                    NavigationLink(book) {
                        ScriptureBookView(scriptureService: scriptureService, book: book)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Bible unavailable",
                    systemImage: "book.closed",
                    description: Text("The bundled King James Bible could not be loaded.")
                )
            }
        }
        .navigationTitle("KJV Bible")
    }
}

private struct ScriptureBookView: View {
    let scriptureService: KJVScriptureService
    let book: String

    var body: some View {
        Group {
            if let chapters = try? scriptureService.chapters(in: book) {
                List(chapters) { chapter in
                    NavigationLink("Chapter \(chapter.chapter)") {
                        ScriptureChapterView(chapter: chapter)
                    }
                }
            } else {
                ContentUnavailableView("Chapter unavailable", systemImage: "exclamationmark.triangle")
            }
        }
        .navigationTitle(book)
    }
}

private struct ScriptureChapterView: View {
    let chapter: ScriptureChapter
    @State private var firstVerse: Int
    @State private var lastVerse: Int

    init(chapter: ScriptureChapter) {
        self.chapter = chapter
        _firstVerse = State(initialValue: chapter.verses.first?.reference.verse ?? 1)
        _lastVerse = State(initialValue: chapter.verses.first?.reference.verse ?? 1)
    }

    private var selected: [KJVVerse] {
        chapter.verses.filter { min(firstVerse, lastVerse)...max(firstVerse, lastVerse) ~= $0.reference.verse }
    }

    var body: some View {
        List(chapter.verses) { verse in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(verse.reference.verse)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(verse.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                HStack {
                    Picker("From", selection: $firstVerse) { ForEach(chapter.verses) { Text("\($0.reference.verse)").tag($0.reference.verse) } }
                    Picker("To", selection: $lastVerse) { ForEach(chapter.verses) { Text("\($0.reference.verse)").tag($0.reference.verse) } }
                }
                #if os(iOS)
                if !selected.isEmpty { ScriptureCopyControls(verses: selected, rangeLabel: chapter.displayName) }
                #endif
            }
            .padding()
            .background(.regularMaterial)
        }
        .navigationTitle(chapter.displayName)
    }
}
