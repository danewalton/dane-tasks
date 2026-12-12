import DaneTasksKit
import SwiftUI

extension Priority {
    /// The ring color for a priority, like Apple Reminders. `nil` means no priority.
    var tint: Color? {
        switch self {
        case .none: nil
        case .low: .blue
        case .medium: .orange
        case .high: .red
        }
    }

    /// Spoken name, for example "High priority".
    var spokenLabel: String { "\(label) priority" }
}

/// The round completion control. The ring is `diameter` points wide but the
/// tap area is 44 × 44. Tapping plays a light haptic and calls `action`; the
/// caller owns what "checked" means (a short delay before completing, undo, …).
///
/// `isChecked` fills the ring with a spring and bounces the checkmark. With
/// Reduce Motion it crossfades instead. Priority tints the ring; `tint` fills it.
struct TaskCheckbox: View {
    var isChecked: Bool
    var priority: Priority = .none
    var tint: Color = .accentColor
    var action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var diameter: CGFloat = 24

    private let hitSize: CGFloat = 44

    private var fill: Color { priority.tint ?? tint }

    var body: some View {
        let overflow = max(hitSize - diameter, 0) / 2
        Button {
            Haptics.tap()
            action()
        } label: {
            ring
                .frame(width: diameter, height: diameter)
                .frame(width: max(hitSize, diameter), height: max(hitSize, diameter))
                .contentShape(Rectangle())
        }
        .buttonStyle(CheckboxPressStyle())
        // The hit area is 44 pt, but the row lays out around the ring only.
        .padding(-overflow)
        // Lines the ring's center up with the first line of a `.body` title.
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + diameter * 0.26 }
        .accessibilityLabel(isChecked ? "Mark as not done" : "Mark as done")
    }

    private var ring: some View {
        ZStack {
            Circle()
                .strokeBorder(isChecked ? fill : (priority.tint ?? Color.secondary), lineWidth: 1.6)
            Circle()
                .fill(fill)
                .scaleEffect(isChecked || reduceMotion ? 1 : 0.2)
                .opacity(isChecked ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: diameter * 0.5, weight: .bold))
                .foregroundStyle(.white)
                .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? false : isChecked)
                .scaleEffect(isChecked || reduceMotion ? 1 : 0.4)
                .opacity(isChecked ? 1 : 0)
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.3),
            value: isChecked
        )
    }
}

private struct CheckboxPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// A title that fades to secondary and draws a strikethrough when `isStruck`
/// changes. Needs iOS 18 for the drawn line; iOS 17 switches the line on
/// instantly and still fades the color.
struct StrikethroughTitle: View {
    let text: String
    var isStruck: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let title = Text(text)
            .foregroundStyle(isStruck ? Color.secondary : Color.primary)
        Group {
            if #available(iOS 18.0, *) {
                title.textRenderer(StrikeRenderer(progress: isStruck ? 1 : 0))
            } else {
                title.strikethrough(isStruck)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .easeOut(duration: 0.3), value: isStruck)
    }
}

/// Draws each line of text, then a line through it that grows from the leading edge.
@available(iOS 18.0, *)
private struct StrikeRenderer: TextRenderer, Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            context.draw(line)
            guard progress > 0 else { continue }
            let bounds = line.typographicBounds
            let y = bounds.origin.y - bounds.ascent * 0.32
            var path = Path()
            path.move(to: CGPoint(x: bounds.origin.x, y: y))
            path.addLine(to: CGPoint(x: bounds.origin.x + bounds.width * progress, y: y))
            context.stroke(path, with: .color(Color(.secondaryLabel)), lineWidth: 1.3)
        }
    }
}

#Preview {
    VStack(spacing: 16) {
        TaskCheckbox(isChecked: false, action: {})
        TaskCheckbox(isChecked: true, priority: .high, action: {})
        TaskCheckbox(isChecked: false, priority: .medium, action: {})
        StrikethroughTitle(text: "A finished task", isStruck: true)
    }
    .padding()
}
