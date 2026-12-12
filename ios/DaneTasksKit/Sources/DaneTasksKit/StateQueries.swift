import Foundation

// Read-only views of the state used by the screens, plus the local
// (optimistic) form of each queued change.

extension AppState {
    public var inbox: TaskList? {
        lists.first { $0.name == "Inbox" } ?? lists.first { $0.isInbox }
    }

    /// Every list in sidebar order: Inbox first, then the top level with each
    /// folder's lists at the folder's place.
    public var sortedLists: [TaskList] {
        var result = inbox.map { [$0] } ?? []
        for entry in sidebarEntries {
            switch entry {
            case .folder(let folder): result += lists(inFolder: folder.id)
            case .list(let list): result.append(list)
            }
        }
        return result
    }

    public func folder(id: String) -> TaskFolder? {
        folders.first { $0.id == id }
    }

    /// The folder a list is shown in, or nil at the top level. A list whose
    /// folder is missing locally shows at the top level so it never disappears.
    public func effectiveFolderID(of list: TaskList) -> String? {
        guard !list.isInbox, let id = list.folderID, folder(id: id) != nil else { return nil }
        return id
    }

    /// Folders and top-level custom lists mixed in one order. Inbox is pinned
    /// separately and is not included.
    public var sidebarEntries: [SidebarEntry] {
        let inboxID = inbox?.id
        let entries = folders.map(SidebarEntry.folder)
            + lists.filter { $0.id != inboxID && effectiveFolderID(of: $0) == nil }.map(SidebarEntry.list)
        return entries.sorted { $0.rank < $1.rank }
    }

    public func lists(inFolder folderID: String) -> [TaskList] {
        let inboxID = inbox?.id
        return lists
            .filter { $0.id != inboxID && effectiveFolderID(of: $0) == folderID }
            .sorted { ($0.sortOrder, $0.createdAt, $0.id) < ($1.sortOrder, $1.createdAt, $1.id) }
    }

    /// Inbox items as one queue. Inbox has no sections, so any old section ID is ignored.
    public func inboxItems(includeCompleted: Bool = false) -> [TaskItem] {
        guard let inboxID = inbox?.id else { return [] }
        return items
            .filter { $0.listID == inboxID && (includeCompleted || !$0.isCompleted) }
            .sorted(by: TaskItem.listOrder)
    }

    /// Lists a task can move to, grouped for a picker in sidebar order.
    /// Neighbouring top-level lists share one group with no folder. Folders
    /// are headings only; empty folders and `excluding` are left out.
    public func destinationGroups(excluding excludedID: String? = nil) -> [DestinationGroup] {
        var groups: [DestinationGroup] = []
        for entry in sidebarEntries {
            switch entry {
            case .folder(let folder):
                let members = lists(inFolder: folder.id).filter { $0.id != excludedID }
                if !members.isEmpty { groups.append(DestinationGroup(folder: folder, lists: members)) }
            case .list(let list):
                guard list.id != excludedID else { continue }
                if let last = groups.indices.last, groups[last].folder == nil {
                    groups[last].lists.append(list)
                } else {
                    groups.append(DestinationGroup(folder: nil, lists: [list]))
                }
            }
        }
        return groups
    }

    public func list(id: String) -> TaskList? {
        lists.first { $0.id == id }
    }

    public func section(id: String) -> TaskSection? {
        sections.first { $0.id == id }
    }

    public func item(id: String) -> TaskItem? {
        items.first { $0.id == id }
    }

    public func sections(inList listID: String) -> [TaskSection] {
        sections
            .filter { $0.listID == listID }
            .sorted { ($0.sortOrder, $0.name) < ($1.sortOrder, $1.name) }
    }

    /// Items shown under `sectionID` in a list, or the unsectioned items when
    /// `sectionID` is nil. An item whose section is missing locally (or belongs
    /// to another list) shows as unsectioned so it never disappears.
    public func items(inList listID: String, section sectionID: String?, includeCompleted: Bool = false) -> [TaskItem] {
        let validSections = Set(sections(inList: listID).map(\.id))
        return items
            .filter { item in
                guard item.listID == listID, includeCompleted || !item.isCompleted else { return false }
                let effectiveSection = item.sectionID.flatMap { validSections.contains($0) ? $0 : nil }
                return effectiveSection == sectionID
            }
            .sorted(by: TaskItem.listOrder)
    }

    public func openCount(listID: String) -> Int {
        items.lazy.filter { $0.listID == listID && !$0.isCompleted }.count
    }

    /// Absolute icon badge: due before the next local midnight, not reminders.
    public func dueBadgeCount(now: Date, calendar: Calendar = .current) -> Int {
        let tomorrow = SnoozeDates.tomorrowMorning(after: now, calendar: calendar, hour: 0)
        return Set(items.lazy.filter {
            !$0.isCompleted && $0.dueAt.map { $0 < tomorrow } == true
        }.map(\.id)).count
    }

    /// Open items that are overdue, due today, or have a reminder today,
    /// earliest first. "Today" is the local day in `calendar.timeZone`.
    public func todayItems(now: Date, calendar: Calendar) -> [TaskItem] {
        let startOfTomorrow = SnoozeDates.tomorrowMorning(after: now, calendar: calendar, hour: 0)
        return scheduledItems(before: startOfTomorrow)
    }

    func scheduledItems(before cutoff: Date) -> [TaskItem] {
        return items
            .compactMap { item -> (TaskItem, Date)? in
                guard !item.isCompleted, let date = item.todayDate(before: cutoff) else { return nil }
                return (item, date)
            }
            .sorted { ($0.1, $0.0.title) < ($1.1, $1.0.title) }
            .map(\.0)
    }

    /// Applies a queued change locally so the screen shows it before the server confirms.
    public mutating func applyOptimistically(_ mutation: PendingMutation, now: Date) {
        switch mutation {
        case .complete(let itemID):
            updateItem(id: itemID) { item in
                if item.completedAt == nil { item.completedAt = now }
                item.updatedAt = now
            }
        case .snooze(let itemID, let request):
            guard let remindAt = request.remindAt(now: now) else { return }
            updateItem(id: itemID) { item in
                item.remindAt = remindAt
                item.notifiedAt = nil
                item.updatedAt = now
            }
        case .capture(let request, let placeholderID):
            guard item(id: placeholderID) == nil, let inbox else { return }
            let lastOrder = items.filter { $0.listID == inbox.id }.map(\.sortOrder).max() ?? 0
            items.append(TaskItem(
                id: placeholderID,
                listID: inbox.id,
                title: request.text,
                rawInput: request.text,
                sortOrder: lastOrder + 1,
                createdAt: now,
                updatedAt: now
            ))
        }
    }

    public mutating func upsert(_ item: TaskItem) {
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            items[index] = item
        } else {
            items.append(item)
        }
    }

    /// The server's folder delete: the folder's lists take its top-level place
    /// in their order, and the whole top level is re-ranked `index - count`.
    public mutating func removeFolderKeepingLists(id: String) {
        guard folder(id: id) != nil else { return }
        let members = lists(inFolder: id).map(\.id)
        var sequence: [String] = []
        for entry in sidebarEntries {
            if case .folder(let folder) = entry, folder.id == id {
                sequence += members
            } else {
                sequence.append(entry.entityID)
            }
        }
        folders.removeAll { $0.id == id }
        for (index, entityID) in sequence.enumerated() {
            let rank = index - sequence.count
            if let i = folders.firstIndex(where: { $0.id == entityID }) {
                folders[i].sortOrder = rank
            } else if let i = lists.firstIndex(where: { $0.id == entityID }) {
                lists[i].sortOrder = rank
                lists[i].folderID = nil
            }
        }
    }

    @discardableResult
    public mutating func removeItem(id: String) -> TaskItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        return items.remove(at: index)
    }

    private mutating func updateItem(id: String, _ change: (inout TaskItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }
}

/// One top-level row in the Lists sidebar.
public enum SidebarEntry: Hashable, Identifiable, Sendable {
    case folder(TaskFolder)
    case list(TaskList)

    /// The folder or list ID, as used for `before` when reordering.
    public var entityID: String {
        switch self {
        case .folder(let folder): folder.id
        case .list(let list): list.id
        }
    }

    public var id: String {
        switch self {
        case .folder(let folder): "folder:\(folder.id)"
        case .list(let list): "list:\(list.id)"
        }
    }

    /// The server's top-level order: sort_order, then created_at, then ID.
    var rank: Rank {
        switch self {
        case .folder(let folder): Rank(sortOrder: folder.sortOrder, createdAt: folder.createdAt, id: folder.id)
        case .list(let list): Rank(sortOrder: list.sortOrder, createdAt: list.createdAt, id: list.id)
        }
    }

    struct Rank: Comparable {
        let sortOrder: Int
        let createdAt: Date
        let id: String

        static func < (a: Rank, b: Rank) -> Bool {
            (a.sortOrder, a.createdAt, a.id) < (b.sortOrder, b.createdAt, b.id)
        }
    }
}

public struct DestinationGroup: Hashable, Identifiable, Sendable {
    public var folder: TaskFolder?
    public var lists: [TaskList]

    public var id: String { folder.map { "folder:\($0.id)" } ?? "top:\(lists.first?.id ?? "")" }
}

extension TaskItem {
    /// The date that puts this item on the Today screen: the earlier of
    /// `due_at` and `remind_at` that falls before `startOfTomorrow`.
    public func todayDate(before startOfTomorrow: Date) -> Date? {
        [dueAt, remindAt].compactMap { $0 }.filter { $0 < startOfTomorrow }.min()
    }

    public func isOverdue(now: Date) -> Bool {
        guard !isCompleted, let dueAt else { return false }
        return dueAt < now
    }

    static func listOrder(_ a: TaskItem, _ b: TaskItem) -> Bool {
        if a.isCompleted != b.isCompleted { return !a.isCompleted }
        if a.sortOrder != b.sortOrder { return a.sortOrder < b.sortOrder }
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.id < b.id
    }
}
