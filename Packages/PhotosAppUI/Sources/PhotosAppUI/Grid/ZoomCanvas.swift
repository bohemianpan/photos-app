import GridGeometry
import UIKit

/// The library as one canvas during a pinch. Each zoom level is a view of tiles, one layer per
/// photo, laid out by the level's metrics and posed by the pinch. Nothing clips them, so a level
/// drawn smaller than the screen still shows its rows above and below. The level the pinch is
/// heading for is filled in ahead: under the shown one when zooming out (its photos fill the
/// screen around the shrinking grid), over it and transparent when zooming in. At a switch each
/// photo fades in or out on its own.
@MainActor
final class ZoomCanvas: UIView {
    @MainActor
    final class Level {
        let columns: Int
        let metrics: GridMetrics
        /// The content offset the level is laid out from: a tile's y on the level is its frame's minY minus this.
        let offsetY: CGFloat
        let pixelSize: Int
        let view = UIView()
        fileprivate var tiles: [Int: CALayer] = [:]
        /// The opacity its tiles have, or are fading to.
        fileprivate var opacity: Float = 1
        /// Added over a shown level: its tiles appear only with their own image, never a placeholder.
        fileprivate var waitsForImages = false
        /// Tiles whose image is still being fetched.
        fileprivate var waiting: Set<Int> = []
        /// Images to use as they are, by photo index: what the grid showed when the pinch began.
        fileprivate var seeds: [Int: CGImage] = [:]

        init(columns: Int, metrics: GridMetrics, offsetY: CGFloat, pixelSize: Int) {
            self.columns = columns
            self.metrics = metrics
            self.offsetY = offsetY
            self.pixelSize = pixelSize
        }
    }

    struct TileImage {
        var image: CGImage?
        /// Not the tile's own image yet: `requestImage` brings it.
        var request: Bool
    }

    enum Placement {
        /// Over the others, transparent until it takes over.
        case top
        /// Just under the shown level, filling the screen around it.
        case belowCurrent
    }

    /// The best image already in memory for each photo index.
    var images: (_ indices: [Int], _ pixelSize: Int) -> [TileImage] = { indices, _ in indices.map { _ in TileImage(request: false) } }
    /// Fetches a tile's own image; delivers nil if there is none.
    var requestImage: (_ index: Int, _ pixelSize: Int, _ deliver: @escaping @MainActor (CGImage?) -> Void) -> Void = { _, _, _ in }
    /// As measured on Photos: about a quarter second, evenly (half-way at about 120 ms).
    var fadeDuration: CFTimeInterval = 0.25
    /// Size and centre of a level's view: those of the grid.
    var levelSize: CGSize = .zero
    var levelCenter: CGPoint = .zero
    var emptyColor = UIColor.systemGray5.cgColor
    /// The colour between photos on a level with spacing. Each tile carries its share of it, so a
    /// seamless level under a spaced one cannot show through the gaps.
    var gapColor = UIColor.systemBackground.cgColor

    /// Bottom to top.
    private(set) var levels: [Level] = []
    /// The level the pinch is on.
    private(set) var current: Level?

    private func position(_ level: Level) -> Int {
        levels.firstIndex { $0 === level } ?? -1
    }

    /// The level with `columns` if it is placed as asked (or is the current one); one placed
    /// otherwise is removed.
    func level(columns: Int, placement: Placement) -> Level? {
        guard let level = levels.first(where: { $0.columns == columns }) else { return nil }
        guard let current, level !== current else { return level }
        if (position(level) > position(current)) == (placement == .top) { return level }
        remove(level)
        return nil
    }

    @discardableResult
    func addLevel(columns: Int, metrics: GridMetrics, offsetY: CGFloat, pixelSize: Int, placement: Placement) -> Level {
        let level = Level(columns: columns, metrics: metrics, offsetY: offsetY, pixelSize: pixelSize)
        level.view.bounds = CGRect(origin: .zero, size: levelSize)
        level.view.center = levelCenter
        level.view.isUserInteractionEnabled = false
        if let current, placement == .belowCurrent {
            insertSubview(level.view, belowSubview: current.view)
            levels.insert(level, at: position(current))
        } else {
            // One level is prepared over the shown one at a time.
            if let current {
                for other in levels.filter({ position($0) > position(current) }) { remove(other) }
                level.opacity = 0
                level.waitsForImages = true
            }
            addSubview(level.view)
            levels.append(level)
        }
        if current == nil { current = level }
        return level
    }

    func remove(_ level: Level) {
        level.view.removeFromSuperview()
        levels.removeAll { $0 === level }
    }

    /// Gives a level the images the grid shows for these photos, so its tiles start exactly as
    /// the grid looked. Call before the level is first filled.
    func seed(_ level: Level, _ images: [Int: CGImage]) {
        level.seeds = images
    }

    /// The images a level's tiles show, by photo index (tiles still waiting for theirs left out).
    func shownImages(_ level: Level) -> [Int: CGImage] {
        var shown: [Int: CGImage] = [:]
        for (index, tile) in level.tiles where !level.waiting.contains(index) {
            // A tile with a gap holds its photo as its one sublayer.
            guard let contents = (tile.sublayers?.first ?? tile).contents,
                  CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { continue }
            shown[index] = (contents as! CGImage)
        }
        return shown
    }

    /// Sets a level's pose and fills in the tiles it shows on screen.
    func pose(_ level: Level, _ transform: CGAffineTransform) {
        level.view.transform = transform
        fill(level, transform: transform)
    }

    /// Adds the tiles the level shows on screen with `transform` (and a row either side).
    func fill(_ level: Level, transform: CGAffineTransform) {
        let scale = max(transform.d, 0.01)
        // Screen y to the level's own y (its view is scaled about its centre, then moved).
        func levelY(_ y: CGFloat) -> CGFloat {
            (y - level.view.center.y - transform.ty) / scale + level.view.bounds.midY + level.offsetY
        }
        let margin = level.metrics.rowHeight
        let range = level.metrics.indexRange(minY: levelY(bounds.minY) - margin, maxY: levelY(bounds.maxY) + margin)
        let missing = range.filter { level.tiles[$0] == nil }
        guard !missing.isEmpty else { return }
        let found = images(missing, level.pixelSize)
        let gap = level.metrics.spacing / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (position, index) in missing.enumerated() {
            let frame = level.metrics.frame(at: index).offsetBy(dx: 0, dy: -level.offsetY)
            let photo = CALayer()
            photo.contentsGravity = .resizeAspectFill
            photo.masksToBounds = true
            photo.backgroundColor = emptyColor
            // The tile is the photo plus half the gap around it, so it fades with its border.
            let tile: CALayer
            if gap > 0 {
                tile = CALayer()
                tile.frame = frame.insetBy(dx: -gap, dy: -gap)
                tile.backgroundColor = gapColor
                photo.frame = CGRect(x: gap, y: gap, width: frame.width, height: frame.height)
                tile.addSublayer(photo)
            } else {
                tile = photo
                tile.frame = frame
            }
            let seed = level.seeds[index]
            let waits = seed == nil && position < found.count && found[position].request
            tile.opacity = waits && level.waitsForImages ? 0 : level.opacity
            if let seed {
                photo.contents = seed
            } else if position < found.count {
                photo.contents = found[position].image
                if waits {
                    level.waiting.insert(index)
                    requestImage(index, level.pixelSize) { [weak self, weak level, weak tile, weak photo] image in
                        guard let level, let tile, let photo else { return }
                        level.waiting.remove(index)
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        if let image { photo.contents = image }
                        CATransaction.commit()
                        // A tile held back for its image fades in on its own once the level has taken over.
                        if level.waitsForImages, level.opacity == 1, tile.opacity == 0 {
                            CATransaction.begin()
                            CATransaction.setAnimationDuration(self?.fadeDuration ?? 0.25)
                            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
                            tile.opacity = 1
                            CATransaction.commit()
                        }
                    }
                }
            }
            level.view.layer.addSublayer(tile)
            level.tiles[index] = tile
        }
        CATransaction.commit()
    }

    /// `level` takes over, each photo fading on its own: over the old level its photos fade in
    /// as their images are ready (the old one stays under it, filling the sides and any photo
    /// still loading); under it, the old level's photos fade out.
    func switchTo(_ level: Level) {
        guard let old = current, level !== old, position(level) >= 0 else { return }
        current = level
        CATransaction.begin()
        CATransaction.setAnimationDuration(fadeDuration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        if position(level) > position(old) {
            level.opacity = 1
            for (index, tile) in level.tiles where !level.waiting.contains(index) { tile.opacity = 1 }
        } else {
            old.opacity = 0
            CATransaction.setCompletionBlock { [weak self, weak old] in
                guard let self, let old, old.opacity == 0, old !== self.current else { return }
                self.remove(old)
            }
            for tile in old.tiles.values { tile.opacity = 0 }
        }
        CATransaction.commit()
        // Keep one level under the current one; anything further down is hidden by it.
        let keepFrom = position(level) - 1
        for other in levels.filter({ position($0) < keepFrom }) { remove(other) }
    }
}
