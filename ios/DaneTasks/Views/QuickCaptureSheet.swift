import DaneTasksKit
import SwiftUI

/// Freehand text -> `POST /api/capture`. The server works out the title,
/// list, section, and dates. Shows what it created, with one-tap Undo.
struct QuickCaptureSheet: View {
    @Environment(TaskStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var text = ""
    @State private var isSending = false
    @State private var isPreviewing = false
    @State private var outcome: CaptureOutcome?
    @State private var preview: CapturePreviewResponse?
    @State private var previewItems: [PreviewItemDraft] = []
    @State private var previewError: String?
    @State private var isUndone = false
    @FocusState private var isFocused: Bool

    private struct PreviewItemDraft: Identifiable {
        let id = UUID()
        var item: CapturePreviewItem
    }

    private static let examples = [
        "Buy milk tomorrow at 5pm",
        "Call the dentist next Monday morning",
        "Add eggs and spinach to groceries",
        "Water the plants every Monday",
    ]

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var failureMessage: String? {
        if case .failed(let message) = outcome { return message }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    inputCard

                    if let outcome {
                        result(outcome)
                    } else if let preview {
                        capturePreview(preview)
                    } else if trimmed.isEmpty {
                        examples
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: outcome)
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: trimmed.isEmpty)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Quick Capture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(outcome == nil ? "Cancel" : "Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending || isPreviewing {
                        ProgressView()
                    } else {
                        Button(preview == nil ? "Add" : "Save") { send() }
                            .fontWeight(.semibold)
                            .disabled(trimmed.isEmpty || (preview != nil && previewItems.isEmpty))
                    }
                }
            }
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                isFocused = true
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .storeAlert()
    }

    // MARK: - Input

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Buy milk tomorrow at 5pm", text: $text, axis: .vertical)
                .font(.title3)
                .lineLimit(2...6)
                .focused($isFocused)
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(failureMessage == nil ? Color.clear : Color.red.opacity(0.6), lineWidth: 1.5)
                )

            Text("Write it the way you'd say it. Add a list, a day, or a time and it gets filled in for you.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            if outcome == nil {
                Button {
                    previewCapture()
                } label: {
                    Label("Preview before adding", systemImage: "calendar.badge.clock")
                        .font(.subheadline.weight(.medium))
                }
                .disabled(trimmed.isEmpty || isSending || isPreviewing)
            }
            if let previewError {
                Text(previewError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: text) { _, _ in
            preview = nil
            previewItems = []
            previewError = nil
        }
    }

    private func capturePreview(_ response: CapturePreviewResponse) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Review before adding", systemImage: "eye")
                .font(.headline)
            Text("Check the dates, then tap Save. The regular Add button skips this review.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let warning = response.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
            ForEach(previewItems) { item in
                previewItem(item)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func previewItem(_ draft: PreviewItemDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let index = previewItems.firstIndex(where: { $0.id == draft.id }), index > 0 {
                Divider()
            }
            Text(draft.item.title)
                .font(.body.weight(.medium))
            Text(placeName(for: draft.item))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Toggle("Due date", isOn: Binding(
                get: { previewDraft(id: draft.id)?.dueAt != nil },
                set: { enabled in
                    updatePreviewDraft(id: draft.id) {
                        $0.dueAt = enabled ? QuickDate.today.date(from: nil, now: Date()) : nil
                    }
                }
            ))
            if let dueAt = previewDraft(id: draft.id)?.dueAt {
                DatePicker("Due", selection: Binding(
                    get: { previewDraft(id: draft.id)?.dueAt ?? dueAt },
                    set: { value in updatePreviewDraft(id: draft.id) { $0.dueAt = value } }
                ), displayedComponents: [.date, .hourAndMinute])
            }
            Toggle("Reminder", isOn: Binding(
                get: { previewDraft(id: draft.id)?.remindAt != nil },
                set: { enabled in
                    updatePreviewDraft(id: draft.id) {
                        $0.remindAt = enabled ? QuickDate.today.date(from: nil, now: Date()) : nil
                    }
                }
            ))
            if let remindAt = previewDraft(id: draft.id)?.remindAt {
                DatePicker("Remind", selection: Binding(
                    get: { previewDraft(id: draft.id)?.remindAt ?? remindAt },
                    set: { value in updatePreviewDraft(id: draft.id) { $0.remindAt = value } }
                ), displayedComponents: [.date, .hourAndMinute])
            }
        }
        .font(.subheadline)
    }

    private func previewDraft(id: UUID) -> CapturePreviewItem? {
        previewItems.first { $0.id == id }?.item
    }

    private func updatePreviewDraft(id: UUID, _ update: (inout CapturePreviewItem) -> Void) {
        guard let index = previewItems.firstIndex(where: { $0.id == id }) else { return }
        update(&previewItems[index].item)
    }

    private var examples: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Try something like")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            ChipFlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(Self.examples, id: \.self) { example in
                    Button {
                        Haptics.selectionChanged()
                        text = example
                        isFocused = true
                    } label: {
                        Text(example)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color(.secondarySystemGroupedBackground)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Fills in the example")
                }
            }
        }
        .transition(.opacity)
    }

    // MARK: - Result

    @ViewBuilder
    private func result(_ outcome: CaptureOutcome) -> some View {
        switch outcome {
        case .created(let items, let warning):
            VStack(alignment: .leading, spacing: 12) {
                resultHeader(isUndone ? "Undone" : "Added", systemImage: isUndone ? "arrow.uturn.backward.circle.fill" : "checkmark.circle.fill")
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider().padding(.leading, 52) }
                        createdRow(item)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                )
                undoButton(outcome)
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        case .queued:
            VStack(alignment: .leading, spacing: 12) {
                resultHeader(isUndone ? "Undone" : "Saved on this phone", systemImage: isUndone ? "arrow.uturn.backward.circle.fill" : "icloud.and.arrow.up.fill", tint: .orange)
                Text("The server can't be reached right now. It will be added as soon as you're back online.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                undoButton(outcome)
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("That didn't work", systemImage: "xmark.octagon.fill")
                    .font(.headline)
                    .foregroundStyle(.red)
                Text("\(message) Your text is still here, so you can try again.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .transition(.opacity)
        }
    }

    private func resultHeader(_ title: String, systemImage: String, tint: Color = .green) -> some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
            .foregroundStyle(isUndone ? Color.secondary : tint)
            .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? 0 : (outcome?.hashValue ?? 0))
    }

    private func createdRow(_ item: TaskItem) -> some View {
        let list = store.state.list(id: item.listID)
        return HStack(alignment: .top, spacing: 12) {
            if let list {
                ListIcon(list: list, size: 28)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.body)
                    .strikethrough(isUndone)
                    .foregroundStyle(isUndone ? Color.secondary : Color.primary)
                ChipFlowLayout(spacing: 10, lineSpacing: 2) {
                    MetaLabel(text: placeName(for: item))
                    if let dueAt = item.dueAt {
                        MetaLabel(text: BadgeText.string(for: dueAt), systemImage: "calendar")
                            .accessibilityLabel("Due \(BadgeText.string(for: dueAt))")
                    }
                    if let remindAt = item.remindAt, remindAt != item.dueAt {
                        MetaLabel(text: BadgeText.string(for: remindAt), systemImage: "bell.fill")
                            .accessibilityLabel("Reminder \(BadgeText.string(for: remindAt))")
                    }
                    if let recurrence = item.recurrence {
                        MetaLabel(text: recurrence.label, systemImage: "repeat")
                            .accessibilityLabel("Repeats \(recurrence.rawValue)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func undoButton(_ outcome: CaptureOutcome) -> some View {
        if !isUndone {
            Button {
                Haptics.tap()
                isUndone = true
                Task { await store.undoCapture(outcome) }
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(.bordered)
        }
    }

    /// "Groceries / Dairy", or just the list name.
    private func placeName(for item: TaskItem) -> String {
        let listName = store.state.list(id: item.listID)?.name ?? "New list"
        guard let sectionID = item.sectionID, let section = store.state.section(id: sectionID) else { return listName }
        return "\(listName) / \(section.name)"
    }

    private func placeName(for item: CapturePreviewItem) -> String {
        let listName = store.state.list(id: item.listID)?.name ?? "Inbox"
        guard let sectionID = item.sectionID, let section = store.state.section(id: sectionID) else { return listName }
        return "\(listName) / \(section.name)"
    }

    // MARK: - Sending

    private func previewCapture() {
        guard !trimmed.isEmpty, !isSending, !isPreviewing else { return }
        isPreviewing = true
        previewError = nil
        Task { @MainActor in
            defer { isPreviewing = false }
            do {
                let response = try await store.previewCapture(
                    text: text,
                    timeZone: TimeZone.current.identifier
                )
                previewItems = response.items.map { PreviewItemDraft(item: $0) }
                preview = response
            } catch {
                previewError = error.localizedDescription
            }
        }
    }

    private func send() {
        let input = text
        guard !trimmed.isEmpty, !isSending else { return }
        let reviewedItems = preview == nil ? nil : previewItems.map(\.item)
        isSending = true
        Task { @MainActor in
            let result = await store.capture(
                text: input,
                timeZone: TimeZone.current.identifier,
                source: "ios",
                previewItems: reviewedItems
            )
            isSending = false
            isUndone = false
            outcome = result
            preview = nil
            previewItems = []
            if case .failed = result {
                // Keep what was typed so nothing is lost.
                Haptics.error()
                isFocused = true
                return
            }
            Haptics.success()
            // Ready for the next capture.
            text = ""
            isFocused = true
        }
    }
}

#Preview {
    QuickCaptureSheet()
        .appEnvironment(.preview())
}
