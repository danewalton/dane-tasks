import UIKit

/// How a cell is placed in the blocks layout.
enum BlockStyle: Hashable {
    /// A full-width row, such as a heading.
    case plain
    /// A folder's header. Its card also holds the folder's tiles.
    case folderHeader
    /// A list tile, two to a row. Tiles inside a folder sit on the folder's card.
    case tile(inGroup: Bool)
}

struct BlockInfo {
    var style: BlockStyle
    /// Height for full-width rows. Tiles use `BlocksMetrics.tileHeight`.
    var height: CGFloat
}

@MainActor
protocol BlocksLayoutSource: AnyObject {
    func blockInfo(at indexPath: IndexPath) -> BlockInfo?
}

enum BlocksMetrics {
    static let side: CGFloat = 16
    static let spacing: CGFloat = 12
    static let cardPadding: CGFloat = 10
    static let cardSpacing: CGFloat = 10
    static let cornerRadius: CGFloat = 18

    /// Sizes follow the user's text size, but never grow past one and a half times.
    @MainActor
    static func scaled(_ value: CGFloat) -> CGFloat {
        min(UIFontMetrics(forTextStyle: .body).scaledValue(for: value), value * 1.5)
    }

    /// Two tiles to a row, or one at accessibility text sizes where a name needs the width.
    @MainActor
    static func columns(for traits: UITraitCollection) -> Int {
        traits.preferredContentSizeCategory.isAccessibilityCategory ? 1 : 2
    }

    @MainActor static var tileHeight: CGFloat { scaled(92) }
    @MainActor static var folderHeaderHeight: CGFloat { scaled(54) }
}

/// Tiles in rows of two, with folders drawn as cards that hold their own tiles.
/// Cells keep their index paths, so UIKit slides them between layouts when a
/// drag opens a gap, and a folder card grows and shrinks with its tiles.
final class BlocksLayout: UICollectionViewLayout {
    static let cardKind = "folder-card"

    weak var source: BlocksLayoutSource?

    private var itemAttributes: [IndexPath: UICollectionViewLayoutAttributes] = [:]
    private var cardAttributes: [UICollectionViewLayoutAttributes] = []
    private var contentSize: CGSize = .zero

    override init() {
        super.init()
        register(FolderCardView.self, forDecorationViewOfKind: Self.cardKind)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepare() {
        super.prepare()
        itemAttributes.removeAll()
        cardAttributes.removeAll()
        guard let collectionView, let source else {
            contentSize = .zero
            return
        }

        let side = BlocksMetrics.side
        let spacing = BlocksMetrics.spacing
        let pad = BlocksMetrics.cardPadding
        let inner = BlocksMetrics.cardSpacing
        let width = collectionView.bounds.width - side * 2
        let tileHeight = BlocksMetrics.tileHeight
        let columns = BlocksMetrics.columns(for: collectionView.traitCollection)

        var y: CGFloat = 8
        var column = 0
        var rowTop: CGFloat = 0
        var cardTop: CGFloat?
        var cardBottom: CGFloat = 0

        func endRow(spacingAfter: CGFloat) {
            guard column != 0 else { return }
            y = rowTop + tileHeight + spacingAfter
            column = 0
        }

        func closeCard() {
            guard let top = cardTop else { return }
            let card = UICollectionViewLayoutAttributes(
                forDecorationViewOfKind: Self.cardKind,
                with: IndexPath(item: cardAttributes.count, section: 1)
            )
            card.frame = CGRect(x: side, y: top, width: width, height: cardBottom - top)
            card.zIndex = -1
            cardAttributes.append(card)
            y = cardBottom + spacing
            cardTop = nil
        }

        for section in 0..<collectionView.numberOfSections {
            for item in 0..<collectionView.numberOfItems(inSection: section) {
                let path = IndexPath(item: item, section: section)
                guard let info = source.blockInfo(at: path) else { continue }
                let attributes = UICollectionViewLayoutAttributes(forCellWith: path)
                switch info.style {
                case .plain, .folderHeader:
                    endRow(spacingAfter: spacing)
                    closeCard()
                    attributes.frame = CGRect(x: side, y: y, width: width, height: info.height)
                    y += info.height
                    if info.style == .folderHeader {
                        cardTop = attributes.frame.minY
                        cardBottom = y
                    } else {
                        y += spacing
                    }
                case .tile(let requestedGroup):
                    let inGroup = requestedGroup && cardTop != nil
                    if !inGroup, cardTop != nil {
                        endRow(spacingAfter: spacing)
                        closeCard()
                    }
                    let gap = inGroup ? inner : spacing
                    let start = inGroup ? side + pad : side
                    let available = inGroup ? width - pad * 2 : width
                    let tileWidth = (available - gap * CGFloat(columns - 1)) / CGFloat(columns)
                    if column == 0 { rowTop = y }
                    attributes.frame = CGRect(
                        x: start + CGFloat(column) * (tileWidth + gap),
                        y: rowTop,
                        width: tileWidth,
                        height: tileHeight
                    )
                    if inGroup { cardBottom = max(cardBottom, rowTop + tileHeight + pad) }
                    column += 1
                    if column == columns { endRow(spacingAfter: inGroup ? inner : spacing) }
                }
                attributes.zIndex = 0
                itemAttributes[path] = attributes
            }
        }
        endRow(spacingAfter: spacing)
        closeCard()
        contentSize = CGSize(width: collectionView.bounds.width, height: y + 24)
    }

    override var collectionViewContentSize: CGSize { contentSize }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let cells = itemAttributes.values.filter { $0.frame.intersects(rect) }
        let cards = cardAttributes.filter { $0.frame.intersects(rect) }
        return cells + cards
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        itemAttributes[indexPath]
    }

    override func layoutAttributesForDecorationView(ofKind elementKind: String, at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        cardAttributes.indices.contains(indexPath.item) ? cardAttributes[indexPath.item] : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != collectionView?.bounds.width
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = itemAttributes[itemIndexPath]?.copy() as? UICollectionViewLayoutAttributes
        attributes?.alpha = 0
        attributes?.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        return attributes
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = itemAttributes[itemIndexPath]?.copy() as? UICollectionViewLayoutAttributes
        attributes?.alpha = 0
        attributes?.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        return attributes
    }
}

/// The rounded card behind a folder and its tiles.
final class FolderCardView: UICollectionReusableView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = BlocksMetrics.cornerRadius
        layer.cornerCurve = .continuous
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
