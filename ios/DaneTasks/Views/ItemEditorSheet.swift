import DaneTasksKit
import SwiftUI

/// Edits one item. Saving sends only the changed fields (`PATCH /api/items/:id`).
struct ItemEditorSheet: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let itemID: String

    @State private var original: TaskItem?
    @State private var draft: TaskItem?
    @State private var isConfirmingDelete = false

    var body: some View {
        NavigationStack {
            Group {
                if let item = Binding($draft) {
                    form(item)
                } else if store.isRefreshing {
                    ProgressView()
                } else {
                    ContentUnavailableView("Item Not Found", systemImage: "questionmark.circle")
                }
            }
            .navigationTitle("Edit Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!canSave)
                }
            }
        }
        .storeAlert()
        .onAppear(perform: loadIfNeeded)
        .onChange(of: store.state.item(id: itemID)) { _, _ in
            // The item can arrive after the sheet opens (notification tap
            // before the first refresh finished).
            loadIfNeeded()
        }
    }

    private func form(_ item: Binding<TaskItem>) -> some View {
        Form {
            Section {
                TextField("Title", text: item.title)
                TextField("Notes", text: item.notes, axis: .vertical)
                    .lineLimit(3...8)
            }

            Section {
                Picker("List", selection: item.listID) {
                    ForEach(store.state.sortedLists) { list in
                        Text(list.name).tag(list.id)
                    }
                }
                .onChange(of: item.wrappedValue.listID) { _, newListID in
                    // A section belongs to one list.
                    if let sectionID = item.wrappedValue.sectionID,
                       store.state.section(id: sectionID)?.listID != newListID {
                        item.wrappedValue.sectionID = nil
                    }
                }
                Picker("Section", selection: item.sectionID) {
                    Text("None").tag(String?.none)
                    ForEach(store.state.sections(inList: item.wrappedValue.listID)) { section in
                        Text(section.name).tag(Optional(section.id))
                    }
                }
            }

            Section {
                dateRow("Due", systemImage: "calendar", date: item.dueAt)
                dateRow("Remind Me", systemImage: "bell", date: item.remindAt)
            }

            Section {
                Picker("Priority", selection: item.priority) {
                    ForEach(Priority.allCases) { priority in
                        Text(priority.label).tag(priority.rawValue)
                    }
                }
            }

            if let rawInput = item.wrappedValue.rawInput, !rawInput.isEmpty {
                Section("Captured As") {
                    Text(rawInput)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section {
                Button(item.wrappedValue.isCompleted ? "Mark as Not Done" : "Mark as Done") {
                    let completed = !item.wrappedValue.isCompleted
                    dismiss()
                    Task { await store.setCompleted(completed, itemID: itemID) }
                }
                Button("Delete Item", role: .destructive) {
                    isConfirmingDelete = true
                }
            }
        }
        .confirmationDialog("Delete this item?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                dismiss()
                Task { await store.deleteItem(id: itemID) }
            }
        }
    }

    /// A toggle that adds or removes the date, and a picker while it is set.
    @ViewBuilder
    private func dateRow(_ title: String, systemImage: String, date: Binding<Date?>) -> some View {
        Toggle(isOn: Binding(
            get: { date.wrappedValue != nil },
            set: { date.wrappedValue = $0 ? SnoozeDates.tomorrowMorning(after: Date(), calendar: .current) : nil }
        )) {
            Label(title, systemImage: systemImage)
        }
        if let value = date.wrappedValue {
            DatePicker(
                title,
                selection: Binding(get: { value }, set: { date.wrappedValue = $0 }),
                displayedComponents: [.date, .hourAndMinute]
            )
        }
    }

    private var canSave: Bool {
        guard let original, let draft else { return false }
        return !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.isPlaceholder
            && ItemUpdate(from: original, to: draft) != nil
    }

    private func loadIfNeeded() {
        guard draft == nil, let item = store.state.item(id: itemID) else { return }
        original = item
        draft = item
    }

    private func save() {
        guard let original, var draft else { return }
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
        if let update = ItemUpdate(from: original, to: draft) {
            Task { await store.updateItem(id: itemID, update) }
        }
    }
}

#Preview {
    let services = AppServices.preview()
    let itemID = services.store.state.items.first?.id ?? ""
    return ItemEditorSheet(itemID: itemID)
        .appEnvironment(services)
}
