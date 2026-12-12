import Foundation

/// A literal Inbox item, not freehand capture: the parser must not discard a shared link.
public struct ShareDraft: Equatable, Sendable {
    public var title: String
    public var notes: String
    public let link: URL?

    public init?(text: String?, url: URL?, suggestedTitle: String? = nil) {
        let text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let url, !Self.isWebLink(url) { return nil }
        let textURL = text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
            ? URL(string: text).flatMap { Self.isWebLink($0) ? $0 : nil } : nil
        let link = url ?? textURL
        let body = text == link?.absoluteString ? "" : text
        guard !body.isEmpty || link != nil else { return nil }
        self.link = link

        let suggestion = (suggestedTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let heading = !suggestion.isEmpty && suggestion != link?.absoluteString ? suggestion : firstLine
        let fullTitle = heading.isEmpty ? "Read \(link?.host ?? "link")" : heading
        title = fullTitle.count > 80 ? String(fullTitle.prefix(79)) + "…" : fullTitle
        notes = body != title || body.localizedCaseInsensitiveContains("http://")
            || body.localizedCaseInsensitiveContains("https://") ? body : ""
    }

    public func item(in inboxID: String) throws -> NewItem {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw TaskEntryError.emptyTitle }
        var body = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if let source = link?.absoluteString, !body.components(separatedBy: .whitespacesAndNewlines).contains(source) {
            body += (body.isEmpty ? "" : "\n\n") + source
        }
        return NewItem(listID: inboxID, title: title, notes: body)
    }

    /// Validate both the preview and shared Inbox against the credential used
    /// by `api`. The extension is never a second writer to the app's outbox.
    public func save(
        previewedConnection: UUID, connection: UUID, snapshot: WidgetSnapshot?, api: any TasksAPI
    ) async throws {
        guard connection == previewedConnection else { throw TaskEntryError.changedConnection }
        guard let snapshot else { throw TaskEntryError.missingInbox }
        let item = try item(in: snapshot.shareInbox(for: connection))
        _ = try await api.createItem(item)
    }

    private static func isWebLink(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && !(url.host ?? "").isEmpty
    }
}

public enum TaskEntryError: LocalizedError {
    case notConfigured, changedConnection, missingInbox, emptyTitle, missingTask, unsupportedShare, noItems

    public var errorDescription: String? {
        switch self {
        case .notConfigured: "Open Tasks → Settings and save your server address and token first."
        case .changedConnection: "The connection changed. Choose the task or share again from the current connection."
        case .missingInbox: "Open Tasks and refresh Inbox once, then share again."
        case .emptyTitle: "Enter a task title before saving."
        case .missingTask: "This task is no longer available. Choose an open task from the current connection."
        case .unsupportedShare: "Share text or a web link from its app. Files and images aren’t supported."
        case .noItems: "The server returned no tasks. Check your Inbox before trying again."
        }
    }

    public static func message(for error: Error) -> String {
        switch error {
        case APIError.server(let status, _, _) where status == 401 || status == 403:
            "The server rejected the token. Update it in Tasks → Settings."
        case APIError.transport:
            "Couldn’t reach the server. Check your connection and server address."
        case APIError.notConfigured:
            TaskEntryError.notConfigured.localizedDescription
        default: error.localizedDescription
        }
    }
}
