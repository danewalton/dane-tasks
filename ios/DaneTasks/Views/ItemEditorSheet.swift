import DaneTasksKit
import SwiftUI

enum TaskDetailField: Hashable {
    case title, notes, newSubtask, subtaskName
}

/// Edits one task. Saving sends only the changed fields (`PATCH /api/items/:id`).
struct ItemEditorSheet: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let itemID: String
    private let initialItem: TaskItem?

    @State private var original: TaskItem?
    @State private var draft: TaskItem?
    @State private var checklist: SubtaskChecklist?
    @State private var isSaving = false
    @State private var isConfirmingDelete = false
    @State private var isConfirmingDiscard = false
    @FocusState private var focus: TaskDetailField?

    init(itemID: String, initialItem: TaskItem? = nil) {
        self.itemID = itemID
        self.initialItem = initialItem
    }

    private var isWriting: Bool { isSaving || checklist?.isSaving == true }

    var body: some View {
        NavigationStack {
            Group {
                if let item = Binding($draft) {
                    form(item)
                } else if store.isRefreshing {
                    ProgressView()
                } else {
                    ContentUnavailableView("Task Not Found", systemImage: "questionmark.circle")
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if isDirty {
                            isConfirmingDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(isWriting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .disabled(!canSave || isWriting)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focus = nil }
                }
            }
            .alert("Discard your changes?", isPresented: $isConfirmingDiscard) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        // Swiping the sheet away would lose edits without asking.
        .interactiveDismissDisabled(isDirty || isWriting)
        .storeAlert()
        .onAppear(perform: loadIfNeeded)
        .onChange(of: store.state.item(id: itemID)) { _, _ in
            // The item can arrive after the sheet opens (notification tap
            // before the first refresh finished).
            loadIfNeeded()
        }
    }

    // MARK: - Form

    private func form(_ item: Binding<TaskItem>) -> some View {
        Form {
            Section {
                TextField("Title", text: item.title, axis: .vertical)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1...4)
                    .focused($focus, equals: .title)
                    .accessibilityLabel("Title")
                    .submitLabel(.next)
                    .onSubmit { focus = .notes }
                TextField("Notes", text: item.notes, axis: .vertical)
                    .lineLimit(3...8)
                    .focused($focus, equals: .notes)
            }

            Section("Due") {
                quickDateChips(item.dueAt)
                if let value = item.dueAt.wrappedValue {
                    DatePicker(
                        "Date and Time",
                        selection: Binding(get: { value }, set: { item.dueAt.wrappedValue = $0 }),
                        displayedComponents: [.date, .hourAndMinute]
                    )
                }
            }

            Section {
                reminderRow(item.remindAt)
                RecurrencePicker(selection: item.recurrence)
            } footer: {
                if item.wrappedValue.recurrence != nil {
                    Text("Completing this task creates its next occurrence.")
                }
            }

            Section("Priority") {
                priorityPicker(item.priority)
            }

            Section("List") {
                Picker(selection: item.listID) {
                    ForEach(store.state.sortedLists) { list in
                        Label(list.name, systemImage: list.symbolName).tag(list.id)
                    }
                } label: {
                    Label("List", systemImage: "list.bullet")
                }
                .onChange(of: item.wrappedValue.listID) { _, newListID in
                    // A section belongs to one list.
                    if let sectionID = item.wrappedValue.sectionID,
                       store.state.section(id: sectionID)?.listID != newListID {
                        item.wrappedValue.sectionID = nil
                    }
                }
                let sections = store.state.sections(inList: item.wrappedValue.listID)
                if !sections.isEmpty || item.wrappedValue.sectionID != nil {
                    Picker(selection: item.sectionID) {
                        Text("None").tag(String?.none)
                        ForEach(sections) { section in
                            Text(section.name).tag(Optional(section.id))
                        }
                    } label: {
                        Label("Section", systemImage: "rectangle.split.1x2")
                    }
                }
            }

            if let checklist {
                if checklist.rows?.isEmpty == true {
                    EmptySubtaskSection(checklist: checklist, focus: $focus)
                } else {
                    SubtaskSection(checklist: checklist, focus: $focus)
                }
            } else if item.wrappedValue.isPlaceholder {
                Section("Subtasks") { Text("Subtasks are available after this task syncs.") }
            }

            if let rawInput = item.wrappedValue.rawInput, !rawInput.isEmpty {
                Section("Captured As") {
                    Text(rawInput)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section {
                Button {
                    save(togglingCompletion: true)
                } label: {
                    Label(
                        item.wrappedValue.isCompleted ? "Mark as Not Done" : "Mark as Done",
                        systemImage: item.wrappedValue.isCompleted ? "arrow.uturn.backward.circle" : "checkmark.circle"
                    )
                }
                .disabled(item.wrappedValue.isPlaceholder || (isDirty && !canSave) || isWriting)
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("Delete Task", systemImage: "trash")
                }
                .disabled(isWriting)
            }
        }
        .disabled(isSaving)
        .task { await checklist?.load() }
        .onChange(of: store.lastSyncAt) { _, _ in
            Task { await checklist?.load() }
        }
        .refreshable { await checklist?.load() }
        .scrollDismissesKeyboard(.interactively)
        .confirmationDialog("Delete this task?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Haptics.warning()
                dismiss()
                Task { await store.deleteItem(id: itemID) }
            }
        }
    }

    /// Today, Tomorrow, Next Week, and None, so the common dates take one tap.
    private func quickDateChips(_ date: Binding<Date?>) -> some View {
        let now = Date()
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    quickDateChip(.today, date: date, now: now)
                    quickDateChip(.tomorrow, date: date, now: now)
                }
                VStack(alignment: .leading, spacing: 8) {
                    quickDateChip(.today, date: date, now: now)
                    quickDateChip(.tomorrow, date: date, now: now)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    quickDateChip(.nextWeek, date: date, now: now)
                    noneDateChip(date)
                }
                VStack(alignment: .leading, spacing: 8) {
                    quickDateChip(.nextWeek, date: date, now: now)
                    noneDateChip(date)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func quickDateChip(_ choice: QuickDate, date: Binding<Date?>, now: Date) -> some View {
        QuickDateChip(
            title: choice.rawValue,
            isSelected: date.wrappedValue.map { choice.matches($0, now: now) } ?? false
        ) {
            setDate(date, to: choice.date(from: date.wrappedValue, now: Date()))
        }
    }

    private func noneDateChip(_ date: Binding<Date?>) -> some View {
        QuickDateChip(title: "None", isSelected: date.wrappedValue == nil) {
            setDate(date, to: nil)
        }
    }

    private func setDate(_ date: Binding<Date?>, to value: Date?) {
        Haptics.selectionChanged()
        if reduceMotion {
            date.wrappedValue = value
        } else {
            withAnimation(.snappy(duration: 0.25)) { date.wrappedValue = value }
        }
    }

    /// A toggle that adds or removes the reminder, and a picker while it is set.
    @ViewBuilder
    private func reminderRow(_ date: Binding<Date?>) -> some View {
        Toggle(isOn: Binding(
            get: { date.wrappedValue != nil },
            set: { date.wrappedValue = $0 ? SnoozeDates.tomorrowMorning(after: Date(), calendar: .current) : nil }
        )) {
            Label("Remind Me", systemImage: "bell")
        }
        if let value = date.wrappedValue {
            DatePicker(
                "Remind At",
                selection: Binding(get: { value }, set: { date.wrappedValue = $0 }),
                displayedComponents: [.date, .hourAndMinute]
            )
        }
    }

    @ViewBuilder
    private func priorityPicker(_ priority: Binding<Int>) -> some View {
        let picker = Picker("Priority", selection: priority) {
            ForEach(Priority.allCases) { priority in
                Text(priority.label).tag(priority.rawValue)
            }
        }
        if dynamicTypeSize.isAccessibilitySize {
            picker.pickerStyle(.menu)
        } else {
            picker.pickerStyle(.segmented)
        }
    }

    // MARK: - Saving

    private var isDirty: Bool {
        guard let original, let draft else { return false }
        return ItemUpdate(from: original, to: draft) != nil
    }

    private var canSave: Bool {
        guard let draft else { return false }
        return !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.isPlaceholder
            && isDirty
    }

    private func loadIfNeeded() {
        guard draft == nil, let item = store.state.item(id: itemID) ?? initialItem else { return }
        original = item
        draft = item
        if !item.isPlaceholder {
            checklist = SubtaskChecklist(itemID: item.id, api: store.api)
        }
    }

    private func save(togglingCompletion: Bool = false) {
        guard !isWriting, let original, var draft else { return }
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        isSaving = true
        Task {
            defer { isSaving = false }
            if let update = ItemUpdate(from: original, to: draft),
               !(await store.updateItem(id: itemID, update, knownItem: original)) { return }
            Haptics.success()
            dismiss()
            if togglingCompletion {
                await store.setCompleted(!draft.isCompleted, itemID: itemID)
            }
        }
    }
}

private struct QuickDateChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(isSelected ? Color.accentColor : Color(.tertiarySystemFill)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("Due \(title)")
    }
}

private struct EmptySubtaskSection: View {
    let checklist: SubtaskChecklist
    let focus: FocusState<TaskDetailField?>.Binding

    @State private var newTitle = ""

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
            HStack {
                TextField("New subtask", text: $newTitle)
                    .focused(focus, equals: .newSubtask)
                    .submitLabel(.done)
                    .onSubmit(add)
                    .accessibilityHint("Enter the first subtask.")
                Button("Add", action: add)
                    .accessibilityLabel("Add subtask")
                    .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .disabled(checklist.requiresReload)
        } header: {
            Text("Subtasks")
        } footer: {
            Text("Subtask changes save immediately, separately from task details.")
        }
        .buttonStyle(.borderless)
        .disabled(checklist.isLoading || checklist.isSaving)
    }

    private func add() {
        let title = newTitle
        Task {
            if await checklist.add(title: title), newTitle == title {
                newTitle = ""
            }
        }
    }
}

#Preview {
    let services = AppServices.preview()
    let itemID = services.store.state.items.first?.id ?? ""
    return ItemEditorSheet(itemID: itemID)
        .appEnvironment(services)
}
