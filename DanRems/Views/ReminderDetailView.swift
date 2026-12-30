import EventKit
import SwiftUI

struct ReminderDetailView: View {
    @Environment(ReminderService.self) private var service
    @Environment(\.dismiss) private var dismiss
    let reminderID: String

    @State private var showDeleteConfirmation = false
    @State private var showLastTimeConfirmation = false
    @State private var showFollowUpDate = false
    @State private var showNotTodayAlert = false
    @State private var pendingCompletion: PendingCompletion?
    /// Picked in the follow-up sheet, then held until it closes so the
    /// questions sheet doesn't try to present on top of it.
    @State private var followUpDate: Date?
    @State private var errorMessage: String?
    @State private var loaded = false

    // Editable state
    @State private var title = ""
    @State private var selectedCalendarIndex = 0
    @State private var hasDueDate = true
    @State private var dueDate = Date()
    @State private var includeTime = false
    @State private var notes = ""
    @State private var questions: [String] = []
    @State private var rotation: [String] = []
    @State private var priority = 0
    @State private var storyPoints: StoryPoints?
    @State private var recurrenceType: RecurrenceType = .none
    @State private var recurrenceInterval = 1
    @State private var showHistory = false
    @State private var completionHistory: [CompletionRecord] = []

    private var item: ReminderItem? {
        service.getReminder(identifier: reminderID)
    }

    private var nextDueDate: Date? {
        guard recurrenceType != .none, hasDueDate else { return nil }
        let cal = Calendar.current
        let next: Date? = switch recurrenceType {
        case .none: nil
        case .daily: cal.date(byAdding: .day, value: recurrenceInterval, to: dueDate)
        case .weekly: cal.date(byAdding: .weekOfYear, value: recurrenceInterval, to: dueDate)
        case .monthly: cal.date(byAdding: .month, value: recurrenceInterval, to: dueDate)
        case .yearly: cal.date(byAdding: .year, value: recurrenceInterval, to: dueDate)
        }
        return next.map {
            ReminderNotes.snapping($0, toWeekday: item?.repeatWeekday, after: Date().endOfDay)
        }
    }

    private var hasChanges: Bool {
        guard let item else { return false }
        let calendarChanged = service.calendars.indices.contains(selectedCalendarIndex)
            && service.calendars[selectedCalendarIndex].calendarIdentifier != item.listIdentifier
        let dueDateChanged: Bool = {
            if hasDueDate != (item.dueDate != nil) { return true }
            if hasDueDate, let orig = item.dueDate, dueDate != orig { return true }
            return false
        }()
        let origRecurrence = item.recurrenceFrequency.map { RecurrenceType.from($0) } ?? .none
        let origInterval = item.recurrenceInterval ?? 1
        return title != item.title
            || calendarChanged
            || dueDateChanged
            || notes != (item.displayNotes ?? "")
            || questions != item.questions
            || rotation != item.rotation
            || priority != item.priority
            || storyPoints != item.storyPoints
            || recurrenceType != origRecurrence
            || recurrenceInterval != origInterval
    }

    var body: some View {
        Group {
            if item != nil {
                form
            } else {
                ContentUnavailableView(
                    "Not Found",
                    systemImage: "questionmark.circle",
                    description: Text("This reminder may have been deleted.")
                )
            }
        }
        .navigationTitle(title.isEmpty ? "Reminder" : title)
        .toolbar {
            if let item {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if !item.isCompleted && item.isFlexible {
                            // No "isn't due today" question for these: the
                            // date was only when it became available, and the
                            // repeat should count from the day it got done.
                            completeItem(item, movingToToday: true)
                        } else if !item.isCompleted && !item.isDueToday {
                            showNotTodayAlert = true
                        } else {
                            completeItem(item)
                        }
                    } label: {
                        Label(
                            item.isCompleted ? "Mark Incomplete" : "Mark Complete",
                            systemImage: item.isCompleted ? "circle" : "checkmark.circle"
                        )
                    }
                    .confirmationDialog(
                        "This item isn't due today.",
                        isPresented: $showNotTodayAlert,
                        titleVisibility: .visible
                    ) {
                        Button("Move to Today & Complete") {
                            completeItem(item, movingToToday: true)
                        }
                        Button("Complete As Is") {
                            completeItem(item)
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // Gated on the title alone, not `hasChanges`: a toolbar
                    // button's disabled state doesn't reliably refresh when only
                    // a form value changed, which left Save stuck greyed out.
                    Button("Save") { save() }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .sheet(item: $pendingCompletion) { pending in
            CompletionQuestionsView(pending: pending)
        }
        .sheet(isPresented: $showFollowUpDate, onDismiss: askForFollowUp) {
            PickDateView(
                count: 1,
                title: "Follow Up",
                actionLabel: "Create",
                // The check-back is usually a while out, so start a month
                // ahead rather than on today.
                initialDate: Calendar.current.date(byAdding: .month, value: 1, to: Date().startOfDay)
                    ?? Date().startOfDay
            ) { date in
                followUpDate = date
            }
        }
        .confirmationDialog(
            "Delete Reminder",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                do {
                    try service.deleteReminder(identifier: reminderID)
                    dismiss()
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete this reminder? This cannot be undone.")
        }
        .alert("Error", isPresented: .init(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            if let errorMessage { Text(errorMessage) }
        }
        .onAppear { if !loaded { loadState(); loaded = true } }
    }

    // MARK: - Form

    private var form: some View {
        Form {
            Section("Basic Info") {
                TextField("Title", text: $title)

                if !service.calendars.isEmpty {
                    Picker("List", selection: $selectedCalendarIndex) {
                        ForEach(Array(service.calendars.enumerated()), id: \.offset) { index, cal in
                            Text(cal.title).tag(index)
                        }
                    }
                }

                ForEach(item?.noteURLs ?? [], id: \.self) { url in
                    Link(destination: url) {
                        Label(url.absoluteString, systemImage: "link")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Section("Schedule") {
                Toggle("Due Date", isOn: $hasDueDate)

                if hasDueDate {
                    DatePicker(
                        "Date",
                        selection: $dueDate,
                        displayedComponents: includeTime ? [.date, .hourAndMinute] : [.date]
                    )
                    Toggle("Include Time", isOn: $includeTime)
                }
            }

            Section("Recurrence") {
                Picker("Repeat", selection: $recurrenceType) {
                    ForEach(RecurrenceType.allCases) { type in
                        Text(type.label).tag(type)
                    }
                }

                if recurrenceType != .none {
                    Stepper("Every \(recurrenceInterval) \(recurrenceType.unit)\(recurrenceInterval > 1 ? "s" : "")",
                            value: $recurrenceInterval, in: 1...999)
                    Picker("Lands On", selection: Binding(
                        get: { item?.repeatWeekday ?? 0 },
                        set: { try? service.setWeekday($0 == 0 ? nil : $0, identifier: reminderID) }
                    )) {
                        Text("Any Day").tag(0)
                        ForEach(1...7, id: \.self) { day in
                            Text(Calendar.current.weekdaySymbols[day - 1]).tag(day)
                        }
                    }
                    if let next = nextDueDate {
                        LabeledContent("Next Due") {
                            Text(next, format: .dateTime.month(.abbreviated).day().year())
                        }
                    }
                }
            }

            Section("Details") {
                Picker("Priority", selection: $priority) {
                    Text("None").tag(0)
                    Text("Low").tag(9)
                    Text("Medium").tag(5)
                    Text("High").tag(1)
                }

                StoryPointsField(selection: $storyPoints)

                TextField("Notes", text: $notes, axis: .vertical)
                    .lineLimit(3...6)
            }

            QuestionsSection(questions: $questions, lastAnswers: item?.lastAnswers ?? [:])

            RotationSection(turns: $rotation)

            Section {
                Toggle(isOn: Binding(
                    get: { item?.isFlexible ?? false },
                    set: { _ in try? service.toggleFlexible(identifier: reminderID) }
                )) {
                    Text("Can Be Done Any Time")
                    Text(item?.isHighPriority == true
                         ? "High priority always belongs to its day."
                         : "Listed as available from its date on, never as overdue.")
                }
                .disabled(item?.isHighPriority == true)


                Toggle("In Progress", isOn: Binding(
                    get: { item?.isInProgress ?? false },
                    set: { _ in try? service.toggleInProgress(identifier: reminderID) }
                ))

                Toggle(isOn: Binding(
                    get: { item?.isFun ?? false },
                    set: { _ in try? service.toggleFun(identifier: reminderID) }
                )) {
                    Label("Fun", systemImage: "party.popper.fill")
                }
                .tint(.pink)

                Toggle(isOn: Binding(
                    get: { item?.isOutdoor ?? false },
                    set: { _ in try? service.toggleOutdoor(identifier: reminderID) }
                )) {
                    Label("Outdoor or Garage", systemImage: "tree.fill")
                }
                .tint(.green)

                Button {
                    showFollowUpDate = true
                } label: {
                    Label("Follow Up", systemImage: "arrow.turn.up.right")
                }

                if let item, !item.isCompleted, item.recurrenceFrequency != nil {
                    Button {
                        showLastTimeConfirmation = true
                    } label: {
                        Label("Complete for the Last Time", systemImage: "checkmark.circle.badge.xmark")
                    }
                    .confirmationDialog(
                        "Complete this and stop it repeating?",
                        isPresented: $showLastTimeConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("Complete for the Last Time") {
                            askQuestions { answers in finishCompleting(item, answers: answers, lastTime: true) }
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                }

                if item?.isCompleted == false {
                    Button {
                        markNotDone()
                    } label: {
                        Label("Mark Not Done", systemImage: "xmark.circle")
                    }
                }

                if item?.isCompleted == false {
                    // Leaving Apple Reminders: try the archive on one reminder
                    // before running it on all of them from Spreadsheet Sync.
                    Button {
                        do {
                            try service.archive(identifier: reminderID)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    } label: {
                        Label("Archive (Strip Date and Repeat)", systemImage: "archivebox")
                    }
                }

                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    Label("Delete Reminder", systemImage: "trash")
                }
            }

            Section {
                Toggle("Completion History", isOn: $showHistory)
                    .onChange(of: showHistory) { _, newValue in
                        if newValue, let item {
                            Task {
                                completionHistory = await service.fetchCompletionHistory(
                                    title: item.baseTitle, calendarIdentifier: item.listIdentifier
                                )
                            }
                        }
                    }

                if showHistory {
                    if completionHistory.isEmpty {
                        Text("No completions found")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(completionHistory, id: \.self) { record in
                            Label(
                                record.date.formatted(.dateTime.month(.abbreviated).day().year().hour().minute())
                                    + (record.notDone ? " · not done" : ""),
                                systemImage: record.notDone ? "xmark.circle" : "checkmark.circle"
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func loadState() {
        guard let item = service.getReminder(identifier: reminderID) else { return }

        title = item.title
        notes = item.displayNotes ?? ""
        questions = item.questions
        rotation = item.rotation
        priority = item.priority
        storyPoints = item.storyPoints
        if let date = item.dueDate {
            hasDueDate = true
            dueDate = date
            let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
            includeTime = (comps.hour != 0 || comps.minute != 0)
        } else {
            hasDueDate = false
        }
        if let calIndex = service.calendars.firstIndex(where: { $0.calendarIdentifier == item.listIdentifier }) {
            selectedCalendarIndex = calIndex
        }
        if let freq = item.recurrenceFrequency, let interval = item.recurrenceInterval {
            recurrenceType = RecurrenceType.from(freq)
            recurrenceInterval = interval
        } else {
            recurrenceType = .none
            recurrenceInterval = 1
        }
    }

    /// Writes the edited fields back to the reminder. Callers handle dismissal
    /// so completing can save first and then close.
    private func applyChanges() throws {
        let calendar = service.calendars[selectedCalendarIndex]
        let date = hasDueDate ? dueDate : nil
        let noteText = ReminderNotes.combining(notes: notes, questions: questions, rotation: rotation)
        let rule = recurrenceType.rule(interval: recurrenceInterval)

        try service.updateReminder(
            identifier: reminderID, title: title, calendar: calendar,
            dueDate: date, includeTime: includeTime,
            notes: noteText, priority: priority,
            storyPoints: storyPoints, recurrenceRule: rule
        )
    }

    private func save() {
        do {
            try applyChanges()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Marks this item done and files an `F/U` copy for `date`. Any unsaved
    /// edits go in first, so the follow-up copies what's on screen rather than
    /// what was last written.
    private func askForFollowUp() {
        guard let date = followUpDate else { return }
        followUpDate = nil
        askQuestions { answers in createFollowUp(on: date, answers: answers) }
    }

    private func createFollowUp(on date: Date, answers: [String]) {
        do {
            if hasChanges && !title.trimmingCharacters(in: .whitespaces).isEmpty {
                try applyChanges()
            }
            try service.createFollowUp(identifier: reminderID, dueDate: date, answers: answers)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Closes it as a miss. Unsaved edits go in first, same as completing.
    private func markNotDone() {
        do {
            if hasChanges && !title.trimmingCharacters(in: .whitespaces).isEmpty {
                try applyChanges()
            }
            _ = try service.markNotDone(identifier: reminderID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func completeItem(_ item: ReminderItem, movingToToday: Bool = false) {
        guard !item.isCompleted else {
            finishCompleting(item, answers: [])
            return
        }
        askQuestions { answers in
            if movingToToday { try? service.moveToToday(identifier: item.id) }
            finishCompleting(item, answers: answers)
        }
    }

    /// Reads the questions on screen rather than the saved ones, so one added
    /// just now is asked straight away.
    private func askQuestions(then complete: @escaping ([String]) -> Void) {
        pendingCompletion = PendingCompletion.ask(
            title: title,
            notes: ReminderNotes.combining(notes: notes, questions: questions, rotation: rotation),
            complete: complete
        )
    }

    private func finishCompleting(_ item: ReminderItem, answers: [String], lastTime: Bool = false) {
        do {
            if hasChanges && !title.trimmingCharacters(in: .whitespaces).isEmpty {
                try applyChanges()
            }
            if item.isCompleted {
                try service.toggleComplete(identifier: item.id)
            } else {
                _ = try service.completeReminder(identifier: item.id, answers: answers, lastTime: lastTime)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
