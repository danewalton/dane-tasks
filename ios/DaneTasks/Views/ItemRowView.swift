import DaneTasksKit
import SwiftUI

/// One item: checkbox, title, badges, swipe actions, and a Move menu.
struct ItemRowView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppRouter.self) private var router

    let item: TaskItem
    /// Shows the list name, for screens that mix lists (Today).
    var showsList = false
    /// Native drag lists use a visible actions button instead of a competing
    /// SwiftUI context-menu lift gesture.
    var usesNativeDrag = false
    /// Inbox triage: the title edits the title, the rest of the row picks a destination.
    var triage: TriageActions?

    var body: some View {
        if usesNativeDrag {
            row
        } else {
            row.contextMenu { itemActions }
        }
    }

    private var row: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button {
                Task { await store.setCompleted(!item.isCompleted, itemID: item.id) }
            } label: {
                Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(item.isCompleted ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(item.isPlaceholder)
            .accessibilityLabel(item.isCompleted ? "Mark as not done" : "Mark as done")

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if let priority = Priority(rawValue: item.priority), priority != .none {
                        Text(priority.marker)
                            .fontWeight(.bold)
                            .foregroundStyle(.orange)
                    }
                    titleText
                }
                if !item.notes.isEmpty {
                    Text(item.notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                badges
            }
            Spacer(minLength: 0)
            if usesNativeDrag {
                Menu { itemActions } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Actions for \(item.title)")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !item.isPlaceholder || triage == nil else { return }
            if let triage {
                triage.chooseDestination(item)
            } else {
                router.editingItem = ItemRoute(id: item.id)
            }
        }
        .accessibilityAction(named: triage == nil ? "Edit" : "Move to a List") {
            if let triage {
                triage.chooseDestination(item)
            } else {
                router.editingItem = ItemRoute(id: item.id)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !item.isPlaceholder {
                Button {
                    Task { await store.setCompleted(!item.isCompleted, itemID: item.id) }
                } label: {
                    Label(item.isCompleted ? "Not Done" : "Done", systemImage: item.isCompleted ? "arrow.uturn.backward" : "checkmark")
                }
                .tint(.green)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                Task { await store.deleteItem(id: item.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            if !item.isPlaceholder && !item.isCompleted {
                Button {
                    Task { await store.snooze(itemID: item.id, .oneHour) }
                } label: {
                    Label("1 Hour", systemImage: "clock")
                }
                .tint(.orange)
            }
        }
    }

    @ViewBuilder
    private var itemActions: some View {
        if !item.isPlaceholder {
            if !showsList {
                Button("Move Up", systemImage: "arrow.up") { step(-1) }
                    .disabled(stepTarget(-1) == nil)
                Button("Move Down", systemImage: "arrow.down") { step(1) }
                    .disabled(stepTarget(1) == nil)
            }
            moveMenu
            Button {
                Task { await store.snooze(itemID: item.id, .oneHour) }
            } label: {
                Label("Remind in 1 Hour", systemImage: "clock")
            }
            Button {
                let request = SnoozeDates.tomorrowMorningRequest(now: Date(), calendar: .current)
                Task { await store.snooze(itemID: item.id, request) }
            } label: {
                Label("Remind Tomorrow 9 AM", systemImage: "sunrise")
            }
        }
        Button(role: .destructive) {
            Task { await store.deleteItem(id: item.id) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var titleText: some View {
        let text = Text(item.title)
            .strikethrough(item.isCompleted)
            .foregroundStyle(item.isCompleted ? Color.secondary : Color.primary)
        if let triage, !item.isPlaceholder {
            text
                .onTapGesture { triage.editTitle(item) }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Edits the title")
        } else {
            text
        }
    }

    private func stepTarget(_ direction: Int) -> TaskItem? {
        let group = store.state.items(inList: item.listID, section: item.sectionID, includeCompleted: true)
            .filter { $0.isCompleted == item.isCompleted && !$0.isPlaceholder }
        guard let index = group.firstIndex(where: { $0.id == item.id }),
              group.indices.contains(index + direction) else { return nil }
        return group[index + direction]
    }

    private func step(_ direction: Int) {
        guard let neighbor = stepTarget(direction) else { return }
        let group = store.state.items(inList: item.listID, section: item.sectionID, includeCompleted: true)
            .filter { $0.isCompleted == item.isCompleted && !$0.isPlaceholder }
        let before: String?
        if direction < 0 {
            before = neighbor.id
        } else if let index = group.firstIndex(where: { $0.id == neighbor.id }), index + 1 < group.count {
            before = group[index + 1].id
        } else {
            before = nil
        }
        Task { await store.move(itemID: item.id, toList: item.listID, section: item.sectionID, before: before) }
    }

    @ViewBuilder
    private var badges: some View {
        let now = Date()
        let list = store.state.list(id: item.listID)
        let showsListName = showsList && list != nil
        if item.isPlaceholder || item.dueAt != nil || item.remindAt != nil || showsListName {
            HStack(spacing: 10) {
                if item.isPlaceholder {
                    Label("Waiting to sync", systemImage: "icloud.and.arrow.up")
                }
                if let dueAt = item.dueAt {
                    Label(BadgeText.string(for: dueAt, now: now), systemImage: "calendar")
                        .foregroundStyle(item.isOverdue(now: now) ? Color.red : Color.secondary)
                }
                if let remindAt = item.remindAt {
                    Label(BadgeText.string(for: remindAt, now: now), systemImage: "bell")
                }
                if showsListName, let list {
                    Label(list.name, systemImage: "list.bullet")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
        }
    }

    /// Move to another section of this list, or to another list (unsectioned).
    /// Other lists are grouped by folder, in sidebar order.
    private var moveMenu: some View {
        Menu {
            let sections = store.state.sections(inList: item.listID)
            if !sections.isEmpty {
                Section("This List") {
                    if item.sectionID != nil {
                        Button("No Section") { move(toList: item.listID, section: nil) }
                    }
                    ForEach(sections) { section in
                        if section.id != item.sectionID {
                            Button(section.name) { move(toList: item.listID, section: section.id) }
                        }
                    }
                }
            }
            if let inbox = store.state.inbox, inbox.id != item.listID {
                Button(inbox.name) { move(toList: inbox.id, section: nil) }
            }
            ForEach(store.state.destinationGroups(excluding: item.listID)) { group in
                Section(group.folder?.name ?? "Lists") {
                    ForEach(group.lists) { list in
                        Button(list.name) { move(toList: list.id, section: nil) }
                    }
                }
            }
        } label: {
            Label("Move To", systemImage: "folder")
        }
    }

    private func move(toList listID: String, section sectionID: String?) {
        Task { await store.move(itemID: item.id, toList: listID, section: sectionID) }
    }
}

/// What tapping a row does on the Inbox triage screen.
struct TriageActions {
    var editTitle: (TaskItem) -> Void
    var chooseDestination: (TaskItem) -> Void
}

#Preview {
    let services = AppServices.preview()
    return List {
        ForEach(services.store.state.items) { item in
            ItemRowView(item: item, showsList: true)
        }
    }
    .appEnvironment(services)
}
