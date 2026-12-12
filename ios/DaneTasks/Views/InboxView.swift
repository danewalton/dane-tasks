import DaneTasksKit
import SwiftUI

struct InboxView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppSettings.self) private var settings

    var body: some View {
        Group {
            if store.state.inbox != nil {
                InboxContentView()
            } else if store.isRefreshing {
                ProgressView("Loading…")
            } else if !settings.isConfigured {
                ContentUnavailableView(
                    "Not Connected",
                    systemImage: "network.slash",
                    description: Text("Add the server address and token in Settings.")
                )
            } else {
                ContentUnavailableView {
                    Label("No Data Yet", systemImage: "tray")
                } description: {
                    Text(store.syncError ?? "Pull to refresh.")
                } actions: {
                    Button("Try Again") { Task { await store.refresh() } }
                }
            }
        }
        .navigationTitle("Inbox")
        .captureButton()
    }
}

/// Inbox as one queue for triage. Used by the Inbox tab and by Inbox in the Lists tab.
/// Tap a title to rename it; tap the rest of a row to move it to a list.
struct InboxContentView: View {
    @Environment(TaskStore.self) private var store

    @State private var showsCompleted = false
    @State private var isAddingItem = false
    @State private var newItemTitle = ""
    @State private var editingTitle: TaskItem?
    @State private var choosingDestination: TaskItem?

    var body: some View {
        let items = inboxItems
        let rows = items.map { TaskDropRow(id: $0.id, kind: .item(sectionID: nil, isCompleted: $0.isCompleted)) }
        OrganizationList(
            rows: items,
            makeRows: { inboxItems },
            source: { $0.isPlaceholder ? nil : OrganizationDrag(kind: .task, id: $0.id) },
            resolve: { dragged, index, location, size in
                guard dragged.kind == .task, let item = store.state.item(id: dragged.id) else { return nil }
                return TaskDropResolver.resolve(
                    rows: rows, draggingID: item.id, draggingCompleted: item.isCompleted, over: index,
                    zone: DropZone.at(y: location.y, height: size.height, allowsMiddle: false)
                )
            },
            label: { _ in "Move here" },
            perform: perform,
            swipeActions: { OrganizationSwipeActions.task($0, leading: $1, store: store) }
        ) { item in
            ItemRowView(item: item, usesNativeDrag: true, triage: TriageActions(
                editTitle: { editingTitle = $0 },
                chooseDestination: { choosingDestination = $0 }
            ))
        }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("Inbox Zero", systemImage: "tray", description: Text("New captures land here."))
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Add Item", systemImage: "plus") { isAddingItem = true }
                    Toggle(isOn: $showsCompleted) {
                        Label("Show Completed", systemImage: "checkmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .alert("New Item", isPresented: $isAddingItem) {
            TextField("Title", text: $newItemTitle)
            Button("Add") { addItem() }
            Button("Cancel", role: .cancel) { newItemTitle = "" }
        }
        .sheet(item: $editingTitle) { item in
            TitleEditSheet(item: item)
        }
        .sheet(item: $choosingDestination) { item in
            DestinationPickerSheet(item: item)
        }
    }

    private var inboxItems: [TaskItem] {
        store.state.inboxItems(includeCompleted: showsCompleted)
    }

    private func perform(_ payload: OrganizationDrag, _ drop: TaskDrop) -> OrganizeOutcome {
        guard let inboxID = store.state.inbox?.id, case .insert(_, let before) = drop.action,
              payload.kind == .task else { return .rejected }
        return store.beginMove(itemID: payload.id, toList: inboxID, section: nil, before: before)
    }

    private func addItem() {
        let title = newItemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        newItemTitle = ""
        guard !title.isEmpty, let inboxID = store.state.inbox?.id else { return }
        Task { await store.createItem(NewItem(listID: inboxID, sectionID: nil, title: title)) }
    }
}

/// Edits only a task's title. Stays open with the error if saving fails.
struct TitleEditSheet: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let item: TaskItem

    @State private var title: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    init(item: TaskItem) {
        self.item = item
        _title = State(initialValue: item.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title, axis: .vertical)
                    .focused($isFocused)
                    .submitLabel(.done)
                    .onSubmit(save)
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle("Edit Title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save", action: save)
                            .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .disabled(isSaving)
            .onAppear { isFocused = true }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(isSaving)
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            let error = await store.saveTitle(itemID: item.id, title: title)
            isSaving = false
            if let error {
                errorMessage = error
            } else {
                dismiss()
            }
        }
    }
}

/// Picks a list (grouped by folder), then a section if the list has any.
/// The task leaves Inbox only after the server confirms the move.
struct DestinationPickerSheet: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let item: TaskItem

    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                errorRow
                let groups = store.state.destinationGroups(excluding: store.state.inbox?.id)
                if groups.isEmpty {
                    Text("Create a list first, in the Lists tab.")
                        .foregroundStyle(.secondary)
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.lists) { list in
                            listRow(list)
                        }
                    } header: {
                        if let folder = group.folder {
                            Label(folder.name, systemImage: "folder")
                        }
                    }
                }
            }
            .navigationTitle("Move To")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: ListRoute.self) { route in
                sectionPicker(listID: route.id)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    if isSaving { ProgressView() }
                }
            }
            .disabled(isSaving)
        }
        .interactiveDismissDisabled(isSaving)
    }

    @ViewBuilder
    private var errorRow: some View {
        if let errorMessage {
            Text(errorMessage)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func listRow(_ list: TaskList) -> some View {
        if store.state.sections(inList: list.id).isEmpty {
            Button {
                move(to: list.id, section: nil)
            } label: {
                Label { Text(list.name).foregroundStyle(.primary) } icon: { ListIcon(list: list) }
            }
        } else {
            NavigationLink(value: ListRoute(id: list.id)) {
                Label { Text(list.name) } icon: { ListIcon(list: list) }
            }
        }
    }

    private func sectionPicker(listID: String) -> some View {
        List {
            errorRow
            Button("No Section") { move(to: listID, section: nil) }
            ForEach(store.state.sections(inList: listID)) { section in
                Button(section.name) { move(to: listID, section: section.id) }
            }
        }
        .navigationTitle(store.state.list(id: listID)?.name ?? "Sections")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(isSaving)
    }

    private func move(to listID: String, section sectionID: String?) {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task {
            let error = await store.moveToDestination(itemID: item.id, listID: listID, sectionID: sectionID)
            isSaving = false
            if let error {
                errorMessage = error
            } else {
                dismiss()
            }
        }
    }
}

#Preview {
    NavigationStack {
        InboxView()
    }
    .appEnvironment(.preview())
}
