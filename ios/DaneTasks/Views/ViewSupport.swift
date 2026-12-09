import DaneTasksKit
import SwiftUI
import UIKit

extension Color {
    /// A list's `color`: a hex value like `#34C759` or a name like `green`.
    init?(listColor: String?) {
        guard let raw = listColor?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        let named: [String: Color] = [
            "red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint,
            "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple,
            "pink": .pink, "brown": .brown, "gray": .gray, "grey": .gray,
        ]
        if let color = named[raw] {
            self = color
            return
        }
        let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

/// A list's SF Symbol, falling back to a plain list symbol.
struct ListIcon: View {
    let list: TaskList

    var body: some View {
        Image(systemName: symbolName)
            .foregroundStyle(Color(listColor: list.color) ?? .accentColor)
            .frame(width: 28)
    }

    private var symbolName: String {
        if list.isInbox { return "tray" }
        if let icon = list.icon, UIImage(systemName: icon) != nil { return icon }
        return "list.bullet"
    }
}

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
