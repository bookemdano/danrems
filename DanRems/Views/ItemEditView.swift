import SwiftUI

/// One item: everything about it, its history, and the ways to close it.
struct ItemEditView: View {
    @Environment(ItemStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State var item: Item
    let isNew: Bool

    /// The row as it was when the sheet opened, to tell what was changed here from what a sync changed
    /// underneath the sheet.
    @State private var opened: Item?
    @State private var pointsText = ""
    /// The questions being edited, each with its own id: rows bound by position can read a position
    /// that is gone when a question is deleted while its field has focus.
    @State private var questions: [QuestionLine] = []

    private struct QuestionLine: Identifiable {
        let id = UUID()
        var text: String
    }
    @State private var confirmingDelete = false

    private static let months = Calendar.current.shortMonthSymbols
    private static let weekdays = Calendar.current.weekdaySymbols

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $item.title)
                    Picker("Kind", selection: $item.kind) {
                        ForEach(Kind.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                    }
                    TextField("Place", text: text(\.place))
                    TextField("Notes", text: text(\.notes), axis: .vertical)
                } footer: {
                    Text(kindNote)
                }

                Section("When") {
                    Toggle("Has a date", isOn: Binding(
                        get: { item.due != nil },
                        set: { item.due = $0 ? Stamp.day(.now) : nil; if !$0 { item.dueTime = nil } }))
                    if item.due != nil {
                        DatePicker("Due", selection: Binding(
                            get: { item.dueDay ?? Stamp.today },
                            set: { item.due = Stamp.day($0) }), displayedComponents: .date)
                        Toggle("At a time", isOn: Binding(
                            get: { item.dueTime != nil },
                            set: { item.dueTime = $0 ? "09:00:00" : nil }))
                        if item.dueTime != nil {
                            DatePicker("Time", selection: timeOfDay, displayedComponents: .hourAndMinute)
                        }
                    }
                    Toggle("Repeats", isOn: Binding(
                        get: { item.repeats },
                        set: {
                            item.repeatEvery = $0 ? 1 : nil
                            item.repeatUnit = $0 ? .month : nil
                        }))
                    if item.repeats {
                        Stepper("Every \(item.repeatEvery ?? 1)", value: Binding(
                            get: { item.repeatEvery ?? 1 },
                            set: { item.repeatEvery = $0 }), in: 1...500)
                        Picker("Unit", selection: Binding(
                            get: { item.repeatUnit ?? .month },
                            set: { item.repeatUnit = $0 })) {
                            ForEach(RepeatUnit.allCases) { Text($0.rawValue.capitalized + "s").tag($0) }
                        }
                        Picker("Counted from", selection: $item.repeatFrom) {
                            Text("When last done").tag(RepeatFrom.done)
                            Text("The calendar").tag(RepeatFrom.date)
                        }
                        Picker("Lands on", selection: $item.landsOn) {
                            Text("Any day").tag(Int?.none)
                            ForEach(1...7, id: \.self) { Text(Self.weekdays[$0 - 1]).tag(Int?.some($0)) }
                        }
                    }
                    if item.kind == .maintenance {
                        Stepper("Grace: \(item.grace) days", value: Binding(
                            get: { item.grace },
                            set: { item.graceDays = $0 }), in: 0...90)
                    }
                    monthPicker("In season from", \.seasonFrom)
                    monthPicker("In season to", \.seasonTo)
                }

                Section("Details") {
                    TextField("Points", text: $pointsText)
                        .keyboardType(.decimalPad)
                    Toggle("Outdoor", isOn: $item.outdoor)
                    Toggle("Fun", isOn: $item.fun)
                    Toggle("In progress", isOn: $item.wip)
                }

                RotationSection(turns: $item.rotation)

                Section("Questions when done") {
                    ForEach($questions) { $question in
                        TextField("Question", text: $question.text)
                    }
                    .onDelete { questions.remove(atOffsets: $0) }
                    Button("Add Question") { questions.append(QuestionLine(text: "")) }
                }

                if !isNew {
                    let history = store.history(of: item.id)
                    if !history.isEmpty {
                        Section("Done \(history.count) times") {
                            ForEach(history.prefix(12)) { done in
                                HStack {
                                    Text(Stamp.time(done.doneAt)?.formatted(date: .abbreviated, time: .shortened) ?? done.doneAt)
                                    Spacer()
                                    Text([done.turn, done.answers].compactMap { $0 }.joined(separator: " · "))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    Section {
                        if item.isLive {
                            Button("Mark Done") {
                                save()
                                store.complete(item.id)
                                dismiss()
                            }
                            if item.repeats {
                                Button("Done for the Last Time") {
                                    save()
                                    store.complete(item.id)
                                    store.stop(item.id)
                                    dismiss()
                                }
                            }
                        }
                        Button("Delete", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
            .navigationTitle(isNew ? "New Item" : "Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save()
                        dismiss()
                    }
                    .disabled(item.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("Delete \(item.title)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    store.delete(item.id)
                    dismiss()
                }
            }
            .onAppear {
                if opened == nil { opened = item }
                pointsText = item.points.map(HomeView.number) ?? ""
                questions = item.questions.map { QuestionLine(text: $0) }
            }
        }
    }

    private var kindNote: String {
        switch item.kind {
        case .safety: "Safety never slides: it is a must-do from its due day and nags morning and evening."
        case .maintenance: "Maintenance is due on its day and becomes a must-do after its grace days."
        case .cleaning: "Cleaning is never overdue. It is ranked by how far past its target it is."
        default: "Due on its day. Tied to the calendar or to a time, it is a must-do."
        }
    }

    private var timeOfDay: Binding<Date> {
        Binding(
            get: {
                let parts = (item.dueTime ?? "09:00").split(separator: ":").compactMap { Int($0) }
                return Calendar.current.date(bySettingHour: parts.first ?? 9, minute: parts.count > 1 ? parts[1] : 0,
                                             second: 0, of: Stamp.today) ?? Stamp.today
            },
            set: {
                let c = Calendar.current.dateComponents([.hour, .minute], from: $0)
                item.dueTime = String(format: "%02d:%02d:00", c.hour ?? 9, c.minute ?? 0)
            })
    }

    /// An optional text column: empty text is stored as nothing.
    private func text(_ path: WritableKeyPath<Item, String?>) -> Binding<String> {
        Binding(get: { item[keyPath: path] ?? "" }, set: { item[keyPath: path] = $0.isEmpty ? nil : $0 })
    }

    private func monthPicker(_ label: String, _ path: WritableKeyPath<Item, Int?>) -> some View {
        Picker(label, selection: Binding(get: { item[keyPath: path] }, set: { item[keyPath: path] = $0 })) {
            Text(item.outdoor ? "Default (sleeps Dec to Feb)" : "All year").tag(Int?.none)
            ForEach(1...12, id: \.self) { Text(Self.months[$0 - 1]).tag(Int?.some($0)) }
        }
    }

    private func save() {
        item.title = item.title.trimmingCharacters(in: .whitespaces)
        item.points = Item.cleanPoints(Double(pointsText.replacing(",", with: ".")))
        item.questions = questions.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // A season needs both ends.
        if item.seasonFrom == nil || item.seasonTo == nil {
            item.seasonFrom = nil
            item.seasonTo = nil
        }
        // A sync may have brought a newer row while the sheet was open: put only what was changed here
        // on top of it, instead of writing the sheet's old copy over it.
        if !isNew, let opened, let current = store.item(item.id), current != opened {
            item = Item.merging(item, base: opened, onto: current)
        }
        store.save(item)
    }
}
