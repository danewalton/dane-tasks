import Foundation

public enum WidgetList: String, Sendable {
    case today, inbox

    public var url: URL { URL(string: "danetasks://\(rawValue)")! }
}

/// Only fields used on the Home and Lock Screens. No notes, capture text, or credentials.
public struct WidgetTask: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let date: Date?
    public let dueAt: Date?
    public let isPending: Bool

    init(_ item: TaskItem) {
        id = item.id
        title = item.title
        date = item.todayDate(before: .distantFuture)
        dueAt = item.dueAt
        isPending = item.isPlaceholder
    }
}

public struct WidgetPage: Sendable {
    public let rows: [WidgetTask]
    public let count: Int
}

public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public let connectionID: UUID
    /// Also used by the share sheet. Older widget snapshots lack this field.
    public let inboxID: String?
    public let syncedAt: Date
    private let scheduled: [WidgetTask]
    private let inbox: [WidgetTask]
    private let inboxCount: Int
    public static let rowLimit = 6

    public init(state: AppState, connectionID: UUID, syncedAt: Date) {
        self.connectionID = connectionID
        self.syncedAt = syncedAt
        scheduled = state.scheduledItems(before: .distantFuture).map(WidgetTask.init)
        let queue = state.inboxItems()
        inboxID = state.inbox?.id
        inboxCount = queue.count
        inbox = queue.prefix(Self.rowLimit).map(WidgetTask.init)
    }

    public func shareInbox(for connection: UUID) throws -> String {
        guard connection == connectionID else { throw TaskEntryError.changedConnection }
        guard let inboxID, !inboxID.isEmpty else { throw TaskEntryError.missingInbox }
        return inboxID
    }

    public func page(for list: WidgetList, at now: Date, calendar: Calendar = .current) -> WidgetPage {
        switch list {
        case .inbox:
            return WidgetPage(rows: inbox, count: inboxCount)
        case .today:
            let tomorrow = SnoozeDates.tomorrowMorning(after: now, calendar: calendar, hour: 0)
            let today = scheduled.prefix { $0.date.map { $0 < tomorrow } == true }
            return WidgetPage(rows: Array(today.prefix(Self.rowLimit)), count: today.count)
        }
    }
}
