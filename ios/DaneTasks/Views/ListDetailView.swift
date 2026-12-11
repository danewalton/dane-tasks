import DaneTasksKit
import SwiftUI

/// Items of one list: unsectioned items first, then collapsible sections.
/// Drag a task between rows to place it (an indented gap lands inside a
/// section), or onto a section or list name to add it at the end there.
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
    @State private var drop: TaskDrop?
    @State private var heights = RowHeights()
    /// Collapsed section IDs, joined with commas. IDs are ULIDs, so they never contain a comma.
    @AppStorage("collapsedSections") private var collapsedRaw = ""

    private struct NewItemTarget: Identifiable {
        let sectionID: String?
        var id: String { sectionID ?? "" }
    }

    private enum Content {
        case item(TaskItem)
        case section(TaskSection)
        case otherLists
        case folder(TaskFolder)
        case otherList(TaskList)
        case help
    }

    private struct Row: Identifiable {
        let content: Content
        let drop: TaskDropRow
        var id: String { drop.id }
    }

    private enum DisplayRow: Identifiable {
        case row(Row, index: Int)
        case gap(TaskDrop)

        var id: String {
            switch self {
            case .row(let row, _): row.id
            case .gap: "drop-gap"
            }
        }
    }

    var body: some View {
        let rows = contentRows
        let dropRows = rows.map(\.drop)

        List {
            ForEach(displayRows(rows)) { display in
                switch display {
                case .gap(let gapDrop):
                    InsertionGap(depth: gapDrop.depth, label: gapLabel(gapDrop))
                        .listRowSeparator(.hidden)
                        .onDrop(of: [.daneOrganization], delegate: GapDropDelegate(drop: gapDrop, current: $drop, perform: perform))
                case .row(let row, let index):
                    rowView(row)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .recordsHeight(row.id, in: heights)
                        .dropHighlight(drop?.highlightedID == row.id)
                        .onDrop(of: [.daneOrganization], delegate: RowDropDelegate(
                            preview: { preview(rows: dropRows, index: index, at: $0) },
                            current: $drop,
                            perform: perform
                        ))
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
                    if store.state.list(id: listID)?.isInbox == false {
                        Button {
                            isAddingSection = true
                        } label: {
                            Label("Add Section", systemImage: "rectangle.stack.badge.plus")
                        }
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

    // MARK: Rows

    private var contentRows: [Row] {
        var rows: [Row] = store.state.items(inList: listID, section: nil, includeCompleted: showsCompleted).map(itemRow)
        for section in store.state.sections(inList: listID) {
            let collapsed = isCollapsed(section.id)
            rows.append(Row(content: .section(section), drop: TaskDropRow(id: section.id, kind: .section(isCollapsed: collapsed))))
            if !collapsed {
                rows += store.state.items(inList: listID, section: section.id, includeCompleted: showsCompleted).map(itemRow)
            }
        }
        let inbox = store.state.inbox.flatMap { $0.id == listID ? nil : $0 }
        let groups = store.state.destinationGroups(excluding: listID)
        if inbox != nil || !groups.isEmpty {
            rows.append(Row(content: .otherLists, drop: TaskDropRow(id: "other-lists", kind: .inert)))
            if showsOtherLists {
                if let inbox {
                    rows.append(Row(content: .otherList(inbox), drop: TaskDropRow(id: inbox.id, kind: .otherList)))
                }
                for group in groups {
                    if let folder = group.folder {
                        rows.append(Row(content: .folder(folder), drop: TaskDropRow(id: "folder:\(folder.id)", kind: .inert)))
                    }
                    rows += group.lists.map { Row(content: .otherList($0), drop: TaskDropRow(id: $0.id, kind: .otherList)) }
                }
            }
        }
        rows.append(Row(content: .help, drop: TaskDropRow(id: "help", kind: .inert)))
        return rows
    }

    private func itemRow(_ item: TaskItem) -> Row {
        Row(content: .item(item), drop: TaskDropRow(id: item.id, kind: .item(sectionID: item.sectionID, isCompleted: item.isCompleted)))
    }

    private func displayRows(_ rows: [Row]) -> [DisplayRow] {
        var display = rows.enumerated().map { DisplayRow.row($1, index: $0) }
        if let drop, let index = drop.gapIndex {
            display.insert(.gap(drop), at: min(index, display.count))
        }
        return display
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        switch row.content {
        case .item(let item):
            ItemRowView(item: item)
                .padding(.leading, item.sectionID == nil ? 0 : OrganizationLayout.indent)
        case .section(let section):
            sectionHeader(section, count: store.state.items(inList: listID, section: section.id).count)
        case .otherLists:
            DisclosureGroup("Other Lists", isExpanded: $showsOtherLists) {}
                .accessibilityHint("Shows other lists you can drag tasks onto")
        case .folder(let folder):
            Label(folder.name, systemImage: "folder")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        case .otherList(let list):
            Label { Text(list.name) } icon: { ListIcon(list: list) }
                .padding(.leading, store.state.effectiveFolderID(of: list) == nil ? 0 : OrganizationLayout.indent)
                .accessibilityHint("Drop a task here to move it to the end of this list")
        case .help:
            Text("Drag a task between rows to place it, or onto a section or list name to add it at the end. An indented gap lands inside a section.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Dragging

    private func preview(rows: [TaskDropRow], index: Int, at location: CGPoint) -> TaskDrop? {
        guard let dragged = OrganizationDragSession.current, dragged.kind == .task,
              let item = store.state.item(id: dragged.id) else { return nil }
        let row = rows[index]
        let zone = DropZone.at(y: location.y, height: heights.height(row.id), allowsMiddle: TaskDropResolver.acceptsInto(row))
        return TaskDropResolver.resolve(rows: rows, draggingID: item.id, draggingCompleted: item.isCompleted, over: index, zone: zone)
    }

    private func perform(_ drop: TaskDrop, providers: [NSItemProvider]) {
        OrganizationDrag.receive(providers, store: store) { payload in
            guard payload.kind == .task else { return }
            switch drop.action {
            case .insert(let sectionID, let before):
                Task { await store.move(itemID: payload.id, toList: listID, section: sectionID, before: before) }
            case .appendToSection(let sectionID):
                Task { await store.move(itemID: payload.id, toList: listID, section: sectionID) }
            case .appendToList(let otherListID):
                Task { await store.move(itemID: payload.id, toList: otherListID, section: nil) }
            }
        }
    }

    private func gapLabel(_ drop: TaskDrop) -> String {
        if case .insert(let sectionID?, _) = drop.action, let section = store.state.section(id: sectionID) {
            return "Drop in \(section.name)"
        }
        return "Drop outside sections"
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
