import Foundation

// Read-only views of the state used by the screens, plus the local
// (optimistic) form of each queued change.

extension AppState {
    public var inbox: TaskList? {
        lists.first { $0.name == "Inbox" } ?? lists.first { $0.isInbox }
    }

    public var sortedLists: [TaskList] {
        let pinned = inbox?.id
        return lists.sorted {
            if ($0.id == pinned) != ($1.id == pinned) { return $0.id == pinned }
            return ($0.sortOrder, $0.createdAt, $0.id) < ($1.sortOrder, $1.createdAt, $1.id)
        }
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
        return items
            .compactMap { item -> (TaskItem, Date)? in
                guard !item.isCompleted, let date = item.todayDate(before: startOfTomorrow) else { return nil }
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
