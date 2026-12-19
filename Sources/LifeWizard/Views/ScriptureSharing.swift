#if os(iOS)
import SwiftUI
import UIKit

enum ScriptureSharing {
    static func verseText(_ verse: KJVVerse, includeReference: Bool) -> String {
        let text = "“\(verse.text)”"
        return includeReference ? "\(text)\n\(verse.reference.displayName) — KJV" : text
    }

    static func rangeText(_ verses: [KJVVerse]) -> String {
        verses.map { "\($0.reference.verse). \($0.text)" }.joined(separator: "\n")
    }
}

struct ScriptureCopyControls: View {
    let verses: [KJVVerse]
    let rangeLabel: String

    var body: some View {
        Menu("Copy", systemImage: "doc.on.doc") {
            Button("Copy verse") { copy(ScriptureSharing.verseText(verses[0], includeReference: false)) }
            Button("Copy with reference") { copy(ScriptureSharing.verseText(verses[0], includeReference: true)) }
            if verses.count > 1 { Button("Copy selected range") { copy(ScriptureSharing.rangeText(verses)) } }
        }
        ShareLink(item: shareText) { Label("Share", systemImage: "square.and.arrow.up") }
            .accessibilityLabel("Share \(rangeLabel)")
    }

    private var shareText: String {
        verses.count == 1 ? ScriptureSharing.verseText(verses[0], includeReference: true) : ScriptureSharing.rangeText(verses)
    }

    private func copy(_ text: String) { UIPasteboard.general.string = text }
}
#endif