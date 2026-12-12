import UIKit

/// Small, consistent haptics. iOS already turns these off when the user disables
/// System Haptics, so callers never need to check.
@MainActor
enum Haptics {
    private static let selection = UISelectionFeedbackGenerator()
    private static let soft = UIImpactFeedbackGenerator(style: .soft)
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let notification = UINotificationFeedbackGenerator()

    /// Wakes the haptic engine so the next tap is instant. Call when a gesture starts.
    static func prepare() {
        selection.prepare()
        medium.prepare()
    }

    /// A detent: the target of a drag changed, or a toggle flipped.
    static func selectionChanged() {
        selection.selectionChanged()
        selection.prepare()
    }

    /// A light tap for buttons and small confirmations.
    static func tap() {
        light.impactOccurred()
    }

    /// A soft thud for an item settling into place.
    static func settle() {
        soft.impactOccurred(intensity: 0.9)
    }

    /// A firmer pulse for lifting an item.
    static func lift() {
        medium.impactOccurred(intensity: 0.7)
    }

    static func success() {
        notification.notificationOccurred(.success)
    }

    static func warning() {
        notification.notificationOccurred(.warning)
    }

    static func error() {
        notification.notificationOccurred(.error)
    }
}
