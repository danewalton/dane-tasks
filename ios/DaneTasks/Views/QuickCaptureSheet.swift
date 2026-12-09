import DaneTasksKit
import SwiftUI

/// Freehand text -> `POST /api/capture`. The server works out the title,
/// list, section, and dates. Shows what it created, with one-tap Undo.
struct QuickCaptureSheet: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var isSending = false
    @State private var outcome: CaptureOutcome?
    @State private var isUndone = false
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Buy milk tomorrow at 5pm", text: $text, axis: .vertical)
                        .lineLimit(2...6)
                        .focused($isFocused)
                } footer: {
                    Text("Mention a list, section, due date, or reminder and the server sorts it out.")
                }

                if let outcome {
                    result(outcome)
                }
            }
            .navigationTitle("Quick Capture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(outcome == nil ? "Cancel" : "Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending {
                        ProgressView()
                    } else {
                        Button("Add") { send() }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .onAppear { isFocused = true }
        }
        .presentationDetents([.medium, .large])
        .storeAlert()
    }

    @ViewBuilder
    private func result(_ outcome: CaptureOutcome) -> some View {
        switch outcome {
        case .created(let items, let warning):
            Section(isUndone ? "Undone" : "Added") {
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                ForEach(items) { item in
                    createdRow(item)
                }
                undoButton(outcome)
            }
        case .queued:
            Section(isUndone ? "Undone" : "Saved Offline") {
                Text("It will be sent when the server can be reached.")
                    .foregroundStyle(.secondary)
                undoButton(outcome)
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "xmark.octagon")
                    .foregroundStyle(.red)
            }
        }
    }

    private func createdRow(_ item: TaskItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title)
                .strikethrough(isUndone)
            HStack(spacing: 10) {
                Label(placeName(for: item), systemImage: "list.bullet")
                if let dueAt = item.dueAt {
                    Label(BadgeText.string(for: dueAt), systemImage: "calendar")
                }
                if let remindAt = item.remindAt {
                    Label(BadgeText.string(for: remindAt), systemImage: "bell")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func undoButton(_ outcome: CaptureOutcome) -> some View {
        if !isUndone {
            Button {
                isUndone = true
                Task { await store.undoCapture(outcome) }
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
        }
    }

    /// "Groceries / Dairy", or just the list name.
    private func placeName(for item: TaskItem) -> String {
        let listName = store.state.list(id: item.listID)?.name ?? "New list"
        guard let sectionID = item.sectionID, let section = store.state.section(id: sectionID) else { return listName }
        return "\(listName) / \(section.name)"
    }

    private func send() {
        let input = text
        isSending = true
        Task { @MainActor in
            let result = await store.capture(text: input, timeZone: TimeZone.current.identifier, source: "ios")
            isSending = false
            isUndone = false
            outcome = result
            if case .failed = result {
                return
            }
            // Ready for the next capture.
            text = ""
        }
    }
}

#Preview {
    QuickCaptureSheet()
        .appEnvironment(.preview())
}
