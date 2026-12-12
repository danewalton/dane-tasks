import DaneTasksKit
import SwiftUI

/// A card that dips slightly while pressed, like the tiles in Apple Reminders.
struct TilePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Inbox and Today, pinned above the user's own lists.
struct SmartTilesRow: View {
    @Environment(TaskStore.self) private var store
    @Environment(AppRouter.self) private var router

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let openInbox: () -> Void

    /// The two tiles stack at accessibility text sizes, so each gets the full width.
    static func height(stacked: Bool) -> CGFloat {
        stacked ? BlocksMetrics.tileHeight * 2 + BlocksMetrics.spacing : BlocksMetrics.tileHeight
    }

    var body: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(spacing: BlocksMetrics.spacing)) : AnyLayout(HStackLayout(spacing: BlocksMetrics.spacing))
        layout {
            SmartTile(title: "Inbox", symbol: "tray.fill", tint: .blue, count: inboxCount, action: openInbox)
            SmartTile(title: "Today", symbol: "star.fill", tint: .orange, count: todayCount) {
                router.selectedTab = .today
            }
        }
        .frame(height: Self.height(stacked: stacked))
    }

    private var inboxCount: Int {
        store.state.inbox.map { store.state.openCount(listID: $0.id) } ?? 0
    }

    private var todayCount: Int {
        store.todayItems().count
    }
}

private struct SmartTile: View {
    let title: String
    let symbol: String
    let tint: Color
    let count: Int
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(tint.gradient))
                    Spacer(minLength: 0)
                    Text("\(count)")
                        .font(.system(.largeTitle, design: .rounded, weight: .bold))
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 4)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: BlocksMetrics.cornerRadius - 2, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: BlocksMetrics.cornerRadius - 2, style: .continuous))
        }
        .buttonStyle(TilePressStyle())
        .accessibilityLabel("\(title), \(count)")
        .accessibilityIdentifier("smart-tile-\(title.lowercased())")
    }
}

/// A custom list as a tile: icon, count, and name. The list controller draws the
/// tile's background so it can show the drop highlight.
struct ListTile<Actions: View>: View {
    let list: TaskList
    let count: Int
    let open: () -> Void
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                ListIcon(list: list, size: 32)
                Spacer(minLength: 0)
                Menu {
                    actions()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 32)
                        .contentShape(Rectangle())
                }
                .tint(Color(.secondaryLabel))
                .accessibilityLabel("Actions for \(list.name)")
            }
            Spacer(minLength: 2)
            bottomRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
    }

    private var bottomRow: some View {
        HStack(alignment: .lastTextBaseline, spacing: 4) {
            Text(list.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 2)
            Text("\(count)")
                .font(.system(.title2, design: .rounded, weight: .bold))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }
}
