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

/// The floating "+" button that opens Quick Capture.
private struct CaptureButtonModifier: ViewModifier {
    @Environment(AppRouter.self) private var router

    func body(content: Content) -> some View {
        content
            // Lets the last row scroll above the button.
            .contentMargins(.bottom, 88, for: .scrollContent)
            .overlay(alignment: .bottomTrailing) {
                Button {
                    router.isCapturing = true
                } label: {
                    Image(systemName: "plus")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.accentColor))
                        .shadow(radius: 4, y: 2)
                }
                .padding(20)
                .accessibilityLabel("Quick Capture")
            }
    }
}

/// Shows `TaskStore.alertMessage` (a failed action) as an alert.
private struct StoreAlertModifier: ViewModifier {
    @Environment(TaskStore.self) private var store

    func body(content: Content) -> some View {
        content.alert(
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
