import Foundation

extension AppState {
    /// Example data for SwiftUI previews. Dates are relative to `now`.
    public static func sample(now: Date = Date()) -> AppState {
        let created = now.addingTimeInterval(-3 * 86_400)
        let inbox = TaskList(id: "01JF0SAMPLE0000000000INBOX", name: "Inbox", sortOrder: 0, createdAt: created)
        let groceries = TaskList(id: "01JF0SAMPLE00000000GROCERY", name: "Groceries", color: "green", icon: "cart", sortOrder: 1, createdAt: created)
        let work = TaskList(id: "01JF0SAMPLE0000000000WORK0", name: "Work", color: "blue", icon: "briefcase", sortOrder: 2, createdAt: created)
        let dairy = TaskSection(id: "01JF0SAMPLE000000000DAIRY0", listID: groceries.id, name: "Dairy", sortOrder: 0, createdAt: created)
        let produce = TaskSection(id: "01JF0SAMPLE00000000PRODUCE", listID: groceries.id, name: "Produce", sortOrder: 1, createdAt: created)

        func item(_ id: String, _ list: TaskList, _ section: TaskSection? = nil, _ title: String,
                  due: TimeInterval? = nil, remind: TimeInterval? = nil, priority: Int = 0, order: Int) -> TaskItem {
            TaskItem(
                id: id, listID: list.id, sectionID: section?.id, title: title,
                dueAt: due.map(now.addingTimeInterval), remindAt: remind.map(now.addingTimeInterval),
                priority: priority, sortOrder: order, createdAt: created, updatedAt: created
            )
        }

        return AppState(
            lists: [inbox, groceries, work],
            sections: [dairy, produce],
            items: [
                item("01JF0SAMPLE0000000000ITEM1", inbox, nil, "Call dentist", remind: 2 * 3600, priority: 2, order: 0),
                item("01JF0SAMPLE0000000000ITEM2", inbox, nil, "Renew passport", due: -86_400, order: 1),
                item("01JF0SAMPLE0000000000ITEM3", groceries, nil, "Coffee beans", order: 0),
                item("01JF0SAMPLE0000000000ITEM4", groceries, dairy, "Milk", order: 0),
                item("01JF0SAMPLE0000000000ITEM5", groceries, dairy, "Eggs", order: 1),
                item("01JF0SAMPLE0000000000ITEM6", groceries, produce, "Spinach", order: 0),
                item("01JF0SAMPLE0000000000ITEM7", work, nil, "Send weekly report", due: 4 * 3600, priority: 3, order: 0),
            ],
            serverTime: now
        )
    }
}
