import Foundation

/// A digest is one notification. Its numbered buttons address the IDs that were actually
/// displayed, not the current order of the Today screen.
public enum DigestNotification {
    public static let actionLimit = 4
    public static func category(count: Int) -> String { "DAILY_DIGEST_\(count)" }
    public static func doneIdentifier(number: Int) -> String { "DIGEST_DONE_\(number)" }

    public static func itemIDs(category: String, userInfo: [AnyHashable: Any]) -> [String]? {
        guard let ids = userInfo["digest_item_ids"] as? [String],
              ids.count <= actionLimit, ids.allSatisfy({ !$0.isEmpty }),
              category == self.category(count: ids.count) else { return nil }
        return ids
    }

    public static func itemID(for action: String, in ids: [String]) -> String? {
        ids.indices.first { doneIdentifier(number: $0 + 1) == action }.map { ids[$0] }
    }
}

/// Values shared between the server's APNs payload and the app's notification handling.
public enum ReminderNotification {
    public static let categoryIdentifier = "REMINDER_ACTIONS"
    public static let itemIDKey = "item_id"

    /// Reads `item_id` from a push payload's `userInfo`.
    public static func itemID(from userInfo: [AnyHashable: Any]) -> String? {
        guard let value = userInfo[itemIDKey] as? String, !value.isEmpty else { return nil }
        return value
    }
}

/// Buttons in the `REMINDER_ACTIONS` notification category.
public enum ReminderAction: String, CaseIterable, Sendable {
    case complete = "COMPLETE"
    case snoozeOneHour = "SNOOZE_1H"
    case snoozeTomorrow = "SNOOZE_TOMORROW"

    public var title: String {
        switch self {
        case .complete: "Complete"
        case .snoozeOneHour: "Snooze 1 Hour"
        case .snoozeTomorrow: "Tomorrow 9 AM"
        }
    }

    /// The API call this button makes. `calendar` supplies the local time zone
    /// for "tomorrow 09:00".
    public func mutation(itemID: String, now: Date, calendar: Calendar) -> PendingMutation {
        switch self {
        case .complete:
            .complete(itemID: itemID)
        case .snoozeOneHour:
            .snooze(itemID: itemID, request: .oneHour)
        case .snoozeTomorrow:
            .snooze(itemID: itemID, request: SnoozeDates.tomorrowMorningRequest(now: now, calendar: calendar))
        }
    }
}

public enum SnoozeDates {
    /// 09:00 on the next calendar day in `calendar.timeZone`.
    ///
    /// Built from calendar fields, not by adding 24 hours, so it stays at 09:00
    /// across daylight saving changes.
    public static func tomorrowMorning(after now: Date, calendar: Calendar, hour: Int = 9) -> Date {
        let today = calendar.dateComponents([.year, .month, .day], from: now)
        var components = DateComponents()
        components.year = today.year
        components.month = today.month
        components.day = (today.day ?? 1) + 1
        components.hour = hour
        components.minute = 0
        components.second = 0
        // `Calendar` rolls day 32 into the next month.
        return calendar.date(from: components) ?? now.addingTimeInterval(24 * 3600)
    }

    /// `{ "until": "<tomorrow 09:00 local with offset>" }`, for example
    /// `2026-12-10T09:00:00-08:00`.
    public static func tomorrowMorningRequest(now: Date, calendar: Calendar) -> SnoozeRequest {
        let date = tomorrowMorning(after: now, calendar: calendar)
        return .until(RFC3339.string(from: date, timeZone: calendar.timeZone))
    }
}
