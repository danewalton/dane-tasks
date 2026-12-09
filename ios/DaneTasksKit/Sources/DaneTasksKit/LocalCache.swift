import Foundation

/// A change that failed to reach the server and waits to be sent again.
/// Only complete, snooze, and capture are queued; other edits roll back instead.
public enum PendingMutation: Codable, Hashable, Sendable {
    case complete(itemID: String)
    case snooze(itemID: String, request: SnoozeRequest)
    /// `placeholderID` is the local item shown in the Inbox until the server
    /// returns the real items.
    case capture(request: CaptureRequest, placeholderID: String)

    public var itemID: String? {
        switch self {
        case .complete(let itemID), .snooze(let itemID, _): itemID
        case .capture: nil
        }
    }
}

public struct OutboxEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let mutation: PendingMutation
    public let createdAt: Date
    public var attempts: Int
    public var lastError: String?

    public init(id: UUID = UUID(), mutation: PendingMutation, createdAt: Date, attempts: Int = 0, lastError: String? = nil) {
        self.id = id
        self.mutation = mutation
        self.createdAt = createdAt
        self.attempts = attempts
        self.lastError = lastError
    }
}

/// JSON files on disk: the last known state (for instant launch) and the outbox.
///
/// Files are written atomically, so a crash mid-write leaves the old file.
/// A file that cannot be read (missing, corrupt, or from a newer format) is
/// treated as empty; the next refresh rebuilds the state.
public struct LocalCache: Sendable {
    public let directory: URL

    private static let formatVersion = 1

    public init(directory: URL) {
        self.directory = directory
    }

    /// `Application Support/DaneTasks`. A widget or share extension would move
    /// this into an App Group container instead.
    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DaneTasks", isDirectory: true)
    }

    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var outboxURL: URL { directory.appendingPathComponent("outbox.json") }

    public func loadState() -> AppState? {
        read(AppState.self, from: stateURL)
    }

    public func saveState(_ state: AppState) throws {
        try write(state, to: stateURL)
    }

    public func loadOutbox() -> [OutboxEntry] {
        read([OutboxEntry].self, from: outboxURL) ?? []
    }

    public func saveOutbox(_ entries: [OutboxEntry]) throws {
        try write(entries, to: outboxURL)
    }

    private struct Envelope<Value: Codable>: Codable {
        var version: Int
        var value: Value
    }

    private func read<Value: Codable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url),
              let envelope = try? APIJSON.makeDecoder().decode(Envelope<Value>.self, from: data),
              envelope.version == Self.formatVersion
        else { return nil }
        return envelope.value
    }

    private func write<Value: Codable>(_ value: Value, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try APIJSON.makeEncoder().encode(Envelope(version: Self.formatVersion, value: value))
        try data.write(to: url, options: .atomic)
    }
}
