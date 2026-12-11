import DaneTasksKit
import EventKit
import SwiftUI
import UIKit

/// One-time copy of an Apple Reminders list into Inbox. Asks for Reminders
/// access only when the user starts, reads one chosen list, and never writes
/// back to Apple Reminders.
struct ReminderImportView: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var model = ReminderImportModel()

    var body: some View {
        NavigationStack {
            Group {
                switch model.step {
                case .start:
                    startView
                case .requestingAccess, .loading:
                    ProgressView(model.step == .loading ? "Reading reminders…" : "Asking for access…")
                case .denied:
                    deniedView
                case .choosingList(let lists):
                    listPicker(lists)
                case .confirm(let source, let reminders):
                    confirmView(source, reminders)
                case .importing(let progress):
                    importingView(progress)
                case .finished(let progress):
                    finishedView(progress)
                case .failed(let message, let retry):
                    failedView(message, retry: retry)
                }
            }
            .navigationTitle("Import Reminders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !model.isBusy {
                        Button(model.isDone ? "Done" : "Cancel") { dismiss() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(model.isBusy)
    }

    // MARK: Steps

    private var startView: some View {
        Form {
            Section {
                whatIsCopied
            }
            Section {
                Button("Choose a Reminders List") {
                    Task { await model.requestAccess() }
                }
            } footer: {
                Text("iOS asks for access to Reminders the first time.")
            }
        }
    }

    private var deniedView: some View {
        ContentUnavailableView {
            Label("No Access to Reminders", systemImage: "lock")
        } description: {
            Text("Tasks can't read Apple Reminders. Allow full access to Reminders for Tasks in iOS Settings, then try again.")
        } actions: {
            Button("Open iOS Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        }
    }

    private func listPicker(_ lists: [ReminderSource]) -> some View {
        List {
            if lists.isEmpty {
                Text("No Apple Reminders lists were found.")
                    .foregroundStyle(.secondary)
            }
            ForEach(lists) { source in
                Button {
                    Task { await model.load(source) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.title)
                            .foregroundStyle(.primary)
                        if let account = source.account {
                            Text(account)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func confirmView(_ source: ReminderSource, _ reminders: [ReminderSnapshot]) -> some View {
        if reminders.isEmpty {
            ContentUnavailableView {
                Label("Nothing to Import", systemImage: "checklist")
            } description: {
                Text("\(source.title) has no open reminders. Completed reminders are not copied.")
            } actions: {
                Button("Choose Another List") { Task { await model.requestAccess() } }
            }
        } else {
            Form {
                Section {
                    LabeledContent("List", value: source.title)
                    LabeledContent("Open reminders", value: "\(reminders.count)")
                }
                Section {
                    whatIsCopied
                }
                Section {
                    Button("Copy \(reminders.count) to Inbox") {
                        Task { await model.send(reminders, store: store) }
                    }
                } footer: {
                    Text("Needs a connection to your server. Reminders already copied from this iPhone are skipped.")
                }
            }
        }
    }

    private func importingView(_ progress: ReminderImportProgress) -> some View {
        VStack(spacing: 16) {
            ProgressView(value: Double(progress.sent), total: Double(max(progress.total, 1)))
            Text("Copied \(progress.sent) of \(progress.total)")
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    private func finishedView(_ progress: ReminderImportProgress) -> some View {
        ContentUnavailableView {
            Label("Import Finished", systemImage: "checkmark.circle")
        } description: {
            Text(resultText(progress))
        }
    }

    private func failedView(_ message: String, retry: ReminderImportModel.Retry?) -> some View {
        ContentUnavailableView {
            Label("Import Stopped", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            if let retry {
                Button("Try Again") {
                    Task { await model.perform(retry, store: store) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var whatIsCopied: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Copies the open reminders from one list into Inbox, once.")
            Text("Copied: title, notes, due date and time, and priority. A reminder with a date but no time is due at 9 AM.")
            Text("Not copied: completed reminders, repeats, subtask nesting (subtasks may arrive as separate tasks), attachments, location alerts, and other alerts. Tasks doesn't set notifications for them, and nothing changes in Apple Reminders.")
        }
        .font(.callout)
    }

    private func resultText(_ progress: ReminderImportProgress) -> String {
        var text = "Added \(progress.imported) to Inbox."
        if progress.skipped > 0 {
            text += " Skipped \(progress.skipped) already copied before."
        }
        return text
    }
}

/// An Apple Reminders list. `account` is shown when another list has the same name.
struct ReminderSource: Identifiable, Hashable {
    let id: String
    let title: String
    let account: String?
}

@MainActor
@Observable
final class ReminderImportModel {
    enum Step: Equatable {
        case start
        case requestingAccess
        case denied
        case choosingList([ReminderSource])
        case loading
        case confirm(ReminderSource, [ReminderSnapshot])
        case importing(ReminderImportProgress)
        case finished(ReminderImportProgress)
        case failed(String, Retry?)
    }

    /// What "Try Again" repeats. Sending the same reminders again is safe:
    /// the server skips any it already saved.
    enum Retry: Equatable {
        case load(ReminderSource)
        case send([ReminderSnapshot])
    }

    private(set) var step: Step = .start
    private let eventStore = EKEventStore()

    static let installationKey = "reminderImportInstallationID"

    var isBusy: Bool {
        switch step {
        case .requestingAccess, .loading, .importing: true
        default: false
        }
    }

    var isDone: Bool {
        if case .finished = step { return true }
        return false
    }

    func requestAccess() async {
        step = .requestingAccess
        do {
            let status = EKEventStore.authorizationStatus(for: .reminder)
            let granted: Bool
            switch status {
            case .fullAccess:
                granted = true
            case .notDetermined:
                granted = try await eventStore.requestFullAccessToReminders()
            default:
                granted = false
            }
            guard granted else {
                step = .denied
                return
            }
        } catch {
            step = .failed("Could not ask for access to Reminders: \(error.localizedDescription)", nil)
            return
        }
        step = .choosingList(Self.sources(eventStore.calendars(for: .reminder)))
    }

    func load(_ source: ReminderSource) async {
        step = .loading
        guard let calendar = eventStore.calendar(withIdentifier: source.id) else {
            step = .failed("That Reminders list is no longer available. Choose another list.", nil)
            return
        }
        let predicate = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: [calendar])
        let snapshots: [ReminderSnapshot]? = await withCheckedContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders?.map { reminder in
                    ReminderSnapshot(
                        externalID: reminder.calendarItemIdentifier,
                        title: reminder.title,
                        notes: reminder.notes,
                        dueDateComponents: reminder.dueDateComponents,
                        priority: reminder.priority
                    )
                })
            }
        }
        guard let snapshots else {
            step = .failed("Could not read the reminders in \(source.title). Nothing was copied.", .load(source))
            return
        }
        step = .confirm(source, snapshots)
    }

    func send(_ snapshots: [ReminderSnapshot], store: TaskStore) async {
        let reminders = snapshots.map { ReminderConversion.imported($0, defaultTimeZone: .current) }
        step = .importing(ReminderImportProgress(total: reminders.count))
        do {
            let result = try await store.importReminders(reminders, installationID: Self.installationID) { progress in
                self.step = .importing(progress)
            }
            step = .finished(result)
        } catch let failure as ReminderImportFailure {
            var message = failure.message
            if failure.progress.sent > 0 {
                message += "\n\nAlready saved: \(failure.progress.imported) added, \(failure.progress.skipped) skipped. Trying again skips those."
            } else {
                message += "\n\nNothing was copied."
            }
            step = .failed(message, .send(snapshots))
        } catch {
            step = .failed(error.localizedDescription, .send(snapshots))
        }
    }

    func perform(_ retry: Retry, store: TaskStore) async {
        switch retry {
        case .load(let source): await load(source)
        case .send(let snapshots): await send(snapshots, store: store)
        }
    }

    /// A random ID for this app install, kept so repeat imports skip reminders
    /// already copied. Reinstalling the app makes a new one.
    static var installationID: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: installationKey) { return existing }
        let id = UUID().uuidString
        defaults.set(id, forKey: installationKey)
        return id
    }

    static func sources(_ calendars: [EKCalendar]) -> [ReminderSource] {
        let counts = Dictionary(calendars.map { ($0.title.lowercased(), 1) }, uniquingKeysWith: +)
        return calendars
            .map { calendar in
                ReminderSource(
                    id: calendar.calendarIdentifier,
                    title: calendar.title,
                    account: (counts[calendar.title.lowercased()] ?? 0) > 1 ? calendar.source?.title : nil
                )
            }
            .sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? ($0.account ?? "") < ($1.account ?? "") : order == .orderedAscending
            }
    }
}
