import DaneTasksKit
import SwiftUI

struct SubtaskSection: View {
    let checklist: SubtaskChecklist
    let focus: FocusState<TaskDetailField?>.Binding

    @State private var newTitle = ""
    @State private var renamingID: String?
    @State private var newName = ""
    @State private var deleting: Subtask?

    var body: some View {
        Section {
            if let error = checklist.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                if checklist.requiresReload {
                    Text("Reload to check what was saved before making more changes.")
                }
                Button("Reload Subtasks") { Task { await checklist.load() } }
            }
            if checklist.isLoading {
                ProgressView("Loading subtasks…")
            } else if checklist.isSaving {
                ProgressView("Saving subtask…")
            }
            if let rows = checklist.rows {
                if rows.isEmpty {
                    Text("No subtasks yet.").foregroundStyle(.secondary)
                }
                ForEach(rows) { subtask in
                    if renamingID == subtask.id {
                        renameRow(subtask)
                    } else {
                        row(subtask)
                    }
                }
                .disabled(checklist.requiresReload)
                HStack {
                    TextField("New subtask", text: $newTitle)
                        .focused(focus, equals: .newSubtask)
                        .submitLabel(.done)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .accessibilityLabel("Add subtask")
                        .disabled(clean(newTitle).isEmpty)
                }
                .disabled(checklist.requiresReload)
            }
        } header: {
            Text("Subtasks")
        } footer: {
            Text("Subtask changes save immediately, separately from task details.")
        }
        .buttonStyle(.borderless)
        .disabled(checklist.isLoading || checklist.isSaving)
        .confirmationDialog("Delete this subtask?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { subtask in
            Button("Delete", role: .destructive) { Task { await checklist.delete(id: subtask.id) } }
        } message: { subtask in
            Text(subtask.title)
        }
    }

    private func row(_ subtask: Subtask) -> some View {
        HStack {
            Button {
                Task { await checklist.setCompleted(!subtask.completed, id: subtask.id) }
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: subtask.completed ? "checkmark.circle.fill" : "circle")
                    Text(subtask.title)
                        .strikethrough(subtask.completed)
                        .foregroundStyle(subtask.completed ? Color.secondary : Color.primary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(subtask.title)
            .accessibilityValue(subtask.completed ? "Completed" : "Not completed")
            .accessibilityHint(subtask.completed ? "Marks this subtask as not done" : "Marks this subtask as done")
            Menu {
                Button("Rename", systemImage: "pencil") {
                    newName = subtask.title
                    renamingID = subtask.id
                    focus.wrappedValue = .subtaskName
                }
                Button("Delete", systemImage: "trash", role: .destructive) { deleting = subtask }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Actions for subtask \(subtask.title)")
        }
    }

    private func renameRow(_ subtask: Subtask) -> some View {
        VStack(alignment: .leading) {
            TextField("Subtask name", text: $newName)
                .focused(focus, equals: .subtaskName)
                .submitLabel(.done)
                .onSubmit { rename(subtask.id) }
            HStack {
                Button("Save Name") { rename(subtask.id) }
                    .disabled(clean(newName).isEmpty)
                Button("Cancel Rename") { renamingID = nil }
            }
        }
    }

    private func add() {
        let title = newTitle
        Task {
            if await checklist.add(title: title), newTitle == title { newTitle = "" }
        }
    }

    private func rename(_ id: String) {
        let title = newName
        Task {
            if await checklist.rename(id: id, title: title) { renamingID = nil }
        }
    }

    private func clean(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
