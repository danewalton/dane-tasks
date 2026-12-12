import Foundation
import Observation

/// A detail-only collection. Subtasks are not part of `/api/state` or its outbox.
@MainActor
@Observable
public final class SubtaskChecklist {
    public private(set) var rows: [Subtask]?
    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var errorMessage: String?
    public private(set) var requiresReload = false

    private let itemID: String
    private let api: any TasksAPI

    public init(itemID: String, api: any TasksAPI) {
        self.itemID = itemID
        self.api = api
    }

    public func load() async {
        guard !isSaving, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil
        do {
            rows = try await api.fetchSubtasks(itemID: itemID)
            requiresReload = false
        } catch {
            if !Task.isCancelled { errorMessage = TaskStore.message(for: error) }
        }
    }

    @discardableResult
    public func add(title: String) async -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return await save {
            let created = try await api.createSubtask(itemID: itemID, title: trimmed)
            rows?.append(created)
        }
    }

    @discardableResult
    public func rename(id: String, title: String) async -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return await update(id: id, SubtaskUpdate(title: trimmed))
    }

    @discardableResult
    public func setCompleted(_ completed: Bool, id: String) async -> Bool {
        await update(id: id, SubtaskUpdate(completed: completed))
    }

    private func update(id: String, _ body: SubtaskUpdate) async -> Bool {
        guard let index = rows?.firstIndex(where: { $0.id == id }) else { return false }
        return await save {
            let updated = try await api.updateSubtask(itemID: itemID, id: id, body)
            rows?[index] = updated
        }
    }

    @discardableResult
    public func delete(id: String) async -> Bool {
        await save {
            try await api.deleteSubtask(itemID: itemID, id: id)
            rows?.removeAll { $0.id == id }
        }
    }

    private func save(_ operation: () async throws -> Void) async -> Bool {
        guard rows != nil, !requiresReload, !isSaving, !isLoading else { return false }
        isSaving = true
        defer { isSaving = false }
        errorMessage = nil
        do {
            try await operation()
            return true
        } catch {
            // A write might already have committed before its response was lost.
            // In particular, do not allow a second POST against the stale list.
            requiresReload = true
            errorMessage = TaskStore.message(for: error)
            return false
        }
    }
}
