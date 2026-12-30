import SwiftUI

/// The home screen on DanRems' own store. Three numbers say how things
/// stand; below them is only what today asks for: what can't slide, what is
/// due, and a points budget of the stalest chores. Everything else is under
/// All Items.
struct HomeView: View {
    @Environment(ItemStore.self) private var store
    @Environment(ReminderService.self) private var reminderService
    @Environment(\.scenePhase) private var scenePhase

    @State private var editing: Item?
    @State private var adding = false
    @State private var showingOld = false
    /// Tapping the Safety number narrows the screen to the safety items it counts.
    @State private var safetyOnly = false
    /// The item whose completion questions are being asked.
    @State private var asking: Item?
    @State private var answers: [String] = []

    var body: some View {
        let today = Stamp.today
        let live = store.live
        let standings = live.map { ($0, $0.standing(on: today)) }
        let mustDo = standings.filter { $0.1 == .mustDo }.map(\.0).sorted(by: Self.byDue)
        let safety = mustDo.filter { $0.kind == .safety }
        let allDue = standings.filter { $0.1 == .due }.map(\.0).sorted(by: Self.byDue)
        // Body care gets its own section: it is quick, and it got lost among the errands.
        let body = allDue.filter { $0.kind == .body }
        let due = allDue.filter { $0.kind != .body }
        let chores = standings.compactMap { item, standing -> (Item, Double)? in
            if case .chore(let staleness) = standing { return (item, staleness) }
            return nil
        }.sorted { $0.1 > $1.1 }.map(\.0)
        let todays = store.todaysChores(from: chores)
        let cleaning = live.filter { $0.kind == .cleaning && $0.dueDay != nil && !$0.isAsleep(on: today) }

        NavigationStack {
            List {
                Section {
                    HStack {
                        Button { withAnimation { safetyOnly.toggle() } } label: {
                            tally("Safety", "\(safety.count)", "open", alarm: !safety.isEmpty)
                                .padding(.vertical, 4)
                                .background(safetyOnly ? Color.accentColor.opacity(0.15) : .clear, in: .rect(cornerRadius: 8))
                                .contentShape(.rect)
                        }
                        // Plain, so only this number takes the tap and not the whole list row.
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(safetyOnly ? .isSelected : [])
                        Divider()
                        tally("Maintenance", "\(mustDo.filter { $0.kind == .maintenance }.count)", "late", alarm: false)
                        Divider()
                        tally("Cleaning", cleaning.isEmpty ? "-" : "\(100 * (cleaning.count - chores.count) / cleaning.count)%",
                              "fresh", alarm: false)
                    }
                }

                if safetyOnly {
                    Section {
                        ForEach(safety) { row($0, today: today) }
                        if safety.isEmpty {
                            Text("No open safety issues.").foregroundStyle(.secondary)
                        }
                        Button("Show Everything") { withAnimation { safetyOnly = false } }
                    } header: {
                        Text("Safety issues")
                    }
                } else {
                    if !mustDo.isEmpty {
                        Section("Must do") {
                            ForEach(mustDo) { row($0, today: today) }
                        }
                    }

                    Section {
                        ForEach(todays) { item in
                            row(item, today: today)
                                .swipeActions(edge: .trailing) {
                                    Button("Swap") { store.swapOut(item.id) }.tint(.indigo)
                                    laterButton(item)
                                }
                        }
                        if todays.isEmpty {
                            Text(chores.isEmpty ? "Nothing is stale." : "Budget done for today.")
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Today's chores")
                    } footer: {
                        Text("\(Self.number(store.chorePointsDoneToday)) of \(Self.number(store.budget)) points done. \(chores.count) chores are past their target; swipe one to swap it for the next stalest.")
                    }

                    if !body.isEmpty {
                        Section(Kind.body.label) {
                            ForEach(body) { row($0, today: today) }
                        }
                    }

                    if !due.isEmpty {
                        Section("Due") {
                            ForEach(due) { row($0, today: today) }
                        }
                    }

                    Section {
                        NavigationLink("All Items") { AllItemsView() }
                    } footer: {
                        Text(statusLine)
                    }
                }
            }
            .navigationTitle("DanRems")
            .refreshable { await store.sync() }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add", systemImage: "plus") { adding = true }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu("More", systemImage: "ellipsis.circle") {
                        Stepper("Daily budget: \(Self.number(store.budget)) points", value: Bindable(store).budget, in: 1...30)
                        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") { Task { await store.sync() } }
                        Button("Apple Reminders (old screens)", systemImage: "archivebox") { showingOld = true }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let undo = store.undo {
                    HStack {
                        Text("Done: \(undo.before.title)").lineLimit(1)
                        Spacer()
                        Button("Undo") { store.undoLast() }.bold()
                        Button("Dismiss", systemImage: "xmark") { store.clearUndo() }.labelStyle(.iconOnly)
                    }
                    .padding()
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
                    .padding(.horizontal)
                }
            }
        }
        .sheet(item: $editing) { ItemEditView(item: $0, isNew: false) }
        .sheet(isPresented: $adding) { ItemEditView(item: Item(due: Stamp.day(.now)), isNew: true) }
        .sheet(isPresented: $showingOld) {
            // The screens that read Apple Reminders, kept for the backup and archive tools.
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Close") { showingOld = false }.padding()
                }
                ContentView().environment(reminderService)
            }
        }
        .alert(asking?.title ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } })) {
            // Read by position only when the position exists: the alert can redraw after `answers` or the
            // item's questions have shrunk.
            ForEach(answers.indices, id: \.self) { index in
                TextField(asking.flatMap { $0.questions.indices.contains(index) ? $0.questions[index] : nil } ?? "",
                          text: Binding(
                            get: { answers.indices.contains(index) ? answers[index] : "" },
                            set: { if answers.indices.contains(index) { answers[index] = $0 } }))
            }
            Button("Done") {
                if let asking {
                    let given = answers.map { $0.trimmingCharacters(in: .whitespaces) }
                    store.complete(asking.id, answers: given.allSatisfy(\.isEmpty) ? nil : given.joined(separator: ", "))
                }
                asking = nil
            }
            Button("Cancel", role: .cancel) { asking = nil }
        }
        .task { await store.sync() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await store.sync() } }
        }
    }

    private var statusLine: String {
        var parts: [String] = []
        // A failure shows even after an earlier sync worked: "Synced 9:02" alone hid a device that had stopped syncing.
        if let error = store.syncError {
            parts.append("Not synced: \(error)")
            if let last = store.lastSync { parts.append("last synced \(last.formatted(date: .omitted, time: .shortened))") }
        } else if let last = store.lastSync {
            parts.append("Synced \(last.formatted(date: .omitted, time: .shortened))")
        }
        if store.unreadRows > 0 { parts.append("\(store.unreadRows) rows need a newer DanRems") }
        if store.unsentCount > 0 { parts.append("\(store.unsentCount) changes waiting to send") }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        parts.append("v\(version)")
        return parts.joined(separator: " · ")
    }

    private func tally(_ name: String, _ value: String, _ unit: String, alarm: Bool) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title2.bold()).foregroundStyle(alarm ? .red : .primary)
            Text("\(name) \(unit)").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ item: Item, today: Date) -> some View {
        ItemRow(item: item, today: today) { finish(item) }
            .contentShape(.rect)
            .onTapGesture { editing = item }
            .swipeActions(edge: .leading) {
                Button("Done", systemImage: "checkmark") { finish(item) }.tint(.green)
            }
            .swipeActions(edge: .trailing) { laterButton(item) }
    }

    private func laterButton(_ item: Item) -> some View {
        Button("Tomorrow") {
            store.moveDue(item.id, to: Stamp.today.addingTimeInterval(36 * 3600))
        }
        .tint(.orange)
    }

    private func finish(_ item: Item) {
        if item.questions.isEmpty {
            store.complete(item.id)
        } else {
            answers = Array(repeating: "", count: item.questions.count)
            asking = item
        }
    }

    static func byDue(_ a: Item, _ b: Item) -> Bool { (a.due ?? "") < (b.due ?? "") }

    static func number(_ value: Double) -> String { String(format: "%g", value) }
}

/// One item: a button to finish it, its title, and a line saying where it stands.
struct ItemRow: View {
    let item: Item
    let today: Date
    let onDone: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Button("Done", systemImage: "circle", action: onDone)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.rotation.count > 1 ? "\(item.title): \(item.rotation[0])" : item.title)
                Label(caption, systemImage: item.kind.symbol)
                    .font(.caption)
                    .foregroundStyle(late ? .red : .secondary)
            }
            Spacer()
            if item.wip { Image(systemName: "hammer").foregroundStyle(.secondary) }
            if let points = item.points {
                Text(HomeView.number(points)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private var late: Bool { item.standing(on: today) == .mustDo && (item.dueDay ?? today) < today }

    private var caption: String {
        var parts: [String] = []
        if let place = item.place, !place.isEmpty { parts.append(place) }
        guard let due = item.dueDay else {
            parts.append("no date")
            return parts.joined(separator: " · ")
        }
        let past = Stamp.days(from: due, to: today)
        if item.kind == .cleaning, item.standing(on: today) != .notYet {
            // Cleaning talks about how long it has been, not about a date it missed.
            if let last = Stamp.time(item.lastDone) {
                parts.append("done \(Stamp.span(days: Double(Stamp.days(from: last, to: today)))) ago")
            } else {
                parts.append("ready \(Stamp.span(days: Double(past)))")
            }
            if let target = item.targetDays { parts.append("target \(Stamp.span(days: target))") }
        } else {
            let time = item.dueTime.map { " " + String($0.prefix(5)) } ?? ""
            switch past {
            case 0: parts.append("today" + time)
            case 1...: parts.append("\(Stamp.span(days: Double(past))) late")
            default: parts.append(due.formatted(.dateTime.month(.abbreviated).day().year()) + time)
            }
            if let every = item.repeatSummary { parts.append(every) }
        }
        return parts.joined(separator: " · ")
    }
}

/// Every open item, by kind, with search. Finished ones are listed last.
struct AllItemsView: View {
    @Environment(ItemStore.self) private var store
    @State private var search = ""
    @State private var kind: Kind?
    @State private var editing: Item?

    var body: some View {
        let today = Stamp.today
        let shown = store.items.filter { item in
            item.deletedAt == nil
                && (kind == nil || item.kind == kind)
                && (search.isEmpty || item.title.localizedCaseInsensitiveContains(search)
                    || (item.place ?? "").localizedCaseInsensitiveContains(search))
        }
        let open = shown.filter(\.isLive)
        let repeating = open.filter(\.repeats).sorted(by: HomeView.byDue)
        let projects = open.filter { !$0.repeats }.sorted(by: HomeView.byDue)
        let finished = shown.filter { !$0.isLive }.sorted { ($0.lastDone ?? "") > ($1.lastDone ?? "") }

        List {
            Picker("Kind", selection: $kind) {
                Text("All kinds").tag(Kind?.none)
                ForEach(Kind.allCases) { Label($0.label, systemImage: $0.symbol).tag(Kind?.some($0)) }
            }
            if !projects.isEmpty {
                Section("One-time (\(projects.count))") { rows(projects, today: today) }
            }
            if !repeating.isEmpty {
                Section("Repeating (\(repeating.count))") { rows(repeating, today: today) }
            }
            if !finished.isEmpty, !search.isEmpty || kind != nil {
                Section("Finished (\(finished.count))") {
                    ForEach(finished.prefix(200)) { item in
                        Button(item.title) { editing = item }.foregroundStyle(.secondary)
                    }
                }
            }
        }
        .searchable(text: $search)
        .navigationTitle("All Items")
        .sheet(item: $editing) { ItemEditView(item: $0, isNew: false) }
    }

    private func rows(_ items: [Item], today: Date) -> some View {
        ForEach(items) { item in
            ItemRow(item: item, today: today) { store.complete(item.id) }
                .contentShape(.rect)
                .onTapGesture { editing = item }
        }
    }
}
