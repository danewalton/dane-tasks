import DaneTasksKit
import SwiftUI
import UIKit

/// A native collection view that owns the whole drag session. SwiftUI supplies the
/// row content, but opening a gap never replaces the view that receives the drop.
///
/// A drop is shown at once: the store updates its state when the drop is accepted
/// and saves in the background, so the dragged row flies straight to its new place.
/// The list layout is the familiar grouped list; the blocks layout shows two tiles
/// to a row, with folders as cards.
struct OrganizationList<Row: Identifiable, Drop: OrganizationDrop, Content: View>: UIViewControllerRepresentable where Row.ID == String {
    @Environment(TaskStore.self) private var store
    @Environment(AppRouter.self) private var router

    let rows: [Row]
    /// The rows as they are right now. Read straight after a drop is accepted,
    /// before SwiftUI has had a chance to update `rows`.
    let makeRows: () -> [Row]
    let source: (Row) -> OrganizationDrag?
    let resolve: (OrganizationDrag, Int, CGPoint, CGSize) -> Drop?
    let label: (Drop) -> String
    let perform: (OrganizationDrag, Drop) -> OrganizeOutcome
    var layout: OrganizationLayoutStyle = .list
    var blockStyle: (Row) -> BlockStyle = { _ in .plain }
    /// Content above the rows that is not part of the drag, such as smart tiles.
    var pinned: AnyView?
    var pinnedHeight: CGFloat = 96
    /// A heading between the pinned content and the rows.
    var heading: String?
    var swipeActions: (Row, Bool) -> UISwipeActionsConfiguration? = { _, _ in nil }
    var accompanyingRows: (Row) -> [String] = { _ in [] }
    var hidesSeparatorBetween: (Row, Row) -> Bool = { _, _ in false }
    /// Rows that open when a drag rests on them, such as a collapsed folder or section.
    var canSpringLoad: (Row) -> Bool = { _ in false }
    var springLoad: (Row) -> Void = { _ in }
    var select: (Row) -> Void = { _ in }
    /// Reports whether the collection has scrolled far enough to collapse a large navigation title.
    var scrollStateChanged: (Bool) -> Void = { _ in }
    /// Rows that should be visually separated from the grouped task rows.
    var standaloneRow: (Row) -> Bool = { _ in false }
    @ViewBuilder let content: (Row) -> Content

    func makeUIViewController(context: Context) -> Controller {
        Controller(owner: self)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(owner: self)
    }

    final class Controller: UICollectionViewController, UICollectionViewDragDelegate, UICollectionViewDropDelegate, BlocksLayoutSource {
        enum Section: Hashable { case pinned, main }
        enum Entry: Hashable { case pinned, heading, row(String), gap }

        private(set) var owner: OrganizationList
        private var dataSource: UICollectionViewDiffableDataSource<Section, Entry>!
        private var appliedLayout: OrganizationLayoutStyle?
        /// Fresh rows from the moment a drop was accepted, until SwiftUI catches up.
        private var rowsOverride: [Row]?
        private var target: Drop?
        private var draggingID: String?
        private var draggingKind: OrganizationDrag.Kind?
        private var accompanyingIDs: Set<String> = []
        private var liftedHeight: CGFloat = 52
        private var gapAnchor: (id: String, point: CGPoint, size: CGSize, origin: CGPoint)?
        private var springTask: Task<Void, Never>?
        private var springID: String?
        private var isPastTitleThreshold = false
        private var titleScrollOrigin: CGFloat?

        private var rows: [Row] { rowsOverride ?? owner.rows }
        private var isBlocks: Bool { owner.layout == .blocks }
        private var animates: Bool { !UIAccessibility.isReduceMotionEnabled }

        init(owner: OrganizationList) {
            self.owner = owner
            super.init(collectionViewLayout: UICollectionViewLayout())
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidLoad() {
            super.viewDidLoad()
            collectionView.backgroundColor = .systemGroupedBackground
            collectionView.dragDelegate = self
            collectionView.dropDelegate = self
            collectionView.dragInteractionEnabled = true
            collectionView.allowsSelection = true
            collectionView.alwaysBounceVertical = true
            collectionView.keyboardDismissMode = .interactive
            collectionView.accessibilityIdentifier = "organization-list"
            registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
                self.collectionView.collectionViewLayout.invalidateLayout()
            }
            let refresh = UIRefreshControl()
            refresh.addTarget(self, action: #selector(refreshState), for: .valueChanged)
            collectionView.refreshControl = refresh
            let registration = UICollectionView.CellRegistration<UICollectionViewListCell, Entry> { [weak self] cell, _, entry in
                self?.configure(cell, entry: entry)
            }
            dataSource = UICollectionViewDiffableDataSource<Section, Entry>(collectionView: collectionView) { collection, index, entry in
                collection.dequeueConfiguredReusableCell(using: registration, for: index, item: entry)
            }
            applyLayoutIfNeeded()
            render(animated: false)
        }

        override func scrollViewDidScroll(_ scrollView: UIScrollView) {
            updateTitleScrollState()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if titleScrollOrigin == nil {
                titleScrollOrigin = -collectionView.adjustedContentInset.top
                updateTitleScrollState()
            }
        }

        private func updateTitleScrollState() {
            guard let titleScrollOrigin else { return }
            let threshold: CGFloat = 56
            let isScrolled = collectionView.contentOffset.y > titleScrollOrigin + threshold
            guard isScrolled != isPastTitleThreshold else { return }
            isPastTitleThreshold = isScrolled
            owner.scrollStateChanged(isScrolled)
        }

        func update(owner: OrganizationList) {
            self.owner = owner
            rowsOverride = nil
            guard isViewLoaded, dataSource != nil else { return }
            if applyLayoutIfNeeded() { return }
            render(animated: true)
        }

        @objc private func refreshState() {
            Task {
                await owner.store.refresh()
                collectionView.refreshControl?.endRefreshing()
            }
        }

        // MARK: Layout

        /// Switches between the list and blocks layouts. Returns whether it changed.
        @discardableResult
        private func applyLayoutIfNeeded() -> Bool {
            guard appliedLayout != owner.layout else { return false }
            let first = appliedLayout == nil
            appliedLayout = owner.layout
            let layout = makeLayout()
            guard !first else {
                collectionView.collectionViewLayout = layout
                return true
            }
            let change = {
                self.collectionView.collectionViewLayout = layout
                self.render(animated: false, reload: true)
                // The two layouts have different heights, so start from the top.
                self.collectionView.layoutIfNeeded()
                self.collectionView.contentOffset.y = -self.collectionView.adjustedContentInset.top
            }
            if animates {
                UIView.transition(with: collectionView, duration: 0.3, options: .transitionCrossDissolve, animations: change)
            } else {
                change()
            }
            return true
        }

        private func makeLayout() -> UICollectionViewLayout {
            if isBlocks {
                let layout = BlocksLayout()
                layout.source = self
                return layout
            }
            return UICollectionViewCompositionalLayout { [weak self] sectionIndex, environment in
                guard let self, self.dataSource.sectionIdentifier(for: sectionIndex) == .main else {
                    return Self.pinnedSection()
                }
                var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
                configuration.headerMode = .none
                configuration.itemSeparatorHandler = { [weak self] indexPath, separator in
                    guard let self,
                          case .row(let id)? = self.dataSource.itemIdentifier(for: indexPath),
                          let index = self.rows.firstIndex(where: { $0.id == id }),
                          self.rows.indices.contains(index + 1),
                          self.owner.hidesSeparatorBetween(self.rows[index], self.rows[index + 1]) else {
                        return separator
                    }
                    var separator = separator
                    separator.bottomSeparatorVisibility = .hidden
                    return separator
                }
                configuration.leadingSwipeActionsConfigurationProvider = { [weak self] in self?.swipes(at: $0, leading: true) }
                configuration.trailingSwipeActionsConfigurationProvider = { [weak self] in self?.swipes(at: $0, leading: false) }
                return NSCollectionLayoutSection.list(using: configuration, layoutEnvironment: environment)
            }
        }

        private static func pinnedSection() -> NSCollectionLayoutSection {
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(96))
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 16, bottom: 0, trailing: 16)
            section.interGroupSpacing = 8
            return section
        }

        func blockInfo(at indexPath: IndexPath) -> BlockInfo? {
            guard let entry = dataSource.itemIdentifier(for: indexPath) else { return nil }
            let header = BlocksMetrics.folderHeaderHeight
            switch entry {
            case .pinned:
                return BlockInfo(style: .plain, height: owner.pinnedHeight)
            case .heading:
                return BlockInfo(style: .plain, height: BlocksMetrics.scaled(34))
            case .gap:
                if draggingKind == .list {
                    return BlockInfo(style: .tile(inGroup: (target?.depth ?? 0) > 0), height: BlocksMetrics.tileHeight)
                }
                return BlockInfo(style: .plain, height: max(header, liftedHeight))
            case .row(let id):
                guard let row = rows.first(where: { $0.id == id }) else { return nil }
                let style = owner.blockStyle(row)
                return BlockInfo(style: style, height: style == .folderHeader ? header : max(header, BlocksMetrics.tileHeight))
            }
        }

        // MARK: Cells

        private func configure(_ cell: UICollectionViewListCell, entry: Entry) {
            var background = isBlocks ? UIBackgroundConfiguration.clear() : UIBackgroundConfiguration.listGroupedCell()
            switch entry {
            case .pinned:
                background = .clear()
                cell.contentConfiguration = UIHostingConfiguration {
                    if let pinned = owner.pinned {
                        pinned
                            .environment(owner.store)
                            .environment(owner.router)
                    }
                }
                .margins(.all, 0)
                cell.accessibilityIdentifier = "organization-pinned"
            case .heading:
                background = .clear()
                cell.contentConfiguration = UIHostingConfiguration {
                    Text(owner.heading ?? "")
                        .font(.title3.weight(.bold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                }
                .margins(.horizontal, isBlocks ? 4 : 20)
                .margins(.top, 8)
                .margins(.bottom, 0)
                cell.accessibilityIdentifier = "organization-heading"
            case .gap:
                background.backgroundColor = .clear
                cell.contentConfiguration = UIHostingConfiguration { gapView }
                    .margins(.vertical, isBlocks ? 0 : 6)
                    .margins(.horizontal, isBlocks ? 0 : 16)
                cell.accessibilityIdentifier = "organization-gap"
            case .row(let id):
                guard let row = rows.first(where: { $0.id == id }) else { return }
                let isStandalone = owner.standaloneRow(row)
                let highlighted = target?.highlightedID == id
                if isBlocks {
                    var base = UIColor.clear
                    if case .tile(let inGroup) = owner.blockStyle(row) {
                        base = inGroup ? .tertiarySystemGroupedBackground : .secondarySystemGroupedBackground
                        background.cornerRadius = BlocksMetrics.cornerRadius - 2
                    } else {
                        background.cornerRadius = BlocksMetrics.cornerRadius
                    }
                    background.backgroundColor = highlighted ? .tintColor.withAlphaComponent(0.28) : base
                } else {
                    background.backgroundColor = isStandalone
                        ? .clear
                        : highlighted
                            ? .tintColor.withAlphaComponent(0.18)
                            : .secondarySystemGroupedBackground
                }
                cell.contentConfiguration = UIHostingConfiguration {
                    owner.content(row)
                        .environment(owner.store)
                        .environment(owner.router)
                        .frame(maxWidth: .infinity, minHeight: isBlocks ? 0 : 32, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .margins(.vertical, isBlocks || isStandalone ? 0 : 10)
                .margins(.horizontal, isBlocks || isStandalone ? 0 : 16)
                cell.accessibilityIdentifier = "organization-row-\(id)"
            }
            cell.backgroundConfiguration = background
        }

        @ViewBuilder
        private var gapView: some View {
            let tile = isBlocks && draggingKind == .list
            let depth = CGFloat(target?.depth ?? 0)
            ZStack {
                RoundedRectangle(cornerRadius: isBlocks ? BlocksMetrics.cornerRadius - 2 : 12, style: .continuous)
                    .fill(.tint.opacity(0.10))
                RoundedRectangle(cornerRadius: isBlocks ? BlocksMetrics.cornerRadius - 2 : 12, style: .continuous)
                    .strokeBorder(.tint.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                if !tile, let target {
                    Text(owner.label(target))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            .frame(maxWidth: .infinity, minHeight: tile ? 0 : max(44, liftedHeight - 12))
            .padding(.leading, isBlocks ? 0 : depth * OrganizationLayout.indent)
            .accessibilityHidden(true)
        }

        // MARK: Rendering

        func render(animated: Bool, reload: Bool = false) {
            guard isViewLoaded, dataSource != nil else { return }
            var snapshot = NSDiffableDataSourceSnapshot<Section, Entry>()
            var fixed: [Entry] = []
            if owner.pinned != nil { fixed.append(.pinned) }
            if owner.heading != nil { fixed.append(.heading) }
            if !fixed.isEmpty {
                snapshot.appendSections([.pinned])
                snapshot.appendItems(fixed, toSection: .pinned)
            }
            snapshot.appendSections([.main])
            var entries = rows.map { Entry.row($0.id) }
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
            snapshot.appendItems(entries, toSection: .main)
            let previous = Set(dataSource.snapshot().itemIdentifiers)
            if reload {
                // Reconfiguring keeps the cells, so UIKit does not park the folder
                // cards in its reuse queue and leave them hidden.
                snapshot.reconfigureItems(snapshot.itemIdentifiers.filter(previous.contains))
                dataSource.apply(snapshot, animatingDifferences: false)
                return
            }
            // Do not recreate the lifted cell while UIKit is using it as the drag source.
            let lifted = draggingID.map(Entry.row)
            snapshot.reconfigureItems((fixed + entries).filter { previous.contains($0) && $0 != lifted })
            dataSource.apply(snapshot, animatingDifferences: animated && animates)
        }

        private func swipes(at index: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
            guard draggingID == nil,
                  case .row(let id) = dataSource.itemIdentifier(for: index),
                  let row = rows.first(where: { $0.id == id }) else { return nil }
            return owner.swipeActions(row, leading)
        }

        // MARK: Selection

        override func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
            if case .row = dataSource.itemIdentifier(for: indexPath) { return draggingID == nil }
            return false
        }

        override func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
            if case .row = dataSource.itemIdentifier(for: indexPath) { return true }
            return false
        }

        override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            collectionView.deselectItem(at: indexPath, animated: true)
            guard case .row(let id) = dataSource.itemIdentifier(for: indexPath),
                  let row = rows.first(where: { $0.id == id }) else { return }
            owner.select(row)
        }

        // MARK: Dragging

        func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
            guard case .row(let id) = dataSource.itemIdentifier(for: indexPath),
                  let row = rows.first(where: { $0.id == id }),
                  let source = owner.source(row) else { return [] }
            draggingID = source.id
            draggingKind = source.kind
            accompanyingIDs = Set(owner.accompanyingRows(row))
            liftedHeight = collectionView.layoutAttributesForItem(at: indexPath)?.size.height ?? 52
            Haptics.prepare()
            return [source.dragItem]
        }

        func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
            Haptics.lift()
        }

        func collectionView(_ collectionView: UICollectionView, itemsForAddingTo session: UIDragSession, at indexPath: IndexPath, point: CGPoint) -> [UIDragItem] { [] }

        func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
            previewParameters(at: indexPath)
        }

        func collectionView(_ collectionView: UICollectionView, dropPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
            previewParameters(at: indexPath)
        }

        private func previewParameters(at indexPath: IndexPath) -> UIDragPreviewParameters? {
            guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
            let parameters = UIDragPreviewParameters()
            parameters.backgroundColor = .clear
            let radius = isBlocks ? BlocksMetrics.cornerRadius : 12
            parameters.visiblePath = UIBezierPath(roundedRect: cell.bounds, cornerRadius: radius)
            return parameters
        }

        func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

        func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
            payload(session) != nil
        }

        private func payload(_ session: UIDropSession) -> OrganizationDrag? {
            guard session.localDragSession != nil, session.items.count == 1 else { return nil }
            return session.items.first?.localObject as? OrganizationDrag
        }

        func collectionView(_ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UICollectionViewDropProposal {
            guard let payload = payload(session) else {
                return UICollectionViewDropProposal(operation: .forbidden)
            }
            updateTarget(at: session.location(in: collectionView), payload: payload)
            // The app draws a gap or a destination highlight, not UIKit's flat
            // insertion placeholder. UIKit still handles lifting and edge scrolling.
            return UICollectionViewDropProposal(operation: target == nil ? .forbidden : .move, intent: .unspecified)
        }

        private func updateTarget(at point: CGPoint, payload: OrganizationDrag) {
            let hitGap = collectionView.indexPathForItem(at: point).map { dataSource.itemIdentifier(for: $0) == .gap } ?? false
            if isBlocks, hitGap, target != nil { return }
            let stationary = gapAnchor.map { abs(point.y - ($0.origin.y + $0.point.y)) < 6 } ?? false
            if hitGap || (target != nil && stationary && !isBlocks) {
                // Hold the insertion point when the animated gap opens under the finger.
                // Horizontal motion can still change inside/outside at a group boundary.
                if let anchor = gapAnchor,
                   let index = rows.firstIndex(where: { $0.id == anchor.id }) {
                    let local = CGPoint(x: point.x - anchor.origin.x, y: anchor.point.y)
                    setTarget(owner.resolve(payload, index, local, anchor.size))
                } else {
                    setTarget(nil)
                }
                return
            }
            let candidates = collectionView.indexPathsForVisibleItems.compactMap { index -> (Int, CGRect)? in
                guard case .row(let id) = dataSource.itemIdentifier(for: index),
                      let rowIndex = rows.firstIndex(where: { $0.id == id }),
                      let frame = collectionView.layoutAttributesForItem(at: index)?.frame else { return nil }
                return (rowIndex, frame)
            }
            guard let nearest = candidates.min(by: { distance(point, from: $0.1) < distance(point, from: $1.1) }) else {
                setTarget(nil)
                return
            }
            let local = CGPoint(x: point.x - nearest.1.minX, y: point.y - nearest.1.minY)
            let next = owner.resolve(payload, nearest.0, local, nearest.1.size)
            gapAnchor = (rows[nearest.0].id, local, nearest.1.size, nearest.1.origin)
            setTarget(next)
        }

        private func distance(_ point: CGPoint, from rect: CGRect) -> CGFloat {
            hypot(max(rect.minX - point.x, point.x - rect.maxX, 0), max(rect.minY - point.y, point.y - rect.maxY, 0))
        }

        private func setTarget(_ next: Drop?) {
            guard next != target else { return }
            target = next
            if next != nil { Haptics.selectionChanged() }
            scheduleSpringLoad()
            render(animated: true)
            relayoutBlocks()
        }

        /// A gap can change size or group without changing the snapshot.
        private func relayoutBlocks() {
            guard isBlocks, let layout = collectionView.collectionViewLayout as? BlocksLayout else { return }
            let changes = {
                layout.invalidateLayout()
                self.collectionView.layoutIfNeeded()
            }
            if animates {
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                               options: [.allowUserInteraction, .beginFromCurrentState], animations: changes)
            } else {
                changes()
            }
        }

        // MARK: Spring loading

        private func scheduleSpringLoad() {
            let id = target?.highlightedID
            guard id != springID else { return }
            springTask?.cancel()
            springID = id
            guard let id, let row = rows.first(where: { $0.id == id }), owner.canSpringLoad(row) else { return }
            springTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled, let self, self.springID == id else { return }
                Haptics.tap()
                self.owner.springLoad(row)
            }
        }

        private func cancelSpringLoad() {
            springTask?.cancel()
            springTask = nil
            springID = nil
        }

        // MARK: Dropping

        func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
            guard let payload = payload(coordinator.session),
                  let item = coordinator.items.first else { return }
            updateTarget(at: coordinator.session.location(in: collectionView), payload: payload)
            guard let landed = target else {
                clearSession()
                return
            }
            cancelSpringLoad()
            let outcome = owner.perform(payload, landed)
            guard outcome != .rejected else {
                // UIKit slides the row back to where it started.
                Haptics.warning()
                clearSession()
                return
            }

            rowsOverride = owner.makeRows()
            target = nil
            draggingID = nil
            draggingKind = nil
            accompanyingIDs.removeAll()
            gapAnchor = nil
            render(animated: true)
            collectionView.layoutIfNeeded()

            if let index = dataSource.indexPath(for: .row(payload.id)) {
                coordinator.drop(item.dragItem, toItemAt: index)
            } else if let frame = landed.highlightedID
                .flatMap({ dataSource.indexPath(for: .row($0)) })
                .flatMap({ collectionView.layoutAttributesForItem(at: $0)?.frame }) {
                // The row now lives inside its destination: shrink into the name.
                let target = UIDragPreviewTarget(
                    container: collectionView,
                    center: CGPoint(x: frame.midX, y: frame.midY),
                    transform: CGAffineTransform(scaleX: 0.15, y: 0.15)
                )
                coordinator.drop(item.dragItem, to: target)
            }
            if outcome == .applied { Haptics.settle() }
            UIAccessibility.post(notification: .announcement, argument: "Moved")
        }

        func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) {
            cancelSpringLoad()
            setTarget(nil)
        }

        func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: UIDropSession) {
            clearSession()
        }

        func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
            clearSession()
        }

        /// Ends a drag without saving anything: no preview is left behind.
        private func clearSession() {
            cancelSpringLoad()
            draggingID = nil
            draggingKind = nil
            accompanyingIDs.removeAll()
            gapAnchor = nil
            target = nil
            render(animated: true)
        }
    }
}
