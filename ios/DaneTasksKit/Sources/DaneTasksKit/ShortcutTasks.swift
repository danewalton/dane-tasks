import Foundation

/// Shortcuts can save entities indefinitely. A row ID alone must never select
/// an item from a different server after Settings changes.
public struct ShortcutTask: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let list: String
    public let due: Date?

    fileprivate init(_ item: TaskItem, in state: AppState, connectionID: UUID) {
        id = "\(connectionID.uuidString):\(item.id)"
        title = item.title
        list = [state.list(id: item.listID)?.name, item.sectionID.flatMap { state.section(id: $0)?.name }]
            .compactMap { $0 }.joined(separator: " › ")
        due = item.dueAt
    }
}

public struct ShortcutTasks: Sendable {
    private let api: any TasksAPI
    private let connectionID: UUID

    public init(api: any TasksAPI, connectionID: UUID) {
        self.api = api
        self.connectionID = connectionID
    }

    public func add(_ text: String, timeZone: TimeZone = .current) async throws -> CaptureResponse {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TaskEntryError.emptyTitle }
        let result = try await api.capture(CaptureRequest(text: text, timezone: timeZone.identifier, source: "shortcut"))
        guard !result.items.isEmpty else { throw TaskEntryError.noItems }
        return result
    }

    public func choices(matching text: String = "") async throws -> [ShortcutTask] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let state = try await api.fetchState()
        return state.items.filter {
            !$0.isCompleted && !$0.isPlaceholder && (query.isEmpty || $0.title.localizedStandardContains(query))
        }
        .sorted { ($0.title, $0.id) < ($1.title, $1.id) }
        .map { ShortcutTask($0, in: state, connectionID: connectionID) }
    }

    public func complete(selection: String) async throws -> TaskItem {
        let prefix = "\(connectionID.uuidString):"
        guard selection.hasPrefix(prefix) else { throw TaskEntryError.changedConnection }
        let id = String(selection.dropFirst(prefix.count))
        let safeCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard !id.isEmpty, !id.hasPrefix(TaskItem.placeholderPrefix),
              id.rangeOfCharacter(from: safeCharacters.inverted) == nil else {
            throw TaskEntryError.missingTask
        }
        do {
            return try await api.completeItem(id: id)
        } catch APIError.server(status: 404, _, _) {
            throw TaskEntryError.missingTask
        }
    }
}
