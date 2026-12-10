import DaneTasksKit
import SwiftUI

@MainActor
struct SearchView: View {
    @Environment(TaskStore.self) private var store
    @State private var text = ""
    @State private var search: ItemSearch

    init(api: any TasksAPI) {
        _search = State(initialValue: ItemSearch(api: api))
    }

    var body: some View {
        Group {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView("Search All Lists", systemImage: "magnifyingglass",
                                       description: Text("Find titles and notes, including tasks completed in the last 30 days."))
            } else if search.isSearching {
                ProgressView("Searching…")
            } else if let error = search.errorMessage {
                ContentUnavailableView {
                    Label("Search Failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry") { Task { await search.search(text) } }
                }
            } else if search.items.isEmpty {
                ContentUnavailableView.search(text: search.query)
            } else {
                List(search.items) { item in
                    HStack(alignment: .top) {
                        Image(systemName: item.isCompleted ? "checkmark.circle.fill" : "circle")
                            .accessibilityLabel(item.isCompleted ? "Completed" : "Open")
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title)
                            Text("\(store.state.list(id: item.listID)?.name ?? "List") · \(item.isCompleted ? "Completed" : "Open")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !item.notes.isEmpty {
                                Text(item.notes)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Search")
        .searchable(text: $text, prompt: "Titles and notes in all lists")
        .task(id: text) {
            await search.search(text)
        }
    }
}
