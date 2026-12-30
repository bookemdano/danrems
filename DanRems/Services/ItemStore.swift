import Foundation
import Observation
import UserNotifications

/// DanRems' own store: every item and completion, kept in a file on the
/// device and synced with the home server (schema `danrems` in Postgres).
///
/// The server is reachable only at home or over Tailscale, so the app never
/// waits on it: every change is made locally, marked dirty, and sent when a
/// sync gets through. The server replaces whole rows and the last write wins,
/// so a sync pulls first and lays this device's unsent changes over what it
/// pulled, field by field, before pushing.
@MainActor
@Observable
final class ItemStore {
    static let server = "https://home.webuyhairandteeth.com/danrems"

    private(set) var items: [Item] = []
    private(set) var completions: [Completion] = []
    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    /// Why the last sync failed, or nil when it worked.
    private(set) var syncError: String?
    /// Rows in the last pull this build couldn't read (a kind or value newer than it knows).
    private(set) var unreadRows = 0
    /// The last completion, kept so it can be undone.
    private(set) var undo: Undo?

    /// Points of chores offered each day.
    var budget: Double {
        didSet { UserDefaults.standard.set(budget, forKey: "budget") }
    }

    struct Undo {
        let before: Item
        let completionID: String
    }

    private struct Saved: Codable {
        var items: [Item] = []
        var completions: [Completion] = []
        var since: String?
        var dirtyItems: Set<String> = []
        var dirtyCompletions: Set<String> = []
        var swapped: Set<String> = []
        var swappedDay: String = ""
        /// Optional: a file from an older build has no such key, and a missing key that isn't optional
        /// fails the whole decode, which would empty the store.
        var bases: [String: Item]?
        var extras: [String: String]?
    }

    private struct Push: Encodable {
        let items: [Item]
        let completions: [Completion]
    }

    private enum SyncFailure: LocalizedError {
        /// The server answered, but not with 200.
        case status(Int)
        case refused(Int, of: Int)

        var errorDescription: String? {
            switch self {
            case .status(let code): "the server answered \(code)"
            case .refused(let count, let total): "the server refused \(count) of \(total) changes"
            }
        }
    }

    /// The server's clock at the last pull; sent back as-is to ask for what changed since.
    private var since: String?
    private var dirtyItems: Set<String> = []
    private var dirtyCompletions: Set<String> = []
    /// Each unsent item as the server last had it, so a pull can tell which fields were changed here.
    private var bases: [String: Item] = [:]
    /// By row id: the columns the server sent that this build doesn't know, as JSON text. They go back
    /// with the row, because the server replaces whole rows and a column left out is set to nothing.
    private var extras: [String: String] = [:]

    /// The column names this build reads, taken from the structs so a new property can't be forgotten.
    private static let itemColumns = columns(of: Item())
    private static let completionColumns = columns(of: Completion(itemId: "", doneAt: ""))

    private static func columns(of row: Any) -> Set<String> {
        let names = Mirror(reflecting: row).children.compactMap(\.label)
            .map { $0.replacing(/[A-Z]/) { "_" + $0.output.lowercased() } }
        // The server keeps these two itself; devices neither read nor send them.
        return Set(names).union(["created_at", "updated_at"])
    }
    /// Chores swapped out of today's list, and the day that was.
    private var swapped: Set<String> = []
    private var swappedDay = ""
    /// A sync was asked for while one was running, so what changed since it began still has to go.
    private var syncAgain = false

    private let file: URL = {
        let dir = URL.applicationSupportDirectory.appending(path: "DanRems", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "store.json")
    }()

    init() {
        let stored = UserDefaults.standard.double(forKey: "budget")
        budget = stored > 0 ? stored : 5
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            items = saved.items
            completions = saved.completions
            since = saved.since
            dirtyItems = saved.dirtyItems
            dirtyCompletions = saved.dirtyCompletions
            bases = saved.bases ?? [:]
            extras = saved.extras ?? [:]
            swapped = saved.swapped
            swappedDay = saved.swappedDay
        }
    }

    // MARK: - Reading

    var live: [Item] { items.filter(\.isLive) }

    func item(_ id: String) -> Item? { items.first { $0.id == id } }

    /// Newest first.
    func history(of id: String) -> [Completion] {
        completions.filter { $0.itemId == id && $0.deletedAt == nil }.sorted { $0.doneAt > $1.doneAt }
    }

    var unsentCount: Int { dirtyItems.count + dirtyCompletions.count }

    /// Points of cleaning done today, which come out of the day's budget.
    var chorePointsDoneToday: Double {
        let today = Stamp.today
        return completions.reduce(0) { sum, done in
            guard done.deletedAt == nil, let at = Stamp.time(done.doneAt), at >= today,
                  let item = item(done.itemId), item.kind == .cleaning else { return sum }
            return sum + item.cost
        }
    }

    /// Today's chores: the stalest cleaning, up to what is left of the budget.
    /// A chore swapped out stays out for the day and the next stalest takes its place.
    func todaysChores(from chores: [Item]) -> [Item] {
        var left = budget - chorePointsDoneToday
        var picked: [Item] = []
        let out = swappedDay == Stamp.day(.now) ? swapped : []
        for chore in chores where !out.contains(chore.id) {
            guard left > 0 else { break }
            // A big chore that doesn't fit is passed over, unless nothing else has been picked.
            if chore.cost <= left || picked.isEmpty {
                picked.append(chore)
                left -= chore.cost
            }
        }
        return picked
    }

    // MARK: - Changing

    func save(_ item: Item) {
        var item = item
        item.points = Item.cleanPoints(item.points)
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            guard items[index] != item else { return }
            keepBase(items[index])
            items[index] = item
        } else {
            items.append(item)
        }
        dirtyItems.insert(item.id)
        changed()
    }

    func complete(_ id: String, answers: String? = nil) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let before = items[index]
        keepBase(before)
        var done = items[index].complete()
        done.answers = answers
        completions.append(done)
        dirtyItems.insert(id)
        dirtyCompletions.insert(done.id)
        undo = Undo(before: before, completionID: done.id)
        changed()
    }

    /// Takes back the last completion: the item returns as it was and the completion is tombstoned.
    func undoLast() {
        guard let undo else { return }
        self.undo = nil
        if let index = completions.firstIndex(where: { $0.id == undo.completionID }) {
            completions[index].deletedAt = Stamp.time(.now)
            dirtyCompletions.insert(undo.completionID)
        }
        save(undo.before)
        changed()
    }

    func clearUndo() { undo = nil }

    func moveDue(_ id: String, to day: Date) {
        guard var item = item(id) else { return }
        item.due = Stamp.day(day)
        save(item)
    }

    /// A repeating item that won't come round again.
    func stop(_ id: String) {
        guard var item = item(id) else { return }
        item.stoppedAt = Stamp.time(.now)
        save(item)
    }

    /// Deletes are tombstones, so the other devices hear of them.
    func delete(_ id: String) {
        guard var item = item(id) else { return }
        item.deletedAt = Stamp.time(.now)
        save(item)
    }

    func swapOut(_ id: String) {
        let today = Stamp.day(.now)
        if swappedDay != today {
            swapped = []
            swappedDay = today
        }
        swapped.insert(id)
        persist()
    }

    /// Call before changing a row: remembers it as the server has it, unless it already has unsent changes.
    private func keepBase(_ item: Item) {
        if !dirtyItems.contains(item.id) { bases[item.id] = item }
    }

    private func changed() {
        persist()
        ItemNotifications.reschedule(for: items)
        Task { await sync() }
    }

    private func persist() {
        let saved = Saved(items: items, completions: completions, since: since, dirtyItems: dirtyItems,
                          dirtyCompletions: dirtyCompletions, swapped: swapped, swappedDay: swappedDay, bases: bases, extras: extras)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: file, options: .atomic)
        }
    }

    // MARK: - Sync

    /// Pulls what changed there, then sends what changed here.
    func sync() async {
        // A change made mid-sync used to wait for the next change or app open: it is picked up by
        // another pass instead.
        guard !isSyncing else {
            syncAgain = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        // Capped, and stopped by a failure, so a server that is down or a row that never goes clean
        // can't keep it spinning.
        for _ in 0..<5 {
            syncAgain = false
            guard await syncOnce(), syncAgain else { break }
        }
        syncAgain = false
    }

    /// One pull and push. False when it failed.
    ///
    /// The pull comes first. The server replaces a row with whatever is pushed, so pushing a row that
    /// was changed here on an old copy undid what another device had done to it since (an item done on
    /// the phone came back as due). Pulling first lets `mergeItems` put this device's changes on top of
    /// the newer row. It also means a push the server refuses no longer stops this device receiving.
    /// What is left: another device pushing between this pull and this push, which only a check on
    /// the server can close.
    private func syncOnce() async -> Bool {
        do {
            try await pull()
            try await push()
            lastSync = .now
            syncError = nil
            persist()
            ItemNotifications.reschedule(for: items)
            return true
        } catch {
            syncError = error.localizedDescription
            persist()
            // The pull may have landed before the push failed.
            ItemNotifications.reschedule(for: items)
            return false
        }
    }

    private func pull() async throws {
        // "+" in a time zone offset would arrive as a space unless everything is escaped.
        let query = since?.addingPercentEncoding(withAllowedCharacters: .alphanumerics).map { "?since=\($0)" } ?? ""
        let data = try await Self.fetch(URLRequest(url: URL(string: Self.server + "/api/sync" + query)!))
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let now = reply["now"] as? String,
              let itemRows = reply["items"] as? [[String: Any]],
              let completionRows = reply["completions"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        let (pulledItems, unreadItems): ([Item], Int) = read(itemRows, known: Self.itemColumns)
        let (pulledCompletions, unreadCompletions): ([Completion], Int) = read(completionRows, known: Self.completionColumns)
        mergeItems(pulledItems)
        merge(pulledCompletions, into: &completions, skipping: dirtyCompletions)
        unreadRows = unreadItems + unreadCompletions
        // With a row left unread the cursor stays put, so the row is asked for again and arrives once
        // a build that can read it is installed.
        if unreadRows == 0 { since = Self.cursor(from: now) }
    }

    /// Decodes the rows one by one. The reply used to be decoded in one piece, so a single row with a
    /// kind this build doesn't know (as `body` once was) failed every pull, and the device stopped
    /// syncing until it was updated. Such a row is now skipped and counted.
    private func read<Row: Decodable & Identifiable>(_ objects: [[String: Any]], known: Set<String>) -> ([Row], Int)
    where Row.ID == String {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var rows: [Row] = []
        var unread = 0
        for object in objects {
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  let row = try? decoder.decode(Row.self, from: data) else {
                unread += 1
                continue
            }
            rows.append(row)
            let unknown = object.filter { !known.contains($0.key) }
            extras[row.id] = unknown.isEmpty ? nil
                : (try? JSONSerialization.data(withJSONObject: unknown)).flatMap { String(data: $0, encoding: .utf8) }
        }
        return (rows, unread)
    }

    /// Sends every unsent row in one request. The server saves a push all or nothing, so one row it
    /// refuses (a value Postgres won't take) used to hold back every other change for good: when the
    /// whole push is refused, the rows go one at a time and only the refused ones stay unsent.
    private func push() async throws {
        let sendItems = items.filter { dirtyItems.contains($0.id) }
        let sendCompletions = completions.filter { dirtyCompletions.contains($0.id) }
        let total = sendItems.count + sendCompletions.count
        guard total > 0 else { return }
        do {
            try await send(sendItems, sendCompletions)
        } catch SyncFailure.status(let code) where (code == 400 || code == 500) && total > 1 {
            var refused = 0
            // Items first: a completion points at its item.
            for item in sendItems {
                do { try await send([item], []) } catch SyncFailure.status { refused += 1 }
            }
            for completion in sendCompletions {
                do { try await send([], [completion]) } catch SyncFailure.status { refused += 1 }
            }
            if refused > 0 { throw SyncFailure.refused(refused, of: total) }
        }
    }

    private func send(_ sendItems: [Item], _ sendCompletions: [Completion]) async throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var request = URLRequest(url: URL(string: Self.server + "/api/push")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = withExtras(try encoder.encode(Push(items: sendItems, completions: sendCompletions)))
        _ = try await Self.fetch(request)
        // Only what went as sent is clean: a row changed again while this was in flight stays dirty,
        // and what was sent is now what the server has.
        for sent in sendItems {
            if item(sent.id) == sent {
                dirtyItems.remove(sent.id)
                bases[sent.id] = nil
            } else {
                bases[sent.id] = sent
            }
        }
        for sent in sendCompletions where completions.first(where: { $0.id == sent.id }) == sent {
            dirtyCompletions.remove(sent.id)
        }
    }

    /// Adds back the columns this build doesn't know (`extras`) to the rows of a push.
    private func withExtras(_ body: Data) -> Data {
        guard !extras.isEmpty, var root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return body }
        var added = false
        for part in ["items", "completions"] {
            guard var rows = root[part] as? [[String: Any]] else { continue }
            for at in rows.indices {
                guard let id = rows[at]["id"] as? String, let text = extras[id],
                      let extra = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { continue }
                rows[at].merge(extra) { mine, _ in mine }
                added = true
            }
            root[part] = rows
        }
        guard added, let data = try? JSONSerialization.data(withJSONObject: root) else { return body }
        return data
    }

    /// Pulled items replace the local copies, except one with unsent changes: its changed fields are
    /// kept on top of the pulled row. Completions don't need this: they are only added or tombstoned.
    private func mergeItems(_ rows: [Item]) {
        guard !rows.isEmpty else { return }
        var index = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for row in rows {
            guard let at = index[row.id] else {
                index[row.id] = items.count
                items.append(row)
                continue
            }
            guard dirtyItems.contains(row.id) else {
                items[at] = row
                continue
            }
            // Unsent, with no record of what it started from (made dirty by an older build): the local
            // copy is kept whole, as it always was.
            guard let base = bases[row.id] else { continue }
            items[at] = Item.merging(items[at], base: base, onto: row)
            if items[at] == row {
                dirtyItems.remove(row.id)
                bases[row.id] = nil
            } else {
                bases[row.id] = row
            }
        }
    }

    /// Where the next pull starts: a little before the server's clock at this one. The server stamps a
    /// row with the time its save began, so a save still in flight during this pull would be stamped
    /// earlier than `now`, be missed here, and never be asked for again. Getting a row twice is harmless.
    private static func cursor(from now: String) -> String {
        guard let at = Stamp.time(now) else { return now }
        return Stamp.time(at.addingTimeInterval(-10))
    }

    private func merge<Row: Identifiable>(_ rows: [Row], into list: inout [Row], skipping dirty: Set<String>) where Row.ID == String {
        guard !rows.isEmpty else { return }
        var index = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, $0) })
        for row in rows where !dirty.contains(row.id) {
            if let at = index[row.id] {
                list[at] = row
            } else {
                index[row.id] = list.count
                list.append(row)
            }
        }
    }

    private nonisolated static func fetch(_ request: URLRequest) async throws -> Data {
        var request = request
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw (response as? HTTPURLResponse).map { SyncFailure.status($0.statusCode) } ?? URLError(.badServerResponse)
        }
        return data
    }
}

/// Nudges for what can't slide: each morning and evening for a week ahead,
/// naming the must-dos that will be due by then, plus an alert at the time of
/// any item that has one. Booked ahead because the app
/// isn't running when they fire, and rebuilt on every change.
enum ItemNotifications {
    private static let prefix = "danrems.must."
    static let hours = [9, 19]
    /// The reschedule in progress. Each one clears what is booked and books its own plan; two running
    /// at once could leave a nag from the older plan for something since done, so they run in turn.
    @MainActor private static var running: Task<Void, Never>?

    @MainActor
    static func reschedule(for items: [Item]) {
        let cal = Calendar.current
        // Plain values, built into requests inside the task: a request can't cross into it.
        var plans: [(id: String, title: String, body: String, when: DateComponents)] = []
        for offset in 0..<7 {
            guard let day = cal.date(byAdding: .day, value: offset, to: Stamp.today) else { continue }
            let titles = items.filter { $0.standing(on: day) == .mustDo }.map(\.title).sorted()
            guard !titles.isEmpty else { continue }
            for hour in hours {
                guard let at = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day), at > .now else { continue }
                plans.append((
                    id: "\(prefix)\(Stamp.day(day)).\(hour)",
                    title: titles.count == 1 ? "Must do" : "\(titles.count) must-dos",
                    body: titles.prefix(6).joined(separator: ", ") + (titles.count > 6 ? ", and more" : ""),
                    when: cal.dateComponents([.year, .month, .day, .hour, .minute], from: at)))
            }
        }
        // An item with a time of day also alerts at that time, not only in the 9:00 and 19:00 round-ups.
        // The soonest 40: iOS keeps at most 64 booked notifications per app.
        let timed = items.compactMap { item -> (item: Item, at: Date)? in
            guard item.isLive, let day = item.dueDay, let time = item.dueTime, !item.isAsleep(on: day) else { return nil }
            let parts = time.split(separator: ":").compactMap { Int($0) }
            guard parts.count >= 2, let at = cal.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: day),
                  at > .now else { return nil }
            return (item, at)
        }
        for (item, at) in timed.sorted(by: { $0.at < $1.at }).prefix(40) {
            plans.append((
                id: "\(prefix)at.\(item.id)",
                title: item.title,
                body: "Due now",
                when: cal.dateComponents([.year, .month, .day, .hour, .minute], from: at)))
        }
        // Everything above is booked only while the app runs and reaches a week ahead. If the app
        // isn't opened for a week this one fires, instead of the reminders going quiet. Opening the
        // app books it afresh, so it never fires on a device in use.
        if let day = cal.date(byAdding: .day, value: 7, to: Stamp.today),
           let at = cal.date(bySettingHour: hours[0], minute: 0, second: 0, of: day) {
            plans.append((
                id: "\(prefix)stale",
                title: "DanRems",
                body: "Reminders on this device are a week old. Open DanRems to bring them up to date.",
                when: cal.dateComponents([.year, .month, .day, .hour, .minute], from: at)))
        }
        let booked = plans
        let previous = running
        running = Task {
            // The older plan is out of date: stop it, and wait until it has, before clearing.
            previous?.cancel()
            await previous?.value
            let center = UNUserNotificationCenter.current()
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            let old = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
            center.removePendingNotificationRequests(withIdentifiers: old)
            for plan in booked {
                if Task.isCancelled { return }
                let content = UNMutableNotificationContent()
                content.title = plan.title
                content.body = plan.body
                content.sound = .default
                try? await center.add(UNNotificationRequest(
                    identifier: plan.id, content: content,
                    trigger: UNCalendarNotificationTrigger(dateMatching: plan.when, repeats: false)))
            }
        }
    }
}
