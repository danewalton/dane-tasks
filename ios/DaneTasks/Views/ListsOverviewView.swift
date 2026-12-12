import DaneTasksKit
import SwiftUI

/// Inbox, then folders and lists in the user's order, with open item counts.
struct ListsOverviewView: View {
    @Environment(TaskStore.self) private var store

    @State private var isCreatingList = false
    @State private var isCreatingFolder = false
    @State private var newName = ""
    @State private var deletingList: TaskList?
    @State private var deletingFolder: TaskFolder?
    @State private var renamingFolder: TaskFolder?
    @State private var renameText = ""
    @State private var openedListID: String?
    /// Collapsed folder IDs, joined with commas. IDs are ULIDs, so they never contain a comma.
    @AppStorage("collapsedFolders") private var collapsedRaw = ""

    private enum OverviewDrop: OrganizationDrop {
        case sidebar(SidebarDrop)
        /// A task over a list name: append there, without a section.
        case taskToList(String)

        var gapIndex: Int? {
            if case .sidebar(let drop) = self { return drop.gapIndex }
            return nil
        }

        var depth: Int {
            if case .sidebar(let drop) = self { return drop.depth }
            return 0
        }

        var highlightedID: String? {
            switch self {
            case .sidebar(let drop): drop.highlightedID
            case .taskToList(let id): id
            }
        }
    }

    var body: some View {
        let rows = sidebarRows
        OrganizationList(
            rows: rows,
            source: { row in
                switch row.kind {
                case .inbox: nil
                case .folder: OrganizationDrag(kind: .folder, id: row.id)
                case .list: OrganizationDrag(kind: .list, id: row.id)
                }
            },
            resolve: { preview($0, rows: rows, index: $1, at: $2, size: $3) },
            label: { $0.depth > 0 ? "Move inside folder" : "Move to top level" },
            perform: perform,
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
            select: { row in
                if case .folder = row.kind { toggleCollapsed(row.id) }
                else { openedListID = row.id }
            },
            content: rowView
        )
        .navigationTitle("Lists")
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
        if let inbox = store.state.inbox {
            rows.append(SidebarRow(id: inbox.id, kind: .inbox))
        }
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
        case .inbox, .list:
            if let list = store.state.list(id: row.id) {
                listRow(list, nested: row.folderID != nil)
            }
        }
    }

    private func folderRow(_ folder: TaskFolder, isExpanded: Bool) -> some View {
        let count = store.state.lists(inFolder: folder.id).count
        return HStack {
            HStack {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                Text(folder.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(count)")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Folder \(folder.name), \(count) lists")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggleCollapsed(folder.id) }
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Hides its lists" : "Shows its lists")
            .accessibilityActions { folderMenu(folder) }
            Menu { folderMenu(folder) } label: {
                Image(systemName: "ellipsis").frame(width: 32, height: 32)
            }
            .accessibilityLabel("Actions for \(folder.name)")
        }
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
            HStack {
                ListIcon(list: list)
                Text(list.name).foregroundStyle(.primary)
                Spacer()
                Text("\(store.state.openCount(listID: list.id))")
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.leading, nested ? OrganizationLayout.indent : 0)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { openedListID = list.id }
            .accessibilityActions { if !list.isInbox { listAccessibilityActions(list) } }
            if !list.isInbox {
                Menu { listMenu(list) } label: {
                    Image(systemName: "ellipsis").frame(width: 32, height: 32)
                }
                .accessibilityLabel("Actions for \(list.name)")
            }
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

    private func preview(_ dragged: OrganizationDrag, rows: [SidebarRow], index: Int, at location: CGPoint, size: CGSize) -> OverviewDrop? {
        let row = rows[index]
        switch dragged.kind {
        case .task:
            // Tasks drop onto list names only; folders are not task destinations.
            if case .folder = row.kind { return nil }
            return .taskToList(row.id)
        case .list, .folder:
            let item: SidebarDragItem = dragged.kind == .list ? .list(dragged.id) : .folder(dragged.id)
            let zone = DropZone.at(
                y: location.y,
                height: size.height,
                allowsMiddle: SidebarDropResolver.acceptsInto(row, dragging: item)
            )
            let indented = location.x > OrganizationLayout.indent * 2
            return SidebarDropResolver.resolve(rows: rows, dragging: item, over: index, zone: zone, indented: indented)
                .map(OverviewDrop.sidebar)
        }
    }

    private func perform(_ payload: OrganizationDrag, _ drop: OverviewDrop) async {
        switch (drop, payload.kind) {
        case (.taskToList(let listID), .task):
            await store.move(itemID: payload.id, toList: listID, section: nil)
        case (.sidebar(let sidebar), .list):
            switch sidebar.action {
            case .intoFolder(let folderID):
                await store.moveList(id: payload.id, toFolder: folderID)
            case .insert(let folderID, let before):
                await store.moveList(id: payload.id, toFolder: folderID, before: before)
            }
        case (.sidebar(let sidebar), .folder):
            if case .insert(nil, let before) = sidebar.action {
                await store.moveFolder(id: payload.id, before: before)
            }
        default:
            break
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
        withAnimation {
            collapsedRaw = set.sorted().joined(separator: ",")
        }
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
