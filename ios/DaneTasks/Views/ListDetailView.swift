import DaneTasksKit
import SwiftUI

/// Items of one list: unsectioned items first, then collapsible sections.
/// Drag a task between rows to place it (an indented gap lands inside a
/// section), or onto a section or list name to add it at the end there.
/// Hold over a collapsed section to open it.
struct ListContentView: View {
    @Environment(TaskStore.self) private var store

    let listID: String
    var onScrollStateChanged: (Bool) -> Void = { _ in }

    @State private var showsCompleted = false
    @State private var newItemTarget: NewItemTarget?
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

    private enum Content {
        case item(TaskItem)
        case section(TaskSection, hasSeparator: Bool)
        case otherLists
        case folder(TaskFolder)
        case otherList(TaskList)
    }

    private struct Row: Identifiable {
        let content: Content
        let drop: TaskDropRow
        var id: String { drop.id }
    }

    var body: some View {
        let rows = contentRows
        let dropRows = rows.map(\.drop)

        OrganizationList(
            rows: rows,
            makeRows: { contentRows },
            source: { row in
                guard case .item(let item) = row.content, !item.isPlaceholder else { return nil }
                return OrganizationDrag(kind: .task, id: item.id)
            },
            resolve: { preview($0, rows: dropRows, index: $1, at: $2, size: $3) },
            label: gapLabel,
            perform: perform,
            swipeActions: { row, leading in
                guard case .item(let item) = row.content else { return nil }
                return OrganizationSwipeActions.task(item, leading: leading, store: store)
            },
            hidesSeparatorBetween: { current, next in
                if case .item = current.content, case .section = next.content { return true }
                return false
            },
            canSpringLoad: { row in
                if case .section = row.content { return isCollapsed(row.id) }
                return false
            },
            springLoad: { row in
                if case .section(let section, _) = row.content { toggleCollapsed(section.id) }
            },
            select: { row in
                switch row.content {
                case .section(let section, _): toggleCollapsed(section.id)
                case .otherLists: showsOtherLists.toggle()
                default: break
                }
            },
            scrollStateChanged: onScrollStateChanged,
            standaloneRow: { row in
                if case .otherLists = row.content { return true }
                return false
            },
            content: rowView
        )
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
        .composerBar(isPresented: isPresented($newItemTarget), destinationLabel: newItemDestination, onSubmit: addItem)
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
            rows.append(Row(
                content: .section(section, hasSeparator: !rows.isEmpty),
                drop: TaskDropRow(id: section.id, kind: .section(isCollapsed: collapsed))
            ))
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
        return rows
    }

    private func itemRow(_ item: TaskItem) -> Row {
        Row(content: .item(item), drop: TaskDropRow(id: item.id, kind: .item(sectionID: item.sectionID, isCompleted: item.isCompleted)))
    }

    @ViewBuilder
    private func rowView(_ row: Row) -> some View {
        switch row.content {
        case .item(let item):
            ItemRowView(item: item, usesNativeDrag: true)
                .padding(.leading, item.sectionID == nil ? 0 : OrganizationLayout.indent)
        case .section(let section, let hasSeparator):
            sectionHeader(section, count: store.state.items(inList: listID, section: section.id).count, hasSeparator: hasSeparator)
        case .otherLists:
            HStack(spacing: 10) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .rotationEffect(.degrees(showsOtherLists ? 90 : 0))
                    .animation(.spring(response: 0.3, dampingFraction: 0.75), value: showsOtherLists)
                    .frame(width: 14)
                Text("Move Tasks to Another List")
                    .font(.subheadline.weight(.semibold))
                Spacer()
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { showsOtherLists.toggle() }
            .accessibilityHint("Shows other lists you can drag tasks onto")
        case .folder(let folder):
            Label { Text(folder.name) } icon: { FolderIcon(size: 22) }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        case .otherList(let list):
            Label { Text(list.name) } icon: { ListIcon(list: list, size: 26) }
                .padding(.leading, store.state.effectiveFolderID(of: list) == nil ? 0 : OrganizationLayout.indent)
                .accessibilityHint("Drop a task here to move it to the end of this list")
        }
    }

    // MARK: Dragging

    private func preview(_ dragged: OrganizationDrag, rows: [TaskDropRow], index: Int, at location: CGPoint, size: CGSize) -> TaskDrop? {
        guard dragged.kind == .task,
              let item = store.state.item(id: dragged.id) else { return nil }
        let row = rows[index]
        let zone = DropZone.at(y: location.y, height: size.height, allowsMiddle: TaskDropResolver.acceptsInto(row))
        return TaskDropResolver.resolve(
            rows: rows, draggingID: item.id, draggingCompleted: item.isCompleted, over: index, zone: zone,
            indented: location.x > OrganizationLayout.indent * 2
        )
    }

    private func perform(_ payload: OrganizationDrag, _ drop: TaskDrop) -> OrganizeOutcome {
        guard payload.kind == .task else { return .rejected }
        switch drop.action {
        case .insert(let sectionID, let before):
            return store.beginMove(itemID: payload.id, toList: listID, section: sectionID, before: before)
        case .appendToSection(let sectionID):
            return store.beginMove(itemID: payload.id, toList: listID, section: sectionID)
        case .appendToList(let otherListID):
            return store.beginMove(itemID: payload.id, toList: otherListID, section: nil)
        }
    }

    private func gapLabel(_ drop: TaskDrop) -> String {
        if case .insert(let sectionID?, _) = drop.action, let section = store.state.section(id: sectionID) {
            return "Drop in \(section.name)"
        }
        return "Drop outside sections"
    }

    private func sectionHeader(_ section: TaskSection, count: Int, hasSeparator: Bool) -> some View {
        VStack(spacing: hasSeparator ? 10 : 0) {
            if hasSeparator {
                Divider()
            }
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
        }
        .padding(.top, hasSeparator ? 8 : 0)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggleCollapsed(section.id) }
        .accessibilityValue(isCollapsed(section.id) ? "Collapsed" : "Expanded")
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

    private func addItem(_ title: String, recurrence: TaskRecurrence?) async -> Bool {
        let sectionID = newItemTarget?.sectionID
        return await store.createItem(NewItem(listID: listID, sectionID: sectionID, title: title, recurrence: recurrence)) != nil
    }

    /// "List" or "List · Section", shown above the keyboard while adding.
    private var newItemDestination: String? {
        guard let list = store.state.list(id: listID) else { return nil }
        guard let sectionID = newItemTarget?.sectionID,
              let section = store.state.section(id: sectionID) else { return list.name }
        return "\(list.name) · \(section.name)"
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
        Haptics.tap()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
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
    @State private var isScrolled = false

    var body: some View {
        Group {
            if let list = store.state.list(id: listID) {
                ListContentView(listID: listID, onScrollStateChanged: { isScrolled = $0 })
                    .navigationTitle(list.name)
                    .navigationBarTitleDisplayMode(isScrolled
                        ? NavigationBarItem.TitleDisplayMode.inline
                        : NavigationBarItem.TitleDisplayMode.large)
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
