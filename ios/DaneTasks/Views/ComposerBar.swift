import DaneTasksKit
import SwiftUI

/// A keyboard-anchored bar for adding tasks one after another.
///
/// `onSubmit` receives the trimmed text and optional repeat rule; on success the field
/// clears and keeps focus so several tasks can be typed in a row, on `false` the text stays.
/// The destination chip and a Done button appear while the field is focused; `onDismiss` runs when
/// the user taps Done or the field loses focus, so the host can hide the bar. Pass `autofocus: true`
/// when the host shows the bar in response to a tap. Hosts that scroll should use
/// `.scrollDismissesKeyboard(.interactively)` (SwiftUI) or `keyboardDismissMode = .interactive` (UIKit).
struct ComposerBar: View {
    var placeholder: String = "New Task"
    var destinationLabel: String?
    var autofocus = false
    var onDismiss: (() -> Void)?
    var onSubmit: (String, TaskRecurrence?) async -> Bool

    @State private var text = ""
    @State private var recurrence: TaskRecurrence?
    @State private var isSubmitting = false
    @State private var isRefocusing = false
    @FocusState private var isFocused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !trimmed.isEmpty && !isSubmitting }

    var body: some View {
        VStack(spacing: 8) {
            if isFocused, destinationLabel != nil || onDismiss != nil {
                accessoryRow
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            field
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .animation(.snappy(duration: 0.25), value: isFocused)
        .onChange(of: isFocused) { _, focused in
            if !focused && !isRefocusing { onDismiss?() }
        }
        .task {
            guard autofocus else { return }
            try? await Task.sleep(for: .milliseconds(150))
            isFocused = true
        }
    }

    private var accessoryRow: some View {
        HStack(spacing: 8) {
            if let destinationLabel {
                Label(destinationLabel, systemImage: "arrow.turn.down.right")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .composerGlass(in: Capsule())
                    .accessibilityLabel("Adding to \(destinationLabel)")
            }
            Spacer(minLength: 0)
            Menu {
                RecurrencePicker(selection: $recurrence)
                    .pickerStyle(.inline)
            } label: {
                Label(recurrence?.label ?? "Repeat", systemImage: "repeat")
                    .font(.subheadline)
            }
            .accessibilityLabel("Repeat")
            .accessibilityValue(recurrence?.label ?? "Never")
            .disabled(isSubmitting)
            Button("Done") {
                Haptics.selectionChanged()
                isFocused = false
            }
            .font(.body.weight(.semibold))
        }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.accentColor))
                .accessibilityHidden(true)

            TextField(placeholder, text: $text)
                .focused($isFocused)
                .submitLabel(.send)
                .textInputAutocapitalization(.sentences)
                .onSubmit(submit)

            Button(action: submit) {
                ZStack {
                    if isSubmitting {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title)
                            .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
                    }
                }
                .frame(width: 32, height: 32)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Add task")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .composerGlass(in: Capsule())
    }

    private func submit() {
        let value = trimmed
        guard !value.isEmpty, !isSubmitting else {
            // Return on an empty field keeps the keyboard up.
            isFocused = true
            return
        }
        isSubmitting = true
        // Return resigns focus on its own; ask for it back right away.
        isRefocusing = true
        isFocused = true
        Task {
            let added = await onSubmit(value, recurrence)
            isSubmitting = false
            if added {
                // Keep anything typed while the task was being added.
                if trimmed == value { text = "" }
                recurrence = nil
                Haptics.tap()
            } else {
                Haptics.warning()
            }
            isFocused = true
            try? await Task.sleep(for: .milliseconds(200))
            isRefocusing = false
        }
    }
}

/// Shows a `ComposerBar` above the keyboard while `isPresented` is true, and hides
/// the floating "+" button so the two never overlap.
private struct ComposerBarModifier: ViewModifier {
    @Environment(AppRouter.self) private var router

    @Binding var isPresented: Bool
    let placeholder: String
    let destinationLabel: String?
    let onSubmit: (String, TaskRecurrence?) async -> Bool

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if isPresented {
                    ComposerBar(
                        placeholder: placeholder,
                        destinationLabel: destinationLabel,
                        autofocus: true,
                        onDismiss: { isPresented = false },
                        onSubmit: onSubmit
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.28), value: isPresented)
            .onChange(of: isPresented) { _, presented in
                router.isComposing = presented
            }
            .onDisappear { router.isComposing = false }
    }
}

extension View {
    func composerBar(
        isPresented: Binding<Bool>,
        placeholder: String = "New Task",
        destinationLabel: String? = nil,
        onSubmit: @escaping (String, TaskRecurrence?) async -> Bool
    ) -> some View {
        modifier(ComposerBarModifier(
            isPresented: isPresented,
            placeholder: placeholder,
            destinationLabel: destinationLabel,
            onSubmit: onSubmit
        ))
    }
}

private extension View {
    /// Liquid Glass on iOS 26, a material before that.
    @ViewBuilder
    func composerGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Color(.separator).opacity(0.5), lineWidth: 0.5))
        }
    }
}

#Preview {
    Color(.systemGroupedBackground)
        .safeAreaInset(edge: .bottom) {
            ComposerBar(placeholder: "New Task", destinationLabel: "Groceries · Produce", autofocus: true) { _, _ in
                try? await Task.sleep(for: .milliseconds(400))
                return true
            }
        }
}
