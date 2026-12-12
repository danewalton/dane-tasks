import Foundation

/// Today / Tomorrow / Next Week choices for due dates, used by the item editor
/// and by Reschedule on the Today screen.
enum QuickDate: String, CaseIterable, Identifiable {
    case today = "Today"
    case tomorrow = "Tomorrow"
    case nextWeek = "Next Week"

    var id: String { rawValue }

    private var dayOffset: Int {
        switch self {
        case .today: 0
        case .tomorrow: 1
        case .nextWeek: 7
        }
    }

    /// The date for this choice. It keeps the time of day of `existing` when that has
    /// one, and otherwise uses 9:00 AM. Today moves to the next full hour when the
    /// kept time has already passed.
    func date(from existing: Date?, now: Date, calendar: Calendar = .current) -> Date {
        let time = existing.flatMap { Self.timeOfDay(of: $0, calendar: calendar) }
        let day = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: now)) ?? now

        if self == .today {
            if let time,
               let kept = calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: day),
               kept > now {
                return kept
            }
            let nextHour = calendar.nextDate(
                after: now,
                matching: DateComponents(minute: 0, second: 0),
                matchingPolicy: .nextTime
            ) ?? now
            if calendar.isDate(nextHour, inSameDayAs: now) { return nextHour }
            return calendar.date(bySettingHour: 23, minute: 59, second: 0, of: now) ?? now
        }

        return calendar.date(
            bySettingHour: time?.hour ?? 9,
            minute: time?.minute ?? 0,
            second: 0,
            of: day
        ) ?? day
    }

    /// Whether `date` is on the day this choice points to.
    func matches(_ date: Date, now: Date, calendar: Calendar = .current) -> Bool {
        guard let day = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: now)) else {
            return false
        }
        return calendar.isDate(date, inSameDayAs: day)
    }

    /// Midnight means "no time of day".
    private static func timeOfDay(of date: Date, calendar: Calendar) -> (hour: Int, minute: Int)? {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        return hour == 0 && minute == 0 ? nil : (hour, minute)
    }
}
