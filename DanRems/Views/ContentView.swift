import SwiftUI
import UIKit

/// Identifies which reminders a presented date picker will move.
struct PickDateTargets: Identifiable {
    let id = UUID()
    let ids: [String]
    var endsSelection = false
}

/// A transient bottom banner. When `reminderID` is set the banner is tappable
/// and opens that reminder's detail page.
struct Toast: Equatable {
    let id = UUID()
    let message: String
    var reminderID: String?
}

/// Navigation value for pushing a detail page by identifier, for reminders we
/// only know by ID (a just-completed item is no longer in the loaded list).
struct ReminderDestination: Hashable {
    let id: String
}

struct ContentView: View {
    @Environment(ReminderService.self) private var service
    @Environment(\.scenePhase) private var scenePhase
    @State private var showCompleted = false
    @State private var showUpcoming = false
    /// Remembered, so the pool of any-time upkeep can be folded away.
    @AppStorage("showAvailable") private var showAvailable = true
    @AppStorage("showOutdoor") private var showOutdoor = true
    @State private var upcomingDays = 3
    @State private var showSearch = false
    @State private var showNewReminder = false
    @State private var completedReminders: [ReminderItem] = []
    @State private var upcomingReminders: [ReminderItem] = []
    @State private var todayOrder: [String] = UserDefaults.standard.stringArray(forKey: "todayOrder") ?? []
    @State private var toast: Toast?
    @State private var navPath = NavigationPath()
    @State private var isSelecting = false
    @State private var selectedIDs: Set<String> = []
    @State private var pickDateTargets: PickDateTargets?
    /// Gates the foreground refresh: `scenePhase` reaches `.active` during
    /// launch too, and that first load is `.task`'s job.
    @State private var didInitialLoad = false
    /// A plan read off the clipboard, waiting for the user to approve it.
    @State private var pendingPlan: ResolvedPlan?
    @State private var planError: String?
    /// A "last time" completion from a row's menu, waiting on its questions.
    @State private var pendingCompletion: PendingCompletion?

    private var overdueReminders: [ReminderItem] {
        service.reminders.filter { $0.isOverdue && !$0.isOutdoor }
    }

    /// Everything tagged outdoor that's due or available, oldest first. Pulled
    /// out of the other sections because whether it gets done depends on the
    /// weather, not on which day it was put down for.
    private var outdoorReminders: [ReminderItem] {
        service.reminders.filter(\.isOutdoor)
            .sorted { ($0.dueDate ?? .distantPast, $0.title) < ($1.dueDate ?? .distantPast, $1.title) }
    }

    /// Any-time upkeep whose date has arrived, longest-waiting first. These
    /// stay out of Overdue and Today: nothing here is late, it's just ready.
    private var availableReminders: [ReminderItem] {
        service.reminders.filter { $0.isAvailable && !$0.isOutdoor }
            .sorted { ($0.dueDate ?? .distantPast, $0.title) < ($1.dueDate ?? .distantPast, $1.title) }
    }

    private var orderedTodayReminders: [ReminderItem] {
        let today = service.reminders.filter { $0.isDueToday && !$0.isOverdue && !$0.isAvailable && !$0.isOutdoor }
        let idSet = Set(today.map(\.id))
        let validOrder = todayOrder.filter { idSet.contains($0) }
        let newItems = today.filter { !validOrder.contains($0.id) }.map(\.id)
        let fullOrder = validOrder + newItems
        return fullOrder.compactMap { id in today.first { $0.id == id } }
    }

    private var groupedOverdue: [(String, [ReminderItem])] {
        Dictionary(grouping: overdueReminders, by: \.listName)
            .sorted { $0.key < $1.key }
    }

    private var groupedCompleted: [(String, [ReminderItem])] {
        Dictionary(grouping: completedReminders, by: \.listName)
            .sorted { $0.key < $1.key }
    }

    private var groupedUpcoming: [(String, [(String, [ReminderItem])])] {
        let byDay = Dictionary(grouping: upcomingReminders) { item -> String in
            guard let date = item.dueDate else { return "No Date" }
            return date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        }
        return byDay.sorted { a, b in
            let dateA = a.value.compactMap(\.dueDate).min() ?? .distantFuture
            let dateB = b.value.compactMap(\.dueDate).min() ?? .distantFuture
            return dateA < dateB
        }.map { dayLabel, items in
            let byList = Dictionary(grouping: items, by: \.listName)
                .sorted { $0.key < $1.key }
            return (dayLabel, byList)
        }
    }

    /// The on-screen sections, in display order — including Upcoming and
    /// Completed only while they're actually shown, so the export matches what
    /// the user is looking at.
    private var exportGroups: [ReminderExport.Group] {
        var groups = groupedOverdue.map {
            ReminderExport.Group(title: "Overdue — \($0.0)", items: $0.1)
        }
        groups.append(ReminderExport.Group(title: "Today", items: orderedTodayReminders))
        if showOutdoor, !outdoorReminders.isEmpty {
            groups.append(ReminderExport.Group(title: "Outdoor and garage", items: outdoorReminders))
        }
        if showAvailable, !availableReminders.isEmpty {
            groups.append(ReminderExport.Group(title: "Available any time (not overdue)", items: availableReminders))
        }
        if showUpcoming {
            for (dayLabel, listGroups) in groupedUpcoming {
                for (listName, items) in listGroups {
                    groups.append(ReminderExport.Group(title: "Upcoming — \(dayLabel) — \(listName)", items: items))
                }
            }
        }
        if showCompleted {
            groups.append(contentsOf: groupedCompleted.map {
                ReminderExport.Group(title: "Completed Today — \($0.0)", items: $0.1)
            })
        }
        return groups
    }

    /// The Markdown that Share and Copy both hand out — reminders as displayed,
    /// plus the contract telling the model what plan JSON to send back.
    private var exportText: String {
        ReminderExport.markdown(
            groups: exportGroups,
            listNames: service.calendars.map(\.title).sorted()
        )
    }

    // MARK: - Date shortcuts

    private var tomorrow: Date {
        Calendar.current.date(byAdding: .day, value: 1, to: Date().startOfDay)!
    }

    /// Saturday of the coming weekend (a week out when today is Saturday).
    private var nextSaturday: Date {
        let cal = Calendar.current
        let today = Date().startOfDay
        let weekday = cal.component(.weekday, from: today)
        let daysToSat = ((7 - weekday) % 7 == 0) ? 7 : (7 - weekday)
        return cal.date(byAdding: .day, value: daysToSat, to: today)!
    }

    private var nextSunday: Date {
        Calendar.current.date(byAdding: .day, value: 1, to: nextSaturday)!
    }

    /// Saturday or Sunday of the coming weekend, alternating each time a
    /// move menu opens (see nextWeekDayCount for why it isn't random).
    @AppStorage("weekendIsSunday") private var weekendIsSunday = false

    private var nextWeekend: Date {
        weekendIsSunday ? nextSunday : nextSaturday
    }

    /// A day of next week that walks Mon, Tue … Fri and back to Mon, one step
    /// each time a move menu opens, so deferred items spread across the week.
    /// This replaced a random pick: on iPhone the roll only happened at launch
    /// (rerolls hung off pointer hover, and SwiftUI builds a context menu when
    /// the row renders, not when it opens), so it showed the same day for days.
    /// The count lives in AppStorage so the walk carries on across launches.
    @AppStorage("nextWeekDayCount") private var nextWeekDayCount = 0
    @State private var lastNextWeekBump = Date.distantPast

    private var rotatingNextWeek: Date {
        Calendar.current.date(byAdding: .day, value: nextWeekDayCount % 5, to: nextWeek)!
    }

    /// Called from the menu's onAppear. The debounce guards against SwiftUI
    /// rebuilding the open menu after the count changes and firing onAppear
    /// again, which would skip days.
    private func advanceMenuDates() {
        guard Date().timeIntervalSince(lastNextWeekBump) > 1 else { return }
        lastNextWeekBump = Date()
        nextWeekDayCount = (nextWeekDayCount + 1) % 5
        weekendIsSunday.toggle()
    }

    
    private var nextWeek: Date {
        let cal = Calendar.current
        let today = Date().startOfDay
        let weekday = cal.component(.weekday, from: today)
        // On a Monday the modulo lands on 0, which would "move" the item to
        // today — always jump the whole week instead.
        let offset = (9 - weekday) % 7
        let daysToNextMonday = offset == 0 ? 7 : offset
        return cal.date(byAdding: .day, value: daysToNextMonday, to: today)!
    }
    
    /// The 1st of next month, or the month after when that 1st is less than
    /// a week away — late in a month "Next Month" should still be a real jump
    /// rather than landing beside "Next Week".
    private var nextMonth: Date {
        let cal = Calendar.current
        let today = Date().startOfDay
        var comps = cal.dateComponents([.year, .month], from: today)
        comps.month = (comps.month ?? 1) + 1
        comps.day = 1
        let first = cal.date(from: comps)!
        let days = cal.dateComponents([.day], from: today, to: first).day ?? 0
        return days < 7 ? cal.date(byAdding: .month, value: 1, to: first)! : first
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if service.authorizationStatus == .fullAccess {
                    remindersList
                } else if service.authorizationStatus == .notDetermined {
                    ProgressView("Requesting access...")
                } else {
                    ContentUnavailableView(
                        "No Access",
                        systemImage: "lock.shield",
                        description: Text("DanRems needs access to your reminders. Please grant access in Settings.")
                    )
                }
            }
            .navigationTitle(isSelecting && !selectedIDs.isEmpty ? "\(selectedIDs.count) Selected" : "DanRems")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if !isSelecting {
                        Button { showSearch = true } label: {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                        ShareLink(
                            item: exportText,
                            subject: Text("DanRems reminders")
                        ) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                        // The share sheet offers Copy too; this is the one-tap path.
                        .contextMenu {
                            Button { copyDisplayedReminders() } label: {
                                Label("Copy to Clipboard", systemImage: "doc.on.doc")
                            }
                        }
                    }
                }
                // Its own item rather than a third button inside the group
                // above: Mac Catalyst renders only the first two of that group,
                // so a third one silently vanishes from the Mac build while
                // looking fine on iOS.
                ToolbarItem(placement: .topBarLeading) {
                    if !isSelecting {
                        Button { pastePlan() } label: {
                            Label("Paste Plan", systemImage: "text.badge.checkmark")
                        }
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !isSelecting {
                        Button { showNewReminder = true } label: {
                            Label("New Reminder", systemImage: "plus")
                        }
                    }
                    Button(isSelecting ? "Cancel" : "Select") {
                        isSelecting.toggle()
                        if !isSelecting { selectedIDs = [] }
                    }
                }
                if isSelecting {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button("Today") { rescheduleSelected(to: Date().startOfDay) }
                            .disabled(selectedIDs.isEmpty)
                        Spacer()
                        Button("Tomorrow") { rescheduleSelected(to: tomorrow) }
                            .disabled(selectedIDs.isEmpty)
                        Spacer()
                        Button("Weekend") { rescheduleSelected(to: nextWeekend) }
                            .disabled(selectedIDs.isEmpty)
                        Spacer()
                        Button("Next Month") { rescheduleSelected(to: nextMonth) }
                            .disabled(selectedIDs.isEmpty)
                        Spacer()
                        Button {
                            pickDateTargets = PickDateTargets(ids: Array(selectedIDs), endsSelection: true)
                        } label: {
                            Label("Pick Date", systemImage: "calendar")
                        }
                        .disabled(selectedIDs.isEmpty)
                    }
                }
            }
            .sheet(isPresented: $showSearch) {
                SearchView()
            }
            .sheet(isPresented: $showNewReminder) {
                ReminderEditView(mode: .create)
            }
            .sheet(item: $pendingPlan) { plan in
                PlanPreviewView(plan: plan) { apply(plan) }
            }
            .alert("Couldn't Read That Plan", isPresented: Binding(
                get: { planError != nil },
                set: { if !$0 { planError = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(planError ?? "")
            }
            .sheet(item: $pickDateTargets) { targets in
                PickDateView(count: targets.ids.count) { date in
                    move(targets.ids, to: date)
                    if targets.endsSelection {
                        selectedIDs = []
                        isSelecting = false
                    }
                }
            }
            .task {
                // Before the first load, so that load's reload is what writes
                // the spreadsheet on launch.
                SheetSync.shared.attach(to: service)
                await service.requestAccess()
                syncTodayOrder()
                didInitialLoad = true
            }
            .refreshable { await refreshAll() }
            .onChange(of: NotificationRouter.shared.openReminderID, initial: true) { _, id in
                // A tapped notification: show that reminder on top of the list.
                guard let id else { return }
                NotificationRouter.shared.openReminderID = nil
                navPath = NavigationPath([ReminderDestination(id: id)])
            }
            .onChange(of: scenePhase) { _, phase in
                // What's on screen was fetched before we were suspended: Apple
                // Reminders may have moved on, and if the day rolled over while
                // we were away, "today" and "overdue" mean something different
                // now.
                if phase == .background {
                    flushSheetSync()
                    return
                }
                guard phase == .active, didInitialLoad else { return }
                Task { await refreshAll() }
            }
        }
    }

    // MARK: - Actions

    /// Reloads the main list plus whichever optional sections are showing.
    private func refreshAll() async {
        await service.refresh()
        syncTodayOrder()
        if showCompleted {
            completedReminders = await service.fetchCompletedToday()
        }
        if showUpcoming {
            upcomingReminders = await service.fetchUpcoming(days: upcomingDays)
        }
    }

    /// Writes any spreadsheet sync still waiting out its delay, under a
    /// background task so iOS gives it time to finish before suspending us.
    private func flushSheetSync() {
        let app = UIApplication.shared
        let taskID = app.beginBackgroundTask(withName: "SheetSync", expirationHandler: nil)
        Task {
            await SheetSync.shared.flush()
            app.endBackgroundTask(taskID)
        }
    }

    private func syncTodayOrder() {
        // The same set the Today section shows, so the offsets `onMove` hands
        // back line up with `todayOrder`.
        let today = service.reminders.filter { $0.isDueToday && !$0.isOverdue && !$0.isAvailable && !$0.isOutdoor }
        let idSet = Set(today.map(\.id))
        let validOrder = todayOrder.filter { idSet.contains($0) }
        let newItems = today.filter { !validOrder.contains($0.id) }.map(\.id)
        todayOrder = validOrder + newItems
        saveTodayOrder()
    }

    private func saveTodayOrder() {
        UserDefaults.standard.set(todayOrder, forKey: "todayOrder")
    }

    private func handleComplete(_ id: String, _ title: String, _ nextDate: Date?) {
        // completeReminder clears the #wip tag itself, so there's nothing to
        // reset here — the next occurrence comes back not-started.
        if let nextDate {
            showToast("\(title) — next due \(nextDate.formatted(.dateTime.month(.abbreviated).day().year()))",
                      reminderID: id)
        } else {
            showToast("\(title) completed", reminderID: id)
        }
    }

    /// Completes a repeating reminder and takes its repeat off, asking its
    /// `#q` questions first like any other completion.
    private func completeForLastTime(_ item: ReminderItem) {
        pendingCompletion = PendingCompletion.ask(title: item.title, notes: item.notes) { answers in
            _ = try? service.completeReminder(identifier: item.id, answers: answers, lastTime: true)
            showToast("\(item.title) completed for the last time")
            if showCompleted { Task { completedReminders = await service.fetchCompletedToday() } }
        }
    }

    private func markNotDone(_ item: ReminderItem) {
        guard let next = try? service.markNotDone(identifier: item.id) else {
            showToast("\(item.title) marked not done")
            if showCompleted { Task { completedReminders = await service.fetchCompletedToday() } }
            return
        }
        showToast("\(item.title) not done, next \(next.formatted(.dateTime.month(.abbreviated).day().year()))",
                  reminderID: item.id)
        if showCompleted { Task { completedReminders = await service.fetchCompletedToday() } }
    }

    private func showToast(_ message: String, reminderID: String? = nil) {
        let new = Toast(message: message, reminderID: reminderID)
        toast = new
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            // Leave a newer toast alone; only this one's timer may clear it.
            if toast?.id == new.id { toast = nil }
        }
    }

    @ViewBuilder
    private func toastLabel(_ message: String, tappable: Bool) -> some View {
        HStack(spacing: 6) {
            Text(message)
            if tappable {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: Capsule())
        .shadow(radius: 4)
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    private func copyDisplayedReminders() {
        let count = ReminderExport.itemCount(in: exportGroups)
        UIPasteboard.general.string = exportText
        showToast(count == 0
            ? "Nothing to copy"
            : "Copied \(count) reminder\(count == 1 ? "" : "s")")
    }

    /// Reads a plan off the clipboard and opens it for review. Resolution needs
    /// a fresh fetch — the plan may name a reminder that isn't in any section
    /// currently on screen.
    private func pastePlan() {
        let text = UIPasteboard.general.string
        Task {
            do {
                let parsed = try ReminderPlan.parse(text)
                let candidates = await service.fetchPlanCandidates()
                pendingPlan = ResolvedPlan.resolve(
                    parsed,
                    candidates: candidates,
                    calendars: service.calendars
                )
            } catch {
                planError = error.localizedDescription
            }
        }
    }

    /// Anything the plan moved to another day may have crossed into or out of
    /// the Upcoming window, which is fetched separately and won't update itself.
    private func apply(_ plan: ResolvedPlan) {
        do {
            let applied = try service.apply(plan)
            showToast(applied == 0
                ? "Nothing changed"
                : "Updated \(applied) reminder\(applied == 1 ? "" : "s")")
            if showUpcoming {
                Task { upcomingReminders = await service.fetchUpcoming(days: upcomingDays) }
            }
        } catch {
            planError = error.localizedDescription
        }
    }

    /// Moving an item can move it into or out of the Upcoming window, which is
    /// fetched separately from `service.reminders` and so won't update itself.
    private func move(_ ids: [String], to date: Date) {
        do {
            try service.reschedule(identifiers: ids, to: date)
        } catch {
            showToast("Couldn't move: \(error.localizedDescription)")
            return
        }
        showMovedToast(ids, to: date)
        guard showUpcoming else { return }
        Task { upcomingReminders = await service.fetchUpcoming(days: upcomingDays) }
    }

    /// Same shape as the completion toast: one item names the reminder and
    /// opens it on tap; several just report the count.
    private func showMovedToast(_ ids: [String], to date: Date) {
        let when = date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        if ids.count == 1, let id = ids.first {
            let title = (service.reminders + upcomingReminders + completedReminders)
                .first { $0.id == id }?.title ?? "Reminder"
            showToast("\(title) — moved to \(when)", reminderID: id)
        } else {
            showToast("\(ids.count) reminders moved to \(when)")
        }
    }

    private func rescheduleSelected(to date: Date) {
        move(Array(selectedIDs), to: date)
        selectedIDs = []
        isSelecting = false
    }

    // MARK: - Row builders

    @ViewBuilder
    private func overdueRow(for item: ReminderItem) -> some View {
        if isSelecting {
            Button { toggleSelection(item.id) } label: {
                selectableContent(for: item)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: item) {
                ReminderRow(item: item, onComplete: handleComplete)
            }
            .contextMenu { dateContextMenu(for: item) }
        }
    }

    @ViewBuilder
    private func todayRow(for item: ReminderItem) -> some View {
        if isSelecting {
            Button { toggleSelection(item.id) } label: {
                selectableContent(for: item, showExtras: true)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: item) {
                HStack {
                    ReminderRow(item: item, onComplete: handleComplete)
                    Spacer()
                    if item.isInProgress {
                        Image(systemName: "hammer.fill")
                            .foregroundStyle(.orange)
                            .imageScale(.small)
                    }
                    if item.listName != "Reminders" {
                        Text(item.listName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu { dateContextMenu(for: item) }
        }
    }

    @ViewBuilder
    private func availableRow(for item: ReminderItem) -> some View {
        if isSelecting {
            Button { toggleSelection(item.id) } label: {
                selectableContent(for: item, showExtras: true)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: item) {
                ReminderRow(item: item, showAvailableSince: true, onComplete: handleComplete)
            }
            .contextMenu { dateContextMenu(for: item) }
        }
    }

    private func checkbox(checked: Bool) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(checked ? Color.accentColor : Color.clear)
            RoundedRectangle(cornerRadius: 5)
                .stroke(checked ? Color.accentColor : Color.secondary, lineWidth: 1.5)
            if checked {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 22, height: 22)
    }

    private func selectableContent(for item: ReminderItem, showExtras: Bool = false) -> some View {
        HStack {
            checkbox(checked: selectedIDs.contains(item.id))
            ReminderRow(item: item)
            Spacer()
            if showExtras {
                if item.isInProgress {
                    Image(systemName: "hammer.fill")
                        .foregroundStyle(.orange)
                        .imageScale(.small)
                }
                if item.listName != "Reminders" {
                    Text(item.listName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The move shortcuts in the order they land on the calendar, which
    /// changes with the day of the week (on a Saturday "Monday" is two days off
    /// but "Weekend" is a week away).
    private var dateShortcuts: [(label: String, date: Date)] {
        let weekend = nextWeekend
        return [
            (moveLabel("Today", Date().startOfDay), Date().startOfDay),
            (moveLabel("Tomorrow", tomorrow), tomorrow),
            (moveLabel("Weekend", weekend), weekend),
            (moveLabel("Monday", nextWeek), nextWeek),
            (moveLabel("Week", rotatingNextWeek), rotatingNextWeek),
            (moveLabel("Next Month", nextMonth), nextMonth),
        ]
        // Swift's sort isn't stable; break date ties (Week on its Monday
        // step) by list position so Monday always comes before Week.
        .enumerated()
        .sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }
        .map(\.element)
    }

    @ViewBuilder
    private func dateContextMenu(for item: ReminderItem) -> some View {
        ForEach(dateShortcuts, id: \.label) { shortcut in
            Button(shortcut.label) { move([item.id], to: shortcut.date) }
        }
        // onAppear sits on Pick Date because it is the one item every menu
        // has exactly once, so the rotating dates step once per opening.
        Button("Pick Date...") { pickDateTargets = PickDateTargets(ids: [item.id]) }
            .onAppear { advanceMenuDates() }
        Divider()
        if item.recurrenceFrequency != nil {
            Button("Complete for the Last Time", systemImage: "checkmark.circle.badge.xmark") {
                completeForLastTime(item)
            }
        }
        Button("Mark Not Done", systemImage: "xmark.circle") { markNotDone(item) }
    }

    /// "Week (Wed 10/29)" — the shortcut plus the day it lands on.
    private func moveLabel(_ name: String, _ date: Date) -> String {
        "\(name) (\(monthDay(date)))"
    }

    private static let menuDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE M/d"
        return f
    }()

    /// "Fri 10/24"
    private func monthDay(_ date: Date) -> String {
        Self.menuDateFormatter.string(from: date)
    }

    // MARK: - List

    private var remindersList: some View {
        List {
            if !overdueReminders.isEmpty {
                if !isSelecting {
                    Section {
                        Button("Move All to Today") {
                            let count = overdueReminders.count
                            try? service.moveOverdueToToday(only: Set(overdueReminders.map(\.id)))
                            showToast(count == 1 ? "1 reminder moved to today" : "\(count) reminders moved to today")
                        }
                    }
                }
                ForEach(groupedOverdue, id: \.0) { listName, items in
                    Section {
                        ForEach(items) { item in
                            overdueRow(for: item)
                        }
                    } header: {
                        ReminderSectionHeader(title: "Overdue - \(listName)", items: items)
                    }
                }
            }

            Section {
                if isSelecting {
                    ForEach(orderedTodayReminders) { item in
                        todayRow(for: item)
                    }
                } else {
                    ForEach(orderedTodayReminders) { item in
                        todayRow(for: item)
                    }
                    .onMove { from, to in
                        todayOrder.move(fromOffsets: from, toOffset: to)
                        saveTodayOrder()
                    }
                }
            } header: {
                ReminderSectionHeader(title: "Today", items: orderedTodayReminders)
            }

            if !outdoorReminders.isEmpty {
                Section {
                    Toggle(isOn: $showOutdoor) {
                        Text("Show Outdoor")
                        Text("\(outdoorReminders.count) outside or in the garage")
                    }
                    if showOutdoor {
                        ForEach(outdoorReminders) { item in
                            availableRow(for: item)
                        }
                    }
                } header: {
                    ReminderSectionHeader(title: "Outdoor", items: showOutdoor ? outdoorReminders : [])
                }
            }

            if !availableReminders.isEmpty {
                Section {
                    Toggle(isOn: $showAvailable) {
                        Text("Show Available")
                        Text("\(availableReminders.count) you could do any time")
                    }
                    if showAvailable {
                        ForEach(availableReminders) { item in
                            availableRow(for: item)
                        }
                    }
                } header: {
                    ReminderSectionHeader(title: "Available", items: showAvailable ? availableReminders : [])
                }
            }

            Section {
                Toggle("Show Upcoming", isOn: $showUpcoming)
                    .onChange(of: showUpcoming) { _, newValue in
                        if newValue {
                            Task { upcomingReminders = await service.fetchUpcoming(days: upcomingDays) }
                        } else {
                            upcomingReminders = []
                        }
                    }
                if showUpcoming {
                    Stepper("Next \(upcomingDays) days", value: $upcomingDays, in: 1...30)
                        .onChange(of: upcomingDays) { _, _ in
                            Task { upcomingReminders = await service.fetchUpcoming(days: upcomingDays) }
                        }
                }
            }

            if showUpcoming && !upcomingReminders.isEmpty {
                ForEach(groupedUpcoming, id: \.0) { dayLabel, listGroups in
                    ForEach(listGroups, id: \.0) { listName, items in
                        Section {
                            ForEach(items) { item in
                                NavigationLink(value: item) {
                                    ReminderRow(item: item, onComplete: handleComplete)
                                }
                                .contextMenu { dateContextMenu(for: item) }
                            }
                        } header: {
                            ReminderSectionHeader(title: "\(dayLabel) - \(listName)", items: items)
                        }
                    }
                }
            }

            Section {
                Toggle("Show Completed", isOn: $showCompleted)
                    .onChange(of: showCompleted) { _, newValue in
                        if newValue {
                            Task { completedReminders = await service.fetchCompletedToday() }
                        } else {
                            completedReminders = []
                        }
                    }
            }

            if showCompleted && !completedReminders.isEmpty {
                ForEach(groupedCompleted, id: \.0) { listName, items in
                    Section {
                        ForEach(items) { item in
                            NavigationLink(value: item) {
                                ReminderRow(item: item, onComplete: handleComplete, onUncomplete: {
                                    Task { completedReminders = await service.fetchCompletedToday() }
                                })
                            }
                        }
                    } header: {
                        ReminderSectionHeader(title: "Completed - \(listName)", items: items)
                    }
                }
            }

            Section {
                NavigationLink {
                    SheetSyncView()
                } label: {
                    Label("Spreadsheet Sync", systemImage: "tablecells")
                }
            }
        }
        .sheet(item: $pendingCompletion) { pending in
            CompletionQuestionsView(pending: pending)
        }
        .navigationDestination(for: ReminderItem.self) { item in
            ReminderDetailView(reminderID: item.id)
        }
        .navigationDestination(for: ReminderDestination.self) { destination in
            ReminderDetailView(reminderID: destination.id)
        }
        .overlay {
            if service.reminders.isEmpty && !showCompleted && !showUpcoming {
                ContentUnavailableView(
                    "All Clear",
                    systemImage: "checkmark.circle",
                    description: Text("No reminders due today or overdue.")
                )
            }
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Group {
                    if let reminderID = toast.reminderID {
                        Button {
                            self.toast = nil
                            navPath.append(ReminderDestination(id: reminderID))
                        } label: {
                            toastLabel(toast.message, tappable: true)
                        }
                        .buttonStyle(.plain)
                    } else {
                        toastLabel(toast.message, tappable: false)
                    }
                }
                .padding(.bottom, 32)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: toast)
    }
}
