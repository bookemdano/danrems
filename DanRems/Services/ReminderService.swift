import EventKit
import Foundation
import UserNotifications

@MainActor
@Observable
final class ReminderService {
    private let eventStore = EKEventStore()

    var reminders: [ReminderItem] = []
    var calendars: [EKCalendar] = []
    /// Most recent completion of each repeating reminder in `reminders`,
    /// keyed by `lastCompletionKey`. EventKit advances a recurring reminder
    /// in place and leaves a completed copy behind, so the copies are what
    /// say when it was last done. Refreshed after every `fetchReminders`.
    private(set) var lastCompletions: [String: Date] = [:]
    var authorizationStatus: EKAuthorizationStatus = .notDetermined
    var errorMessage: String?
    /// Called after every reload of the main list — which every edit made
    /// here, and every return to the foreground, ends in. `SheetSync` hangs
    /// off this so the spreadsheet follows along without each mutation having
    /// to remember to ask.
    @ObservationIgnored var onRemindersFetched: (() -> Void)?
    /// Flips the `#wip` tag on the reminder itself, so the flag syncs across
    /// devices and can be cleared as part of completing the item.
    func toggleInProgress(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        setInProgress(!ReminderNotes.isInProgress(reminder.notes), on: reminder)
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    private func setInProgress(_ inProgress: Bool, on reminder: EKReminder) {
        reminder.notes = ReminderNotes.encode(
            notes: reminder.notes,
            points: StoryPoints.parse(from: reminder.notes),
            inProgress: inProgress,
            isFun: ReminderNotes.isFun(reminder.notes),
            timing: ReminderNotes.timing(in: reminder.notes),
            isOutdoor: ReminderNotes.isOutdoor(reminder.notes),
            weekday: ReminderNotes.weekday(in: reminder.notes)
        )
    }

    /// Flips the `#fun` tag on the reminder itself. Unlike `#wip` this one
    /// describes the task rather than its state, so completing leaves it be and
    /// the next occurrence of a recurring reminder still shows up as fun.
    func toggleFun(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        reminder.notes = ReminderNotes.encode(
            notes: reminder.notes,
            points: StoryPoints.parse(from: reminder.notes),
            inProgress: ReminderNotes.isInProgress(reminder.notes),
            isFun: !ReminderNotes.isFun(reminder.notes),
            timing: ReminderNotes.timing(in: reminder.notes),
            isOutdoor: ReminderNotes.isOutdoor(reminder.notes),
            weekday: ReminderNotes.weekday(in: reminder.notes)
        )
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    /// Sets or clears the weekday a repeat should land on (1 = Sunday). The
    /// current date is left alone: it takes effect the next time the reminder
    /// is completed or marked not done.
    func setWeekday(_ weekday: Int?, identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        reminder.notes = ReminderNotes.encode(
            notes: reminder.notes,
            points: StoryPoints.parse(from: reminder.notes),
            inProgress: ReminderNotes.isInProgress(reminder.notes),
            isFun: ReminderNotes.isFun(reminder.notes),
            timing: ReminderNotes.timing(in: reminder.notes),
            isOutdoor: ReminderNotes.isOutdoor(reminder.notes),
            weekday: weekday
        )
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    /// Flips the `#outdoor` tag, which moves the reminder into or out of the
    /// Outdoor section.
    func toggleOutdoor(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        reminder.notes = ReminderNotes.encode(
            notes: reminder.notes,
            points: StoryPoints.parse(from: reminder.notes),
            inProgress: ReminderNotes.isInProgress(reminder.notes),
            isFun: ReminderNotes.isFun(reminder.notes),
            timing: ReminderNotes.timing(in: reminder.notes),
            isOutdoor: !ReminderNotes.isOutdoor(reminder.notes),
            weekday: ReminderNotes.weekday(in: reminder.notes)
        )
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    /// Switches a reminder between "can be done any time" and "belongs to its
    /// day". The tag is only written when the choice differs from the guess,
    /// so notes stay clean and the guess can still change with the schedule.
    func toggleFlexible(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        let item = ReminderItem.from(reminder)
        let wanted = !item.isFlexible
        let timing: ReminderNotes.Timing? = wanted == item.isFlexibleByDefault
            ? nil : (wanted ? .flexible : .dated)
        reminder.notes = ReminderNotes.encode(
            notes: reminder.notes,
            points: StoryPoints.parse(from: reminder.notes),
            inProgress: ReminderNotes.isInProgress(reminder.notes),
            isFun: ReminderNotes.isFun(reminder.notes),
            timing: timing,
            isOutdoor: ReminderNotes.isOutdoor(reminder.notes),
            weekday: ReminderNotes.weekday(in: reminder.notes)
        )
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    func reschedule(identifiers: [String], to date: Date) throws {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        for id in identifiers {
            guard let reminder = eventStore.calendarItem(withIdentifier: id) as? EKReminder else { continue }
            var existing = reminder.dueDateComponents ?? DateComponents()
            existing.year = components.year
            existing.month = components.month
            existing.day = components.day
            reminder.dueDateComponents = existing
            try eventStore.save(reminder, commit: false)
        }
        try eventStore.commit()
        Task { await fetchReminders() }
    }

    /// Writes a plan's edits in a single commit.
    ///
    /// A nil field on an `Edit` means the plan didn't mention it, so the value
    /// is carried across from the reminder as it stands rather than reset to a
    /// default — that's what lets a plan change only a size without clearing
    /// the `#wip` flag sitting next to it in the notes.
    ///
    /// Reminders that have since vanished are skipped rather than thrown on:
    /// a plan can sit on the clipboard for a while, and one deleted item
    /// shouldn't cost the user the rest of the plan. The returned count is what
    /// actually landed, so the toast can't overstate it.
    @discardableResult
    func apply(_ plan: ResolvedPlan) throws -> Int {
        var applied = 0
        for edit in plan.edits {
            guard let reminder = eventStore.calendarItem(withIdentifier: edit.item.id) as? EKReminder else { continue }

            if let due = edit.due {
                // Day only, same as `reschedule` — a plan never sets a time.
                let components = Calendar.current.dateComponents([.year, .month, .day], from: due)
                var existing = reminder.dueDateComponents ?? DateComponents()
                existing.year = components.year
                existing.month = components.month
                existing.day = components.day
                reminder.dueDateComponents = existing
            }

            if edit.points != nil || edit.wip != nil || edit.fun != nil || edit.outdoor != nil {
                reminder.notes = ReminderNotes.encode(
                    notes: reminder.notes,
                    points: edit.points ?? StoryPoints.parse(from: reminder.notes),
                    inProgress: edit.wip ?? ReminderNotes.isInProgress(reminder.notes),
                    isFun: edit.fun ?? ReminderNotes.isFun(reminder.notes),
                    timing: ReminderNotes.timing(in: reminder.notes),
                    isOutdoor: edit.outdoor ?? ReminderNotes.isOutdoor(reminder.notes),
                    weekday: ReminderNotes.weekday(in: reminder.notes)
                )
            }

            if let list = edit.list {
                reminder.calendar = list
            }

            try eventStore.save(reminder, commit: false)
            applied += 1
        }

        guard applied > 0 else { return 0 }
        try eventStore.commit()
        Task { await fetchReminders() }
        return applied
    }

    /// The pool a pasted plan is resolved against: everything still open
    /// regardless of due date, plus what was finished today. Wider than what's
    /// on screen on purpose — the user may have scrolled a section away, or
    /// completed an item, between copying the export and pasting the plan.
    func fetchPlanCandidates() async -> [ReminderItem] {
        let openPredicate = eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: nil, calendars: nil
        )
        let open = await fetchReminderItems(matching: openPredicate)
        let completed = await fetchCompletedToday()
        return open + completed
    }

    func requestAccess() async {
        do {
            let granted = try await eventStore.requestFullAccessToReminders()
            authorizationStatus = EKEventStore.authorizationStatus(for: .reminder)
            if granted {
                loadCalendars()
                await fetchReminders()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        // Request notification permission for delete alerts and the
        // High-priority alerts in `ReminderNotifications`
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func loadCalendars() {
        calendars = eventStore.calendars(for: .reminder)
    }

    /// Reloads everything after time has passed outside the app — coming back
    /// from the background, or from being tombstoned outright.
    ///
    /// `reset()` matters: a suspended store keeps handing back the objects it
    /// had when we went away, so edits made in Apple Reminders meanwhile would
    /// stay invisible until the process restarted. Calendars are reloaded too,
    /// since a list can be added or deleted while we're gone.
    func refresh() async {
        authorizationStatus = EKEventStore.authorizationStatus(for: .reminder)
        guard authorizationStatus == .fullAccess else { return }
        eventStore.reset()
        loadCalendars()
        await fetchReminders()
    }

    private struct UncheckedSendableReminders: @unchecked Sendable {
        let reminders: [EKReminder]
    }

    private func fetchReminderItems(matching predicate: NSPredicate) async -> [ReminderItem] {
        let store = eventStore
        let wrapped = await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendableReminders, Never>) in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: UncheckedSendableReminders(reminders: reminders ?? []))
            }
        }
        // Map on main actor where EKReminder access is safe
        return wrapped.reminders.compactMap { ReminderItem.safeFrom($0) }
    }

    func fetchReminders() async {
        let endOfToday = Date().endOfDay
        let predicate = eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil,
            ending: endOfToday,
            calendars: nil
        )
        reminders = await fetchReminderItems(matching: predicate)
        onRemindersFetched?()
        await refreshLastCompletions()
        await refreshNotifications()
    }

    /// Rebuilds the High-priority alerts and nudges. Needs its own fetch: the
    /// main list stops at today, while nudges and alerts are booked a week out.
    private func refreshNotifications() async {
        let end = Calendar.current.date(
            byAdding: .day, value: ReminderNotifications.lookaheadDays, to: Date().endOfDay
        )
        let open = await fetchReminderItems(matching: eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: end, calendars: nil
        ))
        await ReminderNotifications.reschedule(open: open)
    }

    private func lastCompletionKey(listIdentifier: String, title: String) -> String {
        "\(listIdentifier)|\(title)"
    }

    /// When `item` was last completed, for repeating reminders only.
    func lastCompletion(of item: ReminderItem) -> Date? {
        guard item.recurrenceFrequency != nil else { return nil }
        return lastCompletions[lastCompletionKey(listIdentifier: item.listIdentifier, title: item.title)]
    }

    /// One fetch of the past year's completions covers every repeating
    /// reminder on screen; anything older than that isn't worth a caption.
    private func refreshLastCompletions() async {
        let repeating = reminders.filter { $0.recurrenceFrequency != nil }
        guard !repeating.isEmpty else {
            lastCompletions = [:]
            return
        }
        let wanted = Set(repeating.map { lastCompletionKey(listIdentifier: $0.listIdentifier, title: $0.title) })
        let yearAgo = Calendar.current.date(byAdding: .year, value: -1, to: Date())
        let completed = await fetchReminderItems(matching: eventStore.predicateForCompletedReminders(
            withCompletionDateStarting: yearAgo, ending: nil, calendars: nil
        ))
        var latest: [String: Date] = [:]
        for item in completed {
            guard let done = item.completionDate else { continue }
            let key = lastCompletionKey(listIdentifier: item.listIdentifier, title: item.title)
            guard wanted.contains(key) else { continue }
            if let have = latest[key], have >= done { continue }
            latest[key] = done
        }
        lastCompletions = latest
    }

    /// Every reminder with a due date, open or completed, across all lists —
    /// what the synced spreadsheet holds.
    func fetchDatedReminders() async -> [ReminderItem] {
        let open = await fetchReminderItems(matching: eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: nil, calendars: nil
        ))
        let completed = await fetchReminderItems(matching: eventStore.predicateForCompletedReminders(
            withCompletionDateStarting: nil, ending: nil, calendars: nil
        ))
        return (open + completed).filter { $0.dueDate != nil }
    }

    func fetchCompletedToday() async -> [ReminderItem] {
        let startOfToday = Date().startOfDay
        let endOfToday = Date().endOfDay
        let predicate = eventStore.predicateForCompletedReminders(
            withCompletionDateStarting: startOfToday,
            ending: endOfToday,
            calendars: nil
        )
        return await fetchReminderItems(matching: predicate)
    }

    func fetchUpcoming(days: Int) async -> [ReminderItem] {
        let startOfTomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date().startOfDay)!
        let endDate = Calendar.current.date(byAdding: .day, value: days, to: Date().endOfDay)!
        let predicate = eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil,
            ending: endDate,
            calendars: nil
        )
        let all = await fetchReminderItems(matching: predicate)
        return all.filter { item in
            guard let due = item.dueDate else { return false }
            return due >= startOfTomorrow && due <= endDate
        }
    }

    func searchReminders(query: String) async -> [ReminderItem] {
        guard !query.isEmpty else { return [] }
        let lowered = query.lowercased()

        let incompletePredicate = eventStore.predicateForIncompleteReminders(
            withDueDateStarting: nil, ending: nil, calendars: nil
        )
        let completedPredicate = eventStore.predicateForCompletedReminders(
            withCompletionDateStarting: nil, ending: nil, calendars: nil
        )

        let incomplete = await fetchReminderItems(matching: incompletePredicate)
        let completed = await fetchReminderItems(matching: completedPredicate)

        let matches = (incomplete + completed)
            .filter { $0.title.lowercased().contains(lowered) }

        let incompleteNoDueDate = matches.filter { $0.dueDate == nil && !$0.isCompleted }
        let completedNoDueDate = matches.filter { $0.dueDate == nil && $0.isCompleted }
        let dated = matches
            .filter { $0.dueDate != nil }
            .sorted { $0.dueDate! > $1.dueDate! }

        return incompleteNoDueDate + dated + completedNoDueDate
    }

    func createReminder(
        title: String,
        calendar: EKCalendar,
        dueDate: Date?,
        includeTime: Bool,
        notes: String?,
        priority: Int,
        storyPoints: StoryPoints?,
        recurrenceRule: EKRecurrenceRule?
    ) throws {
        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = title
        reminder.calendar = calendar
        if let dueDate {
            var components: Set<Calendar.Component> = [.year, .month, .day]
            if includeTime {
                components.insert(.hour)
                components.insert(.minute)
            }
            reminder.dueDateComponents = Calendar.current.dateComponents(components, from: dueDate)
        }
        reminder.notes = ReminderNotes.encode(
            notes: notes, points: storyPoints, inProgress: false, isFun: false, timing: nil, isOutdoor: false, weekday: nil
        )
        reminder.priority = priority
        if let recurrenceRule {
            reminder.addRecurrenceRule(recurrenceRule)
        }
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    func updateReminder(
        identifier: String,
        title: String,
        calendar: EKCalendar,
        dueDate: Date?,
        includeTime: Bool,
        notes: String?,
        priority: Int,
        storyPoints: StoryPoints?,
        recurrenceRule: EKRecurrenceRule?
    ) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        reminder.title = title
        reminder.calendar = calendar
        if let dueDate {
            var components: Set<Calendar.Component> = [.year, .month, .day]
            if includeTime {
                components.insert(.hour)
                components.insert(.minute)
            }
            reminder.dueDateComponents = Calendar.current.dateComponents(components, from: dueDate)
        } else {
            reminder.dueDateComponents = nil
        }
        // The edit form has no "in progress" or "fun" control, so carry the
        // existing flags across rather than dropping them on every save.
        reminder.notes = ReminderNotes.encode(
            notes: notes,
            points: storyPoints,
            inProgress: ReminderNotes.isInProgress(reminder.notes),
            isFun: ReminderNotes.isFun(reminder.notes),
            timing: ReminderNotes.timing(in: reminder.notes),
            isOutdoor: ReminderNotes.isOutdoor(reminder.notes),
            weekday: ReminderNotes.weekday(in: reminder.notes)
        )
        reminder.priority = priority
        if let existing = reminder.recurrenceRules {
            for rule in existing { reminder.removeRecurrenceRule(rule) }
        }
        if let recurrenceRule {
            reminder.addRecurrenceRule(recurrenceRule)
        }
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    func toggleComplete(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        reminder.isCompleted.toggle()
        // Reopening a miss gives it its plain title back.
        if !reminder.isCompleted, let title = reminder.title, title.hasPrefix(ReminderItem.notDonePrefix) {
            reminder.title = String(title.dropFirst(ReminderItem.notDonePrefix.count))
        }
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    /// Closes a reminder as not done: it leaves the lists like a completed one
    /// but is titled `NOT DONE: …`, so the miss is on record. Returns the next
    /// date when it repeats.
    ///
    /// A repeating reminder isn't completed at all. EventKit advances one in
    /// place and keeps its own copy of the finished occurrence, and what that
    /// copy is titled isn't ours to set. So the miss is filed as a separate,
    /// already-completed reminder and the real one is just moved to its next
    /// date, with its rotation left on the same turn since that turn wasn't done.
    func markNotDone(identifier: String) throws -> Date? {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        let title = reminder.title ?? ""
        let missTitle = title.hasPrefix(ReminderItem.notDonePrefix) ? title : ReminderItem.notDonePrefix + title
        setInProgress(false, on: reminder)

        var nextDue: Date?
        if let rule = reminder.recurrenceRules?.first, var comps = reminder.dueDateComponents {
            if comps.calendar == nil { comps.calendar = Calendar.current }
            if let currentDue = comps.date {
                let cal = Calendar.current
                // Anything that can be done any time skips a full interval from
                // today; a dated one keeps its rhythm and lands on its next
                // date still ahead.
                var next = ReminderItem.from(reminder).isFlexible
                    ? cal.date(bySettingHour: cal.component(.hour, from: currentDue),
                               minute: cal.component(.minute, from: currentDue),
                               second: 0, of: Date()) ?? Date()
                    : currentDue
                let endOfToday = Date().endOfDay
                for _ in 0..<1000 {
                    guard let later = Self.date(after: next, by: rule) else { break }
                    next = later
                    if next > endOfToday { break }
                }
                if next > endOfToday {
                    nextDue = ReminderNotes.snapping(
                        next, toWeekday: ReminderNotes.weekday(in: reminder.notes), after: endOfToday
                    )
                }
            }
        }

        guard let nextDue else {
            reminder.title = missTitle
            reminder.isCompleted = true
            try eventStore.save(reminder, commit: true)
            reminders.removeAll { $0.id == identifier }
            Task { await fetchReminders() }
            return nil
        }

        let miss = EKReminder(eventStore: eventStore)
        miss.title = missTitle
        miss.calendar = reminder.calendar
        miss.priority = reminder.priority
        miss.dueDateComponents = reminder.dueDateComponents
        miss.notes = reminder.notes
        miss.isCompleted = true
        try eventStore.save(miss, commit: false)

        let cal = Calendar.current
        var newComps = cal.dateComponents([.year, .month, .day], from: nextDue)
        if reminder.dueDateComponents?.hour != nil { newComps.hour = cal.component(.hour, from: nextDue) }
        if reminder.dueDateComponents?.minute != nil { newComps.minute = cal.component(.minute, from: nextDue) }
        reminder.dueDateComponents = newComps
        try eventStore.save(reminder, commit: false)
        try eventStore.commit()

        reminders.removeAll { $0.id == identifier }
        Task { await fetchReminders() }
        return nextDue
    }

    private static func date(after date: Date, by rule: EKRecurrenceRule) -> Date? {
        let cal = Calendar.current
        return switch rule.frequency {
        case .daily: cal.date(byAdding: .day, value: rule.interval, to: date)
        case .weekly: cal.date(byAdding: .weekOfYear, value: rule.interval, to: date)
        case .monthly: cal.date(byAdding: .month, value: rule.interval, to: date)
        case .yearly: cal.date(byAdding: .year, value: rule.interval, to: date)
        @unknown default: nil
        }
    }

    /// Completes a reminder and returns the next due date if it's recurring.
    /// `answers` are the replies to its `#q` questions, logged into the notes.
    ///
    /// `lastTime` is for a repeating reminder that's finished for good: the
    /// repeat is taken off first, so completing it leaves nothing behind to
    /// come round again. Past completions stay in its history.
    func completeReminder(identifier: String, answers: [String] = [], lastTime: Bool = false) throws -> Date? {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        if lastTime, let rules = reminder.recurrenceRules {
            for rule in rules { reminder.removeRecurrenceRule(rule) }
        }

        var nextDueDate: Date?
        var nextDueComponents: DateComponents?
        if let rule = reminder.recurrenceRules?.first,
           let comps = reminder.dueDateComponents {
            var dueDateComps = comps
            if dueDateComps.calendar == nil { dueDateComps.calendar = Calendar.current }
            if let currentDue = dueDateComps.date {
                let cal = Calendar.current
                nextDueDate = Self.date(after: currentDue, by: rule).map {
                    ReminderNotes.snapping(
                        $0, toWeekday: ReminderNotes.weekday(in: reminder.notes), after: Date().endOfDay
                    )
                }
                if let nextDueDate {
                    var newComps = cal.dateComponents([.year, .month, .day], from: nextDueDate)
                    if comps.hour != nil { newComps.hour = cal.component(.hour, from: nextDueDate) }
                    if comps.minute != nil { newComps.minute = cal.component(.minute, from: nextDueDate) }
                    nextDueComponents = newComps
                }
            }
        }

        // Clear "in progress" before the save that completes it: EventKit
        // advances a recurring reminder in place, so anything left in the notes
        // here would show up on the next occurrence as already started.
        setInProgress(false, on: reminder)
        // Logged on this same save for the same reason, which is also what
        // makes it useful: the log rides along to every later occurrence.
        if let entry = ReminderNotes.logEntry(answers: answers, on: Date()) {
            reminder.notes = ReminderNotes.appendingLog(entry, to: reminder.notes)
        }
        // Same save again: the next occurrence should open on the next turn.
        reminder.notes = ReminderNotes.advancingRotation(in: reminder.notes)
        let carriedNotes = reminder.notes
        let isRecurring = reminder.hasRecurrenceRules
        reminder.isCompleted = true
        try eventStore.save(reminder, commit: true)

        if isRecurring,
           let advanced = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder,
           !advanced.isCompleted {
            var changed = false
            // EventKit advances a completed recurring reminder using its original schedule
            // anchor, not whatever due date it had when completed — force-correct it so
            // late completions (e.g. after "Move to Today") recur from the edited date.
            if let nextDueComponents {
                advanced.dueDateComponents = nextDueComponents
                changed = true
            }
            // Make sure the next occurrence carries the answers just logged
            // (and the cleared `#wip`) rather than trusting the advance to
            // copy them — the log is what the next prompt's hints come from.
            if advanced.notes != carriedNotes {
                advanced.notes = carriedNotes
                changed = true
            }
            if changed {
                try eventStore.save(advanced, commit: true)
            }
        }

        reminders.removeAll { $0.id == identifier }
        Task { await fetchReminders() }
        return nextDueDate
    }

    /// The tag that marks a reminder as a check-back on something already done.
    static let followUpPrefix = "F/U "

    /// Completes a reminder and files a copy of it for a later date — the
    /// "I fixed the gurgling pipe, now check next month that it stayed fixed"
    /// pattern.
    ///
    /// The copy never inherits recurrence even when the original repeats: a
    /// follow-up is a one-off check, not a new schedule. It's created before
    /// the original is completed so a failure can't lose the work.
    func createFollowUp(identifier: String, dueDate: Date, answers: [String] = []) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }

        let title = reminder.title ?? ""
        let followUp = EKReminder(eventStore: eventStore)
        followUp.title = title.hasPrefix(Self.followUpPrefix) ? title : Self.followUpPrefix + title
        followUp.calendar = reminder.calendar
        followUp.priority = reminder.priority
        followUp.dueDateComponents = Calendar.current.dateComponents(
            [.year, .month, .day], from: dueDate
        )
        // Carries the details and the tags across, minus `#wip`: a follow-up
        // starts fresh no matter how the original was left.
        followUp.notes = ReminderNotes.encode(
            notes: reminder.notes,
            points: StoryPoints.parse(from: reminder.notes),
            inProgress: false,
            isFun: ReminderNotes.isFun(reminder.notes),
            timing: ReminderNotes.timing(in: reminder.notes),
            isOutdoor: ReminderNotes.isOutdoor(reminder.notes),
            weekday: ReminderNotes.weekday(in: reminder.notes)
        )
        try eventStore.save(followUp, commit: true)

        _ = try completeReminder(identifier: identifier, answers: answers)
    }

    func deleteReminder(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        let title = reminder.title ?? "Reminder"
        try eventStore.remove(reminder, commit: true)
        sendDeleteNotification(title: title)
        Task { await fetchReminders() }
    }

    private func sendDeleteNotification(title: String) {
        let content = UNMutableNotificationContent()
        content.title = "Reminder Deleted"
        content.body = "Deleted \"\(title)\""
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil // deliver immediately
        )
        UNUserNotificationCenter.current().add(request)
    }

    func moveToToday(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        let todayComponents = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        var components = reminder.dueDateComponents ?? DateComponents()
        components.year = todayComponents.year
        components.month = todayComponents.month
        components.day = todayComponents.day
        reminder.dueDateComponents = components
        try eventStore.save(reminder, commit: true)
        Task { await fetchReminders() }
    }

    /// `only` limits the move to those reminders. Flexible ones are never
    /// overdue, so they keep their dates either way.
    func moveOverdueToToday(only ids: Set<String>? = nil) throws {
        let endOfYesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date().startOfDay)!.endOfDay
        let todayComponents = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        for item in reminders where item.isOverdue && (ids?.contains(item.id) ?? true) {
            guard let reminder = eventStore.calendarItem(withIdentifier: item.id) as? EKReminder else { continue }
            var components = reminder.dueDateComponents ?? DateComponents()
            components.year = todayComponents.year
            components.month = todayComponents.month
            components.day = todayComponents.day
            reminder.dueDateComponents = components
            try eventStore.save(reminder, commit: false)
        }
        try eventStore.commit()
        Task { await fetchReminders() }
    }

    /// Every time a reminder was closed, newest first, misses included.
    /// `title` is the plain title, without the not-done marker.
    func fetchCompletionHistory(title: String, calendarIdentifier: String) async -> [CompletionRecord] {
        let calendar = calendars.first { $0.calendarIdentifier == calendarIdentifier }
        let cals = calendar.map { [$0] }
        let predicate = eventStore.predicateForCompletedReminders(
            withCompletionDateStarting: nil, ending: nil, calendars: cals
        )
        let items = await fetchReminderItems(matching: predicate)
        return items
            .filter { $0.baseTitle == title }
            .compactMap { item in
                item.completionDate.map { CompletionRecord(date: $0, notDone: item.isNotDone) }
            }
            .sorted { $0.date > $1.date }
    }

    func getReminder(identifier: String) -> ReminderItem? {
        // Access reminders so @Observable tracks this call and re-renders callers on list changes.
        if let cached = reminders.first(where: { $0.id == identifier }) {
            return cached
        }
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            return nil
        }
        return ReminderItem.from(reminder)
    }
}

enum ReminderError: LocalizedError {
    case notFound

    var errorDescription: String? {
        switch self {
        case .notFound: "Reminder not found. It may have been deleted."
        }
    }
}

// MARK: - Leaving Apple Reminders

/// First step of moving DanRems off Apple Reminders and onto its own store.
/// A reminder is "archived" by writing its schedule into its notes, stripping
/// the date, repeat and alarms so Apple stops counting it, and moving it to
/// the `archiveListName` list. Nothing is deleted, and `backupAll` saves every
/// field first so a script can put things back or load them into the new store.
extension ReminderService {
    nonisolated static let archiveListName = "Archive Reminders"
    /// Starts the line `archive` adds to the notes:
    /// `#was due 2026-12-20 09:00; every 3 months; list Reminders`.
    nonisolated static let archiveTag = "#was"

    /// Writes every reminder, open and completed, to a JSON file in the app's
    /// Documents folder with its raw notes (tags included) and full repeat
    /// rules — more than the synced CSV keeps.
    func backupAll() async throws -> (url: URL, count: Int) {
        let store = eventStore
        let predicate = store.predicateForReminders(in: nil)
        let wrapped = await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendableReminders, Never>) in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: UncheckedSendableReminders(reminders: reminders ?? []))
            }
        }
        let iso = ISO8601DateFormatter()
        let rows: [[String: Any]] = wrapped.reminders.map { r in
            var row: [String: Any] = [
                "id": r.calendarItemIdentifier,
                "externalId": r.calendarItemExternalIdentifier ?? "",
                "list": r.calendar?.title ?? "",
                "title": r.title ?? "",
                "notes": r.notes ?? "",
                "priority": r.priority,
                "completed": r.isCompleted,
            ]
            if let d = r.completionDate { row["completionDate"] = iso.string(from: d) }
            if let d = r.creationDate { row["creationDate"] = iso.string(from: d) }
            if let d = r.lastModifiedDate { row["lastModifiedDate"] = iso.string(from: d) }
            if let c = r.dueDateComponents { row["due"] = Self.text(for: c) }
            if let c = r.startDateComponents { row["start"] = Self.text(for: c) }
            if let u = r.url { row["url"] = u.absoluteString }
            row["recurrence"] = (r.recurrenceRules ?? []).map { rule -> [String: Any] in
                var out: [String: Any] = [
                    "frequency": Self.unit(for: rule.frequency),
                    "interval": rule.interval,
                    "text": Self.text(for: rule),
                ]
                if let days = rule.daysOfTheWeek { out["daysOfTheWeek"] = days.map { ["weekday": $0.dayOfTheWeek.rawValue, "week": $0.weekNumber] } }
                if let days = rule.daysOfTheMonth { out["daysOfTheMonth"] = days }
                if let months = rule.monthsOfTheYear { out["monthsOfTheYear"] = months }
                if let end = rule.recurrenceEnd {
                    if let d = end.endDate { out["endDate"] = iso.string(from: d) }
                    if end.occurrenceCount > 0 { out["occurrenceCount"] = end.occurrenceCount }
                }
                return out
            }
            row["alarms"] = (r.alarms ?? []).map { alarm -> [String: Any] in
                var out: [String: Any] = ["relativeOffset": alarm.relativeOffset]
                if let d = alarm.absoluteDate { out["absoluteDate"] = iso.string(from: d) }
                return out
            }
            return row
        }
        let data = try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let url = folder.appendingPathComponent("DanRems backup \(stamp.string(from: Date())).json")
        try data.write(to: url, options: .atomic)
        return (url, rows.count)
    }

    /// Archives one open reminder. Throws rather than skipping, so a test on a
    /// single reminder says why nothing happened.
    func archive(identifier: String) throws {
        guard let reminder = eventStore.calendarItem(withIdentifier: identifier) as? EKReminder else {
            throw ReminderError.notFound
        }
        try strip(reminder, into: try archiveCalendar())
        try eventStore.commit()
        Task { await fetchReminders() }
    }

    /// Archives every open reminder that has a due date. Returns how many it
    /// archived and the ones it couldn't.
    ///
    /// Each reminder is saved on its own. Doing them all in one commit was
    /// tried first and failed whole (2026-12-23), with no way to tell which
    /// reminder was at fault. One that can't be moved to the archive list — a
    /// list in another account can refuse — is stripped where it is instead.
    /// Failures are also written to "DanRems archive log.txt" in Documents.
    func archiveAllOpen() async throws -> (archived: Int, failures: [String]) {
        let store = eventStore
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let wrapped = await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendableReminders, Never>) in
            store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: UncheckedSendableReminders(reminders: reminders ?? []))
            }
        }
        var archive = try archiveCalendar()
        var archived = 0
        var failures: [String] = []
        // Only dated ones: undated reminders are shopping lists and the
        // like (Walmart, Hardware Store, Dad's List), which stay in Apple
        // Reminders and have nothing to strip.
        // Chosen and named up front: after a `reset()` the objects fetched
        // above can't be trusted, so nothing below reads them again.
        let archiveID = archive.calendarIdentifier
        let chosen = wrapped.reminders
            .filter { $0.dueDateComponents != nil && $0.calendar?.calendarIdentifier != archiveID }
            .map { (reminder: $0, id: $0.calendarItemIdentifier, name: "\($0.calendar?.title ?? "?") / \($0.title ?? "?")") }
        // Set by the first failure. From then on each reminder and the
        // archive list are looked up afresh: carrying on with the objects
        // from before the reset could send every later one down the
        // "stripped but left in its list" path.
        var wasReset = false
        for (fetched, id, name) in chosen {
            var reminder = fetched
            if wasReset {
                guard let fresh = eventStore.calendarItem(withIdentifier: id) as? EKReminder else {
                    failures.append("\(name): not found after an earlier failure")
                    continue
                }
                reminder = fresh
                archive = eventStore.calendar(withIdentifier: archiveID) ?? archive
            }
            do {
                try strip(reminder, into: archive)
                try eventStore.commit()
                archived += 1
            } catch let moveError {
                eventStore.reset()
                wasReset = true
                guard let again = eventStore.calendarItem(withIdentifier: reminder.calendarItemIdentifier) as? EKReminder else {
                    failures.append("\(name): \(moveError.localizedDescription)")
                    continue
                }
                do {
                    try strip(again, into: nil)
                    try eventStore.commit()
                    archived += 1
                    failures.append("\(name): stripped but left in its list (\(moveError.localizedDescription))")
                } catch {
                    eventStore.reset()
                    failures.append("\(name): \(moveError.localizedDescription) / in place: \(error.localizedDescription)")
                }
            }
        }
        if !failures.isEmpty, let folder = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
            try? failures.joined(separator: "\n").write(to: folder.appendingPathComponent("DanRems archive log.txt"), atomically: true, encoding: .utf8)
        }
        await fetchReminders()
        return (archived, failures)
    }

    private func archiveCalendar() throws -> EKCalendar {
        if let existing = eventStore.calendars(for: .reminder).first(where: { $0.title == Self.archiveListName }) {
            return existing
        }
        let calendar = EKCalendar(for: .reminder, eventStore: eventStore)
        calendar.title = Self.archiveListName
        // Same account as the everyday list, so it syncs to the other devices.
        calendar.source = eventStore.defaultCalendarForNewReminders()?.source
        try eventStore.saveCalendar(calendar, commit: true)
        loadCalendars()
        return calendar
    }

    /// Saves without committing; the caller commits.
    private func strip(_ reminder: EKReminder, into archive: EKCalendar?) throws {
        var parts: [String] = []
        if let due = reminder.dueDateComponents { parts.append("due \(Self.text(for: due))") }
        for rule in reminder.recurrenceRules ?? [] { parts.append(Self.text(for: rule)) }
        parts.append("list \(reminder.calendar?.title ?? "")")
        if reminder.priority != 0 { parts.append("priority \(reminder.priority)") }
        let line = "\(Self.archiveTag) " + parts.joined(separator: "; ")
        let notes = reminder.notes ?? ""
        reminder.notes = notes.isEmpty ? line : notes + "\n" + line

        // Rules first: a repeat can't exist without a due date.
        for rule in reminder.recurrenceRules ?? [] { reminder.removeRecurrenceRule(rule) }
        for alarm in reminder.alarms ?? [] { reminder.removeAlarm(alarm) }
        reminder.dueDateComponents = nil
        reminder.startDateComponents = nil
        if let archive { reminder.calendar = archive }
        try eventStore.save(reminder, commit: false)
    }

    /// "2026-12-20", or "2026-12-20 09:00" when a time was set.
    nonisolated private static func text(for c: DateComponents) -> String {
        let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        guard let hour = c.hour else { return day }
        return day + String(format: " %02d:%02d", hour, c.minute ?? 0)
    }

    nonisolated private static func unit(for frequency: EKRecurrenceFrequency) -> String {
        switch frequency {
        case .daily: "day"
        case .weekly: "week"
        case .monthly: "month"
        case .yearly: "year"
        @unknown default: "unknown"
        }
    }

    /// "every 3 months" — always with the number, so a script can read it back.
    nonisolated private static func text(for rule: EKRecurrenceRule) -> String {
        let n = max(rule.interval, 1)
        return "every \(n) \(unit(for: rule.frequency))\(n == 1 ? "" : "s")"
    }
}
