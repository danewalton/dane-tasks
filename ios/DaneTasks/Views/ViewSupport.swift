import DaneTasksKit
import SwiftUI
import UIKit

enum BadgeText {
    /// Short date for row badges: "9:00 AM", "Tomorrow 9:00 AM", "Yesterday", "Dec 14".
    static func string(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return time }
        if calendar.isDateInTomorrow(date) { return "Tomorrow \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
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
