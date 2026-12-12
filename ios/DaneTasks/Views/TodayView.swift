import DaneTasksKit
import SwiftUI

/// Overdue items, then what is due today grouped by time of day.
struct TodayView: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var pendingReschedule: PendingReschedule?

    var body: some View {
        // Re-evaluate every minute so items move to Overdue as time passes.
        TimelineView(.everyMinute) { context in
            content(now: context.date)
        }
        .refreshable { await store.refresh() }
        .navigationTitle("Today")
        .captureButton()
        .confirmationDialog(
            pendingReschedule?.title ?? "",
            isPresented: Binding(
                get: { pendingReschedule != nil },
                set: { if !$0 { pendingReschedule = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingReschedule
        ) { pending in
            Button("Reschedule") { reschedule(pending, now: Date()) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func content(now: Date) -> some View {
        let calendar = Calendar.current
        let items = store.state.todayItems(now: now, calendar: calendar)
        let overdue = items.filter { $0.isOverdue(now: now) }
        let groups = TodayGroup.groups(for: items.filter { !$0.isOverdue(now: now) }, now: now, calendar: calendar)
        let ids = overdue.map(\.id) + groups.flatMap { $0.items.map(\.id) }

        return List {
            Section {
                TodayHeader(date: now, taskCount: items.count, overdueCount: overdue.count)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 4, trailing: 4))
            }

            if items.isEmpty {
                Section {
                    AllCaughtUp()
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            if !overdue.isEmpty {
                Section {
                    ForEach(overdue) { ItemRowView(item: $0, showsList: true) }
                } header: {
                    OverdueHeader(count: overdue.count) { choice in
                        pendingReschedule = PendingReschedule(choice: choice, items: overdue)
                    }
                }
            }

            ForEach(groups) { group in
                Section {
                    ForEach(group.items) { ItemRowView(item: $0, showsList: true) }
                } header: {
                    Label(group.part.title, systemImage: group.part.symbol)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .textCase(nil)
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
        .listStyle(.insetGrouped)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: ids)
    }

    private func reschedule(_ pending: PendingReschedule, now: Date) {
        let store = store
        let calendar = Calendar.current
        Task {
            for item in pending.items {
                guard let due = item.dueAt else { continue }
                let target = pending.choice.date(keepingTimeOf: due, now: now, calendar: calendar)
                var update = ItemUpdate(dueAt: .set(target))
                // A reminder still in the past would keep the item on Today.
                if let remindAt = item.remindAt, remindAt < target { update.remindAt = .set(target) }
                await store.updateItem(id: item.id, update)
            }
            Haptics.success()
        }
    }
}

// MARK: - Grouping

private enum DayPart: Int, CaseIterable {
    case morning, afternoon, evening, anytime

    var title: String {
        switch self {
        case .morning: "Morning"
        case .afternoon: "Afternoon"
        case .evening: "Evening"
        case .anytime: "Anytime"
        }
    }

    var symbol: String {
        switch self {
        case .morning: "sunrise.fill"
        case .afternoon: "sun.max.fill"
        case .evening: "moon.stars.fill"
        case .anytime: "calendar"
        }
    }

    /// A midnight time means the item has a day but no time.
    init(date: Date, calendar: Calendar) {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let hour = parts.hour ?? 0
        if hour == 0 && (parts.minute ?? 0) == 0 {
            self = .anytime
        } else if hour < 12 {
            self = .morning
        } else if hour < 18 {
            self = .afternoon
        } else {
            self = .evening
        }
    }
}

private struct TodayGroup: Identifiable {
    let part: DayPart
    let items: [TaskItem]
    var id: Int { part.rawValue }

    /// Splits today's items by time of day. `items` is already in time order.
    static func groups(for items: [TaskItem], now: Date, calendar: Calendar) -> [TodayGroup] {
        let startOfTomorrow = SnoozeDates.tomorrowMorning(after: now, calendar: calendar, hour: 0)
        var byPart: [DayPart: [TaskItem]] = [:]
        for item in items {
            let date = item.todayDate(before: startOfTomorrow) ?? now
            byPart[DayPart(date: date, calendar: calendar), default: []].append(item)
        }
        return DayPart.allCases.compactMap { part in
            byPart[part].map { TodayGroup(part: part, items: $0) }
        }
    }
}

// MARK: - Reschedule

private enum RescheduleChoice: String, CaseIterable, Identifiable {
    case today = "Today"
    case tomorrow = "Tomorrow"
    case nextWeek = "Next Week"

    var id: String { rawValue }

    /// Keeps each task's time of day, except Today, which moves to the next full hour.
    func date(keepingTimeOf due: Date, now: Date, calendar: Calendar) -> Date {
        switch self {
        case .today:
            let nextHour = calendar.nextDate(
                after: now,
                matching: DateComponents(minute: 0, second: 0),
                matchingPolicy: .nextTime
            ) ?? now
            if calendar.isDate(nextHour, inSameDayAs: now) { return nextHour }
            return calendar.date(bySettingHour: 23, minute: 59, second: 0, of: now) ?? now
        case .tomorrow:
            return moved(due, byDays: 1, now: now, calendar: calendar)
        case .nextWeek:
            return moved(due, byDays: 7, now: now, calendar: calendar)
        }
    }

    private func moved(_ due: Date, byDays days: Int, now: Date, calendar: Calendar) -> Date {
        let parts = calendar.dateComponents([.hour, .minute], from: due)
        let hasTime = (parts.hour ?? 0) != 0 || (parts.minute ?? 0) != 0
        let day = calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: now)) ?? now
        return calendar.date(
            bySettingHour: hasTime ? (parts.hour ?? 9) : 9,
            minute: hasTime ? (parts.minute ?? 0) : 0,
            second: 0,
            of: day
        ) ?? day
    }
}

private struct PendingReschedule: Identifiable {
    let choice: RescheduleChoice
    let items: [TaskItem]
    var id: String { choice.id }

    var title: String {
        let noun = items.count == 1 ? "task" : "tasks"
        return "Move \(items.count) overdue \(noun) to \(choice.rawValue.lowercased())?"
    }
}

// MARK: - Pieces

private struct TodayHeader: View {
    let date: Date
    let taskCount: Int
    let overdueCount: Int

    private var summary: String {
        guard taskCount > 0 else { return "Nothing due" }
        var text = taskCount == 1 ? "1 task" : "\(taskCount) tasks"
        if overdueCount > 0 { text += " · \(overdueCount) overdue" }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(.title3.weight(.semibold))
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct OverdueHeader: View {
    let count: Int
    let onReschedule: (RescheduleChoice) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                title
                Spacer()
                rescheduleMenu
            }
            VStack(alignment: .leading, spacing: 4) {
                title
                rescheduleMenu
            }
        }
        .textCase(nil)
    }

    private var title: some View {
        Label("Overdue", systemImage: "exclamationmark.circle.fill")
            .font(.headline)
            .foregroundStyle(.red)
            .accessibilityAddTraits(.isHeader)
    }

    private var rescheduleMenu: some View {
        Menu {
            ForEach(RescheduleChoice.allCases) { choice in
                Button(choice.rawValue) {
                    Haptics.selectionChanged()
                    onReschedule(choice)
                }
            }
        } label: {
            Text("Reschedule")
                .font(.subheadline)
        }
        .accessibilityLabel("Reschedule \(count) overdue tasks")
    }
}

private struct AllCaughtUp: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounce = 0

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? 0 : bounce)
            Text("You're all caught up")
                .font(.title3.weight(.semibold))
            Text("Nothing is due today. Tap + to add a task.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: .milliseconds(250))
            bounce += 1
        }
    }
}

#Preview {
    NavigationStack {
        TodayView()
    }
    .appEnvironment(.preview())
}
