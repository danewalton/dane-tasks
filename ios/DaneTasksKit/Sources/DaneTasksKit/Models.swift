import Foundation

// Codable models for the objects in docs/architecture.md.
//
// Field names match the database columns. Encoding writes nullable fields as
// `null` instead of leaving them out, matching the server's JSON. Decoding is a
// little lenient: nullable fields may be missing, and fields with a database
// default (`notes`, `priority`, `sort_order`) fall back to that default.

/// One level of grouping for custom lists. Folders share the top-level order with lists.
public struct TaskFolder: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var sortOrder: Int
    public var createdAt: Date

    public init(id: String, name: String, sortOrder: Int = 0, createdAt: Date) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name
        case sortOrder = "sort_order"
        case createdAt = "created_at"
    }
}

public struct TaskList: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var color: String?
    public var icon: String?
    public var sortOrder: Int
    public var createdAt: Date
    /// The folder holding this list, or nil at the top level. Missing in old caches.
    public var folderID: String?

    public init(
        id: String,
        name: String,
        color: String? = nil,
        icon: String? = nil,
        sortOrder: Int = 0,
        createdAt: Date,
        folderID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.icon = icon
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.folderID = folderID
    }

    enum CodingKeys: String, CodingKey {
        case id, name, color, icon
        case sortOrder = "sort_order"
        case createdAt = "created_at"
        case folderID = "folder_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        folderID = try c.decodeIfPresent(String.self, forKey: .folderID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(color, forKey: .color)
        try c.encode(icon, forKey: .icon)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(folderID, forKey: .folderID)
    }

    /// The server seeds a list named `Inbox` that cannot be deleted.
    public var isInbox: Bool { name.caseInsensitiveCompare("Inbox") == .orderedSame }
}

public struct TaskSection: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var listID: String
    public var name: String
    public var sortOrder: Int
    public var createdAt: Date

    public init(id: String, listID: String, name: String, sortOrder: Int = 0, createdAt: Date) {
        self.id = id
        self.listID = listID
        self.name = name
        self.sortOrder = sortOrder
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name
        case listID = "list_id"
        case sortOrder = "sort_order"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        listID = try c.decode(String.self, forKey: .listID)
        name = try c.decode(String.self, forKey: .name)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(listID, forKey: .listID)
        try c.encode(name, forKey: .name)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

public enum TaskRecurrence: String, CaseIterable, Codable, Hashable, Sendable {
    case daily, weekdays, weekly, monthly

    public var label: String { rawValue.capitalized }
}

public struct Subtask: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public var title: String
    public var completed: Bool
}

public struct TaskItem: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var listID: String
    public var sectionID: String?
    public var title: String
    public var notes: String
    public var rawInput: String?
    public var dueAt: Date?
    public var remindAt: Date?
    public var recurrence: TaskRecurrence?
    /// 0 = none, 1 = low, 2 = medium, 3 = high.
    public var priority: Int
    public var sortOrder: Int
    public var completedAt: Date?
    public var notifiedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        listID: String,
        sectionID: String? = nil,
        title: String,
        notes: String = "",
        rawInput: String? = nil,
        dueAt: Date? = nil,
        remindAt: Date? = nil,
        recurrence: TaskRecurrence? = nil,
        priority: Int = 0,
        sortOrder: Int = 0,
        completedAt: Date? = nil,
        notifiedAt: Date? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.listID = listID
        self.sectionID = sectionID
        self.title = title
        self.notes = notes
        self.rawInput = rawInput
        self.dueAt = dueAt
        self.remindAt = remindAt
        self.recurrence = recurrence
        self.priority = priority
        self.sortOrder = sortOrder
        self.completedAt = completedAt
        self.notifiedAt = notifiedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, title, notes, priority, recurrence
        case listID = "list_id"
        case sectionID = "section_id"
        case rawInput = "raw_input"
        case dueAt = "due_at"
        case remindAt = "remind_at"
        case sortOrder = "sort_order"
        case completedAt = "completed_at"
        case notifiedAt = "notified_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        listID = try c.decode(String.self, forKey: .listID)
        sectionID = try c.decodeIfPresent(String.self, forKey: .sectionID)
        title = try c.decode(String.self, forKey: .title)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        rawInput = try c.decodeIfPresent(String.self, forKey: .rawInput)
        dueAt = try c.decodeIfPresent(Date.self, forKey: .dueAt)
        remindAt = try c.decodeIfPresent(Date.self, forKey: .remindAt)
        recurrence = try c.decodeIfPresent(TaskRecurrence.self, forKey: .recurrence)
        priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        notifiedAt = try c.decodeIfPresent(Date.self, forKey: .notifiedAt)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(listID, forKey: .listID)
        try c.encode(sectionID, forKey: .sectionID)
        try c.encode(title, forKey: .title)
        try c.encode(notes, forKey: .notes)
        try c.encode(rawInput, forKey: .rawInput)
        try c.encode(dueAt, forKey: .dueAt)
        try c.encode(remindAt, forKey: .remindAt)
        try c.encode(recurrence, forKey: .recurrence)
        try c.encode(priority, forKey: .priority)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encode(completedAt, forKey: .completedAt)
        try c.encode(notifiedAt, forKey: .notifiedAt)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    public var isCompleted: Bool { completedAt != nil }

    /// A local stand-in for a capture that is still waiting in the outbox.
    public var isPlaceholder: Bool { id.hasPrefix(TaskItem.placeholderPrefix) }

    static let placeholderPrefix = "local-"
}

public enum Priority: Int, CaseIterable, Identifiable, Sendable {
    case none = 0, low, medium, high

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .none: "None"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    /// Short marker for list rows, like Apple Reminders: "!", "!!", "!!!".
    public var marker: String { String(repeating: "!", count: rawValue) }
}

/// Response of `GET /api/state`, also the shape of the on-disk cache.
public struct AppState: Codable, Hashable, Sendable {
    public var folders: [TaskFolder]
    public var lists: [TaskList]
    public var sections: [TaskSection]
    public var items: [TaskItem]
    public var serverTime: Date

    public init(
        folders: [TaskFolder] = [],
        lists: [TaskList] = [],
        sections: [TaskSection] = [],
        items: [TaskItem] = [],
        serverTime: Date
    ) {
        self.folders = folders
        self.lists = lists
        self.sections = sections
        self.items = items
        self.serverTime = serverTime
    }

    public static let empty = AppState(serverTime: Date(timeIntervalSince1970: 0))

    enum CodingKeys: String, CodingKey {
        case folders, lists, sections, items
        case serverTime = "server_time"
    }

    /// Caches and servers from before folders have no `folders` key.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folders = try c.decodeIfPresent([TaskFolder].self, forKey: .folders) ?? []
        lists = try c.decode([TaskList].self, forKey: .lists)
        sections = try c.decode([TaskSection].self, forKey: .sections)
        items = try c.decode([TaskItem].self, forKey: .items)
        serverTime = try c.decode(Date.self, forKey: .serverTime)
    }
}
