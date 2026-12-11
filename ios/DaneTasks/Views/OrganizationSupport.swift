import DaneTasksKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let daneOrganization = UTType(exportedAs: "com.danetasks.organization")
}

struct OrganizationDrag: Codable, Hashable {
    enum Kind: String, Codable { case task, list, folder }
    let kind: Kind
    let id: String

    /// Also records the drag as the current one, so drop targets can show a
    /// preview while hovering (the provider's data only loads on drop).
    var itemProvider: NSItemProvider {
        OrganizationDragSession.current = self
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.daneOrganization.identifier, visibility: .all) { completion in
            do {
                completion(try JSONEncoder().encode(self), nil)
            } catch {
                completion(nil, error)
            }
            return nil
        }
        return provider
    }

    @MainActor
    static func receive(_ providers: [NSItemProvider], store: TaskStore, perform: @escaping @MainActor (OrganizationDrag) -> Void) {
        guard providers.count == 1, let provider = providers.first, !store.isOrganizing else { return }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.daneOrganization.identifier) { data, error in
            Task { @MainActor in
                do {
                    if let error { throw error }
                    guard let data else {
                        store.alertMessage = "Could not read the dragged item. Try dragging it again."
                        return
                    }
                    perform(try JSONDecoder().decode(OrganizationDrag.self, from: data))
                } catch {
                    store.alertMessage = "Could not read the dragged item: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// The drag in progress inside this app. Set when a drag starts.
final class OrganizationDragSession: @unchecked Sendable {
    private static let shared = OrganizationDragSession()
    private let lock = NSLock()
    private var value: OrganizationDrag?

    static var current: OrganizationDrag? {
        get { shared.lock.withLock { shared.value } }
        set { shared.lock.withLock { shared.value = newValue } }
    }
}

/// Row heights, read by drop delegates to tell the top, middle, and bottom of a row apart.
/// Not observed: changing a height never redraws anything.
final class RowHeights {
    private var heights: [String: CGFloat] = [:]

    func height(_ id: String) -> CGFloat { heights[id] ?? 44 }
    func set(_ id: String, _ height: CGFloat) { heights[id] = height }
}

extension View {
    func recordsHeight(_ id: String, in heights: RowHeights) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { heights.set(id, proxy.size.height) }
                    .onChange(of: proxy.size.height) { _, height in heights.set(id, height) }
            }
        }
    }

    @ViewBuilder
    func taskDragSource(_ item: TaskItem) -> some View {
        if item.isPlaceholder {
            self
        } else {
            itemProvider { OrganizationDrag(kind: .task, id: item.id).itemProvider }
        }
    }

    /// The highlight for a name a drag would drop into.
    func dropHighlight(_ isHighlighted: Bool) -> some View {
        listRowBackground(isHighlighted ? Color.accentColor.opacity(0.22) : nil)
            .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }
}

/// Forwards one row's drag events. `preview` returns the drop for a point in
/// the row (nil = not a destination); `perform` saves it.
struct RowDropDelegate<Drop: Equatable>: DropDelegate {
    let preview: (CGPoint) -> Drop?
    @Binding var current: Drop?
    let perform: (Drop, [NSItemProvider]) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.daneOrganization]) && OrganizationDragSession.current != nil
    }

    func dropEntered(info: DropInfo) {
        update(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: current == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) {
        // Leaving a row (or cancelling the drag) clears the preview, unless
        // another row or the new gap takes over the hover right away.
        DropHover.clearSoon($current)
    }

    func performDrop(info: DropInfo) -> Bool {
        let drop = preview(info.location) ?? current
        withAnimation(.snappy) { current = nil }
        guard let drop else { return false }
        perform(drop, info.itemProviders(for: [.daneOrganization]))
        return true
    }

    private func update(_ info: DropInfo) {
        DropHover.touch()
        let next = preview(info.location)
        guard next != current else { return }
        withAnimation(.snappy) { current = next }
    }
}

/// Clears a drop preview shortly after the drag leaves a row, unless any row
/// reports a hover first. This stops the preview flickering when the gap
/// opens under the finger and the row it replaced reports an exit.
@MainActor
enum DropHover {
    private static var generation = 0

    static func touch() { generation += 1 }

    static func clearSoon<Drop>(_ current: Binding<Drop?>) {
        let ticket = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard ticket == generation else { return }
            withAnimation(.snappy) { current.wrappedValue = nil }
        }
    }
}

/// The delegate for a gap row: it keeps the drop it shows.
struct GapDropDelegate<Drop: Equatable>: DropDelegate {
    let drop: Drop
    @Binding var current: Drop?
    let perform: (Drop, [NSItemProvider]) -> Void

    func dropEntered(info: DropInfo) {
        DropHover.touch()
        if current != drop { current = drop }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropHover.touch()
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        DropHover.clearSoon($current)
    }

    func performDrop(info: DropInfo) -> Bool {
        withAnimation(.snappy) { current = nil }
        perform(drop, info.itemProviders(for: [.daneOrganization]))
        return true
    }
}

/// The space that opens between rows during a drag. It is indented when the
/// drop lands inside a folder or section, and flush when it lands outside.
struct InsertionGap: View {
    let depth: Int
    let label: String

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.08)))
            .frame(height: 36)
            .padding(.leading, CGFloat(depth) * OrganizationLayout.indent)
            .accessibilityLabel(label)
    }
}

enum OrganizationLayout {
    /// Leading indent for lists in a folder and tasks in a section.
    static let indent: CGFloat = 24
}
