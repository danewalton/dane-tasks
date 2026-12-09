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
            ForEach(store.state.sortedLists) { list in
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
        }
        .refreshable { await store.refresh() }
        .navigationTitle("Lists")
        .navigationDestination(for: ListRoute.self) { route in
            ListDetailView(listID: route.id)
        }
        .toolbar {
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
}

#Preview {
    NavigationStack {
        ListsOverviewView()
    }
    .appEnvironment(.preview())
}
