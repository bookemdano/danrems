import EventKit
import SwiftUI
import UIKit

/// One past closing of a reminder, for its history list.
struct CompletionRecord: Hashable, Sendable {
    let date: Date
    /// Closed as not done rather than completed.
    let notDone: Bool
}

struct ReminderItem: Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var notes: String?
    var dueDate: Date?
    var isCompleted: Bool
    var priority: Int
    var listName: String
    var listIdentifier: String
    var listColorRed: CGFloat
    var listColorGreen: CGFloat
    var listColorBlue: CGFloat
    var completionDate: Date?
    var recurrenceFrequency: EKRecurrenceFrequency?
    var recurrenceInterval: Int?
    var storyPoints: StoryPoints?
    var isInProgress: Bool
    var isFun: Bool
    /// Whether the due date carries a time of day, rather than just a day.
    var hasDueTime: Bool
    /// Whether the reminder has its own alert set in Apple Reminders.
    var hasAlarms: Bool

    /// Notes with every tag and `#q` question removed — what every editor and
    /// label shows, since the tags are storage rather than something Dan
    /// typed, and questions are edited in their own section.
    var displayNotes: String? {
        ReminderNotes.strippingTagsAndQuestions(from: notes)
    }

    /// The `#q` questions asked when this reminder is completed.
    var questions: [String] {
        ReminderNotes.questions(in: notes)
    }

    /// The answer each question got last time, keyed by question, for showing
    /// next to it. Empty when nothing has been logged yet.
    var lastAnswers: [String: String] {
        let questions = questions
        guard let answers = ReminderNotes.lastAnswers(in: notes, count: questions.count) else { return [:] }
        return Dictionary(
            zip(questions, answers).filter { !$0.1.isEmpty },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// "weekly", "every 3d" — the recurrence in as few characters as read
    /// well in a row caption. Nil when the reminder doesn't repeat.
    var repeatSummary: String? {
        guard let recurrenceFrequency else { return nil }
        let interval = recurrenceInterval ?? 1
        let (every, unit): (String, String) = switch recurrenceFrequency {
        case .daily: ("daily", "d")
        case .weekly: ("weekly", "w")
        case .monthly: ("monthly", "mo")
        case .yearly: ("yearly", "y")
        @unknown default: ("repeats", "")
        }
        let rate = interval == 1 || unit.isEmpty ? every : "every \(interval)\(unit)"
        guard let repeatWeekday, Calendar.current.shortWeekdaySymbols.indices.contains(repeatWeekday - 1) else {
            return rate
        }
        return "\(rate) on \(Calendar.current.shortWeekdaySymbols[repeatWeekday - 1])"
    }

    /// The weekday (1 = Sunday) this reminder's repeats are nudged onto, if set.
    var repeatWeekday: Int? {
        ReminderNotes.weekday(in: notes)
    }

    /// Outside or garage work, tagged `#outdoor`. Shown in its own section so
    /// it can be picked up when the weather suits, whatever its date.
    var isOutdoor: Bool {
        ReminderNotes.isOutdoor(notes)
    }

    /// Tagged `#safety`: nagged until done, see `ReminderNotifications`.
    var isSafety: Bool {
        ReminderNotes.isSafety(notes)
    }

    /// The turns this reminder cycles through, next one first. Empty for
    /// most reminders.
    var rotation: [String] {
        ReminderNotes.rotation(in: notes)
    }

    /// What this time round includes, or nil when there's no rotation or it's
    /// a turn with nothing extra.
    var currentTurn: String? {
        guard let turn = rotation.first, turn != ReminderNotes.emptyTurn else { return nil }
        return turn
    }

    /// The title plus whose turn it is: "Vacuum basement: stairs and theater
    /// room". The stored title stays plain, because completion history is
    /// matched by title and would split in two if the turn were written into it.
    var displayTitle: String {
        currentTurn.map { "\(title): \($0)" } ?? title
    }

    /// What `isFlexible` falls back to when the notes don't say: anything in
    /// the "Long Term House" list, plus anything that repeats every 3 months
    /// or less often (garage shelves, dryer vent, tub edge). Most of those live
    /// in the default Reminders list, so the list alone caught almost nothing.
    var isFlexibleByDefault: Bool {
        if listName == "Long Term House" { return true }
        guard let recurrenceFrequency else { return false }
        let interval = recurrenceInterval ?? 1
        return switch recurrenceFrequency {
        case .daily: interval >= 90
        case .weekly: interval >= 13
        case .monthly: interval >= 3
        case .yearly: true
        @unknown default: false
        }
    }

    /// Upkeep that can be done any time from its date on, as opposed to
    /// something that belongs to its day. Its date means "available from", so
    /// it is never overdue: Dan wants these offered, not held against him.
    /// A `#flex` or `#dated` tag overrides the guess. High priority is always
    /// dated, since that flag means "deal with this now".
    var isFlexible: Bool {
        if isHighPriority { return false }
        return switch ReminderNotes.timing(in: notes) {
        case .flexible: true
        case .dated: false
        case nil: isFlexibleByDefault
        }
    }

    /// Flexible and its date has arrived: ready to be picked up.
    var isAvailable: Bool {
        guard !isCompleted, isFlexible, let dueDate else { return false }
        return dueDate <= Date().endOfDay
    }

    /// Put in front of the title of a reminder that was closed without being
    /// done. The title carries it, rather than a notes tag, so Apple Reminders
    /// shows it too, and so a miss doesn't match the plain title that "last
    /// done" and the completion count look for.
    static let notDonePrefix = "NOT DONE: "

    /// Closed as not done, rather than completed.
    var isNotDone: Bool {
        isCompleted && title.hasPrefix(Self.notDonePrefix)
    }

    /// The title without the not-done marker.
    var baseTitle: String {
        title.hasPrefix(Self.notDonePrefix) ? String(title.dropFirst(Self.notDonePrefix.count)) : title
    }

    /// EventKit's 1–4 band, which Apple Reminders shows as High (!!!).
    var isHighPriority: Bool {
        (1...4).contains(priority)
    }

    var isOverdue: Bool {
        guard !isCompleted, !isFlexible, let dueDate else { return false }
        return dueDate < Date().startOfDay
    }

    var isDueToday: Bool {
        guard let dueDate else { return false }
        return Calendar.current.isDateInToday(dueDate)
    }

    var listColor: Color {
        Color(red: listColorRed, green: listColorGreen, blue: listColorBlue)
    }

    /// EventKit doesn't expose the Reminders app's dedicated URL field, so we
    /// scan notes for links instead — see https://developer.apple.com/forums/thread/739541
    var noteURLs: [URL] {
        guard let notes, !notes.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return [] }
        let range = NSRange(notes.startIndex..., in: notes)
        return detector.matches(in: notes, range: range).compactMap(\.url)
    }

    static func safeFrom(_ reminder: EKReminder) -> ReminderItem? {
        // Guard against reminders with missing essential data
        guard !reminder.calendarItemIdentifier.isEmpty else { return nil }
        return from(reminder)
    }

    static func from(_ reminder: EKReminder) -> ReminderItem {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        let uiColor = UIColor(cgColor: reminder.calendar.cgColor)
        // Convert to sRGB to ensure getRed works regardless of source color space
        let srgbColor = uiColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        if !srgbColor.getRed(&r, green: &g, blue: &b, alpha: nil) {
            // Fallback for non-RGB color spaces (grayscale, etc.)
            var white: CGFloat = 0
            srgbColor.getWhite(&white, alpha: nil)
            r = white; g = white; b = white
        }

        var dueDate: Date?
        if let components = reminder.dueDateComponents {
            // Ensure we have a calendar for date conversion
            var comps = components
            if comps.calendar == nil {
                comps.calendar = Calendar.current
            }
            dueDate = comps.date
        }

        let rule = reminder.recurrenceRules?.first
        return ReminderItem(
            id: reminder.calendarItemIdentifier,
            title: reminder.title ?? "",
            notes: reminder.notes,
            dueDate: dueDate,
            isCompleted: reminder.isCompleted,
            priority: reminder.priority,
            listName: reminder.calendar.title,
            listIdentifier: reminder.calendar.calendarIdentifier,
            listColorRed: r,
            listColorGreen: g,
            listColorBlue: b,
            completionDate: reminder.completionDate,
            recurrenceFrequency: rule?.frequency,
            recurrenceInterval: rule?.interval,
            storyPoints: StoryPoints.parse(from: reminder.notes),
            isInProgress: ReminderNotes.isInProgress(reminder.notes),
            isFun: ReminderNotes.isFun(reminder.notes),
            hasDueTime: reminder.dueDateComponents?.hour != nil,
            hasAlarms: reminder.hasAlarms
        )
    }

    static func == (lhs: ReminderItem, rhs: ReminderItem) -> Bool {
        lhs.id == rhs.id &&
        lhs.title == rhs.title &&
        lhs.notes == rhs.notes &&
        lhs.dueDate == rhs.dueDate &&
        lhs.isCompleted == rhs.isCompleted &&
        lhs.priority == rhs.priority &&
        lhs.listIdentifier == rhs.listIdentifier &&
        lhs.storyPoints == rhs.storyPoints &&
        lhs.isInProgress == rhs.isInProgress &&
        lhs.isFun == rhs.isFun
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
