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
    @State private var showsOtherLists = false
    /// Collapsed section IDs, joined with commas. IDs are ULIDs, so they never contain a comma.
    @AppStorage("collapsedSections") private var collapsedRaw = ""

    private struct NewItemTarget: Identifiable {
        let sectionID: String?
        var id: String { sectionID ?? "" }
    }
    private enum OrganizationRow: Identifiable {
        case heading(TaskSection?)
        case item(TaskItem)
        case target(listID: String, sectionID: String?, title: String)
        case otherLists
        case help

        var id: String {
            switch self {
            case .heading(let section): "heading:\(section?.id ?? "none")"
            case .item(let item): "item:\(item.id)"
            case .target(let listID, let sectionID, _): "target:\(listID):\(sectionID ?? "none")"
            case .otherLists: "other-lists"
            case .help: "help"
            }
        }

    }

    var body: some View {
        let rows = organizationRows

        List {
            ForEach(rows) { row in
                Group {
                    switch row {
                    case .heading(let section):
                        if let section {
                            sectionHeader(section, count: store.state.items(inList: listID, section: section.id).count)
                        } else {
                            Text("No Section")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                    case .item(let item):
                        ItemRowView(item: item)
                    case .target(_, _, let title):
                        TaskDropRow(title: title)
                    case .otherLists:
                        DisclosureGroup("Move to Another List", isExpanded: $showsOtherLists) {}
                    case .help:
                        Text("Drag tasks between rows, or onto a drop target to append. Expand other lists before dragging.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                // Disabling these rows also blocks drops across them in List.
                .itemProvider {
                    if case .item(let item) = row, !item.isPlaceholder {
                        return OrganizationDrag(kind: .task, id: item.id).itemProvider
                    }
                    return nil
                }
            }
            .onMove { offsets, index in
                guard offsets.count == 1, let source = offsets.first,
                      rows.indices.contains(source), case .item(let item) = rows[source] else { return }
                move(item, to: index, in: rows)
            }
            .onInsert(of: [.daneOrganization]) { index, providers in
                OrganizationDrag.receive(providers, store: store) { payload in
                    guard payload.kind == .task, let item = store.state.item(id: payload.id) else { return }
                    move(item, to: index, in: rows)
                }
            }
        }
        .disabled(store.isOrganizing)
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

    private var organizationRows: [OrganizationRow] {
        var rows: [OrganizationRow] = [.heading(nil)]
        rows += store.state.items(inList: listID, section: nil, includeCompleted: showsCompleted).map(OrganizationRow.item)
        rows.append(.target(listID: listID, sectionID: nil, title: "Drop here — No Section"))
        for section in store.state.sections(inList: listID) {
            rows.append(.heading(section))
            if !isCollapsed(section.id) {
                rows += store.state.items(inList: listID, section: section.id, includeCompleted: showsCompleted).map(OrganizationRow.item)
            }
            rows.append(.target(listID: listID, sectionID: section.id, title: "Drop here — \(section.name)"))
        }
        let otherLists = store.state.sortedLists.filter { $0.id != listID }
        if !otherLists.isEmpty {
            rows.append(.otherLists)
            if showsOtherLists {
                rows += otherLists.map { .target(listID: $0.id, sectionID: nil, title: $0.name) }
            }
        }
        rows.append(.help)
        return rows
    }

    private func move(_ item: TaskItem, to index: Int, in rows: [OrganizationRow]) {
        let preceding = rows.prefix(index).last { $0.id != "item:\(item.id)" }
        let destination: OrganizationRow?
        if case .target = preceding {
            destination = preceding
        } else {
            destination = rows.dropFirst(index).first { $0.id != "item:\(item.id)" }
        }
        let targetList: String
        let targetSection: String?
        var before: String?
        switch destination {
        case .item(let target):
            targetList = target.listID
            targetSection = target.sectionID
            before = target.isCompleted == item.isCompleted && !target.isPlaceholder ? target.id : nil
        case .target(let list, let section, _):
            targetList = list
            targetSection = section
        case .heading(let section):
            targetList = listID
            targetSection = section?.id
            before = store.state.items(inList: listID, section: targetSection, includeCompleted: true)
                .first { $0.id != item.id && !$0.isPlaceholder && $0.isCompleted == item.isCompleted }?.id
        default:
            return
        }
        Task { await store.move(itemID: item.id, toList: targetList, section: targetSection, before: before) }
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
