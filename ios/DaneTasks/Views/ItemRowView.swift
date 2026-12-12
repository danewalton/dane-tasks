import DaneTasksKit
import SwiftUI

/// One item: checkbox, title, notes, date / priority / list chips, swipe actions,
/// and a Move menu. Rows inside a native collection list (`usesNativeDrag`) get
/// their swipe actions and press highlight from UIKit; the SwiftUI ones here
/// serve Today and Search.
struct ItemRowView: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppRouter.self) private var router
    @Environment(\.rowReferenceDate) private var referenceDate

    let item: TaskItem
    /// Shows the list name, for screens that mix lists (Today).
    var showsList = false
    /// Native drag lists use a visible actions button instead of a competing
    /// SwiftUI context-menu lift gesture.
    var usesNativeDrag = false
    /// Inbox triage: the title edits the title, the rest of the row picks a destination.
    var triage: TriageActions?

    /// The checkbox shows as done during the short wait before the item is really completed.
    @State private var isPendingCompletion = false
    @State private var completionTask: Task<Void, Never>?

    private var isChecked: Bool { item.isCompleted || isPendingCompletion }
    private var priority: Priority { Priority(rawValue: item.priority) ?? .none }

    var body: some View {
        if usesNativeDrag {
            row
        } else {
            row.contextMenu { itemActions }
        }
    }

    private var row: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            TaskCheckbox(
                isChecked: isChecked,
                priority: priority,
                tint: store.state.list(id: item.listID)?.tint ?? .accentColor,
                action: toggleCompletion
            )
            .disabled(item.isPlaceholder)

            details

            if usesNativeDrag {
                actionsMenu
            }
        }
        .modifier(NativeRowTap(isEnabled: usesNativeDrag, action: activate))
        .accessibilityAction(named: triage == nil ? "Edit" : "Move to a List", activate)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !item.isPlaceholder {
                Button {
                    Haptics.tap()
                    Task { await store.setCompleted(!item.isCompleted, itemID: item.id) }
                } label: {
                    Label(item.isCompleted ? "Not Done" : "Done", systemImage: item.isCompleted ? "arrow.uturn.backward" : "checkmark")
                }
                .tint(.green)
            }
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                Haptics.tap()
                Task { await store.deleteItem(id: item.id) }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            if !item.isPlaceholder && !item.isCompleted {
                Button {
                    Haptics.tap()
                    Task { await store.snooze(itemID: item.id, .oneHour) }
                } label: {
                    Label("1 Hour", systemImage: "clock")
                }
                .tint(.orange)
            }
        }
    }

    // MARK: - Content

    /// Title, notes, and chips. Outside native lists this is a button with press feedback.
    @ViewBuilder
    private var details: some View {
        if usesNativeDrag {
            detailsStack
        } else {
            Button(action: activate) {
                detailsStack
                    .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
        }
    }

    private var detailsStack: some View {
        VStack(alignment: .leading, spacing: 3) {
            titleText
            if !item.notes.isEmpty {
                Text(item.notes)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            metadata
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var titleText: some View {
        let text = StrikethroughTitle(text: item.title, isStruck: isChecked)
            .font(.body)
            .multilineTextAlignment(.leading)
        if let triage, !item.isPlaceholder {
            text
                .onTapGesture { triage.editTitle(item) }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Edits the title")
        } else {
            text
        }
    }

    private var actionsMenu: some View {
        Menu { itemActions } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        // A 40 pt tap area that lays out like one line of text.
        .padding(.vertical, -9)
        .padding(.trailing, -8)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
        .accessibilityLabel("Actions for \(item.title)")
    }

    // MARK: - Actions

    private func activate() {
        guard !item.isPlaceholder || triage == nil else { return }
        if let triage {
            triage.chooseDestination(item)
        } else {
            router.editingItem = ItemRoute(id: item.id, initialItem: item)
        }
    }

    /// Checking waits about half a second so the animation can play and a second
    /// tap can still cancel. Unchecking is immediate.
    private func toggleCompletion() {
        let store = store
        let itemID = item.id
        if isPendingCompletion {
            completionTask?.cancel()
            completionTask = nil
            isPendingCompletion = false
            return
        }
        if item.isCompleted {
            Task { await store.setCompleted(false, itemID: itemID) }
            return
        }
        isPendingCompletion = true
        completionTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            await store.setCompleted(true, itemID: itemID)
            isPendingCompletion = false
            completionTask = nil
        }
    }

    @ViewBuilder
    private var itemActions: some View {
        if !item.isPlaceholder {
            Button("Edit Details", systemImage: "square.and.pencil") {
                router.editingItem = ItemRoute(id: item.id, initialItem: item)
            }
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

    // MARK: - Chips

    private var chipList: TaskList? {
        showsList ? store.state.list(id: item.listID) : nil
    }

    private var hasChips: Bool {
        item.isPlaceholder || item.dueAt != nil || item.remindAt != nil || item.recurrence != nil
            || priority != .none || chipList != nil
    }

    @ViewBuilder
    private var metadata: some View {
        if hasChips {
            // No TimelineView here: inside a UIKit self-sizing cell it kept
            // invalidating the cell and pinned the main thread.
            chips(now: referenceDate ?? Date())
        }
    }

    private func chips(now: Date) -> some View {
        let isOverdue = item.isOverdue(now: now)
        return ChipFlowLayout(spacing: 10, lineSpacing: 2) {
            if item.isPlaceholder {
                MetaLabel(text: "Waiting to sync", systemImage: "icloud.and.arrow.up")
            }
            if let dueAt = item.dueAt {
                MetaLabel(
                    text: BadgeText.string(for: dueAt, now: now),
                    color: isOverdue ? .red : .secondary
                )
                .accessibilityLabel("\(isOverdue ? "Overdue, due" : "Due") \(BadgeText.string(for: dueAt, now: now))")
            }
            if let remindAt = item.remindAt, remindAt != item.dueAt {
                MetaLabel(text: BadgeText.string(for: remindAt, now: now), systemImage: "bell.fill")
                    .accessibilityLabel("Reminder \(BadgeText.string(for: remindAt, now: now))")
            }
            if let recurrence = item.recurrence {
                MetaLabel(text: recurrence.label, systemImage: "repeat")
                    .accessibilityLabel("Repeats \(recurrence.rawValue)")
            }
            if priority != .none {
                Text(priority.marker)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(priority.tint ?? .secondary)
                    .fixedSize()
                    .accessibilityLabel(priority.spokenLabel)
            }
            if let list = chipList {
                ListChip(list: list)
            }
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

/// Makes the whole row tappable inside native collection lists, where the
/// details are not their own button.
private struct NativeRowTap: ViewModifier {
    let isEnabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: action)
        } else {
            content
        }
    }
}

/// Dims the row text while pressed, like a native list row.
private struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.5 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// A caption with an optional small icon, used for due dates and reminders under a title.
struct MetaLabel: View {
    let text: String
    var systemImage: String?
    var color: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2)
            }
            Text(text)
                .font(.caption)
                .lineLimit(1)
        }
        .foregroundStyle(color)
    }
}

/// A list's color and name in a small capsule, for rows that mix lists.
struct ListChip: View {
    let list: TaskList

    var body: some View {
        HStack(spacing: 4) {
            ListIcon(list: list, size: 14)
            Text(list.name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
        .padding(.leading, 3)
        .padding(.trailing, 8)
        .background(Capsule().fill(Color(.tertiarySystemFill)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("List \(list.name)")
    }
}

/// What tapping a row does on the Inbox triage screen.
struct TriageActions {
    var editTitle: (TaskItem) -> Void
    var chooseDestination: (TaskItem) -> Void
}

private struct RowReferenceDateKey: EnvironmentKey {
    static let defaultValue: Date? = nil
}

extension EnvironmentValues {
    /// The "now" rows use to decide whether a due date is overdue. A screen that
    /// ticks (Today) sets it so rows follow its clock; otherwise rows use the
    /// time they were last drawn.
    var rowReferenceDate: Date? {
        get { self[RowReferenceDateKey.self] }
        set { self[RowReferenceDateKey.self] = newValue }
    }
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
