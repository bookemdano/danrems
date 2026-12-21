import Foundation

/// The tag vocabulary DanRems embeds in a reminder's notes.
///
/// EventKit exposes no custom fields on `EKReminder`, so per-reminder state
/// that has to travel with the reminder — across devices, and across the
/// occurrences of a recurring one — lives as tags in the notes:
///
///   - `#sp<n>` — size, see `StoryPoints`
///   - `#wip`   — started but not finished
///   - `#fun`   — the ones worth looking forward to
///   - `#q <question>?` — asked on completion, answers logged as `10/1 25mg`
///   - `#flex` / `#dated` — overrides the guess at whether this can be done
///     any time or belongs to its day, see `ReminderItem.isFlexible`
///   - `#outdoor` — outside or garage work, kept in its own section
///   - `#safety` — nagged morning and evening until done, whatever its
///     priority, see `ReminderNotifications`. Left in the notes as typed
///     rather than gathered by `encode`, so it survives every edit
///   - `#onsat` (`#onsun` … `#onsat`) — the weekday a repeat should land on
///   - `#rot a | b` — the turns a repeating reminder cycles through, the
///     next one first
///
/// One type owns them all so that stripping and encoding can't disagree about
/// what counts as a tag. Editors and labels read `ReminderItem.displayNotes`,
/// so the raw tags never surface as text.
///
/// Questions are the exception to the trailing tag line: they're free text, so
/// a `#q` typed anywhere is honoured and survives `encode`. The editors list
/// them in their own section and write them back with `combining`, one per
/// line beneath the rest of the notes. The `#rot` line is free text too and is
/// treated the same way.
enum ReminderNotes {
    /// Which kind of reminder this is, when the notes say so outright.
    enum Timing: Sendable {
        /// Can be done any time once its date arrives; never overdue.
        case flexible
        /// Belongs to its day, and is overdue after it.
        case dated

        var tag: String {
            switch self {
            case .flexible: "#flex"
            case .dated: "#dated"
            }
        }
    }

    /// A turn with nothing extra in it — "just the basement this time".
    static let emptyTurn = "-"

    private static var flexPattern: Regex<Substring> { /(?i)#flex\b/ }

    private static var outdoorPattern: Regex<Substring> { /(?i)#outdoor\b/ }

    private static var safetyPattern: Regex<Substring> { /(?i)#safety\b/ }

    /// `#onmon` … `#onsun`.
    private static var weekdayPattern: Regex<(Substring, Substring)> { /(?i)#on(sun|mon|tue|wed|thu|fri|sat)\b/ }

    /// In `Calendar` weekday order, so index + 1 is the weekday number.
    private static let weekdayCodes = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    private static var datedPattern: Regex<Substring> { /(?i)#dated\b/ }

    /// A whole line: `#rot stairs and theater room | -`.
    private static var rotationPattern: Regex<(Substring, Substring)> { /(?i)^[ \t]*#rot[ \t]+(.+)$/ }

    /// Computed rather than stored: `Regex` isn't `Sendable`, so a static
    /// constant trips Swift 6's global-state check.
    private static var inProgressPattern: Regex<Substring> { /(?i)#wip\b/ }

    private static var funPattern: Regex<Substring> { /(?i)#fun\b/ }

    /// `#q` and a question running to its `?`, so several can share a line:
    /// `#q Dose? #q Site?`. The required space keeps `#quick` from matching.
    private static var questionPattern: Regex<(Substring, Substring)> { /(?i)#q[ \t]+([^?\n]*\?)/ }

    /// `10/1 25mg, left arm` — a logged set of answers.
    private static var logPattern: Regex<(Substring, Substring)> { /^\d{1,2}\/\d{1,2}[ \t]+(.+)$/ }

    /// Stands in for a blank answer when others were given, so the commas
    /// still line up with the questions.
    private static let skippedAnswer = "-"

    static func isInProgress(_ notes: String?) -> Bool {
        guard let notes else { return false }
        return notes.firstMatch(of: inProgressPattern) != nil
    }

    static func isFun(_ notes: String?) -> Bool {
        guard let notes else { return false }
        return notes.firstMatch(of: funPattern) != nil
    }

    static func isOutdoor(_ notes: String?) -> Bool {
        guard let notes else { return false }
        return notes.firstMatch(of: outdoorPattern) != nil
    }

    static func isSafety(_ notes: String?) -> Bool {
        guard let notes else { return false }
        return notes.firstMatch(of: safetyPattern) != nil
    }

    /// The `Calendar` weekday (1 = Sunday) a repeat should land on, if set.
    static func weekday(in notes: String?) -> Int? {
        guard let notes, let match = notes.firstMatch(of: weekdayPattern) else { return nil }
        return weekdayCodes.firstIndex(of: match.1.lowercased()).map { $0 + 1 }
    }

    /// `date` moved to the nearest `weekday`, at most three days either way,
    /// so "weekly, on Saturday" stays about a week whichever day it got done.
    /// Never lands on or before `earliest`: a short repeat pulled backwards
    /// would otherwise come due again the day it was completed.
    static func snapping(_ date: Date, toWeekday weekday: Int?, after earliest: Date) -> Date {
        guard let weekday, (1...7).contains(weekday) else { return date }
        let cal = Calendar.current
        var offset = (weekday - cal.component(.weekday, from: date) + 7) % 7
        if offset > 3 { offset -= 7 }
        var snapped = cal.date(byAdding: .day, value: offset, to: date) ?? date
        while snapped <= earliest {
            snapped = cal.date(byAdding: .day, value: 7, to: snapped) ?? snapped.addingTimeInterval(7 * 86400)
        }
        return snapped
    }

    /// `#dated` wins if both are somehow present: showing something as late
    /// that didn't need to be is the smaller mistake.
    static func timing(in notes: String?) -> Timing? {
        guard let notes else { return nil }
        if notes.firstMatch(of: datedPattern) != nil { return .dated }
        if notes.firstMatch(of: flexPattern) != nil { return .flexible }
        return nil
    }

    /// The turns on the `#rot` line, next one first. Only the first such line
    /// counts. Empty when there isn't one.
    static func rotation(in notes: String?) -> [String] {
        guard let notes else { return [] }
        for line in notes.split(separator: "\n") {
            guard let match = String(line).firstMatch(of: rotationPattern) else { continue }
            return match.1.split(separator: "|", omittingEmptySubsequences: false).map(normalizedTurn)
        }
        return []
    }

    /// One turn as it's stored: a single line with no `|`, and `-` for blank.
    static func normalizedTurn(_ text: some StringProtocol) -> String {
        let words = String(text).replacing("|", with: " ").split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? emptyTurn : words.joined(separator: " ")
    }

    /// The notes with the turn just done moved to the back of the `#rot` line.
    /// The order on the line is the whole state, so there's no counter to get
    /// out of step when the reminder is edited in Apple Reminders.
    static func advancingRotation(in notes: String?) -> String? {
        guard let notes else { return nil }
        let turns = rotation(in: notes)
        guard turns.count > 1 else { return notes }
        var advanced = false
        return notes.components(separatedBy: "\n").map { line in
            guard !advanced, line.firstMatch(of: rotationPattern) != nil else { return line }
            advanced = true
            return rotationLine(Array(turns.dropFirst()) + [turns[0]])
        }.joined(separator: "\n")
    }

    private static func rotationLine(_ turns: [String]) -> String {
        "#rot " + turns.map(normalizedTurn).joined(separator: " | ")
    }

    /// The questions to ask on completion, in the order they appear.
    static func questions(in notes: String?) -> [String] {
        guard let notes else { return [] }
        return notes.matches(of: questionPattern)
            .map { $0.1.trimmingCharacters(in: .whitespaces) }
            .filter { $0 != "?" }
    }

    /// The user-authored text, with every tag except `#q` and `#rot` removed.
    static func strippingTags(from notes: String?) -> String? {
        guard let notes else { return nil }
        // StoryPoints strips last so its whitespace cleanup runs after ours.
        let cleaned = notes
            .replacing(inProgressPattern, with: "")
            .replacing(funPattern, with: "")
            .replacing(flexPattern, with: "")
            .replacing(datedPattern, with: "")
            .replacing(outdoorPattern, with: "")
            .replacing(weekdayPattern, with: "")
        return StoryPoints.strippingTags(from: cleaned)
    }

    /// `strippingTags`, then the questions and the `#rot` line too — what an
    /// editor or label shows. Lines left empty by the removal go with it.
    static func strippingTagsAndQuestions(from notes: String?) -> String? {
        guard let notes = strippingTags(from: notes) else { return nil }
        let cleaned = notes
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { line -> String? in
                if String(line).firstMatch(of: rotationPattern) != nil { return nil }
                guard line.firstMatch(of: questionPattern) != nil else { return String(line) }
                let rest = line.replacing(questionPattern, with: "")
                    .replacing(/[ \t]{2,}/, with: " ")
                    .trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? nil : rest
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// The log line for one completion — `10/1 25mg, left arm` — or nil when
    /// every answer was left blank.
    static func logEntry(answers: [String], on date: Date) -> String? {
        let trimmed = answers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard trimmed.contains(where: { !$0.isEmpty }) else { return nil }
        let comps = Calendar.current.dateComponents([.month, .day], from: date)
        let day = "\(comps.month ?? 0)/\(comps.day ?? 0)"
        let text = trimmed.map { $0.isEmpty ? skippedAnswer : $0 }.joined(separator: ", ")
        return "\(day) \(text)"
    }

    /// Adds a log line to the end of the text, above any trailing run of
    /// question-only lines, the `#rot` line and the tag line, so the history reads oldest
    /// first with the questions underneath.
    static func appendingLog(_ entry: String, to notes: String?) -> String? {
        var lines = strippingTags(from: notes)
            .map { $0.components(separatedBy: "\n") } ?? []
        var insertAt = lines.count
        while insertAt > 0, isQuestionOnly(lines[insertAt - 1]) { insertAt -= 1 }
        lines.insert(entry, at: insertAt)
        return encode(
            notes: lines.joined(separator: "\n"),
            points: StoryPoints.parse(from: notes),
            inProgress: isInProgress(notes),
            isFun: isFun(notes),
            timing: timing(in: notes),
            isOutdoor: isOutdoor(notes),
            weekday: weekday(in: notes)
        )
    }

    /// The answers from the most recent log line, one per question — a hint
    /// for the next prompt. Splitting on commas is a guess, so a line that
    /// doesn't split into exactly `count` parts is only used whole, for a
    /// single question.
    static func lastAnswers(in notes: String?, count: Int) -> [String]? {
        guard let notes else { return nil }
        let lastLog = notes.split(separator: "\n").reversed().lazy
            .compactMap { $0.trimmingCharacters(in: .whitespaces).firstMatch(of: logPattern) }
            .first
        guard let text = lastLog.map({ String($0.1) }) else { return nil }
        let parts = text.components(separatedBy: ", ")
            .map { $0 == skippedAnswer ? "" : $0 }
        if parts.count == count { return parts }
        return count == 1 ? [text] : nil
    }

    /// Tidies typed text into something `questionPattern` reads back whole: one
    /// line, no `#q` of its own, and a single `?` at the end — an inner `?`
    /// would cut the question short. Nil when nothing is left.
    static func normalizedQuestion(_ text: String) -> String? {
        let words = text
            .replacing(/(?i)#q(?=\s|$)/, with: " ")
            .replacing("?", with: " ")
            .split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        return words.joined(separator: " ") + "?"
    }

    /// Editor text with no questions in it, plus the questions to put back —
    /// the inverse of `strippingTagsAndQuestions` and `questions(in:)`. Each
    /// question gets its own line at the end, which is where `appendingLog`
    /// expects to find them.
    ///
    /// `rotation` goes back the same way, as one `#rot` line after them. A
    /// single turn isn't a rotation, so it's dropped.
    static func combining(notes: String?, questions: [String], rotation: [String]) -> String? {
        var lines: [String] = []
        if let body = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty {
            lines.append(body)
        }
        lines += questions.compactMap(normalizedQuestion).map { "#q \($0)" }
        if rotation.count > 1 { lines.append(rotationLine(rotation)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func isQuestionOnly(_ line: String) -> Bool {
        if line.firstMatch(of: rotationPattern) != nil { return true }
        return line.firstMatch(of: questionPattern) != nil
            && line.replacing(questionPattern, with: "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Rebuilds a notes string from user-authored text plus the current tags,
    /// gathering them onto a single trailing line.
    static func encode(
        notes: String?, points: StoryPoints?, inProgress: Bool, isFun: Bool, timing: Timing?, isOutdoor: Bool, weekday: Int?
    ) -> String? {
        var tags: [String] = []
        if inProgress { tags.append("#wip") }
        if isFun { tags.append("#fun") }
        if let timing { tags.append(timing.tag) }
        if isOutdoor { tags.append("#outdoor") }
        if let weekday, weekdayCodes.indices.contains(weekday - 1) { tags.append("#on" + weekdayCodes[weekday - 1]) }
        if let points { tags.append("#sp\(points.label)") }

        let body = strippingTags(from: notes)
        guard !tags.isEmpty else { return body }
        let tagLine = tags.joined(separator: " ")
        guard let body else { return tagLine }
        return "\(body)\n\(tagLine)"
    }
}
