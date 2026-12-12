import Foundation
import Observation

public enum CaptureOutcome: Hashable, Sendable {
    /// The server parsed the text. `warning` is set when it fell back to one Inbox item.
    case created(items: [TaskItem], warning: String?)
    /// The server was unreachable; the text waits in the outbox.
    case queued(entryID: UUID, placeholderID: String)
    /// The server rejected the text.
    case failed(message: String)
}

/// What happened to a move the store was asked to start.
public enum OrganizeOutcome: Sendable {
    /// Shown at once; saving continues in the background.
    case applied
    /// Already in that place; nothing to save.
    case unchanged
    /// Not allowed right now. The store set an alert.
    case rejected
}

/// One save in the ordering queue, with the row as it was before, to undo it.
private enum OrganizeStep {
    case item(id: String, update: ItemUpdate, before: TaskItem)
    case list(id: String, update: ListUpdate, before: TaskList)
    case folder(id: String, update: FolderUpdate, before: TaskFolder)
}

public struct OutboxReplayReport: Hashable, Sendable {
    public var sent = 0
    /// Entries the server rejected for good (for example 404 for a deleted item).
    public var dropped: [OutboxEntry] = []
    /// Set when replay stopped early on a temporary failure.
    public var stoppedError: String?
    /// True when another replay was already running, so this call did nothing.
    public var skipped = false

    public init() {}
}

/// The single source of state for all screens.
///
/// Flow for a change such as "complete item":
/// 1. Apply it to `state` at once and save the cache (optimistic update).
/// 2. Send it to the server and apply the object the server returns.
/// 3. If the server rejects it (4xx), undo the local change and show an alert.
///    If the server can't be reached, keep the local change and, for complete,
///    snooze, and capture, add it to the outbox for later replay.
///
/// `refresh()` first replays the outbox, then loads `GET /api/state`, then
/// re-applies whatever is still queued so a pending change does not flicker back.
@MainActor
@Observable
public final class TaskStore {
    public private(set) var state: AppState
    public private(set) var outbox: [OutboxEntry]
    public private(set) var isRefreshing = false
    public private(set) var isOrganizing = false
    public private(set) var lastSyncAt: Date?
    /// Nil until a full server snapshot is available; launch cache is not authoritative.
    public private(set) var badgeCount: Int?
    /// Last background sync problem, shown quietly (not as an alert).
    public private(set) var syncError: String?
    /// A failed user action to show in an alert. The view clears it.
    public var alertMessage: String?

    public nonisolated let api: any TasksAPI

    private let cache: LocalCache?
    private let now: @Sendable () -> Date
    private let badgeUpdater: BadgeUpdater?
    private let publishWidgetState: ((AppState, Date?) throws -> Void)?
    @ObservationIgnored private var isReplaying = false
    /// Bumped on every local change, so `refresh` can tell when a snapshot is stale.
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var activeWrites = 0
    @ObservationIgnored private var needsOccurrenceRefresh = false
    @ObservationIgnored private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var organizationNeedsRefresh = false
    @ObservationIgnored private var organizationWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var organizeSteps: [OrganizeStep] = []
    @ObservationIgnored private var organizeRunner: Task<Void, Never>?
    /// Queued captures that the user undid while they were being sent.
    @ObservationIgnored private var undoneEntryIDs: Set<UUID> = []
    @ObservationIgnored private var sendingEntryID: UUID?
    /// Item IDs created by replayed captures, so Undo still works after replay.
    @ObservationIgnored private var replayedCaptures: [UUID: [String]] = [:]

    /// - Parameter initialState: used instead of the cache, for previews.
    public init(
        api: any TasksAPI,
        cache: LocalCache?,
        initialState: AppState? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        badgeUpdater: BadgeUpdater? = nil,
        publishWidgetState: ((AppState, Date?) throws -> Void)? = nil
    ) {
        self.api = api
        self.cache = cache
        self.now = now
        self.badgeUpdater = badgeUpdater
        self.publishWidgetState = publishWidgetState
        state = initialState ?? cache?.loadState() ?? .empty
        outbox = cache?.loadOutbox() ?? []
    }

    // MARK: - Queries

    public func todayItems(calendar: Calendar = .current) -> [TaskItem] {
        state.todayItems(now: now(), calendar: calendar)
    }

    public var currentDate: Date { now() }

    /// An in-flight fetch must not publish the previous server's snapshot.
    public func connectionDidChange() {
        revision &+= 1
        lastSyncAt = nil
    }

    /// Background notification handlers wait before telling iOS they are done.
    public func waitForBadgeUpdates() async {
        await badgeUpdater?.waitForUpdates()
    }

    // MARK: - Sync

    /// Sends queued changes, then reloads the full state from the server.
    public func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let replay = await drainOutbox()
        await reloadSnapshot(replayError: replay.stoppedError)
    }

    private func reloadSnapshot(replayError: String?) async {
        // A local change can land while the snapshot is in flight. The snapshot
        // may miss it, and applying it would undo the change on screen. Fetch
        // again in that case, and keep the local state if it keeps changing.
        for _ in 0..<3 {
            // A recurring completion returns the original, not the next task. Wait
            // for overlapping writes rather than exhausting the snapshot retries.
            while needsOccurrenceRefresh, activeWrites > 0 {
                await withCheckedContinuation { writeWaiters.append($0) }
            }
            let startRevision = revision
            do {
                let snapshot = try await api.fetchState()
                guard revision == startRevision, activeWrites == 0 else { continue }
                applySnapshot(snapshot)
                needsOccurrenceRefresh = false
                if let replayError { syncError = replayError }
                return
            } catch {
                syncError = Self.message(for: error)
                return
            }
        }
    }

    /// Sends queued changes oldest first.
    ///
    /// Stops at the first temporary failure so later changes never overtake
    /// earlier ones. Drops entries the server rejects for good, so one bad entry
    /// (for example a deleted item) cannot block the queue forever.
    @discardableResult
    public func replayOutbox() async -> OutboxReplayReport {
        let report = await drainOutbox()
        await refreshNextOccurrenceIfNeeded(replayError: report.stoppedError)
        return report
    }

    private func drainOutbox() async -> OutboxReplayReport {
        var report = OutboxReplayReport()
        guard !isReplaying else {
            report.skipped = true
            return report
        }
        isReplaying = true
        defer {
            isReplaying = false
            sendingEntryID = nil
        }

        while let entry = outbox.first {
            sendingEntryID = entry.id
            do {
                let result = try await send(entry.mutation)
                removeOutboxEntry(entry.id)
                report.sent += 1
                if undoneEntryIDs.remove(entry.id) != nil {
                    // Undo was tapped while this capture was in flight.
                    if case .captured(let response) = result {
                        for item in response.items {
                            try? await api.deleteItem(id: item.id)
                        }
                    }
                } else {
                    applySent(entry.mutation, result)
                    if case .captured(let response) = result {
                        replayedCaptures[entry.id] = response.items.map(\.id)
                    }
                }
            } catch let error where Self.isPermanent(error) {
                undoneEntryIDs.remove(entry.id)
                removeOutboxEntry(entry.id)
                undoLocally(entry.mutation, previous: nil, error: error)
                report.dropped.append(entry)
            } catch {
                undoneEntryIDs.remove(entry.id)
                recordFailedAttempt(entry.id, error: error)
                report.stoppedError = Self.message(for: error)
                break
            }
        }

        if !report.dropped.isEmpty {
            let count = report.dropped.count
            alertMessage = "The server rejected \(count) queued change\(count == 1 ? "" : "s"), so \(count == 1 ? "it was" : "they were") dropped."
        }
        if report.stoppedError == nil, report.sent > 0 {
            syncError = nil
        }
        return report
    }

    // MARK: - Queued changes (complete, snooze, capture)

    @discardableResult
    public func complete(itemID: String) async -> Bool {
        if case .failed = await perform(.complete(itemID: itemID), mayOvertakeQueue: false) { return false }
        return true
    }

    public func snooze(itemID: String, _ request: SnoozeRequest) async {
        _ = await perform(.snooze(itemID: itemID, request: request), mayOvertakeQueue: false)
    }

    /// Runs a notification button in the background.
    public func handleReminderAction(_ action: ReminderAction, itemID: String, calendar: Calendar = .current) async {
        let mutation = action.mutation(itemID: itemID, now: now(), calendar: calendar)
        _ = await perform(mutation, mayOvertakeQueue: false)
    }

    /// Posts freehand text to `POST /api/capture`.
    public func capture(
        text: String,
        timeZone: String,
        source: String = "ios",
        previewItems: [CapturePreviewItem]? = nil
    ) async -> CaptureOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed(message: "Type something to capture.") }
        let placeholderID = TaskItem.placeholderPrefix + UUID().uuidString
        let mutation = PendingMutation.capture(
            request: CaptureRequest(text: trimmed, timezone: timeZone, source: source, previewItems: previewItems),
            placeholderID: placeholderID
        )
        // A capture only creates new items, so it cannot conflict with older
        // queued changes and may be sent ahead of them.
        switch await perform(mutation, mayOvertakeQueue: true) {
        case .sent(.captured(let response)):
            if response.items.contains(where: { state.list(id: $0.listID) == nil }) {
                // The capture used a list this device has not seen yet.
                Task { await self.refresh() }
            }

            return .created(items: response.items, warning: response.warning)
        case .sent(.item):
            return .created(items: [], warning: nil)
        case .queued(let entry):
            return .queued(entryID: entry.id, placeholderID: placeholderID)
        case .failed(let message):
            return .failed(message: message)
        }
    }

    /// Parses text into editable items without saving them.
    public func previewCapture(
        text: String,
        timeZone: String,
        source: String = "ios"
    ) async throws -> CapturePreviewResponse {
        try await api.previewCapture(CaptureRequest(text: text, timezone: timeZone, source: source))
    }

    /// Undoes a capture: deletes the created items, or drops the queued text.
    public func undoCapture(_ outcome: CaptureOutcome) async {
        switch outcome {
        case .created(let items, _):
            for item in items {
                await deleteItem(id: item.id)
            }
        case .queued(let entryID, let placeholderID):
            if let createdIDs = replayedCaptures.removeValue(forKey: entryID) {
                for id in createdIDs {
                    await deleteItem(id: id)
                }
                return
            }
            if sendingEntryID == entryID {
                undoneEntryIDs.insert(entryID)
            }
            removeOutboxEntry(entryID)
            mutateState { $0.removeItem(id: placeholderID) }
        case .failed:
            break
        }
    }

    // MARK: - Organization (shown at once, saved in order)

    /// Checks or unchecks an item.
    public func setCompleted(_ completed: Bool, itemID: String) async {
        if completed {
            await complete(itemID: itemID)
        } else {
            await updateItem(id: itemID, ItemUpdate(completedAt: .clear))
        }
    }

    /// Moves an item to another section or list. `sectionID` nil means unsectioned.
    public func move(itemID: String, toList listID: String, section sectionID: String?, before beforeID: String? = nil) async {
        if beginMove(itemID: itemID, toList: listID, section: sectionID, before: beforeID) == .applied {
            await waitForOrganization()
        }
    }

    /// Moves a custom list within its current group (its folder, or the top level).
    public func reorderList(id: String, before beforeID: String? = nil) async {
        if beginReorderList(id: id, before: beforeID) == .applied {
            await waitForOrganization()
        }
    }

    /// Moves a custom list into a folder (or to the top level when `folderID`
    /// is nil), before `beforeID` or at the end. At the top level `beforeID`
    /// can be a folder or a list. Inbox stays pinned and is never in a folder.
    public func moveList(id: String, toFolder folderID: String?, before beforeID: String? = nil) async {
        if beginMoveList(id: id, toFolder: folderID, before: beforeID) == .applied {
            await waitForOrganization()
        }
    }

    /// Moves a folder among the top-level folders and lists.
    public func moveFolder(id: String, before beforeID: String? = nil) async {
        if beginMoveFolder(id: id, before: beforeID) == .applied {
            await waitForOrganization()
        }
    }

    /// Like `move`, but shows the new order at once and saves it in the
    /// background, so a drop lands without waiting for the network. Changes are
    /// sent one at a time, in the order they were made. If one fails, the unsaved
    /// ones are undone, the saved state is reloaded, and an alert explains.
    @discardableResult
    public func beginMove(itemID: String, toList listID: String, section sectionID: String?, before beforeID: String? = nil) -> OrganizeOutcome {
        guard let item = state.item(id: itemID), !item.isPlaceholder,
              state.list(id: listID) != nil,
              sectionID == nil || state.section(id: sectionID!)?.listID == listID,
              !(state.list(id: listID)!.isInbox && sectionID != nil) else {
            alertMessage = OrganizationError.missingDestination.localizedDescription
            return .rejected
        }
        guard beforeID != itemID else { return .unchanged }
        do {
            let group = state.items(inList: listID, section: sectionID, includeCompleted: true)
                .filter { $0.isCompleted == item.isCompleted && !$0.isPlaceholder }
            let ids = group.map(\.id)
            let next = try Organization.inserting(itemID, into: ids, before: beforeID)
            guard next != ids || item.listID != listID || item.sectionID != sectionID else { return .unchanged }
            var steps: [OrganizeStep] = []
            for (index, id) in next.enumerated() {
                guard let current = state.item(id: id) else { throw OrganizationError.missingDestination }
                let rank = index - next.count
                let changesPlacement = id == itemID && (current.listID != listID || current.sectionID != sectionID)
                guard current.sortOrder != rank || changesPlacement else { continue }
                let update = ItemUpdate(
                    listID: changesPlacement ? listID : nil,
                    sectionID: changesPlacement ? NullableChange(sectionID) : .unchanged,
                    sortOrder: rank
                )
                steps.append(.item(id: id, update: update, before: current))
            }
            return commitOrganization(steps)
        } catch {
            alertMessage = Self.message(for: error)
            return .rejected
        }
    }

    @discardableResult
    public func beginReorderList(id: String, before beforeID: String? = nil) -> OrganizeOutcome {
        guard let list = state.list(id: id), !list.isInbox else {
            alertMessage = "Only custom lists can be reordered."
            return .rejected
        }
        return beginMoveList(id: id, toFolder: state.effectiveFolderID(of: list), before: beforeID)
    }

    @discardableResult
    public func beginMoveList(id: String, toFolder folderID: String?, before beforeID: String? = nil) -> OrganizeOutcome {
        guard let list = state.list(id: id), !list.isInbox else {
            alertMessage = "Only custom lists can be moved."
            return .rejected
        }
        guard folderID == nil || state.folder(id: folderID!) != nil else {
            alertMessage = OrganizationError.missingDestination.localizedDescription
            return .rejected
        }
        let ids = folderID.map { state.lists(inFolder: $0).map(\.id) } ?? state.sidebarEntries.map(\.entityID)
        do {
            let next = try Organization.inserting(id, into: ids, before: beforeID)
            let changesFolder = state.effectiveFolderID(of: list) != folderID
            guard next != ids || changesFolder else { return .unchanged }
            return commitOrganization(try orderSteps(next, movingList: id, toFolder: folderID))
        } catch {
            alertMessage = Self.message(for: error)
            return .rejected
        }
    }

    @discardableResult
    public func beginMoveFolder(id: String, before beforeID: String? = nil) -> OrganizeOutcome {
        guard state.folder(id: id) != nil else {
            alertMessage = OrganizationError.missingDestination.localizedDescription
            return .rejected
        }
        let ids = state.sidebarEntries.map(\.entityID)
        do {
            let next = try Organization.inserting(id, into: ids, before: beforeID)
            guard next != ids else { return .unchanged }
            return commitOrganization(try orderSteps(next, movingList: nil, toFolder: nil))
        } catch {
            alertMessage = Self.message(for: error)
            return .rejected
        }
    }

    /// One PATCH per row whose rank changes (ranks are `index - count`, like the
    /// web app), plus the folder change for `movingList`.
    private func orderSteps(_ ids: [String], movingList: String?, toFolder folderID: String?) throws -> [OrganizeStep] {
        var steps: [OrganizeStep] = []
        for (index, id) in ids.enumerated() {
            let rank = index - ids.count
            if let folder = state.folder(id: id) {
                guard folder.sortOrder != rank else { continue }
                steps.append(.folder(id: id, update: FolderUpdate(sortOrder: rank), before: folder))
                continue
            }
            guard let current = state.list(id: id) else { throw OrganizationError.missingDestination }
            let changesFolder = id == movingList && state.effectiveFolderID(of: current) != folderID
            guard current.sortOrder != rank || changesFolder else { continue }
            let update = ListUpdate(sortOrder: rank, folderID: changesFolder ? NullableChange(folderID) : .unchanged)
            steps.append(.list(id: id, update: update, before: current))
        }
        return steps
    }

    // MARK: - Inbox triage (confirmed before the task leaves the Inbox)

    /// Changes only the title. Returns an error message, or nil once saved.
    public func saveTitle(itemID: String, title: String) async -> String? {
        await waitForOrganization()
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter a title." }
        guard let item = state.item(id: itemID) else { return OrganizationError.missingDestination.localizedDescription }
        guard !item.isPlaceholder else { return "This item is still waiting to sync." }
        guard trimmed != item.title else { return nil }
        beginWrite()
        defer { endWrite() }
        do {
            let saved = try await api.updateItem(id: itemID, ItemUpdate(title: trimmed))
            mutateState { $0.upsert(saved) }
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    /// Moves a task to the end of a list (and section, if given). The task
    /// stays where it is until the server confirms. Returns an error message,
    /// or nil once saved.
    public func moveToDestination(itemID: String, listID: String, sectionID: String?) async -> String? {
        await waitForOrganization()
        guard let item = state.item(id: itemID) else { return OrganizationError.missingDestination.localizedDescription }
        guard !item.isPlaceholder else { return "This item is still waiting to sync." }
        guard let list = state.list(id: listID),
              sectionID == nil || state.section(id: sectionID!)?.listID == listID,
              !(list.isInbox && sectionID != nil) else {
            return OrganizationError.missingDestination.localizedDescription
        }
        let group = state.items(inList: listID, section: sectionID, includeCompleted: true).filter { $0.id != itemID }
        let rank = (group.map(\.sortOrder).max() ?? -1) + 1
        beginWrite()
        defer { endWrite() }
        do {
            let saved = try await api.updateItem(
                id: itemID,
                ItemUpdate(listID: listID, sectionID: NullableChange(sectionID), sortOrder: rank)
            )
            mutateState { $0.upsert(saved) }
            return nil
        } catch {
            return Self.message(for: error)
        }
    }

    // MARK: - Folders

    @discardableResult
    public func createFolder(name: String) async -> TaskFolder? {
        await waitForOrganization()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        beginWrite()
        defer { endWrite() }
        do {
            let folder = try await api.createFolder(NewFolder(name: trimmed, sortOrder: nextTopLevelOrder))
            mutateState { $0.folders.append(folder) }
            return folder
        } catch {
            alertMessage = Self.message(for: error)
            return nil
        }
    }

    public func renameFolder(id: String, to name: String) async {
        await waitForOrganization()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = state.folders.firstIndex(where: { $0.id == id }) else { return }
        beginWrite()
        defer { endWrite() }
        let previous = state.folders[index]
        mutateState { $0.folders[index].name = trimmed }
        do {
            let saved = try await api.updateFolder(id: id, FolderUpdate(name: trimmed))
            replaceFolder(saved)
        } catch {
            replaceFolder(previous)
            alertMessage = Self.message(for: error)
        }
    }

    /// Deletes a folder. Its lists take the folder's place at the top level,
    /// in the same order, with all their contents (server rule).
    public func deleteFolder(id: String) async {
        await waitForOrganization()
        guard state.folder(id: id) != nil else { return }
        beginWrite()
        do {
            try await api.deleteFolder(id: id)
        } catch APIError.server(status: 404, _, _) {
            // Already gone on the server.
        } catch {
            endWrite()
            alertMessage = Self.message(for: error)
            return
        }
        mutateState { $0.removeFolderKeepingLists(id: id) }
        endWrite()
        await refresh()
    }

    // MARK: - Apple Reminders import

    /// Sends reminders in batches of `ImportRemindersRequest.maxReminders`.
    /// Needs a live connection. Stops at the first failure; batches already
    /// sent stay saved, and a retry with the same IDs skips them. Refreshes
    /// state (and the badge) when it ends.
    public func importReminders(
        _ reminders: [ImportedReminder],
        installationID: String,
        onProgress: (ReminderImportProgress) -> Void = { _ in }
    ) async throws -> ReminderImportProgress {
        await waitForOrganization()
        var progress = ReminderImportProgress(total: reminders.count)
        onProgress(progress)
        do {
            _ = try await api.health()
        } catch {
            throw ReminderImportFailure(progress: progress, message: "Could not reach the server. \(Self.message(for: error))")
        }
        var start = 0
        while start < reminders.count {
            let batch = Array(reminders[start..<min(start + ImportRemindersRequest.maxReminders, reminders.count)])
            do {
                let response = try await api.importReminders(
                    ImportRemindersRequest(installationID: installationID, reminders: batch)
                )
                progress.sent += batch.count
                progress.imported += response.imported
                progress.skipped += response.skipped
                mutateState { state in
                    for item in response.items { state.upsert(item) }
                }
                onProgress(progress)
            } catch {
                // Earlier batches are saved; show them.
                await refresh()
                throw ReminderImportFailure(progress: progress, message: Self.message(for: error))
            }
            start += batch.count
        }
        await refresh()
        return progress
    }

    /// Shows the steps now and queues them to be saved. Refuses while another
    /// kind of write, a replay, or a pending sync could race with the new order.
    private func commitOrganization(_ steps: [OrganizeStep]) -> OrganizeOutcome {
        guard !steps.isEmpty else { return .unchanged }
        guard activeWrites <= (isOrganizing ? 1 : 0), !isReplaying else {
            alertMessage = "Wait for the current change to finish, then try again."
            return .rejected
        }
        guard !organizationNeedsRefresh, outbox.isEmpty else {
            alertMessage = "Refresh and sync pending changes before organizing."
            return .rejected
        }
        for step in steps { applyLocally(step) }
        organizeSteps += steps
        if organizeRunner == nil {
            isOrganizing = true
            beginWrite()
            organizeRunner = Task { await runOrganizeQueue() }
        }
        return .applied
    }

    private func runOrganizeQueue() async {
        var failure: Error?
        while let step = organizeSteps.first {
            do {
                try await send(step)
                organizeSteps.removeFirst()
            } catch {
                failure = error
                break
            }
        }
        // Whatever was not saved goes back to how it was, newest first.
        let unsaved = organizeSteps
        organizeSteps.removeAll()
        for step in unsaved.reversed() { undoLocally(step) }
        endWrite()
        if let failure {
            // PATCHes are not atomic and a response may have been lost, so reload
            // before accepting another ordering operation.
            organizationNeedsRefresh = true
            while isRefreshing { try? await Task.sleep(for: .milliseconds(50)) }
            await refresh()
            alertMessage = "Order not fully saved. \(Self.message(for: failure))"
                + (organizationNeedsRefresh ? " Refresh before organizing again." : " Showing the saved state.")
        }
        organizeRunner = nil
        isOrganizing = false
        let waiters = organizationWaiters
        organizationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func send(_ step: OrganizeStep) async throws {
        switch step {
        case .item(let id, let update, _): _ = try await api.updateItem(id: id, update)
        case .list(let id, let update, _): _ = try await api.updateList(id: id, update)
        case .folder(let id, let update, _): _ = try await api.updateFolder(id: id, update)
        }
    }

    private func applyLocally(_ step: OrganizeStep) {
        mutateState { state in
            switch step {
            case .item(let id, let update, _):
                guard let item = state.item(id: id) else { return }
                state.upsert(update.applied(to: item, now: now()))
            case .list(let id, let update, _):
                guard let index = state.lists.firstIndex(where: { $0.id == id }) else { return }
                if let rank = update.sortOrder { state.lists[index].sortOrder = rank }
                state.lists[index].folderID = update.folderID.apply(to: state.lists[index].folderID)
            case .folder(let id, let update, _):
                guard let index = state.folders.firstIndex(where: { $0.id == id }),
                      let rank = update.sortOrder else { return }
                state.folders[index].sortOrder = rank
            }
        }
    }

    private func undoLocally(_ step: OrganizeStep) {
        mutateState { state in
            switch step {
            case .item(let id, _, let before):
                guard var item = state.item(id: id) else { return }
                item.listID = before.listID
                item.sectionID = before.sectionID
                item.sortOrder = before.sortOrder
                item.updatedAt = before.updatedAt
                state.upsert(item)
            case .list(let id, _, let before):
                guard let index = state.lists.firstIndex(where: { $0.id == id }) else { return }
                state.lists[index].sortOrder = before.sortOrder
                state.lists[index].folderID = before.folderID
            case .folder(let id, _, let before):
                guard let index = state.folders.firstIndex(where: { $0.id == id }) else { return }
                state.folders[index].sortOrder = before.sortOrder
            }
        }
    }

    /// Returns once every queued ordering save has finished or been undone.
    public func waitUntilOrganized() async {
        await waitForOrganization()
    }

    private func waitForOrganization() async {
        while isOrganizing {
            await withCheckedContinuation { organizationWaiters.append($0) }
        }
    }

    // MARK: - Other edits (optimistic, rolled back on failure)

    @discardableResult
    public func updateItem(id: String, _ update: ItemUpdate, knownItem: TaskItem? = nil) async -> Bool {
        await waitForOrganization()
        guard let previous = state.item(id: id) ?? knownItem else {
            alertMessage = "This task no longer exists."
            return false
        }
        guard !previous.isPlaceholder else {
            alertMessage = "This item is still waiting to sync."
            return false
        }
        beginWrite()
        defer { endWrite() }
        mutateState { $0.upsert(update.applied(to: previous, now: now())) }
        do {
            let saved = try await api.updateItem(id: id, update)
            mutateState { $0.upsert(saved) }
            return true
        } catch {
            mutateState { $0.upsert(previous) }
            alertMessage = Self.message(for: error)
            return false
        }
    }

    @discardableResult
    public func createItem(_ body: NewItem) async -> TaskItem? {
        await waitForOrganization()
        beginWrite()
        defer { endWrite() }
        do {
            let item = try await api.createItem(body)
            mutateState { $0.upsert(item) }
            return item
        } catch {
            alertMessage = Self.message(for: error)
            return nil
        }
    }

    public func deleteItem(id: String) async {
        await waitForOrganization()
        guard let previous = state.item(id: id) else { return }
        beginWrite()
        defer { endWrite() }
        mutateState { $0.removeItem(id: id) }
        if previous.isPlaceholder {
            // Deleting a queued capture's placeholder drops the queued text.
            if let entry = outbox.first(where: {
                if case .capture(_, let placeholderID) = $0.mutation { return placeholderID == id }
                return false
            }) {
                await undoCapture(.queued(entryID: entry.id, placeholderID: id))
            }
            return
        }
        do {
            try await api.deleteItem(id: id)
        } catch APIError.server(status: 404, _, _) {
            // Already gone on the server.
        } catch {
            mutateState { $0.upsert(previous) }
            alertMessage = Self.message(for: error)
        }
    }

    @discardableResult
    public func createList(name: String) async -> TaskList? {
        await waitForOrganization()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        beginWrite()
        defer { endWrite() }
        do {
            let list = try await api.createList(NewList(name: trimmed, sortOrder: nextTopLevelOrder))
            mutateState { $0.lists.append(list) }
            return list
        } catch {
            alertMessage = Self.message(for: error)
            return nil
        }
    }

    public func deleteList(id: String) async {
        await waitForOrganization()
        guard let list = state.list(id: id), !list.isInbox else { return }
        beginWrite()
        defer { endWrite() }
        let previous = state
        mutateState { state in
            state.lists.removeAll { $0.id == id }
            state.sections.removeAll { $0.listID == id }
            state.items.removeAll { $0.listID == id }
        }
        do {
            try await api.deleteList(id: id)
        } catch APIError.server(status: 404, _, _) {
            // Already gone on the server.
        } catch {
            restoreList(id: id, from: previous)
            alertMessage = Self.message(for: error)
        }
    }

    @discardableResult
    public func createSection(listID: String, name: String) async -> TaskSection? {
        await waitForOrganization()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        beginWrite()
        defer { endWrite() }
        let nextOrder = (state.sections(inList: listID).map(\.sortOrder).max() ?? -1) + 1
        do {
            let section = try await api.createSection(NewSection(listID: listID, name: trimmed, sortOrder: nextOrder))
            mutateState { $0.sections.append(section) }
            return section
        } catch {
            alertMessage = Self.message(for: error)
            return nil
        }
    }

    public func renameSection(id: String, to name: String) async {
        await waitForOrganization()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = state.sections.firstIndex(where: { $0.id == id }) else { return }
        beginWrite()
        defer { endWrite() }
        let previous = state.sections[index]
        mutateState { $0.sections[index].name = trimmed }
        do {
            let saved = try await api.updateSection(id: id, SectionUpdate(name: trimmed))
            replaceSection(saved)
        } catch {
            replaceSection(previous)
            alertMessage = Self.message(for: error)
        }
    }

    /// Deletes a section. Its items stay in the list, unsectioned (server rule).
    public func deleteSection(id: String) async {
        await waitForOrganization()
        guard let section = state.section(id: id) else { return }
        beginWrite()
        defer { endWrite() }
        let movedIDs = state.items.filter { $0.sectionID == id }.map(\.id)
        mutateState { state in
            state.sections.removeAll { $0.id == id }
            for index in state.items.indices where state.items[index].sectionID == id {
                state.items[index].sectionID = nil
            }
        }
        do {
            try await api.deleteSection(id: id)
        } catch APIError.server(status: 404, _, _) {
            // Already gone on the server.
        } catch {
            mutateState { state in
                state.sections.append(section)
                for index in state.items.indices where movedIDs.contains(state.items[index].id) {
                    state.items[index].sectionID = id
                }
            }
            alertMessage = Self.message(for: error)
        }
    }

    // MARK: - Internals

    private enum SendResult {
        case item(TaskItem)
        case captured(CaptureResponse)
    }

    private enum PerformOutcome {
        case sent(SendResult)
        case queued(OutboxEntry)
        case failed(String)
    }

    private func perform(_ mutation: PendingMutation, mayOvertakeQueue: Bool) async -> PerformOutcome {
        let outcome = await performMutation(mutation, mayOvertakeQueue: mayOvertakeQueue)
        await refreshNextOccurrenceIfNeeded(replayError: outbox.isEmpty ? nil : syncError)
        return outcome
    }

    private func refreshNextOccurrenceIfNeeded(replayError: String?) async {
        guard needsOccurrenceRefresh, !isRefreshing, !isReplaying else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await reloadSnapshot(replayError: replayError)
    }

    private func performMutation(_ mutation: PendingMutation, mayOvertakeQueue: Bool) async -> PerformOutcome {
        await waitForOrganization()
        let previous = mutation.itemID.flatMap { state.item(id: $0) }
        if previous?.isPlaceholder == true {
            // The server does not know this item yet; its capture is still queued.
            let message = "This item is still waiting to sync."
            alertMessage = message
            return .failed(message)
        }
        beginWrite()
        defer { endWrite() }
        mutateState { $0.applyOptimistically(mutation, now: now()) }

        if !mayOvertakeQueue, !outbox.isEmpty {
            // Older changes are still queued. Queue this one behind them so the
            // server sees them in the order the user made them.
            let entry = enqueue(mutation, error: nil)
            let report = await drainOutbox()
            if report.dropped.contains(where: { $0.id == entry.id }) {
                return .failed(alertMessage ?? "The server rejected the queued change.")
            }
            return .queued(entry)
        }

        do {
            let result = try await send(mutation)
            applySent(mutation, result)
            return .sent(result)
        } catch let error where Self.isPermanent(error) {
            undoLocally(mutation, previous: previous, error: error)
            let message = Self.message(for: error)
            alertMessage = message
            return .failed(message)
        } catch {
            return .queued(enqueue(mutation, error: error))
        }
    }

    private func send(_ mutation: PendingMutation) async throws -> SendResult {
        switch mutation {
        case .complete(let itemID):
            .item(try await api.completeItem(id: itemID))
        case .snooze(let itemID, let request):
            .item(try await api.snoozeItem(id: itemID, request))
        case .capture(let request, _):
            .captured(try await api.capture(request))
        }
    }

    private func applySent(_ mutation: PendingMutation, _ result: SendResult) {
        if case .complete = mutation, case .item(let original) = result, original.recurrence != nil {
            needsOccurrenceRefresh = true
        }
        mutateState { state in
            switch result {
            case .item(let item):
                state.upsert(item)
            case .captured(let response):
                if case .capture(_, let placeholderID) = mutation {
                    state.removeItem(id: placeholderID)
                }
                for item in response.items {
                    state.upsert(item)
                }
            }
        }
    }

    /// Reverses the optimistic part of a change the server rejected.
    private func undoLocally(_ mutation: PendingMutation, previous: TaskItem?, error: Error) {
        mutateState { state in
            switch mutation {
            case .complete(let itemID), .snooze(let itemID, _):
                if case APIError.server(status: 404, _, _) = error {
                    state.removeItem(id: itemID)
                } else if let previous {
                    state.upsert(previous)
                }
                // Without `previous` (a replayed entry), the next refresh fixes the item.
            case .capture(_, let placeholderID):
                state.removeItem(id: placeholderID)
            }
        }
    }

    private func applySnapshot(_ snapshot: AppState) {
        var next = snapshot
        let time = now()
        for entry in outbox {
            next.applyOptimistically(entry.mutation, now: time)
        }
        state = next
        revision &+= 1
        lastSyncAt = time
        updateBadge()
        syncError = nil
        organizationNeedsRefresh = false
        saveState(refreshedAt: time)
    }

    private func mutateState(_ change: (inout AppState) -> Void) {
        change(&state)
        revision &+= 1
        if lastSyncAt != nil { updateBadge() }
        saveState()
    }

    private func updateBadge() {
        var effective = state
        for entry in outbox {
            effective.applyOptimistically(entry.mutation, now: now())
        }
        let count = effective.dueBadgeCount(now: now())
        badgeCount = count
        badgeUpdater?.setCount(count)
    }

    private func beginWrite() {
        activeWrites += 1
        revision &+= 1
    }

    private func endWrite() {
        activeWrites -= 1
        revision &+= 1
        if activeWrites == 0 {
            let waiters = writeWaiters
            writeWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    /// One past the last folder or top-level list, so a new one shows last.
    private var nextTopLevelOrder: Int {
        (state.sidebarEntries.map(\.rank.sortOrder).max() ?? 0) + 1
    }

    private func replaceFolder(_ folder: TaskFolder) {
        mutateState { state in
            if let index = state.folders.firstIndex(where: { $0.id == folder.id }) {
                state.folders[index] = folder
            }
        }
    }

    private func replaceSection(_ section: TaskSection) {
        mutateState { state in
            if let index = state.sections.firstIndex(where: { $0.id == section.id }) {
                state.sections[index] = section
            } else {
                state.sections.append(section)
            }
        }
    }

    private func restoreList(id: String, from previous: AppState) {
        mutateState { state in
            if let list = previous.list(id: id), state.list(id: id) == nil {
                state.lists.append(list)
            }
            for section in previous.sections where section.listID == id && state.section(id: section.id) == nil {
                state.sections.append(section)
            }
            for item in previous.items where item.listID == id && state.item(id: item.id) == nil {
                state.items.append(item)
            }
        }
    }

    private func enqueue(_ mutation: PendingMutation, error: Error?) -> OutboxEntry {
        if let error { syncError = Self.message(for: error) }
        let entry = OutboxEntry(
            mutation: mutation,
            createdAt: now(),
            attempts: error == nil ? 0 : 1,
            lastError: error.map(Self.message(for:))
        )
        outbox.append(entry)
        saveOutbox()
        return entry
    }

    private func removeOutboxEntry(_ id: UUID) {
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox.remove(at: index)
        saveOutbox()
    }

    private func recordFailedAttempt(_ id: UUID, error: Error) {
        let message = Self.message(for: error)
        syncError = message
        guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[index].attempts += 1
        outbox[index].lastError = message
        saveOutbox()
    }

    private func saveState(refreshedAt: Date? = nil) {
        do {
            try cache?.saveState(state)
        } catch {
            syncError = "Could not save the local cache: \(error.localizedDescription)"
        }
        do {
            try publishWidgetState?(state, refreshedAt)
        } catch {
            syncError = "Could not update widgets: \(error.localizedDescription)"
        }
    }

    private func saveOutbox() {
        do {
            try cache?.saveOutbox(outbox)
        } catch {
            syncError = "Could not save queued changes: \(error.localizedDescription)"
        }
    }

    private static func isPermanent(_ error: Error) -> Bool {
        (error as? APIError)?.isPermanent ?? false
    }

    static func message(for error: Error) -> String {
        (error as? APIError)?.userMessage ?? error.localizedDescription
    }
}
