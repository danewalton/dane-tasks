import DaneTasksKit
import OSLog
import SwiftUI
import WidgetKit

@main
struct TaskWidgets: WidgetBundle {
    var body: some Widget {
        TodayWidget()
        InboxWidget()
        QuickCaptureWidget()
    }
}

struct TodayWidget: Widget {
    var body: some WidgetConfiguration { WidgetList.today.configuration }
}

struct InboxWidget: Widget {
    var body: some WidgetConfiguration { WidgetList.inbox.configuration }
}

extension WidgetList {
    var title: String { self == .today ? "Today" : "Inbox" }
    var symbol: String { self == .today ? "star.fill" : "tray.fill" }
    var tint: Color { self == .today ? .orange : .blue }

    @MainActor var configuration: some WidgetConfiguration {
        StaticConfiguration(kind: "DaneTasks.\(rawValue)", provider: TaskProvider(list: self)) { entry in
            WidgetFace(entry: entry)
                .containerBackground(for: .widget) {
                    Color(.systemBackground).overlay {
                        LinearGradient(colors: [tint.opacity(0.12), .clear],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                }
                .widgetURL(url)
        }
        .configurationDisplayName(title)
        .description(self == .today ? "See what needs your attention today." : "Work through your Inbox in order.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryInline, .accessoryCircular, .accessoryRectangular])
    }
}

struct TaskEntry: TimelineEntry {
    let date: Date
    let list: WidgetList
    let page: WidgetPage?
    let connectionID: UUID?
    let syncedAt: Date?
    let readFailed: Bool

    init(date: Date, list: WidgetList, snapshot: WidgetSnapshot?, readFailed: Bool = false) {
        self.date = date
        self.list = list
        self.page = snapshot?.page(for: list, at: date)
        self.connectionID = snapshot?.connectionID
        self.syncedAt = snapshot?.syncedAt
        self.readFailed = readFailed
    }

    static func sample(_ list: WidgetList) -> TaskEntry {
        let morning = Calendar.current.startOfDay(for: .now).addingTimeInterval(9 * 3600)
        let snapshot = WidgetSnapshot(state: .sample(now: morning), connectionID: UUID(), syncedAt: morning)
        return TaskEntry(date: morning, list: list, snapshot: snapshot)
    }
}

struct TaskProvider: TimelineProvider {
    let list: WidgetList

    func placeholder(in context: Context) -> TaskEntry {
        .sample(list)
    }

    #Preview(as: .systemMedium) {
        TodayWidget()
    } timeline: {
        TaskEntry.sample(.today)
    }

    #Preview(as: .accessoryRectangular) {
        InboxWidget()
    } timeline: {
        TaskEntry.sample(.inbox)
    }

    func getSnapshot(in context: Context, completion: @escaping (TaskEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entries().first!)
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TaskEntry>) -> Void) {
        let entries = entries()
        let policy: TimelineReloadPolicy = entries.first?.readFailed == true
            ? .after(Date().addingTimeInterval(15 * 60)) : .atEnd
        completion(Timeline(entries: entries, policy: policy))
    }

    private func entries() -> [TaskEntry] {
        let now = Date()
        let midnight = SnoozeDates.tomorrowMorning(after: now, calendar: .current, hour: 0)
        do {
            let snapshot = try WidgetFile.read()
            let entry = TaskEntry(date: now, list: list, snapshot: snapshot)
            // Precompute visible overdue transitions and tomorrow's list so the UI can
            // roll over without waking the app or needing an on-time network refresh.
            let changes = (entry.page?.rows ?? []).compactMap(\.dueAt)
                .map { $0.addingTimeInterval(1) }.filter { $0 > now && $0 < midnight }
            return [entry] + Set(changes + [midnight]).sorted().map {
                TaskEntry(date: $0, list: list, snapshot: snapshot)
            }
        } catch {
            Logger(subsystem: "DaneTasks", category: "Widgets").error("Could not read the widget snapshot: \(error.localizedDescription, privacy: .public)")
            return [TaskEntry(date: now, list: list, snapshot: nil, readFailed: true)]
        }
    }
}
