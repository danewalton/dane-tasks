import Foundation

public struct ItemSearchResponse: Codable, Hashable, Sendable {
    public var items: [TaskItem]

    public init(items: [TaskItem]) {
        self.items = items
    }
}

// Request and response bodies from docs/architecture.md section 3.

public struct CaptureRequest: Codable, Hashable, Sendable {
    public var text: String
    /// IANA time zone, for example `America/Los_Angeles`.
    public var timezone: String
    /// Where the text came from: `ios`, `cli`, and so on.
    public var source: String
    /// Items returned by the optional preview flow. Nil keeps standard capture behavior.
    public var previewItems: [CapturePreviewItem]?

    public init(text: String, timezone: String, source: String, previewItems: [CapturePreviewItem]? = nil) {
        self.text = text
        self.timezone = timezone
        self.source = source
        self.previewItems = previewItems
    }

    enum CodingKeys: String, CodingKey {
        case text, timezone, source
        case previewItems = "preview_items"
    }
}

public struct CapturePreviewItem: Codable, Hashable, Sendable {
    public var listID: String
    public var sectionID: String?
    public var title: String
    public var notes: String
    public var dueAt: Date?
    public var remindAt: Date?
    public var recurrence: TaskRecurrence?
    public var priority: Int

    public init(
        listID: String,
        sectionID: String?,
        title: String,
        notes: String,
        dueAt: Date?,
        remindAt: Date?,
        recurrence: TaskRecurrence?,
        priority: Int
    ) {
        self.listID = listID
        self.sectionID = sectionID
        self.title = title
        self.notes = notes
        self.dueAt = dueAt
        self.remindAt = remindAt
        self.recurrence = recurrence
        self.priority = priority
    }

    enum CodingKeys: String, CodingKey {
        case title, notes, recurrence, priority
        case listID = "list_id"
        case sectionID = "section_id"
        case dueAt = "due_at"
        case remindAt = "remind_at"
    }
}

public struct CapturePreviewResponse: Codable, Hashable, Sendable {
    public var items: [CapturePreviewItem]
    public var warning: String?
}

public struct CaptureResponse: Codable, Hashable, Sendable {
    public var items: [TaskItem]
    /// Present only when the LLM parse failed and the text was saved as one Inbox item.
    public var warning: String?

    public init(items: [TaskItem], warning: String? = nil) {
        self.items = items
        self.warning = warning
    }
}

/// Body of `POST /api/items/:id/snooze`.
public enum SnoozeRequest: Codable, Hashable, Sendable {
    /// `{ "minutes": 60 }`
    case minutes(Int)
    /// `{ "until": "<RFC 3339>" }`. Kept as text so a local offset such as
    /// `-08:00` is sent exactly as built.
    case until(String)

    public static let oneHour = SnoozeRequest.minutes(60)

    enum CodingKeys: String, CodingKey {
        case minutes, until
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let minutes = try c.decodeIfPresent(Int.self, forKey: .minutes) {
            self = .minutes(minutes)
        } else {
            self = .until(try c.decode(String.self, forKey: .until))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .minutes(let minutes): try c.encode(minutes, forKey: .minutes)
        case .until(let until): try c.encode(until, forKey: .until)
        }
    }

    /// The `remind_at` the server should end up with, used for optimistic updates.
    public func remindAt(now: Date) -> Date? {
        switch self {
        case .minutes(let minutes): now.addingTimeInterval(TimeInterval(minutes * 60))
        case .until(let until): RFC3339.parse(until)
        }
    }
}

public enum DeviceEnvironment: String, Codable, Hashable, Sendable {
    case sandbox
    case production
}

public struct DeviceRegistration: Codable, Hashable, Sendable {
    /// Hex-encoded APNs device token.
    public var token: String
    public var environment: DeviceEnvironment

    public init(token: String, environment: DeviceEnvironment) {
        self.token = token
        self.environment = environment
    }
}

public enum DeviceToken {
    /// Lowercase hex, the form APNs and the server expect.
    public static func hexString(from token: Data) -> String {
        token.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 16 ? "0" + hex : hex
        }.joined()
    }
}

public struct TestPushResult: Codable, Hashable, Sendable {
    public var sent: Int
    public var failed: Int
    /// Stale tokens that Apple rejected and the server deleted.
    public var removed: Int

    public init(sent: Int, failed: Int, removed: Int) {
        self.sent = sent
        self.failed = failed
        self.removed = removed
    }
}

public struct APIErrorBody: Codable, Hashable, Sendable {
    public struct Detail: Codable, Hashable, Sendable {
        public var code: String
        public var message: String
    }

    public var error: Detail
}

public struct HealthStatus: Codable, Hashable, Sendable {
    public var status: String
}

// MARK: - Create and update bodies

/// A change to a nullable field in a PATCH body. `.clear` sends `null`;
/// `.unchanged` leaves the key out so the server keeps the current value.
public enum NullableChange<Value: Hashable & Sendable>: Hashable, Sendable {
    case unchanged
    case set(Value)
    case clear

    public init(_ value: Value?) {
        self = value.map(NullableChange.set) ?? .clear
    }

    func apply(to current: Value?) -> Value? {
        switch self {
        case .unchanged: current
        case .set(let value): value
        case .clear: nil
        }
    }
}

extension KeyedEncodingContainer {
    mutating func encode<Value: Encodable>(_ change: NullableChange<Value>, forKey key: Key) throws {
        switch change {
        case .unchanged: break
        case .set(let value): try encode(value, forKey: key)
        case .clear: try encodeNil(forKey: key)
        }
    }
}

public struct NewFolder: Encodable, Hashable, Sendable {
    public var name: String
    public var sortOrder: Int?

    public init(name: String, sortOrder: Int? = nil) {
        self.name = name
        self.sortOrder = sortOrder
    }

    enum CodingKeys: String, CodingKey {
        case name
        case sortOrder = "sort_order"
    }
}

public struct FolderUpdate: Encodable, Hashable, Sendable {
    public var name: String?
    public var sortOrder: Int?

    public init(name: String? = nil, sortOrder: Int? = nil) {
        self.name = name
        self.sortOrder = sortOrder
    }

    enum CodingKeys: String, CodingKey {
        case name
        case sortOrder = "sort_order"
    }
}

public struct NewList: Encodable, Hashable, Sendable {
    public var name: String
    public var color: String?
    public var icon: String?
    public var sortOrder: Int?
    public var folderID: String?

    public init(name: String, color: String? = nil, icon: String? = nil, sortOrder: Int? = nil, folderID: String? = nil) {
        self.name = name
        self.color = color
        self.icon = icon
        self.sortOrder = sortOrder
        self.folderID = folderID
    }

    enum CodingKeys: String, CodingKey {
        case name, color, icon
        case sortOrder = "sort_order"
        case folderID = "folder_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(color, forKey: .color)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        try c.encodeIfPresent(folderID, forKey: .folderID)
    }
}

public struct ListUpdate: Encodable, Hashable, Sendable {
    public var name: String?
    public var color: NullableChange<String>
    public var icon: NullableChange<String>
    public var sortOrder: Int?
    /// `.clear` moves the list out of its folder to the top level.
    public var folderID: NullableChange<String>

    public init(
        name: String? = nil,
        color: NullableChange<String> = .unchanged,
        icon: NullableChange<String> = .unchanged,
        sortOrder: Int? = nil,
        folderID: NullableChange<String> = .unchanged
    ) {
        self.name = name
        self.color = color
        self.icon = icon
        self.sortOrder = sortOrder
        self.folderID = folderID
    }

    enum CodingKeys: String, CodingKey {
        case name, color, icon
        case sortOrder = "sort_order"
        case folderID = "folder_id"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(color, forKey: .color)
        try c.encode(icon, forKey: .icon)
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        try c.encode(folderID, forKey: .folderID)
    }
}

public struct NewSection: Encodable, Hashable, Sendable {
    public var listID: String
    public var name: String
    public var sortOrder: Int?

    public init(listID: String, name: String, sortOrder: Int? = nil) {
        self.listID = listID
        self.name = name
        self.sortOrder = sortOrder
    }

    enum CodingKeys: String, CodingKey {
        case name
        case listID = "list_id"
        case sortOrder = "sort_order"
    }
}

public struct SectionUpdate: Encodable, Hashable, Sendable {
    public var name: String?
    public var sortOrder: Int?

    public init(name: String? = nil, sortOrder: Int? = nil) {
        self.name = name
        self.sortOrder = sortOrder
    }

    enum CodingKeys: String, CodingKey {
        case name
        case sortOrder = "sort_order"
    }
}

public struct NewItem: Encodable, Hashable, Sendable {
    public var listID: String
    public var sectionID: String?
    public var title: String
    public var notes: String?
    public var dueAt: Date?
    public var remindAt: Date?
    public var recurrence: TaskRecurrence?
    public var priority: Int?

    public init(
        listID: String,
        sectionID: String? = nil,
        title: String,
        notes: String? = nil,
        dueAt: Date? = nil,
        remindAt: Date? = nil,
        recurrence: TaskRecurrence? = nil,
        priority: Int? = nil
    ) {
        self.listID = listID
        self.sectionID = sectionID
        self.title = title
        self.notes = notes
        self.dueAt = dueAt
        self.remindAt = remindAt
        self.recurrence = recurrence
        self.priority = priority
    }

    enum CodingKeys: String, CodingKey {
        case title, notes, priority, recurrence
        case listID = "list_id"
        case sectionID = "section_id"
        case dueAt = "due_at"
        case remindAt = "remind_at"
    }
}

/// Body of `PATCH /api/items/:id`. Only fields that are set are sent.
public struct ItemUpdate: Encodable, Hashable, Sendable {
    public var title: String?
    public var notes: String?
    public var listID: String?
    public var sectionID: NullableChange<String>
    public var dueAt: NullableChange<Date>
    public var remindAt: NullableChange<Date>
    public var recurrence: NullableChange<TaskRecurrence>
    public var priority: Int?
    public var sortOrder: Int?
    public var completedAt: NullableChange<Date>

    public init(
        title: String? = nil,
        notes: String? = nil,
        listID: String? = nil,
        sectionID: NullableChange<String> = .unchanged,
        dueAt: NullableChange<Date> = .unchanged,
        remindAt: NullableChange<Date> = .unchanged,
        recurrence: NullableChange<TaskRecurrence> = .unchanged,
        priority: Int? = nil,
        sortOrder: Int? = nil,
        completedAt: NullableChange<Date> = .unchanged
    ) {
        self.title = title
        self.notes = notes
        self.listID = listID
        self.sectionID = sectionID
        self.dueAt = dueAt
        self.remindAt = remindAt
        self.recurrence = recurrence
        self.priority = priority
        self.sortOrder = sortOrder
        self.completedAt = completedAt
    }

    /// The fields that differ between `original` and `edited`, or nil if none do.
    public init?(from original: TaskItem, to edited: TaskItem) {
        self.init()
        if edited.title != original.title { title = edited.title }
        if edited.notes != original.notes { notes = edited.notes }
        if edited.listID != original.listID { listID = edited.listID }
        if edited.sectionID != original.sectionID { sectionID = NullableChange(edited.sectionID) }
        if edited.dueAt != original.dueAt { dueAt = NullableChange(edited.dueAt) }
        if edited.remindAt != original.remindAt { remindAt = NullableChange(edited.remindAt) }
        if edited.recurrence != original.recurrence { recurrence = NullableChange(edited.recurrence) }
        if edited.priority != original.priority { priority = edited.priority }
        if edited.sortOrder != original.sortOrder { sortOrder = edited.sortOrder }
        if edited.completedAt != original.completedAt { completedAt = NullableChange(edited.completedAt) }
        if self == ItemUpdate() { return nil }
    }

    enum CodingKeys: String, CodingKey {
        case title, notes, priority, recurrence
        case listID = "list_id"
        case sectionID = "section_id"
        case dueAt = "due_at"
        case remindAt = "remind_at"
        case sortOrder = "sort_order"
        case completedAt = "completed_at"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(notes, forKey: .notes)
        try c.encodeIfPresent(listID, forKey: .listID)
        try c.encode(sectionID, forKey: .sectionID)
        try c.encode(dueAt, forKey: .dueAt)
        try c.encode(remindAt, forKey: .remindAt)
        try c.encode(recurrence, forKey: .recurrence)
        try c.encodeIfPresent(priority, forKey: .priority)
        try c.encodeIfPresent(sortOrder, forKey: .sortOrder)
        try c.encode(completedAt, forKey: .completedAt)
    }

    /// The item as the server should return it, for optimistic updates.
    public func applied(to item: TaskItem, now: Date) -> TaskItem {
        var result = item
        if let title { result.title = title }
        if let notes { result.notes = notes }
        if let listID { result.listID = listID }
        result.sectionID = sectionID.apply(to: item.sectionID)
        result.dueAt = dueAt.apply(to: item.dueAt)
        let newRemindAt = remindAt.apply(to: item.remindAt)
        // Server rule: a new remind_at clears notified_at so the reminder fires again.
        if newRemindAt != item.remindAt, newRemindAt != nil { result.notifiedAt = nil }
        result.remindAt = newRemindAt
        result.recurrence = recurrence.apply(to: item.recurrence)
        if let priority { result.priority = priority }
        if let sortOrder { result.sortOrder = sortOrder }
        result.completedAt = completedAt.apply(to: item.completedAt)
        result.updatedAt = now
        return result
    }
}

public struct SubtaskUpdate: Encodable, Hashable, Sendable {
    public var title: String?
    public var completed: Bool?

    public init(title: String? = nil, completed: Bool? = nil) {
        self.title = title
        self.completed = completed
    }
}

// MARK: - Apple Reminders import

/// Body of `POST /api/imports/reminders`. At most `maxReminders` per request.
public struct ImportRemindersRequest: Encodable, Hashable, Sendable {
    public static let maxReminders = 100

    public var installationID: String
    public var reminders: [ImportedReminder]

    public init(installationID: String, reminders: [ImportedReminder]) {
        self.installationID = installationID
        self.reminders = reminders
    }

    enum CodingKeys: String, CodingKey {
        case reminders
        case installationID = "installation_id"
    }
}

/// One Apple reminder, already converted to DaneTasks fields.
public struct ImportedReminder: Encodable, Hashable, Sendable {
    /// The Apple item ID (`calendarItemIdentifier`).
    public var externalID: String
    public var title: String
    public var notes: String?
    public var dueAt: Date?
    public var priority: Int?

    public init(externalID: String, title: String, notes: String? = nil, dueAt: Date? = nil, priority: Int? = nil) {
        self.externalID = externalID
        self.title = title
        self.notes = notes
        self.dueAt = dueAt
        self.priority = priority
    }

    enum CodingKeys: String, CodingKey {
        case title, notes, priority
        case externalID = "external_id"
        case dueAt = "due_at"
    }
}

public struct ImportRemindersResponse: Codable, Hashable, Sendable {
    public var imported: Int
    public var skipped: Int
    /// The tasks created by this request.
    public var items: [TaskItem]

    public init(imported: Int, skipped: Int, items: [TaskItem]) {
        self.imported = imported
        self.skipped = skipped
        self.items = items
    }
}
