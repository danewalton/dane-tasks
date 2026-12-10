import Foundation
import Observation

/// Search results are a separate, partial snapshot, never the store's full state.
@MainActor
@Observable
public final class ItemSearch {
    public private(set) var items: [TaskItem] = []
    public private(set) var isSearching = false
    public private(set) var errorMessage: String?
    public private(set) var query = ""
    private let api: any TasksAPI
    @ObservationIgnored private var generation = 0

    public init(api: any TasksAPI) {
        self.api = api
    }

    public func search(_ text: String) async {
        generation &+= 1
        let requestGeneration = generation
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        items = []
        errorMessage = nil
        isSearching = !query.isEmpty
        guard isSearching else { return }
        defer {
            if generation == requestGeneration { isSearching = false }
        }
        do {
            let response = try await api.searchItems(query: query)
            guard generation == requestGeneration, !Task.isCancelled else { return }
            items = response.items
        } catch {
            guard generation == requestGeneration, !Task.isCancelled else { return }
            errorMessage = TaskStore.message(for: error)
        }
    }
}
