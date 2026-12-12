import DaneTasksKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension UTType {
    static let daneOrganization = UTType(exportedAs: "com.danetasks.organization")
}

struct OrganizationDrag {
    enum Kind { case task, list, folder }
    let kind: Kind
    let id: String

    var dragItem: UIDragItem {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.daneOrganization.identifier, visibility: .ownProcess) { completion in
            completion(Data(id.utf8), nil)
            return nil
        }
        let item = UIDragItem(itemProvider: provider)
        item.localObject = self
        return item
    }
}

protocol OrganizationDrop: Equatable {
    var gapIndex: Int? { get }
    var depth: Int { get }
    var highlightedID: String? { get }
}

extension TaskDrop: OrganizationDrop {}
extension SidebarDrop: OrganizationDrop {}

/// A native list owns the entire drag session. SwiftUI supplies the row content,
/// but inserting a preview never replaces the object receiving the drop.
struct OrganizationList<Row: Identifiable, Drop: OrganizationDrop, Content: View>: UIViewControllerRepresentable where Row.ID == String {
    @Environment(TaskStore.self) private var store
    @Environment(AppRouter.self) private var router

    let rows: [Row]
    let source: (Row) -> OrganizationDrag?
    let resolve: (OrganizationDrag, Int, CGPoint, CGSize) -> Drop?
    let label: (Drop) -> String
    let perform: (OrganizationDrag, Drop) async -> Void
    var swipeActions: (Row, Bool) -> UISwipeActionsConfiguration? = { _, _ in nil }
    var accompanyingRows: (Row) -> [String] = { _ in [] }
    var select: (Row) -> Void = { _ in }
    @ViewBuilder let content: (Row) -> Content

    func makeUIViewController(context: Context) -> Controller {
        Controller(owner: self)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.owner = self
        // Sequential PATCH responses must not shuffle cells under the landing animation.
        if !controller.isSaving { controller.render(animated: true) }
    }

    final class Controller: UICollectionViewController, UICollectionViewDragDelegate, UICollectionViewDropDelegate {
        enum Entry: Hashable { case row(String), gap }
        var owner: OrganizationList
        private var dataSource: UICollectionViewDiffableDataSource<Int, Entry>!
        private var target: Drop?
        private var draggingID: String?
        private var accompanyingIDs: Set<String> = []
        private var liftedHeight: CGFloat = 52
        private var gapAnchor: (id: String, point: CGPoint, size: CGSize, origin: CGPoint)?
        private let feedback = UISelectionFeedbackGenerator()
        fileprivate var isSaving = false

        init(owner: OrganizationList) {
            self.owner = owner
            super.init(collectionViewLayout: UICollectionViewLayout())
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidLoad() {
            super.viewDidLoad()
            var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            configuration.leadingSwipeActionsConfigurationProvider = { [weak self] in self?.swipes(at: $0, leading: true) }
            configuration.trailingSwipeActionsConfigurationProvider = { [weak self] in self?.swipes(at: $0, leading: false) }
            collectionView.collectionViewLayout = UICollectionViewCompositionalLayout.list(using: configuration)
            collectionView.backgroundColor = .systemGroupedBackground
            collectionView.dragDelegate = self
            collectionView.dropDelegate = self
            collectionView.dragInteractionEnabled = true
            collectionView.allowsSelection = true
            collectionView.alwaysBounceVertical = true
            collectionView.accessibilityIdentifier = "organization-list"
            let refresh = UIRefreshControl()
            refresh.addTarget(self, action: #selector(refreshState), for: .valueChanged)
            collectionView.refreshControl = refresh
            let registration = UICollectionView.CellRegistration<UICollectionViewListCell, Entry> { [weak self] cell, _, entry in
                self?.configure(cell, entry: entry)
            }
            dataSource = UICollectionViewDiffableDataSource<Int, Entry>(collectionView: collectionView) { collection, index, entry in
                collection.dequeueConfiguredReusableCell(using: registration, for: index, item: entry)
            }
            render(animated: false)
        }

        @objc private func refreshState() {
            Task {
                await owner.store.refresh()
                collectionView.refreshControl?.endRefreshing()
            }
        }

        private func configure(_ cell: UICollectionViewListCell, entry: Entry) {
            var background = UIBackgroundConfiguration.listGroupedCell()
            switch entry {
            case .gap:
                guard let target else { return }
                background.backgroundColor = .clear
                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(spacing: 8) {
                        if isSaving { ProgressView().controlSize(.small) }
                        Text(isSaving ? "Saving move…" : owner.label(target))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tint)
                    }
                    .frame(maxWidth: .infinity, minHeight: max(44, liftedHeight - 12))
                    .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10).strokeBorder(.tint.opacity(0.5), lineWidth: 1)
                    }
                    .padding(.leading, CGFloat(target.depth) * OrganizationLayout.indent)
                }
                .margins(.vertical, 6)
                .margins(.horizontal, 16)
                cell.accessibilityIdentifier = "organization-gap"
            case .row(let id):
                guard let row = owner.rows.first(where: { $0.id == id }) else { return }
                let highlighted = target?.highlightedID == id
                background.backgroundColor = highlighted ? .tintColor.withAlphaComponent(0.16) : .secondarySystemGroupedBackground
                cell.contentConfiguration = UIHostingConfiguration {
                    owner.content(row)
                        .environment(owner.store)
                        .environment(owner.router)
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        .contentShape(Rectangle())
                        .overlay(alignment: .trailing) {
                            if highlighted && isSaving { ProgressView().controlSize(.small) }
                        }
                }
                .margins(.vertical, 10)
                .margins(.horizontal, 16)
                cell.accessibilityIdentifier = "organization-row-\(id)"
            }
            cell.backgroundConfiguration = background
        }

        func render(animated: Bool) {
            guard isViewLoaded, dataSource != nil else { return }
            var snapshot = NSDiffableDataSourceSnapshot<Int, Entry>()
            snapshot.appendSections([0])
            var entries = owner.rows.map { Entry.row($0.id) }
            if var index = target?.gapIndex {
                // The gap takes the lifted row's space instead of growing the list
                // by another row and pushing the intended target away from the finger.
                let removed = entries.indices.filter { i in
                    guard case .row(let id) = entries[i] else { return false }
                    return id == draggingID || accompanyingIDs.contains(id)
                }
                let originalIndex = index
                index -= removed.filter { $0 < originalIndex }.count
                for i in removed.reversed() { entries.remove(at: i) }
                entries.insert(.gap, at: min(index, entries.count))
            }
            snapshot.appendItems(entries)
            let previous = Set(dataSource.snapshot().itemIdentifiers)
            // Do not recreate the lifted cell while UIKit is using it as the drag source.
            snapshot.reconfigureItems(entries.filter { previous.contains($0) && $0 != draggingID.map(Entry.row) })
            dataSource.apply(snapshot, animatingDifferences: animated && !UIAccessibility.isReduceMotionEnabled)
        }

        private func swipes(at index: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
            guard !isSaving, draggingID == nil, !owner.store.isOrganizing,
                  case .row(let id) = dataSource.itemIdentifier(for: index),
                  let row = owner.rows.first(where: { $0.id == id }) else { return nil }
            return owner.swipeActions(row, leading)
        }

        override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            collectionView.deselectItem(at: indexPath, animated: true)
            guard !isSaving, case .row(let id) = dataSource.itemIdentifier(for: indexPath),
                  let row = owner.rows.first(where: { $0.id == id }) else { return }
            owner.select(row)
        }

        func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
            guard !isSaving, !owner.store.isOrganizing,
                  case .row(let id) = dataSource.itemIdentifier(for: indexPath),
                  let row = owner.rows.first(where: { $0.id == id }),
                  let source = owner.source(row) else { return [] }
            draggingID = source.id
            accompanyingIDs = Set(owner.accompanyingRows(row))
            liftedHeight = collectionView.layoutAttributesForItem(at: indexPath)?.size.height ?? 52
            feedback.prepare()
            return [source.dragItem]
        }

        func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] { [] }

        func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
            guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
            let parameters = UIDragPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: cell.bounds, cornerRadius: 12)
            return parameters
        }

        func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

        func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
            payload(session) != nil && !isSaving && !owner.store.isOrganizing
        }

        private func payload(_ session: UIDropSession) -> OrganizationDrag? {
            guard session.localDragSession != nil, session.items.count == 1 else { return nil }
            return session.items.first?.localObject as? OrganizationDrag
        }

        func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
            guard let payload = payload(session), !isSaving, !owner.store.isOrganizing else {
                return UICollectionViewDropProposal(operation: .forbidden)
            }
            updateTarget(at: session.location(in: collectionView), payload: payload)
            // The app draws an indented gap or a destination highlight, not UIKit's
            // flat insertion placeholder. UIKit still handles lifting and edge scrolling.
            return UICollectionViewDropProposal(operation: target == nil ? .forbidden : .move, intent: .unspecified)
        }

        private func updateTarget(at point: CGPoint, payload: OrganizationDrag) {
            let hitGap = collectionView.indexPathForItem(at: point).map { dataSource.itemIdentifier(for: $0) == .gap } ?? false
            let stationary = gapAnchor.map { abs(point.y - ($0.origin.y + $0.point.y)) < 6 } ?? false
            if hitGap || (target != nil && stationary) {
                // Hold the insertion point when the animated gap opens under the finger.
                // Horizontal motion can still change inside/outside at a group boundary.
                if let anchor = gapAnchor,
                   let index = owner.rows.firstIndex(where: { $0.id == anchor.id }) {
                    let local = CGPoint(x: point.x - anchor.origin.x, y: anchor.point.y)
                    setTarget(owner.resolve(payload, index, local, anchor.size))
                } else {
                    setTarget(nil)
                }
                return
            }
            let candidates = collectionView.indexPathsForVisibleItems.compactMap { index -> (Int, CGRect)? in
                guard case .row(let id) = dataSource.itemIdentifier(for: index),
                      let rowIndex = owner.rows.firstIndex(where: { $0.id == id }),
                      let frame = collectionView.layoutAttributesForItem(at: index)?.frame else { return nil }
                return (rowIndex, frame)
            }
            guard let nearest = candidates.min(by: { distance(point.y, from: $0.1) < distance(point.y, from: $1.1) }) else {
                setTarget(nil)
                return
            }
            let local = CGPoint(x: point.x - nearest.1.minX, y: point.y - nearest.1.minY)
            let next = owner.resolve(payload, nearest.0, local, nearest.1.size)
            gapAnchor = (owner.rows[nearest.0].id, local, nearest.1.size, nearest.1.origin)
            setTarget(next)
        }

        private func distance(_ y: CGFloat, from rect: CGRect) -> CGFloat {
            max(rect.minY - y, y - rect.maxY, 0)
        }

        private func setTarget(_ next: Drop?) {
            guard next != target else { return }
            target = next
            if next != nil { feedback.selectionChanged(); feedback.prepare() }
            render(animated: true)
        }

        func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
            guard !isSaving, !owner.store.isOrganizing,
                  let payload = payload(coordinator.session),
                  let item = coordinator.items.first else { return }
            updateTarget(at: coordinator.session.location(in: collectionView), payload: payload)
            guard let target else { return }
            isSaving = true
            collectionView.isUserInteractionEnabled = false
            render(animated: false)
            let landing = target.gapIndex != nil ? Entry.gap : target.highlightedID.map(Entry.row)
            if let landing, let index = dataSource.indexPath(for: landing) {
                coordinator.drop(item.dragItem, toItemAt: index)
            }
            UIAccessibility.post(notification: .announcement, argument: "Saving move")
            Task {
                await owner.perform(payload, target)
                isSaving = false
                collectionView.isUserInteractionEnabled = true
                clearSession()
            }
        }

        func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) {
            if !isSaving { setTarget(nil) }
        }

        func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) {
            if !isSaving { clearSession() }
        }

        func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
            if !isSaving { clearSession() }
        }

        private func clearSession() {
            draggingID = nil
            accompanyingIDs.removeAll()
            gapAnchor = nil
            target = nil
            render(animated: true)
        }
    }
}

enum OrganizationLayout {
    static let indent: CGFloat = 24
}

@MainActor
enum OrganizationSwipeActions {
    static func task(_ item: TaskItem, leading: Bool, store: TaskStore) -> UISwipeActionsConfiguration? {
        if leading {
            guard !item.isPlaceholder else { return nil }
            let action = UIContextualAction(style: .normal, title: item.isCompleted ? "Not Done" : "Done") { _, _, finish in
                Task { await store.setCompleted(!item.isCompleted, itemID: item.id); finish(true) }
            }
            action.image = UIImage(systemName: item.isCompleted ? "arrow.uturn.backward" : "checkmark")
            action.backgroundColor = .systemGreen
            return UISwipeActionsConfiguration(actions: [action])
        }
        let delete = UIContextualAction(style: .destructive, title: "Delete") { _, _, finish in
            Task { await store.deleteItem(id: item.id); finish(true) }
        }
        delete.image = UIImage(systemName: "trash")
        var actions = [delete]
        if !item.isPlaceholder && !item.isCompleted {
            let snooze = UIContextualAction(style: .normal, title: "1 Hour") { _, _, finish in
                Task { await store.snooze(itemID: item.id, .oneHour); finish(true) }
            }
            snooze.image = UIImage(systemName: "clock")
            snooze.backgroundColor = .systemOrange
            actions.append(snooze)
        }
        return UISwipeActionsConfiguration(actions: actions)
    }
}
