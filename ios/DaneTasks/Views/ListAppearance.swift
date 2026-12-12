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

extension TaskList {
    /// The list's own color, or the app accent when it has none.
    var tint: Color { Color(listColor: color) ?? .accentColor }

    /// The SF Symbol for the list, falling back to a plain list symbol.
    var symbolName: String {
        if isInbox { return "tray.fill" }
        if let icon, UIImage(systemName: icon) != nil { return icon }
        return "list.bullet"
    }
}

/// A list's symbol on a colored circle, like the lists in Apple Reminders.
struct ListIcon: View {
    let list: TaskList
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: list.symbolName)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(list.tint.gradient))
            .accessibilityHidden(true)
    }
}

/// A folder on a neutral rounded square, so folders never look like a list.
struct FolderIcon: View {
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: "folder.fill")
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).fill(Color.gray.gradient))
            .accessibilityHidden(true)
    }
}
