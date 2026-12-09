import DaneTasksKit
import SwiftUI

/// Items of one list: unsectioned items first, then collapsible sections.
/// Used by both the Inbox tab and List Detail.
struct ListContentView: View {
    @Environment(TaskStore.self) private var store

    let listID: String

    @State private var showsCompleted = false
    @State private var newItemTarget: NewItemTarget?
    @State private var newItemTitle = ""
    @State private var isAddingSection = false
    @State private var newSectionName = ""
    @State private var renamingSection: TaskSection?
    @State private var renameText = ""
    @State private var deletingSection: TaskSection?
    /// Collapsed section IDs, joined with commas. IDs are ULIDs, so they never contain a comma.
    @AppStorage("collapsedSections") private var collapsedRaw = ""

    private struct NewItemTarget: Identifiable {
        let sectionID: String?
        var id: String { sectionID ?? "" }
    }

    var body: some View {
        let state = store.state
        let unsectioned = state.items(inList: listID, section: nil, includeCompleted: showsCompleted)
        let sections = state.sections(inList: listID)

        List {
            if !unsectioned.isEmpty {
                Section {
                    ForEach(unsectioned) { ItemRowView(item: $0) }
                }
            }
            ForEach(sections) { section in
                let items = state.items(inList: listID, section: section.id, includeCompleted: showsCompleted)
                Section {
                    if !isCollapsed(section.id) {
                        ForEach(items) { ItemRowView(item: $0) }
                    }
                } header: {
                    sectionHeader(section, count: items.filter { !$0.isCompleted }.count)
                }
            }
        }
        .overlay {
            if unsectioned.isEmpty && sections.isEmpty {
                ContentUnavailableView("No Items", systemImage: "checkmark.circle", description: Text("Tap + to add one."))
            }
        }
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        newItemTarget = NewItemTarget(sectionID: nil)
                    } label: {
                        Label("Add Item", systemImage: "plus")
                    }
                    Button {
                        isAddingSection = true
                    } label: {
                        Label("Add Section", systemImage: "rectangle.stack.badge.plus")
                    }
                    Toggle(isOn: $showsCompleted) {
                        Label("Show Completed", systemImage: "checkmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .alert("New Item", isPresented: isPresented($newItemTarget)) {
            TextField("Title", text: $newItemTitle)
            Button("Add") { addItem() }
            Button("Cancel", role: .cancel) { newItemTitle = "" }
        }
        .alert("New Section", isPresented: $isAddingSection) {
            TextField("Name", text: $newSectionName)
            Button("Add") {
                let name = newSectionName
                newSectionName = ""
                Task { await store.createSection(listID: listID, name: name) }
            }
            Button("Cancel", role: .cancel) { newSectionName = "" }
        }
        .alert("Rename Section", isPresented: isPresented($renamingSection)) {
            TextField("Name", text: $renameText)
            Button("Save") {
                if let section = renamingSection {
                    let name = renameText
                    Task { await store.renameSection(id: section.id, to: name) }
                }
                renamingSection = nil
            }
            Button("Cancel", role: .cancel) { renamingSection = nil }
        }
        .confirmationDialog(
            "Delete section?",
            isPresented: isPresented($deletingSection),
            titleVisibility: .visible,
            presenting: deletingSection
        ) { section in
            Button("Delete \(section.name)", role: .destructive) {
                Task { await store.deleteSection(id: section.id) }
            }
        } message: { _ in
            Text("Its items stay in the list without a section.")
        }
    }

    private func sectionHeader(_ section: TaskSection, count: Int) -> some View {
        Button {
            toggleCollapsed(section.id)
        } label: {
            HStack {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isCollapsed(section.id) ? 0 : 90))
                Text(section.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .contextMenu {
            Button {
                newItemTarget = NewItemTarget(sectionID: section.id)
            } label: {
                Label("Add Item Here", systemImage: "plus")
            }
            Button {
                renameText = section.name
                renamingSection = section
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button(role: .destructive) {
                deletingSection = section
            } label: {
                Label("Delete Section", systemImage: "trash")
            }
        }
        .accessibilityHint(isCollapsed(section.id) ? "Shows the items" : "Hides the items")
    }

    private func addItem() {
        let title = newItemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let sectionID = newItemTarget?.sectionID
        newItemTitle = ""
        guard !title.isEmpty else { return }
        Task { await store.createItem(NewItem(listID: listID, sectionID: sectionID, title: title)) }
    }

    private var collapsed: Set<String> {
        Set(collapsedRaw.split(separator: ",").map(String.init))
    }

    private func isCollapsed(_ sectionID: String) -> Bool {
        collapsed.contains(sectionID)
    }

    private func toggleCollapsed(_ sectionID: String) {
        var set = collapsed
        if set.contains(sectionID) {
            set.remove(sectionID)
        } else {
            set.insert(sectionID)
        }
        withAnimation {
            collapsedRaw = set.sorted().joined(separator: ",")
        }
    }

    /// A Bool binding that is true while an optional value is set.
    private func isPresented<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(
            get: { value.wrappedValue != nil },
            set: { if !$0 { value.wrappedValue = nil } }
        )
    }
}

/// One list, opened from the Lists tab.
struct ListDetailView: View {
    @Environment(TaskStore.self) private var store

    let listID: String

    var body: some View {
        Group {
            if let list = store.state.list(id: listID) {
                ListContentView(listID: listID)
                    .navigationTitle(list.name)
            } else {
                ContentUnavailableView("List Not Found", systemImage: "questionmark.folder")
            }
        }
        .captureButton()
    }
}

#Preview {
    let services = AppServices.preview()
    let listID = services.store.state.sortedLists.first { !$0.isInbox }?.id ?? ""
    return NavigationStack {
        ListDetailView(listID: listID)
    }
    .appEnvironment(services)
}
