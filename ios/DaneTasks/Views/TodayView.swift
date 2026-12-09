import DaneTasksKit
import SwiftUI

/// Overdue items, then items due or reminding today, in time order.
struct TodayView: View {
    @Environment(TaskStore.self) private var store

    var body: some View {
        // Re-evaluate every minute so items move to Overdue as time passes.
        TimelineView(.everyMinute) { context in
            let items = store.state.todayItems(now: context.date, calendar: .current)
            let overdue = items.filter { $0.isOverdue(now: context.date) }
            let today = items.filter { !$0.isOverdue(now: context.date) }

            List {
                if !overdue.isEmpty {
                    Section("Overdue") {
                        ForEach(overdue) { ItemRowView(item: $0, showsList: true) }
                    }
                }
                if !today.isEmpty {
                    Section("Today") {
                        ForEach(today) { ItemRowView(item: $0, showsList: true) }
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView("Nothing for Today", systemImage: "sun.max")
                }
            }
        }
        .refreshable { await store.refresh() }
        .navigationTitle("Today")
        .captureButton()
    }
}

#Preview {
    NavigationStack {
        TodayView()
    }
    .appEnvironment(.preview())
}
