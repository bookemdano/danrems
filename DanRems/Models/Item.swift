import Foundation

/// What sort of thing an item is. The kind, not a shared due date, decides
/// what being late means: one overdue pile of 150 chores hid the dryer check.
enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
    /// `body` is care of Dano himself (haircut, nails, beard): he dislikes "hygiene" and "grooming" as names.
    case safety, maintenance, cleaning, body, personal, money, other

    var id: String { rawValue }

    var label: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .safety: "exclamationmark.shield"
        case .maintenance: "wrench.and.screwdriver"
        case .cleaning: "sparkles"
        case .body: "figure.stand"
        case .personal: "person"
        case .money: "dollarsign.circle"
        case .other: "circle.dashed"
        }
    }

    /// Days after the due day before a maintenance item escalates to must-do,
    /// when the item doesn't set its own.
    static let maintenanceGrace = 7
}

enum RepeatUnit: String, Codable, CaseIterable, Identifiable, Sendable {
    case day, week, month, year

    var id: String { rawValue }

    var component: Calendar.Component {
        switch self {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
    }

    var days: Double {
        switch self {
        case .day: 1
        case .week: 7
        case .month: 30.44
        case .year: 365.25
        }
    }

    var short: String {
        switch self {
        case .day: "d"
        case .week: "wk"
        case .month: "mo"
        case .year: "yr"
        }
    }
}

/// Where the next one is counted from.
enum RepeatFrom: String, Codable, Sendable {
    /// From when it was last done, so a late chore doesn't pile up behind itself.
    case done
    /// From the calendar: trash day stays on trash day.
    case date
}

/// One row of `danrems.items` on the home server. Property names are the
/// column names in camel case; dates stay as the text the server sends, so a
/// row goes back exactly as it came (the server replaces whole rows).
struct Item: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString.lowercased()
    var title: String = ""
    var kind: Kind = .other
    var place: String?
    var notes: String?
    var points: Double?
    var priority: String?
    var fun = false
    var wip = false
    var outdoor = false
    var repeatEvery: Int?
    var repeatUnit: RepeatUnit?
    var repeatFrom: RepeatFrom = .done
    var graceDays: Int?
    /// 1 = Sunday.
    var landsOn: Int?
    var seasonFrom: Int?
    var seasonTo: Int?
    var rotation: [String] = []
    var questions: [String] = []
    /// `yyyy-MM-dd`.
    var due: String?
    /// `HH:mm:ss`.
    var dueTime: String?
    var lastDone: String?
    var doneAt: String?
    var stoppedAt: String?
    var deletedAt: String?
    var appleId: String?
    var appleList: String?
}

/// One row of `danrems.completions`.
struct Completion: Codable, Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString.lowercased()
    var itemId: String
    var doneAt: String
    var turn: String?
    var answers: String?
    var appleId: String?
    var deletedAt: String?
}

/// Days and timestamps as the server writes them.
enum Stamp {
    // ISO8601DateFormatter is documented as thread-safe; it just isn't marked Sendable.
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static var today: Date { Calendar.current.startOfDay(for: .now) }

    static func day(_ text: String?) -> Date? {
        guard let text else { return nil }
        let parts = text.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    static func day(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Postgres sends microseconds, which the formatter won't read, so they are cut off first.
    static func time(_ text: String?) -> Date? {
        guard let text else { return nil }
        return iso.date(from: text.replacing(/\.\d+/, with: ""))
    }

    static func time(_ date: Date) -> String { iso.string(from: date) }

    static func days(from: Date, to: Date) -> Int {
        Calendar.current.dateComponents([.day], from: from, to: to).day ?? 0
    }

    /// "5 d", "3 wk", "4 mo", "2 yr": a span of days in as few characters as read well.
    static func span(days: Double) -> String {
        let d = abs(days)
        if d < 14 { return "\(Int(d.rounded())) d" }
        if d < 60 { return "\(Int((d / 7).rounded())) wk" }
        if d < 700 { return "\(Int((d / 30.44).rounded())) mo" }
        return String(format: "%.1f yr", d / 365.25)
    }
}

/// Where an item stands today.
enum Standing: Equatable {
    /// Not due yet, has no date, or is finished.
    case notYet
    /// Outdoor or seasonal, and out of season.
    case asleep
    /// Can't slide: safety, anything tied to its day, maintenance past its grace days.
    case mustDo
    /// Due, and worth doing soon, but not escalated.
    case due
    /// Cleaning: never overdue, ranked by how far past its target it is (1 = just reached it).
    case chore(staleness: Double)
}

extension Item {
    var isLive: Bool { doneAt == nil && stoppedAt == nil && deletedAt == nil }

    var repeats: Bool { repeatEvery != nil && repeatUnit != nil }

    var dueDay: Date? { Stamp.day(due) }

    /// The repeat as a number of days, for comparing how stale things are.
    var targetDays: Double? {
        guard let repeatEvery, let repeatUnit else { return nil }
        return Double(repeatEvery) * repeatUnit.days
    }

    /// "every 3 mo", or nil for a one-time item.
    var repeatSummary: String? {
        guard let repeatEvery, let repeatUnit else { return nil }
        return repeatEvery == 1 ? "every \(repeatUnit.rawValue)" : "every \(repeatEvery) \(repeatUnit.short)"
    }

    /// Tied to its day rather than to when it was last done.
    var isCalendarBound: Bool { repeatFrom == .date && repeats || dueTime != nil }

    var grace: Int { graceDays ?? (kind == .maintenance ? Kind.maintenanceGrace : 0) }

    /// Out of season. An outdoor item with no months of its own sleeps December
    /// to February, so mowing isn't "late" all winter; safety never sleeps.
    func isAsleep(on day: Date) -> Bool {
        guard kind != .safety else { return false }
        let month = Calendar.current.component(.month, from: day)
        if let from = seasonFrom, let to = seasonTo {
            return from <= to ? !(from...to).contains(month) : !(month >= from || month <= to)
        }
        return outdoor && [12, 1, 2].contains(month)
    }

    func standing(on today: Date = Stamp.today) -> Standing {
        guard isLive, let dueDay else { return .notYet }
        let past = Stamp.days(from: dueDay, to: today)
        guard past >= 0 else { return .notYet }
        if isAsleep(on: today) { return .asleep }
        // Body care is never a must-do, even on a weekday repeat: late fingernails aren't an emergency.
        if kind == .body { return .due }
        if kind == .safety || isCalendarBound { return .mustDo }
        switch kind {
        case .cleaning:
            return .chore(staleness: 1 + Double(past) / (targetDays ?? 30))
        case .maintenance:
            return past > grace ? .mustDo : .due
        default:
            return .due
        }
    }

    /// Points the server can store: its column is numeric(4,1), and one row it refuses fails the whole
    /// push. "nan" and "inf" parse as numbers but can't be written as JSON at all, which would stop the
    /// local file from saving.
    static func cleanPoints(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return (min(max(value, 0), 999.9) * 10).rounded() / 10
    }

    /// What a budget counts an item as when it has no size.
    var cost: Double { points ?? 1 }

    /// Marks it done now: a repeating item moves to its next date, a one-time item is finished.
    mutating func complete(at now: Date = .now) -> Completion {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let done = Completion(itemId: id, doneAt: Stamp.time(now), turn: rotation.count > 1 ? rotation.first : nil)
        if let repeatEvery, let repeatUnit {
            var next = today
            if repeatFrom == .date, let dueDay {
                // Keep to the calendar: step from the old date, past today (done early skips to the one after).
                next = dueDay
                repeat {
                    next = cal.date(byAdding: repeatUnit.component, value: repeatEvery, to: next) ?? today.addingTimeInterval(86400)
                } while next <= today
            } else {
                next = cal.date(byAdding: repeatUnit.component, value: repeatEvery, to: today) ?? today
            }
            due = Stamp.day(Item.snapping(next, toWeekday: landsOn, after: today))
            if rotation.count > 1 { rotation.append(rotation.removeFirst()) }
        } else {
            doneAt = done.doneAt
        }
        lastDone = done.doneAt
        wip = false
        return done
    }

    /// `mine` laid over `theirs`, field by field: only the fields that differ between `base` (the row
    /// `mine` started from) and `mine` are taken from `mine`; the rest stay as `theirs` has them. This is
    /// how an edit made on an old copy is kept without undoing what another device did to the same row
    /// in the meantime (writing the whole old copy back put a finished item back to due).
    static func merging(_ mine: Item, base: Item, onto theirs: Item) -> Item {
        guard let m = fields(of: mine), let b = fields(of: base), var out = fields(of: theirs) else { return mine }
        for key in Set(m.keys).union(b.keys) where m[key] != b[key] {
            out[key] = m[key]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: out),
              var merged = try? JSONDecoder().decode(Item.self, from: data) else { return mine }
        // Done (or un-done) elsewhere since `base`, and not here: that decides the next date, so a
        // date picked here against the old schedule doesn't put it back.
        if mine.lastDone == base.lastDone, Stamp.time(theirs.lastDone) != Stamp.time(base.lastDone) {
            merged.due = theirs.due
            merged.doneAt = theirs.doneAt
        }
        return merged
    }

    /// The row as JSON values, so fields can be compared and copied without naming each one.
    private static func fields(of item: Item) -> [String: NSObject]? {
        guard let data = try? JSONEncoder().encode(item) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: NSObject]
    }

    /// `date` moved to the nearest `weekday`, at most three days either way, and never on or before `earliest`.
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
}
