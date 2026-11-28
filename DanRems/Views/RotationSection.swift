import SwiftUI

/// The turns a reminder cycles through each time it's completed: "wash MCF"
/// one time and "wash DEF" the next, or the basement alone one time and the
/// basement plus the stairs the next. Works on the editor's copy, so changes
/// land with the rest of the form on Save.
struct RotationSection: View {
    /// Next turn first. `ReminderNotes.emptyTurn` is a turn with nothing extra.
    @Binding var turns: [String]

    @State private var newTurn = ""
    /// Left set after the alert closes: SwiftUI may clear `isPresented`
    /// before running the button's action, so the action can't rely on it.
    @State private var editingIndex: Int?
    @State private var showEdit = false
    @State private var editingText = ""
    @FocusState private var addFocused: Bool

    var body: some View {
        Section {
            ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                Button {
                    editingText = turn == ReminderNotes.emptyTurn ? "" : turn
                    editingIndex = index
                    showEdit = true
                } label: {
                    row(for: turn, isNext: index == 0)
                }
                .buttonStyle(.plain)
            }
            .onDelete { turns.remove(atOffsets: $0) }
            .onMove { turns.move(fromOffsets: $0, toOffset: $1) }

            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(.tint)
                    .imageScale(.large)
                TextField("Add a turn", text: $newTurn)
                    .focused($addFocused)
                    .submitLabel(.done)
                    .onSubmit(add)
            }

            Button("Add a turn with nothing extra") {
                turns.append(ReminderNotes.emptyTurn)
            }
        } header: {
            Text("Takes Turns")
        } footer: {
            Text(footer)
        }
        .alert("Edit Turn", isPresented: $showEdit) {
            TextField("Leave blank for nothing extra", text: $editingText)
            Button("Save") { saveEdit() }
            Button("Delete", role: .destructive) { deleteEditing() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var footer: String {
        switch turns.count {
        case 0: "For a job that changes each time, like washing one set of sheets and then the other, or adding the stairs every other time you vacuum."
        case 1: "Add at least one more turn. A single turn isn't saved."
        default: "Shown after the title. Each time you complete this, the next turn comes up."
        }
    }

    private func row(for turn: String, isNext: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "arrow.triangle.swap")
                .foregroundStyle(.tint)
                .imageScale(.large)
            if turn == ReminderNotes.emptyTurn {
                Text("Nothing extra")
                    .italic()
                    .foregroundStyle(.secondary)
            } else {
                Text(turn)
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 0)
            if isNext {
                Text("This time")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }

    /// Keeps the field focused so several turns can go in one after another.
    private func add() {
        let turn = ReminderNotes.normalizedTurn(newTurn)
        guard turn != ReminderNotes.emptyTurn else { return }
        turns.append(turn)
        newTurn = ""
        addFocused = true
    }

    private func saveEdit() {
        guard let index = editingIndex, turns.indices.contains(index) else { return }
        turns[index] = ReminderNotes.normalizedTurn(editingText)
    }

    private func deleteEditing() {
        guard let index = editingIndex, turns.indices.contains(index) else { return }
        turns.remove(at: index)
    }
}
