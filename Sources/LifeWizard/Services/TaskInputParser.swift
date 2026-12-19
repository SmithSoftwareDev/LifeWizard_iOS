import Foundation

struct TaskInputParser {
    func parse(_ input: String) throws -> [TaskDraft] {
        let separators = CharacterSet(charactersIn: ",;\n")
        let candidates = input.components(separatedBy: separators)
        var seenTitles = Set<String>()
        var drafts: [TaskDraft] = []

        for candidate in candidates {
            let title = normalizedTitle(from: candidate)
            guard !title.isEmpty else { continue }
            let key = title.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard seenTitles.insert(key).inserted else { continue }
            drafts.append(TaskDraft(title: title))
        }

        guard !drafts.isEmpty else { throw TaskInputParserError.noTasksFound }
        return drafts
    }

    private func normalizedTitle(from candidate: String) -> String {
        var title = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.lowercased().hasPrefix("and ") {
            title.removeFirst(4)
        }
        return title.trimmingCharacters(in: CharacterSet(charactersIn: " .\t\n"))
    }
}

enum TaskInputParserError: Error, LocalizedError, Equatable {
    case noTasksFound

    var errorDescription: String? {
        "Enter at least one task."
    }
}
