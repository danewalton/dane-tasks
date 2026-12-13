import DaneTasksKit
import SwiftUI
import UIKit

enum BadgeText {
    /// Short date for row chips: "Today at 3:00 PM", "Tomorrow", "Yesterday at 5:00 PM",
    /// "Wed, Dec 16" within a week, otherwise "Dec 20" (with the year when it differs).
    /// A midnight time means no time of day, so it is left out.
    static func string(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let hasTime = (parts.hour ?? 0) != 0 || (parts.minute ?? 0) != 0
        let time = date.formatted(date: .omitted, time: .shortened)
        func relative(_ name: String) -> String { hasTime ? "\(name) at \(time)" : name }

        if calendar.isDateInToday(date) { return relative("Today") }
        if calendar.isDateInTomorrow(date) { return relative("Tomorrow") }
        if calendar.isDateInYesterday(date) { return relative("Yesterday") }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if abs(days) < 7 {
            return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
        let sameYear = calendar.isDate(date, equalTo: now, toGranularity: .year)
        return sameYear
            ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

private struct CaptureButtonClearanceKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// Bottom scroll-content clearance for the floating Quick Capture button.
    var captureButtonClearance: CGFloat {
        get { self[CaptureButtonClearanceKey.self] }
        set { self[CaptureButtonClearanceKey.self] = newValue }
    }
}

/// The floating "+" button that opens Quick Capture.
private struct CaptureButtonModifier: ViewModifier {
    @Environment(AppRouter.self) private var router
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 56
    private let buttonPadding: CGFloat = 20

    private var clearance: CGFloat {
        router.isComposing ? 0 : size + buttonPadding * 2
    }

    func body(content: Content) -> some View {
        content
            // Reserve scrollable bottom clearance without clipping the list above the tab bar.
            .contentMargins(.bottom, clearance, for: .scrollContent)
            .environment(\.captureButtonClearance, clearance)
            .overlay(alignment: .bottomTrailing) {
                if !router.isComposing {
                    button
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.25), value: router.isComposing)
    }

    private var button: some View {
        Button {
            Haptics.tap()
            router.isCapturing = true
        } label: {
            Image(systemName: "plus")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .modifier(CaptureButtonBackground())
                .contentShape(Circle())
        }
        .buttonStyle(CaptureButtonStyle())
        .padding(buttonPadding)
        .accessibilityLabel("Quick Capture")
        .accessibilityHint("Add a task by typing it")
    }
}

/// Liquid Glass on iOS 26, a tinted circle before that.
private struct CaptureButtonBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(.regular.tint(Color.accentColor).interactive(), in: .circle)
        } else {
            content
                .background(Circle().fill(Color.accentColor.gradient))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
        }
    }
}

/// A gentle shrink while pressed. iOS 26 glass animates its own press.
private struct CaptureButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Shows `TaskStore.alertMessage` (a failed action) as an alert.
private struct StoreAlertModifier: ViewModifier {
    @Environment(TaskStore.self) private var store

    func body(content: Content) -> some View {
        content
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { store.alertMessage != nil },
                    set: { if !$0 { store.alertMessage = nil } }
                ),
                presenting: store.alertMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .onChange(of: store.alertMessage) { _, message in
                if message != nil { Haptics.warning() }
            }
    }
}

extension View {
    func captureButton() -> some View {
        modifier(CaptureButtonModifier())
    }

    func storeAlert() -> some View {
        modifier(StoreAlertModifier())
    }
}
