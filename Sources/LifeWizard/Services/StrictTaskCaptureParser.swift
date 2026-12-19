import Foundation

/// M10-A's opt-in grammar. Quoted titles and named, pipe-delimited fields are
/// consumed in full; an invalid strict request never falls into legacy capture.
struct StrictTaskCaptureParser {
    func interpret(_ request: String, tasks: [LifeTask], now: Date, calendar: Calendar) -> ConversationInterpretation? {
        guard request.lowercased().hasPrefix("add ") else { return nil }
        let body = String(request.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasPrefix("\"") || body.contains("|") else { return nil }
        do {
            let (title, remainder) = try quotedValue(body)
            guard !title.isEmpty, title == title.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.contains(where: { $0.isNewline }) else { throw CaptureError.invalidTitle }
            var draft = TaskDraft(title: title)
            var parent: CreationParentPrecondition?
            var seen = Set<String>()
            for field in try fields(remainder) {
                guard let separator = field.firstIndex(of: ":") else { throw CaptureError.fieldSyntax }
                let key = field[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
                let value = field[field.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty, seen.insert(key).inserted else { throw CaptureError.duplicateOrEmptyField }
                switch key {
                case "organization":
                    guard let organization = TaskOrganization(rawValue: value.lowercased()) else { throw CaptureError.organization }
                    draft.organization = organization
                case "priority":
                    guard let priority = TaskPriority(rawValue: value.lowercased()) else { throw CaptureError.priority }
                    draft.priority = priority
                case "duration":
                    let parts = value.split(separator: " ")
                    guard parts.count == 2, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
                          let minutes = Int(parts[0]), minutes > 0,
                          ["minute", "minutes"].contains(parts[1].lowercased()) else { throw CaptureError.duration }
                    draft.estimatedDurationMinutes = minutes
                case "due": draft.dueDate = try date(value, now: now, calendar: calendar)
                case "start": draft.scheduledStart = try date(value, now: now, calendar: calendar)
                case "project":
                    let (reference, rest) = try quotedValue(value)
                    guard rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptureError.projectSyntax }
                    let normalized = reference.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                    let matches = tasks.filter { $0.isOpen && $0.normalizedTitle == normalized }
                    guard matches.count == 1, let project = matches.first else {
                        throw matches.isEmpty ? CaptureError.missingProject : CaptureError.ambiguousProject
                    }
                    draft.parentTaskID = project.id
                    parent = CreationParentPrecondition(task: project)
                default: throw CaptureError.unknownField
                }
            }
            if let start = draft.scheduledStart, let due = draft.dueDate, start > due { throw CaptureError.dateOrder }
            return .proposal(
                ConversationProposal(sourceText: request, createdAt: now, operations: [.create(draft: draft)], creationParent: parent),
                introduction: "Review this task and its fields before approving creation. No reminder will be scheduled."
            )
        } catch let error as CaptureError {
            return .response(error.rawValue + " No task or reminder was changed.")
        } catch {
            return .response("Use Add \"task title\" | organization: Now, with one supported named field after each |. No task or reminder was changed.")
        }
    }

    private func quotedValue(_ text: String) throws -> (String, String) {
        guard text.first == "\"" else { throw CaptureError.quotedTitle }
        var index = text.index(after: text.startIndex)
        var value = ""
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if character == "\"" { return (value, String(text[index...])) }
            if character == "\\" {
                guard index < text.endIndex, "\"\\'".contains(text[index]) else { throw CaptureError.quoteEscape }
                value.append(text[index])
                index = text.index(after: index)
            } else { value.append(character) }
        }
        throw CaptureError.quotedTitle
    }

    private func fields(_ remainder: String) throws -> [String] {
        let text = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        guard text.first == "|" else { throw CaptureError.fieldSyntax }
        var values: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for character in text.dropFirst() {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\", quoted { current.append(character); escaped = true; continue }
            if character == "\"" { quoted.toggle() }
            if character == "|", !quoted {
                guard !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptureError.fieldSyntax }
                values.append(current)
                current = ""
            } else { current.append(character) }
        }
        guard !quoted, !escaped, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.contains(where: { $0.isNewline }) else { throw CaptureError.fieldSyntax }
        values.append(current)
        return values
    }

    private func date(_ value: String, now: Date, calendar: Calendar) throws -> Date {
        guard calendar.identifier == .gregorian || calendar.identifier == .iso8601,
              let expression = try? NSRegularExpression(pattern: "^(tomorrow|[0-9]{4}-[0-9]{2}-[0-9]{2}) at ([0-9]{1,2})(?::([0-9]{2}))? ?(AM|PM)$", options: .caseInsensitive),
              let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { throw CaptureError.date }
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: value).map { String(value[$0]) }
        }
        guard let day = group(1), let hour = group(2).flatMap(Int.init), (1...12).contains(hour),
              let minute = Int(group(3) ?? "0"), (0...59).contains(minute), let suffix = group(4) else { throw CaptureError.date }
        var components: DateComponents
        if day.lowercased() == "tomorrow" {
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) else { throw CaptureError.date }
            components = calendar.dateComponents([.year, .month, .day], from: tomorrow)
        } else {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { throw CaptureError.date }
            components = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        }
        guard let year = components.year, (1...9999).contains(year) else { throw CaptureError.date }
        components.hour = hour % 12 + (suffix.uppercased() == "PM" ? 12 : 0)
        components.minute = minute
        components.second = 0
        components.timeZone = calendar.timeZone
        guard let approximate = calendar.date(from: components) else { throw CaptureError.date }
        let keys: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        let roundTrip = calendar.dateComponents(keys, from: approximate)
        guard keys.allSatisfy({ roundTrip.value(for: $0) == components.value(for: $0) }) else { throw CaptureError.date }
        // Foundation's first/last repeated-time policies can resolve to the same
        // instant for half-hour rollbacks. Check other actual timezone offsets
        // too; a second instant with identical local components is ambiguous.
        let zone = calendar.timeZone
        var offsets = Set((-2...2).map { zone.secondsFromGMT(for: approximate.addingTimeInterval(Double($0) * 86_400)) })
        var cursor = approximate.addingTimeInterval(-2 * 86_400)
        let windowEnd = approximate.addingTimeInterval(2 * 86_400)
        while let transition = zone.nextDaylightSavingTimeTransition(after: cursor), transition > cursor, transition <= windowEnd {
            offsets.insert(zone.secondsFromGMT(for: transition.addingTimeInterval(-1)))
            offsets.insert(zone.secondsFromGMT(for: transition))
            cursor = transition.addingTimeInterval(1)
        }
        let originalOffset = zone.secondsFromGMT(for: approximate)
        for offset in offsets where offset != originalOffset {
            let alternative = approximate.addingTimeInterval(Double(originalOffset - offset))
            if calendar.dateComponents(keys, from: alternative) == roundTrip { throw CaptureError.date }
        }
        let beforeDay = calendar.startOfDay(for: approximate).addingTimeInterval(-1)
        guard let first = calendar.nextDate(after: beforeDay, matching: components, matchingPolicy: .strict, repeatedTimePolicy: .first),
              let last = calendar.nextDate(after: beforeDay, matching: components, matchingPolicy: .strict, repeatedTimePolicy: .last),
              first == last, calendar.dateComponents(keys, from: first) == roundTrip else { throw CaptureError.date }
        return first
    }
}

private enum CaptureError: String, Error {
    case quotedTitle = "Strict capture requires a closed double-quoted title: Add \"task title\"."
    case quoteEscape = "Inside quotes, escape only a quote, backslash, or apostrophe."
    case invalidTitle = "Use one nonempty quoted title without outer whitespace or newlines."
    case fieldSyntax = "Put each named field after |, for example: Add \"task\" | organization: Now."
    case duplicateOrEmptyField = "Each named field must have a value and appear only once."
    case unknownField = "Supported fields are organization, priority, duration, due, start, and project."
    case organization = "Organization must be Inbox, Now, or Later."
    case priority = "Priority must be urgent, high, normal, or low."
    case duration = "Duration must be a positive whole number of minutes, such as duration: 15 minutes."
    case date = "Use a valid, unique local time: YYYY-MM-DD at 2 PM or tomorrow at 9 AM. Include a time; DST gaps/overlaps and unsupported calendars are rejected."
    case dateOrder = "The scheduled start must not be after the deadline. Re-enter explicit dates."
    case projectSyntax = "Use project: \"exact project title\"."
    case missingProject = "No open project has that exact title. Re-enter its full, unique title."
    case ambiguousProject = "Multiple open tasks have that project title. Re-enter a unique project title; no project was selected."
}
