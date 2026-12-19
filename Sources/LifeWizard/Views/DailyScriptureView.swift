import SwiftUI

/// Read-only access to today's offline scripture and the surrounding chapter.
/// It remains available even when the user has disabled morning notifications.
struct DailyScriptureView: View {
    private let scriptureService: KJVScriptureService?
    @State private var displayedDate = Date()

    init(scriptureService: KJVScriptureService? = try? KJVScriptureService()) {
        self.scriptureService = scriptureService
    }

    var body: some View {
        Group {
            if let scriptureService,
               let scripture = try? scriptureService.scripture(for: displayedDate),
               let chapter = try? scriptureService.chapter(containing: scripture.verse.reference) {
                List {
                    Section("Today") {
                        Text("“\(scripture.verse.text)”")
                            .font(.title3)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Text("\(scripture.verse.reference.displayName) — KJV")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        #if os(iOS)
                        ScriptureCopyControls(verses: [scripture.verse], rangeLabel: scripture.verse.reference.displayName)
                        #endif
                    }
                    Section("\(chapter.displayName)") {
                        ForEach(chapter.verses) { verse in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(verse.reference.verse)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(verse.text)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    ScriptureRangeControls(chapter: chapter)
                }
            } else {
                ContentUnavailableView(
                    "Daily scripture unavailable",
                    systemImage: "book.closed",
                    description: Text("The bundled King James Bible could not be loaded. No scripture notification will be scheduled until it is available.")
                )
            }
        }
        .navigationTitle("Daily Scripture")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") { displayedDate = Date() }
                    .accessibilityLabel("Refresh today’s scripture")
            }
        }
    }
}

private struct ScriptureRangeControls: View {
    let chapter: ScriptureChapter
    @State private var firstVerse: Int
    @State private var lastVerse: Int

    init(chapter: ScriptureChapter) {
        self.chapter = chapter
        _firstVerse = State(initialValue: chapter.verses.first?.reference.verse ?? 1)
        _lastVerse = State(initialValue: chapter.verses.first?.reference.verse ?? 1)
    }

    private var selected: [KJVVerse] {
        let lower = min(firstVerse, lastVerse)
        let upper = max(firstVerse, lastVerse)
        return chapter.verses.filter { lower...upper ~= $0.reference.verse }
    }

    var body: some View {
        Section("Copy a verse range") {
            Picker("From", selection: $firstVerse) { ForEach(chapter.verses) { Text("\($0.reference.verse)").tag($0.reference.verse) } }
            Picker("To", selection: $lastVerse) { ForEach(chapter.verses) { Text("\($0.reference.verse)").tag($0.reference.verse) } }
            #if os(iOS)
            if !selected.isEmpty { ScriptureCopyControls(verses: selected, rangeLabel: chapter.displayName) }
            #endif
        }
    }
}
