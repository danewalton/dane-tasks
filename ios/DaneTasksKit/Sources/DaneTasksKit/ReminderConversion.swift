import Foundation

/// The fields the importer reads from one Apple reminder. The app fills it
/// from EventKit, so this conversion can be tested without EventKit.
public struct ReminderSnapshot: Hashable, Sendable {
    /// `calendarItemIdentifier`.
    public var externalID: String
    public var title: String?
    public var notes: String?
    public var dueDateComponents: DateComponents?
    /// EventKit priority: 0 none, 1–4 high, 5 medium, 6–9 low.
    public var priority: Int

    public init(externalID: String, title: String?, notes: String?, dueDateComponents: DateComponents?, priority: Int) {
        self.externalID = externalID
        self.title = title
        self.notes = notes
        self.dueDateComponents = dueDateComponents
        self.priority = priority
    }
}

public enum ReminderConversion {
    /// Used when a reminder has no title, because DaneTasks tasks need one.
    public static let untitled = "Untitled Reminder"
    /// Hour used for reminders that have a due date but no time.
    public static let dateOnlyHour = 9

    public static func imported(_ reminder: ReminderSnapshot, defaultTimeZone: TimeZone) -> ImportedReminder {
        let title = reminder.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let notes = reminder.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let priority = priority(fromEventKit: reminder.priority)
        return ImportedReminder(
            externalID: reminder.externalID,
            title: title.isEmpty ? untitled : title,
            notes: notes.isEmpty ? nil : notes,
            dueAt: dueDate(from: reminder.dueDateComponents, defaultTimeZone: defaultTimeZone),
            priority: priority == Priority.none.rawValue ? nil : priority
        )
    }

    public static func priority(fromEventKit value: Int) -> Int {
        switch value {
        case 1...4: Priority.high.rawValue
        case 5: Priority.medium.rawValue
        case 6...9: Priority.low.rawValue
        default: Priority.none.rawValue
        }
    }

    /// Keeps an explicit time. A date with no time becomes 9 AM. Both use the
    /// reminder's own time zone, or `defaultTimeZone` (the iPhone's) if it has none.
    public static func dueDate(from components: DateComponents?, defaultTimeZone: TimeZone) -> Date? {
        guard let components, let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = components.timeZone ?? defaultTimeZone
        let hasTime = components.hour != nil
        var resolved = DateComponents()
        resolved.year = year
        resolved.month = month
        resolved.day = day
        resolved.hour = hasTime ? components.hour : dateOnlyHour
        resolved.minute = hasTime ? (components.minute ?? 0) : 0
        resolved.second = hasTime ? (components.second ?? 0) : 0
        return calendar.date(from: resolved)
    }
}

public struct ReminderImportProgress: Hashable, Sendable {
    public var total: Int
    public var sent: Int
    public var imported: Int
    public var skipped: Int

    public init(total: Int, sent: Int = 0, imported: Int = 0, skipped: Int = 0) {
        self.total = total
        self.sent = sent
        self.imported = imported
        self.skipped = skipped
    }
}

/// An import that stopped part way. Batches before the failure are saved on
/// the server; trying again skips them.
public struct ReminderImportFailure: Error, Hashable, Sendable {
    public var progress: ReminderImportProgress
    public var message: String
}
