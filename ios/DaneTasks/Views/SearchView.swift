import DaneTasksKit
import SwiftUI

@MainActor
struct SearchView: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text = ""
    @State private var search: ItemSearch
    /// Results that were in the store when the search finished, so a task
    /// deleted from a result row can drop out of the list.
    @State private var knownIDs: Set<String> = []

    private struct SearchRequest: Equatable {
        let text: String
        let syncedAt: Date?
    }

    init(api: any TasksAPI) {
        _search = State(initialValue: ItemSearch(api: api))
    }

    private var isTextEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Search results come from the server as a snapshot. Rows show the store's
    /// copy when it has one, so completing a result updates it right away.
    private var results: [TaskItem] {
        search.items.compactMap { item in
            let current = store.state.item(id: item.id)
            if current == nil && knownIDs.contains(item.id) { return nil }
            return current ?? item
        }
    }

    var body: some View {
        Group {
            if isTextEmpty {
                ContentUnavailableView(
                    "Search All Lists",
                    systemImage: "magnifyingglass",
                    description: Text("Find tasks by title or notes. Tasks finished in the last 30 days show up too.")
                )
            } else if search.isSearching {
                ProgressView("Searching…")
            } else if let error = search.errorMessage {
                ContentUnavailableView {
                    Label("Search Didn't Work", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await search.search(text) } }
                        .buttonStyle(.bordered)
                }
            } else if results.isEmpty {
                ContentUnavailableView.search(text: search.query)
            } else {
                resultList
            }
        }
        .navigationTitle("Search")
        .searchable(text: $text, prompt: "Search tasks and notes")
        // A full refresh can add a server-created occurrence that wasn't in
        // the search result IDs, even though the query hasn't changed.
        .task(id: SearchRequest(text: text, syncedAt: store.lastSyncAt)) {
            // Wait for a pause in typing before asking the server.
            if !isTextEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            await search.search(text)
        }
        .onChange(of: search.items) { _, items in
            knownIDs = Set(items.compactMap { store.state.item(id: $0.id)?.id })
        }
    }

    private var resultList: some View {
        let open = results.filter { !$0.isCompleted }
        let completed = results.filter(\.isCompleted)
        return List {
            if !open.isEmpty {
                Section {
                    ForEach(open) { ItemRowView(item: $0, showsList: true) }
                } header: {
                    header("Open", count: open.count)
                }
            }
            if !completed.isEmpty {
                Section {
                    ForEach(completed) { ItemRowView(item: $0, showsList: true) }
                } header: {
                    header("Completed", count: completed.count)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: results.map(\.id))
    }

    private func header(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text("\(count)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
