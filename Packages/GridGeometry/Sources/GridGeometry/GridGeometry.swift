import CoreGraphics

/// Row heights for the single-column level, where each photo keeps its aspect
/// ratio instead of a square crop. Built once per (width, items); immutable.
public final class HeightTable: Sendable {
    /// Width / height limits: very tall or very wide items are cropped to these.
    public static let ratioRange: ClosedRange<Double> = 0.5...3.0

    /// `offsets[i]` is the top of item i; `offsets[count]` is the content height + spacing.
    let offsets: [CGFloat]
    let heights: [CGFloat]

    public init(aspectRatios: [Double], width: CGFloat, spacing: CGFloat) {
        var offsets: [CGFloat] = []
        var heights: [CGFloat] = []
        offsets.reserveCapacity(aspectRatios.count + 1)
        heights.reserveCapacity(aspectRatios.count)
        var y: CGFloat = 0
        for ratio in aspectRatios {
            let clamped = min(max(ratio.isFinite && ratio > 0 ? ratio : 1, Self.ratioRange.lowerBound), Self.ratioRange.upperBound)
            let height = (width / CGFloat(clamped)).rounded(.toNearestOrAwayFromZero)
            offsets.append(y)
            heights.append(height)
            y += height + spacing
        }
        offsets.append(y)
        self.offsets = offsets
        self.heights = heights
    }

    var count: Int { heights.count }

    /// Index of the item containing `y` (clamped to the ends). Binary search.
    func index(atY y: CGFloat) -> Int {
        guard count > 0 else { return 0 }
        var low = 0, high = count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

/// The photo grid's geometry for one zoom level. Square tiles (O(1) arithmetic),
/// except the single-column level, which uses a `HeightTable` (binary search).
public struct GridMetrics: Sendable, Equatable {
    public let columns: Int
    public let width: CGFloat
    public let spacing: CGFloat
    public let itemCount: Int
    public let heights: HeightTable?

    public init(columns: Int, width: CGFloat, spacing: CGFloat, itemCount: Int, heights: HeightTable? = nil) {
        self.columns = max(1, columns)
        self.width = max(0, width)
        self.spacing = spacing
        self.itemCount = max(0, itemCount)
        self.heights = heights.flatMap { $0.count == itemCount ? $0 : nil }
    }

    public static func == (lhs: GridMetrics, rhs: GridMetrics) -> Bool {
        lhs.columns == rhs.columns && lhs.width == rhs.width && lhs.spacing == rhs.spacing
            && lhs.itemCount == rhs.itemCount && lhs.heights === rhs.heights
    }

    /// Tile width (and height, for square tiles).
    public var side: CGFloat {
        guard width > 0 else { return 0 }
        return (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
    }

    public var rowHeight: CGFloat { side + spacing }
    public var rows: Int { (itemCount + columns - 1) / columns }

    public var contentHeight: CGFloat {
        if let heights { return max(0, heights.offsets[heights.count] - spacing) }
        return max(0, CGFloat(rows) * rowHeight - spacing)
    }

    public func frame(at index: Int) -> CGRect {
        if let heights {
            return CGRect(x: 0, y: heights.offsets[index], width: width, height: heights.heights[index])
        }
        let row = index / columns
        let column = index % columns
        return CGRect(x: CGFloat(column) * (side + spacing), y: CGFloat(row) * rowHeight, width: side, height: side)
    }

    /// The item whose tile contains `point`, or the nearest one.
    public func index(near point: CGPoint) -> Int? {
        guard itemCount > 0, side > 0 else { return nil }
        if let heights { return heights.index(atY: point.y) }
        let row = min(max(0, Int(point.y / rowHeight)), rows - 1)
        let column = min(max(0, Int(point.x / (side + spacing))), columns - 1)
        return min(row * columns + column, itemCount - 1)
    }

    /// Items intersecting `minY...maxY`.
    public func indexRange(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
        guard itemCount > 0, side > 0, maxY >= minY else { return 0..<0 }
        if let heights {
            guard maxY >= 0, minY <= contentHeight else { return 0..<0 }
            return heights.index(atY: minY)..<(heights.index(atY: maxY) + 1)
        }
        let firstRow = max(0, Int((minY / rowHeight).rounded(.down)))
        let lastRow = min(rows - 1, Int((maxY / rowHeight).rounded(.down)))
        guard firstRow <= lastRow else { return 0..<0 }
        return (firstRow * columns)..<min(itemCount, (lastRow + 1) * columns)
    }

    /// The offset range a scroll view with these insets allows.
    public func offsetBounds(viewportHeight: CGFloat, insetTop: CGFloat, insetBottom: CGFloat) -> ClosedRange<CGFloat> {
        let minY = -insetTop
        let maxY = max(minY, contentHeight - viewportHeight + insetBottom)
        return minY...maxY
    }
}

/// The zoom levels: 1 (uncropped), 3, 5, 15 and 33 columns.
public enum GridLevels {
    public static let columns = [1, 3, 5, 15, 33]

    /// Migrate the previously saved densest level to its new column count.
    public static func restoredColumns(_ savedColumns: Int) -> Int {
        if savedColumns == 30 { return 33 }
        return columns.contains(savedColumns) ? savedColumns : 5
    }

    /// The two compact levels lay thumbnails edge to edge.
    public static func spacing(columns: Int) -> CGFloat {
        columns <= 5 ? 2 : 0
    }

    public static func side(columns: Int, width: CGFloat) -> CGFloat {
        GridMetrics(columns: columns, width: width, spacing: spacing(columns: columns), itemCount: 1).side
    }
}

/// Pure maths for the pinch. The grid is scaled about the screen's horizontal centre (it never
/// slides sideways) and follows the fingers vertically. As in Photos, the level shown is the
/// nearest one, drawn at the pinch's tile size; past a switching point the next one takes over.
public enum ZoomMath {
    /// Log-scale margin before the shown level changes, so it doesn't flicker around a switching point.
    public static let hysteresis: CGFloat = 0.05

    /// Clamps a tile size to the range the levels cover (no over-zoom past 1 or 33 columns).
    /// Returns whether the clamp kicked in, for the haptic stop.
    public static func clampSide(_ side: CGFloat, width: CGFloat, levels: [Int] = GridLevels.columns) -> (side: CGFloat, clamped: Bool) {
        let sides = levels.map { GridLevels.side(columns: $0, width: width) }
        let lower = sides.min() ?? side, upper = sides.max() ?? side
        let clampedSide = min(max(side, lower), upper)
        return (clampedSide, abs(clampedSide - side) > 0.0001)
    }

    /// The level shown during a pinch: the nearest one in log terms, as in Photos, except that
    /// `current` is kept until the side is `hysteresis` past the switching point, so it doesn't
    /// flicker there.
    public static func pinchLevel(effectiveSide: CGFloat, width: CGFloat, current: Int, levels: [Int] = GridLevels.columns) -> Int {
        let nearest = nearestLevel(effectiveSide: effectiveSide, width: width, levels: levels)
        guard nearest != current, levels.contains(current) else { return nearest }
        let side = log(max(effectiveSide, 0.01))
        let fromCurrent = abs(side - log(GridLevels.side(columns: current, width: width)))
        let fromNearest = abs(side - log(GridLevels.side(columns: nearest, width: width)))
        return fromCurrent - fromNearest > 2 * hysteresis ? nearest : current
    }

    /// The level whose tile size is nearest `effectiveSide` in log terms.
    public static func nearestLevel(effectiveSide: CGFloat, width: CGFloat, levels: [Int] = GridLevels.columns) -> Int {
        let target = log(max(effectiveSide, 0.01))
        return levels.min { a, b in
            abs(log(GridLevels.side(columns: a, width: width)) - target) < abs(log(GridLevels.side(columns: b, width: width)) - target)
        }!
    }

    /// Where a pinch released with `velocity` (scale per second) would come to rest.
    /// Only clearly quick pinches carry on; slow releases stay where the fingers are.
    public static func projectedScale(_ scale: CGFloat, velocity: CGFloat, minimumVelocity: CGFloat = 1.5, lookahead: CGFloat = 0.12) -> CGFloat {
        guard abs(velocity) >= minimumVelocity else { return scale }
        let excess = velocity > 0 ? velocity - minimumVelocity : velocity + minimumVelocity
        return max(0.01, scale * exp(excess / max(scale, 0.01) * lookahead))
    }

    /// The level a released pinch settles on: where its projection lands, except that, as in
    /// Photos, a pinch never springs back to the level it started on. Any clear pinch moves at
    /// least one level its way: the way the fingers were moving when they lifted, or, if they had
    /// stopped, the way the whole pinch went. Only a negligible one (`minimumChange` in log terms,
    /// released still) stays.
    public static func releaseLevel(
        start: Int, startSide: CGFloat, rawScale: CGFloat, velocity: CGFloat, width: CGFloat,
        levels: [Int] = GridLevels.columns, minimumChange: CGFloat = 0.015, minimumVelocity: CGFloat = 0.3
    ) -> Int {
        let projected = clampSide(startSide * projectedScale(rawScale, velocity: velocity), width: width, levels: levels).side
        let nearest = nearestLevel(effectiveSide: projected, width: width, levels: levels)
        guard nearest == start else { return nearest }
        let change = log(max(rawScale, 0.01))
        let direction: CGFloat = abs(velocity) >= minimumVelocity ? velocity : abs(change) >= minimumChange ? change : 0
        guard direction != 0 else { return start }
        // Levels by tile size, smallest first: zooming in (bigger tiles) goes up the list.
        let bySide = levels.sorted { GridLevels.side(columns: $0, width: width) < GridLevels.side(columns: $1, width: width) }
        guard let position = bySide.firstIndex(of: start) else { return start }
        let next = position + (direction > 0 ? 1 : -1)
        return bySide.indices.contains(next) ? bySide[next] : start
    }

    /// Vertical translation that draws the anchor (view y, unscaled) at `fingerY` with
    /// the grid scaled by `scale` about `centerY`, then clamped so the scaled content
    /// still covers the viewport whenever it is tall enough to.
    ///
    /// - Parameters:
    ///   - contentTop, contentBottom: the content's extent in view coordinates (unscaled).
    ///   - insetTop, insetBottom: bars over the viewport's ends; the content's ends stop at them.
    public static func verticalTranslation(
        anchorY: CGFloat,
        fingerY: CGFloat,
        scale: CGFloat,
        centerY: CGFloat,
        contentTop: CGFloat,
        contentBottom: CGFloat,
        viewportHeight: CGFloat,
        insetTop: CGFloat = 0,
        insetBottom: CGFloat = 0
    ) -> CGFloat {
        let wanted = fingerY - centerY - scale * (anchorY - centerY)
        // displayed(y) = centerY + scale * (y - centerY) + t
        let maxT = insetTop - (centerY + scale * (contentTop - centerY))                         // top edge at or above the top bar
        let minT = viewportHeight - insetBottom - (centerY + scale * (contentBottom - centerY)) // bottom edge at or below the bottom bar
        guard minT <= maxT else { return wanted }
        return min(max(wanted, minT), maxT)
    }

    /// Applies scale `scale` about `center` plus translation (UIKit's transform maths).
    public static func apply(scale: CGFloat, translation: CGPoint, center: CGPoint, to point: CGPoint) -> CGPoint {
        CGPoint(
            x: center.x + scale * (point.x - center.x) + translation.x,
            y: center.y + scale * (point.y - center.y) + translation.y
        )
    }
}
