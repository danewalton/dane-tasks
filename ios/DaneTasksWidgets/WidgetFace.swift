import DaneTasksKit
import SwiftUI
import WidgetKit

struct WidgetFace: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.dynamicTypeSize) private var typeSize
    let entry: TaskEntry

    private var list: WidgetList { entry.list }
    private var countText: String {
        guard let count = entry.page?.count else { return "Open Tasks" }
        return count == 1 ? "1 task" : "\(count) tasks"
    }
    private var emptyText: String { list == .today ? "All caught up" : "Inbox is clear" }
    private var missingText: String { entry.readFailed ? "Open Tasks to refresh" : "Open Tasks to sync" }
    private var stale: Bool {
        entry.syncedAt.map { !Calendar.current.isDate($0, inSameDayAs: entry.date) } ?? false
    }

    @ViewBuilder var body: some View {
        switch family {
        case .accessoryInline:
            Label("\(list.title): \(countText)", systemImage: list.symbol)
                .privacySensitive()
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: list.symbol).font(.caption2.bold()).widgetAccentable()
                    Text(entry.page.map { "\($0.count)" } ?? "–")
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .lineLimit(1).minimumScaleFactor(0.5)
                }
                .padding(3)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(list.title), \(countText)")
            .privacySensitive()
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 1) {
                Label("\(list.title) · \(countText)", systemImage: list.symbol)
                    .font(.headline).widgetAccentable().lineLimit(1)
                Text(entry.page?.rows.first?.title ?? (entry.page == nil ? missingText : emptyText))
                    .font(.body).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .privacySensitive()
        default:
            home
        }
    }

    private var home: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: list.symbol)
                    .foregroundStyle(list.tint)
                    .widgetAccentable()
                    .accessibilityHidden(true)
                Text(list.title).font(.headline)
                Spacer(minLength: 2)
                if let page = entry.page {
                    Text("\(page.count)")
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .monospacedDigit().minimumScaleFactor(0.6)
                        .accessibilityLabel(countText)
                }
            }
            .lineLimit(1)
            if let page = entry.page, let first = page.rows.first {
                if family == .systemSmall {
                    Spacer(minLength: 0)
                    taskButton(first, featured: true)
                    timeLabel(first)
                } else {
                    let capacity = typeSize.isAccessibilitySize ? 1 : (family == .systemLarge ? 6 : 3)
                    ViewThatFits(in: .vertical) {
                        rows(page, limit: capacity)
                        rows(page, limit: max(1, capacity - 1))
                        rows(page, limit: 1)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                Spacer(minLength: 0)
                Image(systemName: entry.page == nil ? "arrow.triangle.2.circlepath" : "checkmark.circle")
                    .font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(entry.page == nil ? missingText : emptyText)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }
            if stale, let syncedAt = entry.syncedAt {
                Text("Synced \(syncedAt.formatted(.dateTime.month(.abbreviated).day()))")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .privacySensitive()
    }

    private func rows(_ page: WidgetPage, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(page.rows.prefix(limit)) { row in
                HStack(spacing: 6) {
                    taskButton(row, featured: false)
                    Spacer(minLength: 0)
                    timeLabel(row)
                }
                .padding(.vertical, 1)
                if row.id != page.rows.prefix(limit).last?.id { Divider() }
            }
            if family == .systemLarge, page.count > limit {
                Text("\(page.count - limit) more in \(list.title)")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func taskButton(_ row: WidgetTask, featured: Bool) -> some View {
        HStack(alignment: .center, spacing: 4) {
            if let connectionID = entry.connectionID, !row.isPending {
                Button(intent: CompleteWidgetTask(itemID: row.id, connectionID: connectionID)) {
                    Image(systemName: "circle")
                        .font(.title3).foregroundStyle(list.tint)
                        .frame(minWidth: featured ? 30 : 38, minHeight: family == .systemLarge ? 44 : 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Complete \(row.title)")
            } else {
                Image(systemName: "clock").foregroundStyle(.secondary)
                    .accessibilityLabel("Waiting to sync")
            }
            Text(row.title)
                .font(featured ? .headline : .subheadline)
                .lineLimit(featured ? 2 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func timeLabel(_ row: WidgetTask) -> some View {
        let late = row.dueAt.map { $0 < entry.date } == true
        if let date = late ? row.dueAt : row.date {
            let today = Calendar.current.isDate(date, inSameDayAs: entry.date)
            let text = today ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.month(.abbreviated).day())
            Label(text, systemImage: late ? "exclamationmark.circle" : (date == row.dueAt ? "calendar" : "bell"))
                .font(.caption2.weight(.medium)).lineLimit(1)
                .foregroundStyle(late ? Color.red : .secondary)
                .accessibilityLabel("\(late ? "Overdue" : (date == row.dueAt ? "Due" : "Reminder")), \(text)")
        }
    }
}
