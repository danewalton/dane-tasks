import DaneTasksKit
import SwiftUI

/// Inbox and Today tiles, then folders and lists in the user's order, as a list or as blocks.
struct ListsOverviewView: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var isCreatingList = false
    @State private var isCreatingFolder = false
    @State private var newName = ""
    @State private var deletingList: TaskList?
    @State private var deletingFolder: TaskFolder?
    @State private var renamingFolder: TaskFolder?
    @State private var renameText = ""
    @State private var openedListID: String?
    @State private var isScrolled = false
    /// Collapsed folder IDs, joined with commas. IDs are ULIDs, so they never contain a comma.
    @AppStorage("collapsedFolders") private var collapsedRaw = ""

    @AppStorage("listsLayout") private var layoutRaw = OrganizationLayoutStyle.list.rawValue

    private var layout: OrganizationLayoutStyle {
        OrganizationLayoutStyle(rawValue: layoutRaw) ?? .list
    }

    var body: some View {
        let rows = sidebarRows
        OrganizationList(
            rows: rows,
            makeRows: { sidebarRows },
            source: { row in
                switch row.kind {
                case .inbox: nil
                case .folder: OrganizationDrag(kind: .folder, id: row.id)
                case .list: OrganizationDrag(kind: .list, id: row.id)
                }
            },
            resolve: { resolve($0, rows: rows, index: $1, at: $2, size: $3) },
            label: { $0.depth > 0 ? "Move inside folder" : "Move to top level" },
            perform: perform,
            layout: layout,
            blockStyle: { row in
                switch row.kind {
                case .folder: .folderHeader
                case .inbox: .plain
                case .list(let folderID): .tile(inGroup: folderID != nil)
                }
            },
            pinned: AnyView(
                VStack(alignment: .leading, spacing: 0) {
                    SmartTilesRow(openInbox: {
                        openedListID = store.state.inbox?.id
                    })
                    if layout == .list, !rows.isEmpty {
                        Text("My Lists")
                            .font(.title3.weight(.bold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 4)
                            .padding(.top, 16)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
            ),
            pinnedHeight: SmartTilesRow.height(stacked: dynamicTypeSize.isAccessibilitySize),
            heading: layout == .blocks && !rows.isEmpty ? "My Lists" : nil,
            swipeActions: { row, leading in
                guard !leading, row.kind != .inbox else { return nil }
                let action = UIContextualAction(style: .destructive, title: "Delete") { _, _, finish in
                    if case .folder = row.kind { deletingFolder = store.state.folder(id: row.id) }
                    else { deletingList = store.state.list(id: row.id) }
                    finish(true)
                }
                action.image = UIImage(systemName: "trash")
                return UISwipeActionsConfiguration(actions: [action])
            },
            accompanyingRows: { row in
                guard case .folder = row.kind else { return [] }
                return store.state.lists(inFolder: row.id).map(\.id)
            },
            canSpringLoad: { row in
                if case .folder(isExpanded: false) = row.kind { return true }
                return false
            },
            springLoad: { toggleCollapsed($0.id) },
            select: { row in
                if case .folder = row.kind { toggleCollapsed(row.id) }
                else { openedListID = row.id }
            },
            scrollStateChanged: { isScrolled = $0 },
            content: rowView
        )
        .navigationTitle("Lists")
        .navigationBarTitleDisplayMode(isScrolled
            ? NavigationBarItem.TitleDisplayMode.inline
            : NavigationBarItem.TitleDisplayMode.large)
        .navigationDestination(item: $openedListID) { id in
            if id == store.state.inbox?.id {
                InboxContentView()
                    .navigationTitle("Inbox")
                    .captureButton()
            } else {
                ListDetailView(listID: id)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Picker("Layout", selection: layoutSelection) {
                        Label("List", systemImage: "list.bullet").tag(OrganizationLayoutStyle.list)
                        Label("Blocks", systemImage: "square.grid.2x2").tag(OrganizationLayoutStyle.blocks)
                    }
                } label: {
                    Label("View Options", systemImage: layout == .list ? "list.bullet" : "square.grid.2x2")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("New List", systemImage: "list.bullet") { isCreatingList = true }
                    Button("New Folder", systemImage: "folder.badge.plus") { isCreatingFolder = true }
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .alert("New List", isPresented: $isCreatingList) {
            TextField("Name", text: $newName)
            Button("Create") {
                let name = newName
                newName = ""
                Task { await store.createList(name: name) }
            }
            Button("Cancel", role: .cancel) { newName = "" }
        }
        .alert("New Folder", isPresented: $isCreatingFolder) {
            TextField("Name", text: $newName)
            Button("Create") {
                let name = newName
                newName = ""
                Task { await store.createFolder(name: name) }
            }
            Button("Cancel", role: .cancel) { newName = "" }
        }
        .alert("Rename Folder", isPresented: isPresented($renamingFolder)) {
            TextField("Name", text: $renameText)
            Button("Save") {
                if let folder = renamingFolder {
                    let name = renameText
                    Task { await store.renameFolder(id: folder.id, to: name) }
                }
                renamingFolder = nil
            }
            Button("Cancel", role: .cancel) { renamingFolder = nil }
        }
        .confirmationDialog(
            "Delete list?",
            isPresented: isPresented($deletingList),
            titleVisibility: .visible,
            presenting: deletingList
        ) { list in
            Button("Delete \(list.name)", role: .destructive) {
                Task { await store.deleteList(id: list.id) }
            }
        } message: { _ in
            Text("Its sections and items are deleted too.")
        }
        .confirmationDialog(
            "Delete folder?",
            isPresented: isPresented($deletingFolder),
            titleVisibility: .visible,
            presenting: deletingFolder
        ) { folder in
            Button("Delete \(folder.name)", role: .destructive) {
                Task { await store.deleteFolder(id: folder.id) }
            }
        } message: { _ in
            Text("Only the folder is deleted. Its lists move to where the folder was, with all their sections and items.")
        }
        .captureButton()
    }

    // MARK: Rows

    private var sidebarRows: [SidebarRow] {
        var rows: [SidebarRow] = []
        for entry in store.state.sidebarEntries {
            switch entry {
            case .folder(let folder):
                let isExpanded = !isCollapsed(folder.id)
                rows.append(SidebarRow(id: folder.id, kind: .folder(isExpanded: isExpanded)))
                if isExpanded {
                    rows += store.state.lists(inFolder: folder.id).map { SidebarRow(id: $0.id, kind: .list(folderID: folder.id)) }
                }
            case .list(let list):
                rows.append(SidebarRow(id: list.id, kind: .list(folderID: nil)))
            }
        }
        return rows
    }

    @ViewBuilder
    private func rowView(_ row: SidebarRow) -> some View {
        switch row.kind {
        case .folder(let isExpanded):
            if let folder = store.state.folder(id: row.id) {
                folderRow(folder, isExpanded: isExpanded)
            }
        case .inbox:
            EmptyView()
        case .list:
            if let list = store.state.list(id: row.id) {
                if layout == .blocks {
                    ListTile(list: list, count: store.state.openCount(listID: list.id), open: { openedListID = list.id }) {
                        listMenu(list)
                    }
                    .accessibilityActions { listAccessibilityActions(list) }
                } else {
                    listRow(list, nested: row.folderID != nil)
                }
            }
        }
    }

    private func folderRow(_ folder: TaskFolder, isExpanded: Bool) -> some View {
        let count = store.state.lists(inFolder: folder.id).count
        return HStack {
            HStack(spacing: 10) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
                    .frame(width: 14)
                FolderIcon(size: 30)
                Text(folder.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Text(count == 1 ? "1 list" : "\(count) lists")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Folder \(folder.name), \(count) \(count == 1 ? "list" : "lists")")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggleCollapsed(folder.id) }
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Hides its lists" : "Shows its lists")
            .accessibilityActions { folderMenu(folder) }
            Menu { folderMenu(folder) } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .tint(Color(.secondaryLabel))
            .accessibilityLabel("Actions for \(folder.name)")
        }
        .padding(.horizontal, layout == .blocks ? 12 : 0)
    }

    @ViewBuilder
    private func folderMenu(_ folder: TaskFolder) -> some View {
        let entries = store.state.sidebarEntries
        Button("Move Up", systemImage: "arrow.up") { stepTopLevel(folder.id, -1) }
            .disabled(entries.first?.entityID == folder.id)
        Button("Move Down", systemImage: "arrow.down") { stepTopLevel(folder.id, 1) }
            .disabled(entries.last?.entityID == folder.id)
        Button("Rename", systemImage: "pencil") {
            renameText = folder.name
            renamingFolder = folder
        }
        Button("Delete Folder", systemImage: "trash", role: .destructive) { deletingFolder = folder }
    }

    private func listRow(_ list: TaskList, nested: Bool) -> some View {
        HStack {
            HStack(spacing: 12) {
                ListIcon(list: list)
                Text(list.name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Text("\(store.state.openCount(listID: list.id))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, nested ? OrganizationLayout.indent : 0)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("List \(list.name), \(store.state.openCount(listID: list.id)) open tasks")
            .accessibilityAction { openedListID = list.id }
            .accessibilityActions { listAccessibilityActions(list) }
            Menu { listMenu(list) } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .tint(Color(.secondaryLabel))
            .accessibilityLabel("Actions for \(list.name)")
        }
    }

    @ViewBuilder
    private func listMenu(_ list: TaskList) -> some View {
        let group = groupIDs(of: list)
        Button("Move Up", systemImage: "arrow.up") { stepList(list, -1) }
            .disabled(group.first == list.id)
        Button("Move Down", systemImage: "arrow.down") { stepList(list, 1) }
            .disabled(group.last == list.id)
        Menu("Move to Folder", systemImage: "folder") {
            let current = store.state.effectiveFolderID(of: list)
            Button("Top Level") {
                Task { await store.moveList(id: list.id, toFolder: nil) }
            }
            .disabled(current == nil)
            ForEach(store.state.folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { folder in
                Button(folder.name) {
                    Task { await store.moveList(id: list.id, toFolder: folder.id) }
                }
                .disabled(current == folder.id)
            }
        }
        Button("Delete List", systemImage: "trash", role: .destructive) { deletingList = list }
    }

    /// The same moves as the context menu, flattened for VoiceOver's actions rotor.
    @ViewBuilder
    private func listAccessibilityActions(_ list: TaskList) -> some View {
        let group = groupIDs(of: list)
        let current = store.state.effectiveFolderID(of: list)
        if group.first != list.id {
            Button("Move Up") { stepList(list, -1) }
        }
        if group.last != list.id {
            Button("Move Down") { stepList(list, 1) }
        }
        if current != nil {
            Button("Move to Top Level") { Task { await store.moveList(id: list.id, toFolder: nil) } }
        }
        ForEach(store.state.folders.filter { $0.id != current }) { folder in
            Button("Move to \(folder.name)") { Task { await store.moveList(id: list.id, toFolder: folder.id) } }
        }
    }

    // MARK: Dragging

    private func resolve(_ dragged: OrganizationDrag, rows: [SidebarRow], index: Int, at location: CGPoint, size: CGSize) -> SidebarDrop? {
        // Tasks cannot be dragged here, and folders are never task destinations.
        guard dragged.kind != .task, rows.indices.contains(index) else { return nil }
        let row = rows[index]
        let item: SidebarDragItem = dragged.kind == .list ? .list(dragged.id) : .folder(dragged.id)
        let allowsMiddle = SidebarDropResolver.acceptsInto(row, dragging: item)
        if layout == .blocks, case .list = row.kind {
            // Tiles sit side by side, so the left half is "before" and the right half is "after".
            // Below the last tile of a folder, the gap belongs outside it.
            let zone: DropZone = location.x < size.width / 2 ? .top : .bottom
            return SidebarDropResolver.resolve(rows: rows, dragging: item, over: index, zone: zone, indented: location.y <= size.height + 4)
        }
        let zone = DropZone.at(y: location.y, height: size.height, allowsMiddle: allowsMiddle)
        let indented = layout == .blocks ? location.y <= size.height + 4 : location.x > OrganizationLayout.indent * 2
        return SidebarDropResolver.resolve(rows: rows, dragging: item, over: index, zone: zone, indented: indented)
    }

    private func perform(_ payload: OrganizationDrag, _ drop: SidebarDrop) -> OrganizeOutcome {
        switch (payload.kind, drop.action) {
        case (.list, .intoFolder(let folderID)):
            return store.beginMoveList(id: payload.id, toFolder: folderID)
        case (.list, .insert(let folderID, let before)):
            return store.beginMoveList(id: payload.id, toFolder: folderID, before: before)
        case (.folder, .insert(nil, let before)):
            return store.beginMoveFolder(id: payload.id, before: before)
        default:
            return .rejected
        }
    }

    // MARK: Menu moves

    private func groupIDs(of list: TaskList) -> [String] {
        if let folderID = store.state.effectiveFolderID(of: list) {
            return store.state.lists(inFolder: folderID).map(\.id)
        }
        return store.state.sidebarEntries.map(\.entityID)
    }

    private func stepList(_ list: TaskList, _ direction: Int) {
        let ids = groupIDs(of: list)
        guard let before = beforeID(after: list.id, direction, in: ids) else { return }
        Task { await store.moveList(id: list.id, toFolder: store.state.effectiveFolderID(of: list), before: before) }
    }

    private func stepTopLevel(_ folderID: String, _ direction: Int) {
        let ids = store.state.sidebarEntries.map(\.entityID)
        guard let before = beforeID(after: folderID, direction, in: ids) else { return }
        Task { await store.moveFolder(id: folderID, before: before) }
    }

    /// The entry to insert before for a one-step move (`.some(nil)` = the end),
    /// or nil when the move is not possible.
    private func beforeID(after id: String, _ direction: Int, in ids: [String]) -> String?? {
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + direction) else { return nil }
        let target = direction < 0 ? index - 1 : index + 2
        return .some(ids.indices.contains(target) ? ids[target] : nil)
    }

    // MARK: Helpers

    private var collapsed: Set<String> {
        Set(collapsedRaw.split(separator: ",").map(String.init))
    }

    private func isCollapsed(_ folderID: String) -> Bool {
        collapsed.contains(folderID)
    }

    private func toggleCollapsed(_ folderID: String) {
        var set = collapsed
        if set.contains(folderID) {
            set.remove(folderID)
        } else {
            set.insert(folderID)
        }
        Haptics.tap()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
            collapsedRaw = set.sorted().joined(separator: ",")
        }
    }

    private var layoutSelection: Binding<OrganizationLayoutStyle> {
        Binding(
            get: { layout },
            set: { newValue in
                Haptics.selectionChanged()
                layoutRaw = newValue.rawValue
            }
        )
    }

    private func isPresented<Value>(_ value: Binding<Value?>) -> Binding<Bool> {
        Binding(
            get: { value.wrappedValue != nil },
            set: { if !$0 { value.wrappedValue = nil } }
        )
    }
}

#Preview {
    NavigationStack {
        ListsOverviewView()
    }
    .appEnvironment(.preview())
}
