import DaneTasksKit
import SwiftUI

/// All lists with their open item counts.
struct ListsOverviewView: View {
    @Environment(TaskStore.self) private var store

    @State private var isCreating = false
    @State private var newListName = ""
    @State private var deletingList: TaskList?

    var body: some View {
        List {
            if let inbox = store.state.inbox {
                ForEach([inbox]) { list in
                    listRow(list)
                        .moveDisabled(true)
                }
                .onInsert(of: [.daneOrganization]) { _, providers in
                    OrganizationDrag.receive(providers, store: store) { payload in
                        guard payload.kind == .task else { return }
                        Task { await store.move(itemID: payload.id, toList: inbox.id, section: nil) }
                    }
                }
            }
            Section {
                ForEach(customLists) { list in
                    listRow(list)
                        .itemProvider { OrganizationDrag(kind: .list, id: list.id).itemProvider }
                        .contextMenu {
                            Button("Move Up", systemImage: "arrow.up") { step(list, -1) }
                                .disabled(customLists.first?.id == list.id)
                            Button("Move Down", systemImage: "arrow.down") { step(list, 1) }
                                .disabled(customLists.last?.id == list.id)
                        }
                }
                .onInsert(of: [.daneOrganization]) { index, providers in
                    let before = customLists.indices.contains(index) ? customLists[index].id : nil
                    OrganizationDrag.receive(providers, store: store) { payload in
                        if payload.kind == .task, let target = before ?? customLists.last?.id {
                            Task { await store.move(itemID: payload.id, toList: target, section: nil) }
                        } else {
                            reorder(payload, before: before)
                        }
                    }
                }
                .onMove { offsets, index in
                    guard offsets.count == 1, let source = offsets.first,
                          customLists.indices.contains(source) else { return }
                    let moving = customLists[source]
                    let before = customLists.dropFirst(index).first { $0.id != moving.id }?.id
                    Task { await store.reorderList(id: moving.id, before: before) }
                }
            } footer: {
                Text("Drag a custom list onto another to insert before it. Inbox stays pinned.")
            }
        }
        .disabled(store.isOrganizing)
        .refreshable { await store.refresh() }
        .navigationTitle("Lists")
        .navigationDestination(for: ListRoute.self) { route in
            ListDetailView(listID: route.id)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                EditButton()
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isCreating = true
                } label: {
                    Label("New List", systemImage: "folder.badge.plus")
                }
            }
        }
        .alert("New List", isPresented: $isCreating) {
            TextField("Name", text: $newListName)
            Button("Create") {
                let name = newListName
                newListName = ""
                Task { await store.createList(name: name) }
            }
            Button("Cancel", role: .cancel) { newListName = "" }
        }
        .confirmationDialog(
            "Delete list?",
            isPresented: Binding(get: { deletingList != nil }, set: { if !$0 { deletingList = nil } }),
            titleVisibility: .visible,
            presenting: deletingList
        ) { list in
            Button("Delete \(list.name)", role: .destructive) {
                Task { await store.deleteList(id: list.id) }
            }
        } message: { _ in
            Text("Its sections and items are deleted too.")
        }
        .captureButton()
    }

    private var customLists: [TaskList] { store.state.sortedLists.filter { !$0.isInbox } }

    private func listRow(_ list: TaskList) -> some View {
        NavigationLink(value: ListRoute(id: list.id)) {
            HStack {
                ListIcon(list: list)
                Text(list.name)
                Spacer()
                Text("\(store.state.openCount(listID: list.id))")
                    .foregroundStyle(.secondary)
            }
        }
        .swipeActions {
            if !list.isInbox {
                Button(role: .destructive) {
                    deletingList = list
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private func reorder(_ payload: OrganizationDrag, before: String?) {
        guard payload.kind == .list,
              payload.id != before, !store.isOrganizing,
              customLists.contains(where: { $0.id == payload.id }) else { return }
        Task { await store.reorderList(id: payload.id, before: before) }
    }

    private func step(_ list: TaskList, _ direction: Int) {
        guard let index = customLists.firstIndex(where: { $0.id == list.id }),
              customLists.indices.contains(index + direction) else { return }
        let target = direction < 0 ? index - 1 : index + 2
        let before = customLists.indices.contains(target) ? customLists[target].id : nil
        Task { await store.reorderList(id: list.id, before: before) }
    }
}

#Preview {
    NavigationStack {
        ListsOverviewView()
    }
    .appEnvironment(.preview())
}
