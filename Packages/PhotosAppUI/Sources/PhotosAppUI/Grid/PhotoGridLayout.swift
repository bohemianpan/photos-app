import GridGeometry
import UIKit

/// The photo grid at one zoom level (docs/DESIGN.md D10): square tiles from `GridMetrics`
/// (O(1) per query), or at one column each photo at its own aspect ratio.
/// Pinch-zoom never interpolates tile positions here; the view controller scales
/// the whole collection view and switches this layout's level underneath.
final class PhotoGridLayout: UICollectionViewLayout {
    private(set) var columns: Int
    private(set) var metrics: GridMetrics

    /// Width / height per item, used only by the single-column level.
    private var aspectRatios: [Double] = []
    private var ratiosVersion = 0
    private var heightTable: (width: CGFloat, version: Int, table: HeightTable)?

    init(columns: Int) {
        self.columns = max(1, columns)
        metrics = GridMetrics(columns: columns, width: 0, spacing: GridLevels.spacing(columns: columns), itemCount: 0)
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var itemSide: CGFloat { metrics.side }

    /// 15 and 33 columns: the collection view's items are rows (`PhotoRowCell`), not photos.
    static func drawsRows(columns: Int) -> Bool { columns > 5 }
    var drawsRows: Bool { Self.drawsRows(columns: columns) }

    /// Must be called whenever the items change (before the collection view reloads); it also
    /// gives the number of photos.
    func setAspectRatios(_ ratios: [Double]) {
        aspectRatios = ratios
        ratiosVersion += 1
        invalidateLayout()
    }

    func setColumns(_ newColumns: Int) {
        guard newColumns != columns else { return }
        columns = newColumns
        invalidateLayout()
    }

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let width = collectionView.bounds.width
        // The photos, whether the collection view's items are photos or rows.
        let count = aspectRatios.count
        var heights: HeightTable?
        if columns == 1 {
            if let cached = heightTable, cached.width == width, cached.version == ratiosVersion {
                heights = cached.table
            } else {
                let table = HeightTable(aspectRatios: aspectRatios, width: width, spacing: GridLevels.spacing(columns: 1))
                heightTable = (width, ratiosVersion, table)
                heights = table
            }
        }
        metrics = GridMetrics(
            columns: columns, width: width, spacing: GridLevels.spacing(columns: columns),
            itemCount: count, heights: heights
        )
    }

    /// Metrics for another level at the current width, e.g. to plan where an anchor lands.
    func metrics(forColumns other: Int) -> GridMetrics {
        guard other != columns else { return metrics }
        var heights: HeightTable?
        if other == 1, aspectRatios.count == metrics.itemCount {
            heights = HeightTable(aspectRatios: aspectRatios, width: metrics.width, spacing: GridLevels.spacing(columns: 1))
        }
        return GridMetrics(
            columns: other, width: metrics.width, spacing: GridLevels.spacing(columns: other),
            itemCount: metrics.itemCount, heights: heights
        )
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: metrics.width, height: metrics.contentHeight)
    }

    func frame(forItemAt index: Int) -> CGRect { metrics.frame(at: index) }

    func index(near point: CGPoint) -> Int? { metrics.index(near: point) }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let photos = metrics.indexRange(minY: rect.minY, maxY: rect.maxY)
        guard drawsRows else { return photos.map { attributes(at: $0) } }
        guard !photos.isEmpty else { return [] }
        return (photos.lowerBound / columns...(photos.upperBound - 1) / columns).map { rowAttributes(at: $0) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        if drawsRows {
            return indexPath.item < metrics.rows ? rowAttributes(at: indexPath.item) : nil
        }
        guard indexPath.item < metrics.itemCount else { return nil }
        return attributes(at: indexPath.item)
    }

    private func rowAttributes(at row: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: row, section: 0))
        attributes.frame = CGRect(x: 0, y: CGFloat(row) * metrics.rowHeight, width: metrics.width, height: metrics.side)
        return attributes
    }

    private func attributes(at index: Int) -> UICollectionViewLayoutAttributes {
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: index, section: 0))
        attributes.frame = metrics.frame(at: index)
        return attributes
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != metrics.width
    }

    /// The content offset that puts `point` at `viewY` in the visible area, clamped.
    func clampedOffset(placing point: CGPoint, atViewY viewY: CGFloat, in collectionView: UICollectionView) -> CGPoint {
        let insets = collectionView.adjustedContentInset
        let bounds = metrics.offsetBounds(viewportHeight: collectionView.bounds.height, insetTop: insets.top, insetBottom: insets.bottom)
        return CGPoint(x: collectionView.contentOffset.x, y: min(max(point.y - viewY, bounds.lowerBound), bounds.upperBound))
    }
}
