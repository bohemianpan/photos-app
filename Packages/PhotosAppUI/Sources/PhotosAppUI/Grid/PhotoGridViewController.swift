import Core
import GridGeometry
import MediaCache
import Persistence
import UIKit

/// The library grid: oldest at the top, newest at the bottom (opens at the bottom),
/// pinch to change density, fast scrubber, thumbhash placeholders then thumbnails.
///
/// Pinch: the whole grid is scaled about the screen's
/// horizontal centre (it never slides sideways) and follows the fingers vertically.
/// Underneath, the densest level that still covers the screen is shown scaled up,
/// so the grid always overfills the screen and tiles look soft; as the scale passes
/// a level, tiles swap in place (centred levels line up) with the old ones blurring
/// out. On release a quick pinch carries on to further levels; the grid settles on
/// the nearest one. Zoom stops at 1 and 33 columns with a light tap.
final class PhotoGridViewController: UIViewController {
    /// Server thumbnails are at most ~250 px, so every level shares one decoded size.
    static let thumbnailPixelSize = 256
    /// Tiles bigger than this (3 and 1 columns) switch to the server preview once the grid is at rest.
    static let previewThresholdPixels: CGFloat = 330

    var onColumnsChanged: ((Int) -> Void)?
    /// Scrolling reports for the Library header and bar: visible dates, whether the
    /// user is touching or moving the grid, whether it's at the newest photos, and
    /// whether the user scrolled (which morphs the bottom bar).
    var onScrollInfo: ((_ range: ClosedRange<Date>?, _ interacting: Bool, _ atBottom: Bool, _ userScrolled: Bool) -> Void)?
    /// Space under the overlaid header and above the tab bar (or select footer).
    var contentInsets = UIEdgeInsets.zero {
        didSet { if contentInsets != oldValue { applyInsets() } }
    }
    /// View Options › Aspect Ratio Grid: whole photos in their tiles instead of square crops.
    var aspectRatioGrid = false {
        didSet { if aspectRatioGrid != oldValue { reconfigureVisibleCells() } }
    }

    // Select mode
    var isSelecting = false {
        didSet { if isSelecting != oldValue { reconfigureVisibleCells() } }
    }
    var isSelected: (String) -> Bool = { _ in false }
    var onSelectionChange: ((_ ids: [String], _ selected: Bool) -> Void)?
    /// Builds the viewer for a tapped item (set by the SwiftUI wrapper, which has the session).
    var makeViewer: ((_ items: [TimelineItem], _ index: Int, _ source: ViewerTransitionSource, _ placeholder: @escaping (TimelineItem) -> UIImage?) -> UIViewController?)?
    /// Builds the share screen for selected items (select mode's Share button).
    /// Photos on the phone load from here instead of the server.
    var phoneImages: PhoneImages?
    /// The 33-column level's thumbnails of Cloud photos.
    var compactThumbnails: CompactThumbnailTable?
    /// Phone / Cloud / both badges on tiles.
    var showsStatus = true {
        didSet {
            guard showsStatus != oldValue, isViewLoaded else { return }
            for case let cell as PhotoGridCell in collectionView.visibleCells {
                cell.showsStatus = showsStatus
                cell.setNeedsLayout()
            }
        }
    }
    /// Text centred at the bottom of each tile (Recently Deleted's days left).
    var caption: ((TimelineItem) -> TileCaption?)? {
        didSet { if isViewLoaded { reconfigureVisibleCells() } }
    }
    var makeShare: ((_ items: [TimelineItem], _ index: Int, _ selection: [String], _ origin: (frame: CGRect, image: UIImage?)?, _ placeholder: @escaping (TimelineItem) -> UIImage?) -> UIViewController?)?

    private let pipeline: RemoteImagePipeline
    private var items: [TimelineItem] = []
    private var version = -1
    private(set) var columns: Int

    private var collectionView: UICollectionView!
    private var gridLayout: PhotoGridLayout { collectionView.collectionViewLayout as! PhotoGridLayout }
    private let scrubber = ScrubberView()
    private var lastReport: (range: ClosedRange<Date>?, interacting: Bool, atBottom: Bool)?
    private var userScrollReported = false

    // Drag to select
    private var selectPan: UIPanGestureRecognizer!
    /// Taps at 15 and 33 columns, whose cells are whole rows.
    private var rowTap: UITapGestureRecognizer!
    private struct DragSelection {
        let startIndex: Int
        /// Select (true) or deselect (false), decided by the first tile touched.
        let selecting: Bool
        /// Tiles changed by this drag and their state before it.
        var original: [Int: Bool] = [:]
        var location: CGPoint
    }
    private var dragSelection: DragSelection?
    private var autoScrollLink: CADisplayLink?
    private var autoScrollSpeed: CGFloat = 0
    private let placeholders = PlaceholderCache()
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var didInitialScroll = false
    /// The tile hidden while a photo zooms to or from it.
    private var hiddenTileID: String?

    // Pinch state
    private struct Pinch {
        /// Tile size of the level the pinch started on.
        let startSide: CGFloat
        /// The item under the fingers, and where inside it (0...1, vertically) the fingers are.
        let anchorIndex: Int
        let anchorRelativeY: CGFloat
        /// Where the fingers came down. The anchor stays at this height for the whole pinch: the
        /// fingers' midpoint wanders as they spread (and jumps when one lifts first), and
        /// following it made the grid scroll up and down while zooming.
        var fingerY: CGFloat
        /// Raw gesture scale since the pinch began.
        var rawScale: CGFloat = 1
        /// Tile size being shown (after dead zone and clamping).
        var effectiveSide: CGFloat
        var atLimit = false
    }
    private var pinch: Pinch?
    /// The level shown over the grid while zooming in, and where it would settle.
    private struct Preview {
        let columns: Int
        let metrics: GridMetrics
        var offsetY: CGFloat
        /// `previewGrid`, or the snapshot of the level the pinch started on.
        let view: UIView
    }
    /// The level a pinch started on. Zooming out from it, it is the level faded out over the
    /// denser one: a snapshot of the grid as it was, sharp, instead of a preview redrawn from
    /// the small thumbnails.
    private struct PinchOrigin {
        let columns: Int
        let metrics: GridMetrics
        let offsetY: CGFloat
        var snapshot: UIView?
    }
    private var pinchOrigin: PinchOrigin?
    private var preview: Preview?
    private var previewGrid: UICollectionView!
    private var previewLayout: PhotoGridLayout { previewGrid.collectionViewLayout as! PhotoGridLayout }
    private var previewItemsVersion = -1
    private var isSettling = false
    /// What the running settle does when its animation ends; a new gesture runs it at once.
    private var pendingSettle: (() -> Void)?
    /// Tells a cut-short settle's late animation completion from the current settle's.
    private var settleCount = 0
    private var fadingSnapshot: UIView?
    private var isZooming: Bool { pinch != nil || isSettling }
    /// Items that arrived during a pinch; applied when it ends (reloading mid-zoom would jump).
    private var deferredItems: (items: [TimelineItem], version: Int)?
    private let levelHaptics = UISelectionFeedbackGenerator()
    private let limitHaptics = UIImpactFeedbackGenerator(style: .light)

    init(pipeline: RemoteImagePipeline, columns: Int) {
        self.pipeline = pipeline
        self.columns = GridLevels.restoredColumns(columns)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        LaunchTiming.mark("gridLoaded")
        view.backgroundColor = .systemBackground
        view.clipsToBounds = true

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: PhotoGridLayout(columns: columns))
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .systemBackground
        collectionView.showsVerticalScrollIndicator = false
        collectionView.alwaysBounceVertical = true
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.allowsMultipleSelection = false
        collectionView.register(PhotoGridCell.self, forCellWithReuseIdentifier: PhotoGridCell.reuseIdentifier)
        collectionView.register(PhotoRowCell.self, forCellWithReuseIdentifier: PhotoRowCell.reuseIdentifier)
        collectionView.dataSource = self
        collectionView.prefetchDataSource = self
        collectionView.delegate = self
        collectionView.accessibilityLabel = String(localized: "Library")
        view.addSubview(collectionView)
        gridLayout.setAspectRatios(items.map(\.aspectRatio))

        previewGrid = UICollectionView(frame: view.bounds, collectionViewLayout: PhotoGridLayout(columns: columns))
        previewGrid.backgroundColor = .clear
        previewGrid.isUserInteractionEnabled = false
        previewGrid.scrollsToTop = false
        previewGrid.showsVerticalScrollIndicator = false
        previewGrid.contentInsetAdjustmentBehavior = .never
        previewGrid.accessibilityElementsHidden = true
        previewGrid.isHidden = true
        previewGrid.register(PhotoGridCell.self, forCellWithReuseIdentifier: PhotoGridCell.reuseIdentifier)
        previewGrid.register(PhotoRowCell.self, forCellWithReuseIdentifier: PhotoRowCell.reuseIdentifier)
        previewGrid.dataSource = self
        view.addSubview(previewGrid)

        scrubber.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrubber)
        scrubberTop = scrubber.topAnchor.constraint(equalTo: view.topAnchor, constant: 120)
        scrubberBottom = scrubber.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -110)
        NSLayoutConstraint.activate([
            scrubberTop!,
            scrubberBottom!,
            scrubber.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scrubber.widthAnchor.constraint(equalToConstant: 260),
        ])

        scrubber.onScrub = { [weak self] fraction in self?.scrub(to: fraction) }
        scrubber.onScrubEnded = { [weak self] in self?.loadVisibleTilesIfIdle() }
        scrubber.labelForFraction = { [weak self] fraction in self?.monthLabel(atFraction: fraction) }

        collectionView.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))

        selectPan = UIPanGestureRecognizer(target: self, action: #selector(dragSelect(_:)))
        selectPan.delegate = self
        collectionView.addGestureRecognizer(selectPan)
        collectionView.panGestureRecognizer.require(toFail: selectPan)

        rowTap = UITapGestureRecognizer(target: self, action: #selector(tapRow(_:)))
        rowTap.delegate = self
        collectionView.addGestureRecognizer(rowTap)
        applyInsets()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        registerWithTabBar()
        loadVisibleTilesIfIdle()
    }

    /// iOS 26's tab bar shrinks while the tab's main scroll view scrolls (and fades its
    /// edge over it). SwiftUI only finds its own scroll views, so the grid registers itself
    /// with the screen the tab bar watches: the tab's root, or the top of its navigation stack.
    private func registerWithTabBar() {
        guard #available(iOS 26.0, *) else { return }
        var controller = parent
        while let current = controller {
            if current.parent is UITabBarController || current.parent is UINavigationController {
                current.setContentScrollView(collectionView, for: .bottom)
                return
            }
            controller = current.parent
        }
    }

    private var scrubberTop: NSLayoutConstraint?
    private var scrubberBottom: NSLayoutConstraint?

    private func applyInsets() {
        guard isViewLoaded else { return }
        let wasAtBottom = isNearBottom
        collectionView.contentInset = UIEdgeInsets(top: contentInsets.top, left: 0, bottom: contentInsets.bottom, right: 0)
        collectionView.verticalScrollIndicatorInsets = collectionView.contentInset
        scrubberTop?.constant = contentInsets.top + 4
        scrubberBottom?.constant = -contentInsets.bottom - 4
        if wasAtBottom, didInitialScroll { scrollToBottom() }
    }

    /// Select mode › Share: opens the share screen at the first selected item, which
    /// shrinks from its tile into the carousel.
    /// `-ShareScreenSelfTest`: opens the share screen on the newest photo and video.
    private var didRunShareSelfTest = false
    fileprivate static var didRunSpatialSelfTest = false
    fileprivate static var didRunVideoFetchSelfTest = false
    private func runShareSelfTestIfNeeded() {
        guard ScreenCapture.isEnabled, !didRunShareSelfTest, !items.isEmpty, view.window != nil else { return }
        didRunShareSelfTest = true
        ScreenCapture.reset()
        ScreenCapture.log("grid ready with \(items.count) items")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            let recent = self.items.suffix(60)
            let photo = recent.last { !$0.isVideo }
            let video = recent.last { $0.isVideo }
            let selection = [photo, video].compactMap { $0?.id }
            ScreenCapture.log("selection \(selection), presented: \(String(describing: self.presentedViewController))")
            self.presentShare(selection: selection)
        }
    }

    func presentShare(selection: [String]) {
        guard let first = selection.first, let index = items.firstIndex(where: { $0.id == first }), presentedViewController == nil else { return }
        let tile = transitionTile(for: first, scrollIntoView: true)
        guard let screen = makeShare?(items, index, selection, tile, { [weak self] item in self?.placeholderImage(for: item) }) else { return }
        present(screen, animated: false)
    }

    /// The image a visible tile shows (phone photos have no server cache to look in).
    private func visibleTileImage(for id: String) -> UIImage? {
        for case let cell as PhotoGridCell in collectionView.visibleCells where cell.assetID == id {
            return cell.currentImage
        }
        return nil
    }

    private func placeholderImage(for item: TimelineItem) -> UIImage? {
        if item.localID != nil, let tile = visibleTileImage(for: item.id) { return tile }
        if let cached = pipeline.cachedImage(assetID: item.id, size: .thumbnail, maxPixelSize: Self.thumbnailPixelSize) {
            return UIImage(cgImage: cached)
        }
        return placeholders.image(for: item)
    }

    /// A tile's stand-in until its thumbnail shows: the 33-column table's square for Cloud
    /// photos (sharper, and cheaper than decoding a thumbhash), otherwise the thumbhash.
    private func tilePlaceholder(for item: TimelineItem) -> UIImage? {
        if let square = compactThumbnails?.squares(for: [(id: item.id, revision: item.thumbhash)]).first ?? nil,
           let image = CompactThumbnailTable.image(fromSquare: square) {
            return UIImage(cgImage: image)
        }
        return placeholders.image(for: item)
    }

    /// The selection changed outside the grid (Deselect All, the selected-items sheet).
    func refreshSelection() {
        reconfigureVisibleCells()
    }

    private func reconfigureVisibleCells() {
        guard isViewLoaded else { return }
        if gridLayout.drawsRows {
            for case let row as PhotoRowCell in collectionView.visibleCells {
                row.refreshSelection { [isSelecting, isSelected] id in isSelecting && isSelected(id) }
            }
            return
        }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) as? PhotoGridCell, indexPath.item < items.count else { continue }
            let item = items[indexPath.item]
            cell.setDisplay(aspectFit: aspectRatioGrid, selectable: isSelecting, selected: isSelected(item.id))
            cell.setCaption(caption?(item))
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        runShareSelfTestIfNeeded()
        runSpatialSelfTestIfNeeded()
        runVideoFetchSelfTestIfNeeded()
        if !didInitialScroll, !items.isEmpty, collectionView.bounds.height > 0, collectionView.bounds.width > 0 {
            // Items given before the view existed (the cached Library at launch): the grid
            // must lay itself out first, or its height is still 0 and "the bottom" is the top.
            collectionView.layoutIfNeeded()
            if collectionView.contentSize.height > 0 {
                didInitialScroll = true
                scrollToBottom()
                if onScrollInfo != nil {
                    LaunchTiming.firstGridShown(items: items.count)
                    LaunchTiming.checkPosition { [weak self] in self?.isNearBottom ?? false }
                }
            }
        }
        reportScroll()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        let anchor = captureAnchor()
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate { _ in
            self.collectionView.collectionViewLayout.invalidateLayout()
            self.collectionView.layoutIfNeeded()
            self.restore(anchor)
        }
    }

    // MARK: Data

    /// Replaces the items, keeping whatever is on screen in place (new photos arrive
    /// at the bottom; older ones synced later arrive above).
    func apply(items newItems: [TimelineItem], version newVersion: Int) {
        guard newVersion != version else { return }
        defer { DispatchQueue.main.async { self.runShareSelfTestIfNeeded() } }
        if isZooming {
            deferredItems = (newItems, newVersion)
            return
        }
        version = newVersion
        if let phoneImages {
            // The first screen's phone photos in one lookup (the grid opens at the newest), the rest in the background.
            let firstScreen = didInitialScroll ? [] : newItems.suffix(300).compactMap(\.localID)
            phoneImages.preload(firstScreen)
            phoneImages.preloadInBackground(newItems.compactMap(\.localID))
        }
        guard isViewLoaded else {
            items = newItems
            return
        }
        // Its layout holds the old items.
        hidePreview()
        let wasAtBottom = isNearBottom
        let anchor = items.isEmpty ? nil : captureAnchor()
        if !didInitialScroll, onScrollInfo != nil { LaunchTiming.mark("apply") }
        items = newItems
        gridLayout.setAspectRatios(newItems.map(\.aspectRatio))
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        if !didInitialScroll, onScrollInfo != nil { LaunchTiming.mark("laidOut") }

        if !didInitialScroll || wasAtBottom {
            if !items.isEmpty, collectionView.bounds.height > 0 {
                didInitialScroll = true
                scrollToBottom()
                if onScrollInfo != nil {
                    LaunchTiming.mark("scrolled")
                    collectionView.layoutIfNeeded()
                    LaunchTiming.firstGridShown(items: items.count)
                }
            }
        } else {
            restore(anchor)
        }
        reportScroll()
        loadVisibleTilesIfIdle()
    }

    private var isNearBottom: Bool {
        let insets = collectionView.adjustedContentInset
        let maxOffset = collectionView.contentSize.height - collectionView.bounds.height + insets.bottom
        return collectionView.contentOffset.y >= maxOffset - max(gridLayout.itemSide, 44)
    }

    private func scrollToBottom() {
        let insets = collectionView.adjustedContentInset
        let maxOffset = max(-insets.top, collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)
        collectionView.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
    }

    private struct Anchor {
        let id: String
        let viewY: CGFloat
    }

    private func captureAnchor() -> Anchor? {
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        guard let index = gridLayout.index(near: CGPoint(x: 1, y: max(0, visibleTop))), index < items.count else { return nil }
        let frame = gridLayout.frame(forItemAt: index)
        return Anchor(id: items[index].id, viewY: frame.minY - collectionView.contentOffset.y)
    }

    private func restore(_ anchor: Anchor?) {
        guard let anchor, let index = items.firstIndex(where: { $0.id == anchor.id }) else { return }
        let frame = gridLayout.frame(forItemAt: index)
        let offset = gridLayout.clampedOffset(placing: frame.origin, atViewY: anchor.viewY, in: collectionView)
        collectionView.setContentOffset(offset, animated: false)
    }

    // MARK: Scrubbing and date header

    private var scrollFraction: CGFloat {
        let insets = collectionView.adjustedContentInset
        let range = collectionView.contentSize.height - collectionView.bounds.height + insets.top + insets.bottom
        guard range > 0 else { return 1 }
        return (collectionView.contentOffset.y + insets.top) / range
    }

    private func scrub(to fraction: CGFloat) {
        let insets = collectionView.adjustedContentInset
        let range = collectionView.contentSize.height - collectionView.bounds.height + insets.top + insets.bottom
        guard range > 0 else { return }
        collectionView.setContentOffset(CGPoint(x: 0, y: fraction * range - insets.top), animated: false)
    }

    private func monthLabel(atFraction fraction: CGFloat) -> String? {
        guard !items.isEmpty else { return nil }
        let insets = collectionView.adjustedContentInset
        let range = collectionView.contentSize.height - collectionView.bounds.height + insets.top + insets.bottom
        let y = max(0, fraction * range + collectionView.bounds.height / 2 - insets.top)
        guard let index = gridLayout.index(near: CGPoint(x: 1, y: y)) else { return nil }
        return Formatting.monthYear(items[index].date)
    }

    /// Tells the Library header what's on screen (only when something changed).
    private func reportScroll(userScrolled: Bool = false) {
        guard isViewLoaded, collectionView.bounds.height > 0 else { return }
        let offset = collectionView.contentOffset.y
        let visible = gridLayout.metrics.indexRange(
            minY: offset + contentInsets.top,
            maxY: offset + collectionView.bounds.height - contentInsets.bottom
        ).clamped(to: 0..<items.count)
        var range: ClosedRange<Date>?
        if !visible.isEmpty {
            var low = items[visible.lowerBound].date, high = low
            for index in visible {
                let date = items[index].date
                if date < low { low = date }
                if date > high { high = date }
            }
            range = low...high
        }
        let interacting = collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
            || scrubber.isDragging || isZooming || dragSelection != nil
        let atBottom = isNearBottom
        let report = (range, interacting, atBottom)
        let changed = lastReport.map { $0.range != range || $0.interacting != interacting || $0.atBottom != atBottom } ?? true
        let firstUserScroll = userScrolled && !userScrollReported
        if firstUserScroll { userScrollReported = true }
        guard changed || firstUserScroll else { return }
        lastReport = report
        onScrollInfo?(range, interacting, atBottom, firstUserScroll)
    }

    // MARK: Commands from the Library menus

    /// View Options › Zoom In / Zoom Out: one level, centred on the middle of the screen.
    func stepZoom(in zoomIn: Bool, around itemIndex: Int? = nil) {
        finishSettlingNow()
        guard !items.isEmpty, !isZooming, let level = GridLevels.columns.firstIndex(of: columns) else { return }
        let next = zoomIn ? level - 1 : level + 1
        guard GridLevels.columns.indices.contains(next) else {
            limitHaptics.impactOccurred()
            return
        }
        let center = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.midY)
        guard let index = itemIndex ?? gridLayout.index(near: center) else { return }
        let frame = gridLayout.frame(forItemAt: index)
        let anchorY = itemIndex == nil ? center.y : frame.midY
        let relativeY = min(max((anchorY - frame.minY) / max(frame.height, 1), 0), 1)
        let pinch = Pinch(startSide: gridLayout.itemSide, anchorIndex: index, anchorRelativeY: relativeY,
                          fingerY: anchorY - collectionView.contentOffset.y, effectiveSide: gridLayout.itemSide)
        switchLevel(to: GridLevels.columns[next], pinch: pinch)
        onColumnsChanged?(columns)
        reportScroll()
        loadVisibleTilesIfIdle()
    }

    /// Years/Months › a month: shows the first photo on or after `date` near the top.
    func scroll(to date: Date) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.date >= date } ?? items.count - 1
        let frame = gridLayout.frame(forItemAt: index)
        let offset = gridLayout.clampedOffset(placing: frame.origin, atViewY: contentInsets.top + 8, in: collectionView)
        collectionView.setContentOffset(offset, animated: false)
        reportScroll()
        loadVisibleTilesIfIdle()
    }

    // MARK: Pinch to zoom

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            beginPinch(gesture)
        case .changed:
            updatePinch(gesture)
        case .ended:
            endPinch(velocity: gesture.velocity)
        case .cancelled, .failed:
            endPinch(velocity: 0)
        default:
            break
        }
    }

    private func beginPinch(_ gesture: UIPinchGestureRecognizer) {
        guard !items.isEmpty else { return }
        finishSettlingNow()
        // Hold the grid still: stop any deceleration and keep the two-finger pan from scrolling it.
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        collectionView.panGestureRecognizer.isEnabled = false

        let finger = gesture.location(in: view)
        let contentPoint = CGPoint(x: finger.x, y: finger.y + collectionView.contentOffset.y)
        guard let index = gridLayout.index(near: contentPoint) else { return }
        let frame = gridLayout.frame(forItemAt: index)
        let relativeY = min(max((contentPoint.y - frame.minY) / max(frame.height, 1), 0), 1)
        pinch = Pinch(
            startSide: gridLayout.itemSide, anchorIndex: index, anchorRelativeY: relativeY,
            fingerY: finger.y, effectiveSide: gridLayout.itemSide
        )
        pinchOrigin?.snapshot?.removeFromSuperview()
        pinchOrigin = PinchOrigin(columns: columns, metrics: gridLayout.metrics, offsetY: collectionView.contentOffset.y)
        gesture.scale = 1
        levelHaptics.prepare()
        limitHaptics.prepare()
    }

    private func updatePinch(_ gesture: UIPinchGestureRecognizer) {
        guard var pinch else { return }
        let width = collectionView.bounds.width
        pinch.rawScale = gesture.scale
        let (side, clamped) = ZoomMath.clampSide(pinch.startSide * ZoomMath.visualScale(pinch.rawScale), width: width)
        if clamped && !pinch.atLimit { limitHaptics.impactOccurred() }
        pinch.atLimit = clamped
        pinch.effectiveSide = side
        self.pinch = pinch

        let level = ZoomMath.coveringLevel(effectiveSide: side, width: width, current: columns)
        if level != columns {
            if level == denserLevel(than: columns) { snapshotPinchOriginIfLeaving() }
            // Between two adjacent levels the preview shows the sparser one over the whole
            // screen at this point, so the swap underneath doesn't show.
            let covered = level == preview?.columns || sparserLevel(than: level) == columns
            switchLevel(to: level, pinch: pinch, fades: !covered, blurs: false)
        }
        applyPose(effectiveSide: side, pinch: pinch)
        updatePreview(effectiveSide: side, pinch: pinch)
    }

    /// Zooming out from the level the pinch started on: keep a sharp picture of it to fade out.
    private func snapshotPinchOriginIfLeaving() {
        guard var origin = pinchOrigin, origin.columns == columns, origin.snapshot == nil,
              let snapshot = collectionView.snapshotView(afterScreenUpdates: false) else { return }
        snapshot.bounds = CGRect(origin: .zero, size: collectionView.bounds.size)
        snapshot.center = collectionView.center
        snapshot.transform = collectionView.transform
        snapshot.isUserInteractionEnabled = false
        snapshot.isHidden = true
        view.insertSubview(snapshot, aboveSubview: collectionView)
        origin.snapshot = snapshot
        pinchOrigin = origin
    }

    private func endPinch(velocity: CGFloat) {
        collectionView.panGestureRecognizer.isEnabled = true
        guard let pinch else { return }
        self.pinch = nil

        let width = collectionView.bounds.width
        let projectedRaw = ZoomMath.projectedScale(pinch.rawScale, velocity: velocity)
        let projected = ZoomMath.clampSide(pinch.startSide * ZoomMath.visualScale(projectedRaw), width: width).side
        let target = ZoomMath.nearestLevel(effectiveSide: projected, width: width)
        let targetSide = GridLevels.side(columns: target, width: width)

        let settle = { (animations: @escaping () -> Void, completion: @escaping () -> Void) in
            self.isSettling = true
            self.pendingSettle = completion
            self.settleCount += 1
            let settleID = self.settleCount
            UIView.animate(springDuration: 0.5, bounce: 0, initialSpringVelocity: 0, delay: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState], animations: animations) { [weak self] _ in
                guard let self, self.settleCount == settleID else { return }
                self.runPendingSettle()
            }
        }

        if target == preview?.columns {
            // Settling on the level the fingers were zooming into: its preview, already showing
            // the photos it will settle on, grows into place and takes over.
            settle({
                self.applyPose(effectiveSide: targetSide, pinch: pinch)
                self.posePreview(effectiveSide: targetSide, pinch: pinch)
            }, {
                self.switchLevel(to: target, pinch: pinch, fades: false)
                self.collectionView.transform = .identity
                self.fadeOutPreview()
                self.finishSettling()
            })
        } else if target == columns {
            // Back to the level shown: it relaxes to natural size as the preview shrinks away.
            settle({
                self.collectionView.transform = .identity
                self.posePreview(effectiveSide: self.gridLayout.itemSide, pinch: pinch)
            }, {
                self.hidePreview()
                self.finishSettling()
            })
        } else {
            // A quick pinch past the next level. The target takes over at once, under the
            // fingers, at the size shown now; what was showing (the grid and any level fading
            // over it) carries on to the target's tile size as it fades out, so it moves with
            // the photos instead of lingering in place.
            let outgoingPose = pose(scale: targetSide / gridLayout.itemSide, metrics: gridLayout.metrics,
                                    offsetY: collectionView.contentOffset.y, pinch: pinch)
            switchLevel(to: target, pinch: pinch, fades: true, blurs: false)
            let outgoing = fadingSnapshot
            outgoing?.layer.removeAllAnimations()
            outgoing?.alpha = 1
            applyPose(effectiveSide: pinch.effectiveSide, pinch: pinch)
            settle({
                self.collectionView.transform = .identity
                outgoing?.transform = outgoingPose
                outgoing?.alpha = 0
                self.posePreview(effectiveSide: targetSide, pinch: pinch)
            }, {
                outgoing?.removeFromSuperview()
                self.hidePreview()
                self.finishSettling()
            })
        }
    }

    private func runPendingSettle() {
        guard let completion = pendingSettle else { return }
        pendingSettle = nil
        completion()
    }

    /// Jumps a running settle to its end, so a gesture that starts meanwhile is answered at once.
    private func finishSettlingNow() {
        guard isSettling else { return }
        collectionView.layer.removeAllAnimations()
        previewGrid.layer.removeAllAnimations()
        pinchOrigin?.snapshot?.layer.removeAllAnimations()
        fadingSnapshot?.layer.removeAllAnimations()
        runPendingSettle()
    }

    private func finishSettling() {
        if let snapshot = pinchOrigin?.snapshot, preview?.view !== snapshot, snapshot !== fadingOverlay {
            snapshot.removeFromSuperview()
        }
        pinchOrigin = nil
        isSettling = false
        onColumnsChanged?(columns)
        finishZooming()
    }

    /// Scales the grid about the screen's horizontal centre so tiles appear
    /// `effectiveSide` wide, with the anchor row under the fingers (clamped so the
    /// grid always covers the screen).
    private func applyPose(effectiveSide: CGFloat, pinch: Pinch) {
        collectionView.transform = pose(effectiveSide: effectiveSide, pinch: pinch)
    }

    private func pose(effectiveSide: CGFloat, pinch: Pinch) -> CGAffineTransform {
        pose(scale: max(1, effectiveSide / max(gridLayout.itemSide, 0.01)), metrics: gridLayout.metrics,
             offsetY: collectionView.contentOffset.y, pinch: pinch)
    }

    /// A grid with these metrics, scrolled to `offsetY`, scaled about the screen's centre and
    /// moved so the anchor stays under the fingers (as far as the grid still covers the screen).
    private func pose(scale: CGFloat, metrics: GridMetrics, offsetY: CGFloat, pinch: Pinch) -> CGAffineTransform {
        let frame = metrics.frame(at: pinch.anchorIndex)
        let anchorY = frame.minY + pinch.anchorRelativeY * frame.height - offsetY
        // The content's ends as far as the grid scrolls (the insets included), so at the top or
        // bottom of the library the end rows stay clear of the title and the tab bar, where
        // they will settle, instead of sliding under them and back.
        let insets = collectionView.adjustedContentInset
        let ty = ZoomMath.verticalTranslation(
            anchorY: anchorY,
            fingerY: pinch.fingerY,
            scale: scale,
            centerY: collectionView.bounds.height / 2,
            contentTop: -offsetY - insets.top,
            contentBottom: metrics.contentHeight - offsetY + insets.bottom,
            viewportHeight: collectionView.bounds.height
        )
        return CGAffineTransform(translationX: 0, y: ty).scaledBy(x: scale, y: scale)
    }

    /// Where a level is scrolled to put the pinch's anchor under the fingers (as far as it scrolls).
    private func settledOffset(in metrics: GridMetrics, pinch: Pinch) -> CGFloat {
        let frame = metrics.frame(at: pinch.anchorIndex)
        let anchorY = frame.minY + pinch.anchorRelativeY * frame.height
        let insets = collectionView.adjustedContentInset
        let bounds = metrics.offsetBounds(viewportHeight: collectionView.bounds.height, insetTop: insets.top, insetBottom: insets.bottom)
        return min(max(anchorY - pinch.fingerY, bounds.lowerBound), bounds.upperBound)
    }

    private func sparserLevel(than level: Int) -> Int? {
        guard let index = GridLevels.columns.firstIndex(of: level), index > 0 else { return nil }
        return GridLevels.columns[index - 1]
    }

    private func denserLevel(than level: Int) -> Int? {
        guard let index = GridLevels.columns.firstIndex(of: level), index + 1 < GridLevels.columns.count else { return nil }
        return GridLevels.columns[index + 1]
    }

    // MARK: Zoom preview

    /// As in Photos, zooming in shows the next sparser level in the middle of the screen,
    /// scrolled to where it will settle and drawn at the current tile size, fading in as
    /// the fingers spread. When it takes over (the fingers pass its size, or lift and the
    /// grid settles on it), the photos on screen are already the ones it shows.
    private func updatePreview(effectiveSide: CGFloat, pinch: Pinch) {
        guard let next = sparserLevel(than: columns), effectiveSide > gridLayout.itemSide * 1.0001 else {
            hidePreview()
            return
        }
        if preview?.columns != next {
            if let origin = pinchOrigin, origin.columns == next, let snapshot = origin.snapshot {
                hidePreview()
                preview = Preview(columns: next, metrics: origin.metrics, offsetY: origin.offsetY, view: snapshot)
                snapshot.isHidden = false
            } else {
                let metrics = gridLayout.metrics(forColumns: next)
                // Built only once it starts to show, a few frames after the grid underneath
                // changed level, so the two don't add up to one long frame.
                guard ZoomMath.crossfadeAlpha(progress: zoomProgress(effectiveSide, toward: metrics.side)) > 0 else {
                    hidePreview()
                    return
                }
                buildPreviewGrid(columns: next, metrics: metrics, pinch: pinch)
            }
        }
        posePreview(effectiveSide: effectiveSide, pinch: pinch)
    }

    private func buildPreviewGrid(columns next: Int, metrics: GridMetrics, pinch: Pinch) {
        hidePreview()
        let height = collectionView.bounds.height
        let offsetY = settledOffset(in: metrics, pinch: pinch)
        preview = Preview(columns: next, metrics: metrics, offsetY: offsetY, view: previewGrid)
        if previewItemsVersion != version {
            previewLayout.setAspectRatios(items.map(\.aspectRatio))
            previewItemsVersion = version
        }
        // Up to two screens: it covers the screen once it is drawn at half size or more; smaller
        // than that, its top and bottom rows would hardly show through yet.
        let tallest = height * min(metrics.side / gridLayout.itemSide, 2)
        previewGrid.bounds.size = CGSize(width: collectionView.bounds.width, height: tallest)
        previewGrid.center = collectionView.center
        UIView.performWithoutAnimation {
            previewLayout.setColumns(next)
            previewGrid.reloadData()
            previewGrid.contentOffset = CGPoint(x: 0, y: offsetY - (tallest - height) / 2)
            previewGrid.layoutIfNeeded()
        }
        previewGrid.isHidden = false
    }

    /// How far (0...1, in log terms) a zoom from the grid's level has got toward tiles `side` wide.
    private func zoomProgress(_ effectiveSide: CGFloat, toward side: CGFloat) -> CGFloat {
        log(effectiveSide / gridLayout.itemSide) / log(side / gridLayout.itemSide)
    }

    /// Tiles at `effectiveSide`, faded in over the middle of the zoom from the shown level to the preview's.
    private func posePreview(effectiveSide: CGFloat, pinch: Pinch) {
        guard let preview else { return }
        let side = preview.metrics.side
        preview.view.transform = pose(scale: effectiveSide / side, metrics: preview.metrics, offsetY: preview.offsetY, pinch: pinch)
        preview.view.alpha = ZoomMath.crossfadeAlpha(progress: zoomProgress(effectiveSide, toward: side))
    }

    private func hidePreview() {
        previewGrid.layer.removeAllAnimations()
        previewGrid.isHidden = true
        if let snapshot = pinchOrigin?.snapshot {
            snapshot.layer.removeAllAnimations()
            snapshot.isHidden = true
        }
        preview = nil
    }

    /// The preview fading out after its level took over.
    private var fadingOverlay: UIView?

    /// After the preview's level took over: it fades out over the grid, which fills in the
    /// same tiles from the same caches meanwhile.
    private func fadeOutPreview() {
        guard let overlay = preview?.view else { return }
        preview = nil
        fadingOverlay = overlay
        UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction]) {
            overlay.alpha = 0
        } completion: { [weak self] _ in
            guard let self else { return }
            if self.fadingOverlay === overlay { self.fadingOverlay = nil }
            if overlay === self.previewGrid {
                if self.preview == nil { overlay.isHidden = true }
            } else {
                overlay.removeFromSuperview()
            }
        }
    }

    /// Shows another level in place, scrolled so the anchor row is under the fingers. With
    /// `fades`, the old level is snapshotted at low resolution (so it looks blurred) and fades
    /// out over the new one, whose tiles start as cached thumbnails or blurred placeholders.
    private func switchLevel(to level: Int, pinch: Pinch, fades: Bool = true, blurs: Bool = true) {
        if fades, let snapshot = collectionView.snapshotView(afterScreenUpdates: false) {
            fadingSnapshot?.removeFromSuperview()
            snapshot.bounds = CGRect(origin: .zero, size: collectionView.bounds.size)
            snapshot.center = collectionView.center
            snapshot.transform = collectionView.transform
            snapshot.isUserInteractionEnabled = false
            if blurs {
                snapshot.layer.shouldRasterize = true
                snapshot.layer.rasterizationScale = 0.25
                snapshot.layer.minificationFilter = .linear
                snapshot.layer.magnificationFilter = .linear
            }
            view.insertSubview(snapshot, aboveSubview: collectionView)
            fadingSnapshot = snapshot
            UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                snapshot.alpha = 0
            } completion: { _ in
                snapshot.removeFromSuperview()
            }
        }

        let offsetY = settledOffset(in: gridLayout.metrics(forColumns: level), pinch: pinch)
        let reloads = PhotoGridLayout.drawsRows(columns: columns) || PhotoGridLayout.drawsRows(columns: level)
        columns = level
        UIView.performWithoutAnimation {
            gridLayout.setColumns(level)
            if reloads { collectionView.reloadData() }
            collectionView.contentOffset = CGPoint(x: 0, y: offsetY)
            collectionView.layoutIfNeeded()
        }
        levelHaptics.selectionChanged()
    }

    private func finishZooming() {
        if let deferred = deferredItems {
            deferredItems = nil
            apply(items: deferred.items, version: deferred.version)
        }
        reportScroll()
        loadVisibleTilesIfIdle()
    }

    // MARK: Loading policy per level

    private func tilePixelSize(columns: Int) -> Int {
        switch columns {
        case ...5: Self.thumbnailPixelSize
        case ...15: 128
        default: CompactThumbnailTable.side
        }
    }

    private func previewPixelSize(for index: Int) -> Int? {
        guard columns <= 3 else { return nil }
        let frame = gridLayout.frame(forItemAt: index)
        let pixels = max(frame.width, frame.height) * (view.window?.screen.scale ?? 3)
        return pixels > Self.previewThresholdPixels ? Int(pixels.rounded(.up)) : nil
    }

    private var isIdle: Bool {
        !isZooming && !collectionView.isDragging && !collectionView.isDecelerating
            && !scrubber.isDragging && dragSelection == nil
    }

    /// At rest: sharper previews at 3 and 1 columns, thumbnails still missing at the others
    /// (rows nearest the middle of the screen first). Never mid-flick, to spare the Pi.
    private func loadVisibleTilesIfIdle() {
        guard isIdle, view.window != nil else { return }
        if gridLayout.drawsRows {
            let middle = collectionView.contentOffset.y + collectionView.bounds.height / 2
            let rows = collectionView.visibleCells.compactMap { $0 as? PhotoRowCell }
            for row in rows.sorted(by: { abs($0.frame.midY - middle) < abs($1.frame.midY - middle) }) {
                row.loadSharperTiles(diskOnly: false)
            }
            return
        }
        for cell in collectionView.visibleCells {
            guard let cell = cell as? PhotoGridCell, let index = collectionView.indexPath(for: cell)?.item else { continue }
            if let size = previewPixelSize(for: index) {
                cell.upgradeToPreview(pipeline: pipeline, maxPixelSize: size)
            } else {
                cell.loadThumbnailIfNeeded(pipeline: pipeline, maxPixelSize: Self.thumbnailPixelSize)
            }
        }
    }
}

// MARK: - Data source, prefetching, delegate

extension PhotoGridViewController: UICollectionViewDataSource, UICollectionViewDataSourcePrefetching, UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        let layout = collectionView.collectionViewLayout as! PhotoGridLayout
        return layout.drawsRows ? (items.count + layout.columns - 1) / layout.columns : items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let layout = collectionView.collectionViewLayout as! PhotoGridLayout
        if layout.drawsRows {
            let row = collectionView.dequeueReusableCell(withReuseIdentifier: PhotoRowCell.reuseIdentifier, for: indexPath) as! PhotoRowCell
            let first = indexPath.item * layout.columns
            row.configure(
                items: items[first..<min(first + layout.columns, items.count)],
                columns: layout.columns,
                pixelSize: tilePixelSize(columns: layout.columns),
                sources: PhotoRowCell.Sources(pipeline: pipeline, table: compactThumbnails, phone: phoneImages, placeholders: placeholders),
                isPreview: collectionView !== self.collectionView,
                isSelected: { [isSelecting, isSelected] id in isSelecting && isSelected(id) }
            )
            return row
        }
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: PhotoGridCell.reuseIdentifier, for: indexPath) as! PhotoGridCell
        let item = items[indexPath.item]
        cell.phone = phoneImages
        // The zoom preview shows only briefly: no status badges to build.
        cell.showsStatus = showsStatus && collectionView === self.collectionView
        cell.caption = caption?(item)
        cell.setDisplay(aspectFit: aspectRatioGrid, selectable: isSelecting, selected: isSelecting && isSelected(item.id))
        // The zoom preview needs no big-tile previews.
        let previewSize = collectionView === self.collectionView ? previewPixelSize(for: indexPath.item) : nil
        cell.configure(
            with: item,
            placeholder: { tilePlaceholder(for: item) },
            pipeline: pipeline,
            thumbnailPixelSize: tilePixelSize(columns: layout.columns),
            previewPixelSize: previewSize
        )
        if isIdle, let previewSize {
            cell.upgradeToPreview(pipeline: pipeline, maxPixelSize: previewSize)
        }
        cell.contentView.alpha = item.id == hiddenTileID ? 0 : 1
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        // Dense levels don't prefetch: they'd queue hundreds of requests per screen.
        guard columns <= 5 else { return }
        for indexPath in indexPaths where indexPath.item < items.count {
            let item = items[indexPath.item]
            let id = item.id
            // Phone photos come from PhotoKit, which is fast enough without prefetching.
            guard item.localID == nil || phoneImages == nil, prefetchTasks[id] == nil else { continue }
            prefetchTasks[id] = Task { [pipeline] in
                await pipeline.prefetch(assetID: id, size: .thumbnail, revision: item.thumbhash)
            }
        }
        // Forget finished prefetches so the dictionary doesn't grow without bound.
        if prefetchTasks.count > 400 {
            prefetchTasks = prefetchTasks.filter { !$0.value.isCancelled }
            if prefetchTasks.count > 400 { prefetchTasks.removeAll() }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        guard !gridLayout.drawsRows else { return }
        for indexPath in indexPaths where indexPath.item < items.count {
            prefetchTasks.removeValue(forKey: items[indexPath.item].id)?.cancel()
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        // A tap during a settle only ends it: the index path belongs to the level being left.
        let wasSettling = isSettling
        finishSettlingNow()
        // Rows take their taps in `tapRow`.
        guard !wasSettling, !gridLayout.drawsRows, indexPath.item < items.count, !isZooming else { return }
        if isSelecting {
            let id = items[indexPath.item].id
            let selected = !isSelected(id)
            onSelectionChange?([id], selected)
            (collectionView.cellForItem(at: indexPath) as? PhotoGridCell)?.setDisplay(aspectFit: aspectRatioGrid, selectable: true, selected: selected)
            UISelectionFeedbackGenerator().selectionChanged()
            return
        }
        openPhoto(at: indexPath.item)
    }

    /// 15 and 33 columns: a tap zooms in one level around the photo under the finger, as in
    /// Photos (only the sparser levels open a photo); in select mode it selects the photo.
    @objc private func tapRow(_ gesture: UITapGestureRecognizer) {
        finishSettlingNow()
        guard gridLayout.drawsRows, !isZooming,
              let index = gridLayout.index(near: gesture.location(in: collectionView)), index < items.count else { return }
        if isSelecting {
            let id = items[index].id
            onSelectionChange?([id], !isSelected(id))
            reconfigureVisibleCells()
            UISelectionFeedbackGenerator().selectionChanged()
            return
        }
        stepZoom(in: true, around: index)
    }

    private func openPhoto(at index: Int) {
        guard items.indices.contains(index), let presenter = presenterForViewer() else { return }
        let placeholderFor: (TimelineItem) -> UIImage? = { [weak self] item in
            guard let self else { return nil }
            if item.localID != nil, let tile = self.visibleTileImage(for: item.id) { return tile }
            if let cached = self.pipeline.cachedImage(assetID: item.id, size: .thumbnail, maxPixelSize: Self.thumbnailPixelSize) {
                return UIImage(cgImage: cached)
            }
            return self.placeholders.image(for: item)
        }
        guard let viewer = makeViewer?(items, index, self, placeholderFor) else { return }
        // The keyboard goes away (Search's field), then the photo opens on top.
        view.window?.endEditing(true)
        presenter.present(viewer, animated: true)
        if SpatialSelfTest.isEnabled, let viewer = viewer as? ViewerViewController {
            Task { await SpatialSelfTest.run(viewer: viewer) }
        }
    }

    /// `-VideoFetchSelfTest`: opens an older Cloud-only video (10–60 s) in the viewer.
    private func runVideoFetchSelfTestIfNeeded() {
        guard VideoFetchLog.isEnabled, !Self.didRunVideoFetchSelfTest, !items.isEmpty, view.window != nil else { return }
        Self.didRunVideoFetchSelfTest = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.presentedViewController == nil else { return }
            let older = self.items.prefix(max(self.items.count - 200, 0))
            // The big-video run takes the next one (the first may already be cached).
            let range = ProcessInfo.processInfo.arguments.contains("-LargeVideo") ? 60_000...600_000 : 10_000...60_000
            let candidates = older.indices.filter { older[$0].isVideo && older[$0].isRemote && older[$0].localID == nil && range.contains(older[$0].durationMs ?? 0) }
            let args = ProcessInfo.processInfo.arguments
            let wanted = args.firstIndex(of: "-VideoID").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            guard let index = wanted.flatMap({ id in self.items.lastIndex { $0.id == id } }) ?? candidates.dropLast(VideoFetchLog.forcesStreamHold ? 1 : 0).last else {
                return VideoFetchLog.say("no Cloud-only video of 10–60 s found")
            }
            let path = IndexPath(item: index, section: 0)
            self.collectionView.scrollToItem(at: path, at: .centeredVertically, animated: false)
            self.collectionView.layoutIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                VideoFetchLog.say("opening a \((self.items[index].durationMs ?? 0) / 1000) s video")
                self.collectionView(self.collectionView, didSelectItemAt: path)
            }
        }
    }

    /// `-SpatialSelfTest`: opens the newest photo in the viewer.
    private func runSpatialSelfTestIfNeeded() {
        guard SpatialSelfTest.isEnabled, !Self.didRunSpatialSelfTest, !items.isEmpty, view.window != nil else { return }
        Self.didRunSpatialSelfTest = true
        ScreenCapture.reset()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            // An older Cloud photo (its full preview is sure to exist), scrolled into view first.
            let older = self.items.prefix(max(self.items.count - 300, 0))
            var portrait: Int?
            if SpatialSelfTest.isPortraitTest {
                let ids = SpatialSelfTest.portraitLocalIDs()
                portrait = ids.lazy.compactMap { id in self.items.lastIndex(where: { $0.localID == id }) }.first
                if portrait == nil { SpatialSelfTest.say("no Portrait photo on this iPhone (\(ids.count) found in the library)"); return SpatialSelfTest.say("done") }
            }
            guard self.presentedViewController == nil,
                  let index = portrait ?? older.lastIndex(where: { !$0.isVideo && !$0.isScreenshot && $0.hasCamera && $0.isRemote && $0.localID == nil })
                    ?? self.items.lastIndex(where: { !$0.isVideo }) else { return }
            self.collectionView.scrollRectToVisible(self.gridLayout.frame(forItemAt: index), animated: false)
            self.collectionView.layoutIfNeeded()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                SpatialSelfTest.say("opening item \(index + 1) of \(self.items.count)")
                self.openPhoto(at: index)
            }
        }
    }

    /// Who opens a photo: this grid, or, while a search field is active (it shows the
    /// system's search interface on top), that interface. Nil while something else is
    /// already open, so a quick second tap doesn't open the viewer twice.
    private func presenterForViewer() -> UIViewController? {
        guard var top = presentedViewController else { return self }
        while let next = top.presentedViewController { top = next }
        guard top is UISearchController, !top.isBeingDismissed else { return nil }
        return top
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // The settle would otherwise scroll the grid back to where it planned when it ends.
        finishSettlingNow()
        userScrollReported = false
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            loadVisibleTilesIfIdle()
            reportScroll()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        loadVisibleTilesIfIdle()
        reportScroll()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        reportScroll(userScrolled: scrollView.isDragging)
        guard scrollView.isDragging || scrollView.isDecelerating || scrubber.isDragging else { return }
        scrubber.scrollPositionChanged(fraction: scrollFraction)
    }
}

// MARK: - Zoom transition to and from the viewer

extension PhotoGridViewController: ViewerTransitionSource {
    func transitionTile(for itemID: String, scrollIntoView: Bool) -> (frame: CGRect, image: UIImage?)? {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return nil }
        let indexPath = IndexPath(item: index, section: 0)
        if scrollIntoView {
            let frame = gridLayout.frame(forItemAt: index)
            let visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
            if !visible.contains(frame) {
                // Centre the tile of the photo being closed.
                let offset = gridLayout.clampedOffset(placing: CGPoint(x: 0, y: frame.midY), atViewY: collectionView.bounds.height / 2, in: collectionView)
                collectionView.setContentOffset(offset, animated: false)
                collectionView.layoutIfNeeded()
                reportScroll()
            }
        }
        guard let cell = collectionView.cellForItem(at: indexPath) as? PhotoGridCell else { return nil }
        return (cell.convert(cell.bounds, to: nil), cell.currentImage)
    }

    func setTransitionTileHidden(_ itemID: String?) {
        hiddenTileID = itemID
        for case let cell as PhotoGridCell in collectionView.visibleCells {
            cell.contentView.alpha = cell.assetID == itemID && itemID != nil ? 0 : 1
        }
    }
}

// MARK: - Helpers

/// Thumbhash placeholders, decoded once per asset, for tiles without a thumbnail yet.
@MainActor
final class PlaceholderCache {
    private let cache = NSCache<NSString, UIImage>()
    private let denseCache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 6000
        denseCache.countLimit = 6000
    }

    /// `dense`: for the 15- and 33-column rows, where a fast scroll decodes a hundred placeholders
    /// a frame. Tiles there are under 100 px, so an 8 px decode (a sixteenth of the work) will do.
    func image(for item: TimelineItem, dense: Bool = false) -> UIImage? {
        guard let hash = item.thumbhash else { return nil }
        let store = dense ? denseCache : cache
        if let cached = store.object(forKey: item.id as NSString) { return cached }
        guard let cgImage = ThumbHash.image(base64: hash, maxSize: dense ? 8 : 32) else { return nil }
        let image = UIImage(cgImage: cgImage)
        store.setObject(image, forKey: item.id as NSString)
        return image
    }
}

// MARK: - Drag to select

extension PhotoGridViewController: UIGestureRecognizerDelegate {
    /// In select mode, a sideways drag starts selecting (vertical drags still scroll).
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === rowTap { return gridLayout.drawsRows && pinch == nil }
        guard gestureRecognizer === selectPan else { return true }
        guard isSelecting, !isZooming else { return false }
        let velocity = selectPan.velocity(in: collectionView)
        return abs(velocity.x) > abs(velocity.y)
    }

    /// A tap that stops a moving grid only stops it.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        gestureRecognizer !== rowTap || !(collectionView.isDragging || collectionView.isDecelerating)
    }

    @objc private func dragSelect(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: collectionView)
        switch gesture.state {
        case .began:
            guard let index = gridLayout.index(near: location), index < items.count else { return }
            let selecting = !isSelected(items[index].id)
            dragSelection = DragSelection(startIndex: index, selecting: selecting, location: location)
            updateDragSelection()
            UISelectionFeedbackGenerator().selectionChanged()
        case .changed:
            guard dragSelection != nil else { return }
            dragSelection?.location = location
            updateDragSelection()
            updateAutoScroll(viewY: gesture.location(in: view).y)
        default:
            dragSelection = nil
            stopAutoScroll()
            loadVisibleTilesIfIdle()
            reportScroll()
        }
    }

    /// Applies the drag: everything between the first and current tile takes the
    /// drag's state; tiles the drag has left go back to how they were.
    private func updateDragSelection() {
        guard var drag = dragSelection, let current = gridLayout.index(near: drag.location), !items.isEmpty else { return }
        let lower = min(drag.startIndex, current), upper = max(drag.startIndex, current)
        var toSelect: [String] = [], toDeselect: [String] = []

        for (index, wasSelected) in drag.original where index < lower || index > upper {
            if wasSelected { toSelect.append(items[index].id) } else { toDeselect.append(items[index].id) }
            drag.original[index] = nil
        }
        for index in lower...upper where index < items.count {
            let id = items[index].id
            let now = isSelected(id)
            if drag.original[index] == nil { drag.original[index] = now }
            if now != drag.selecting {
                if drag.selecting { toSelect.append(id) } else { toDeselect.append(id) }
            }
        }
        dragSelection = drag
        if !toSelect.isEmpty { onSelectionChange?(toSelect, true) }
        if !toDeselect.isEmpty { onSelectionChange?(toDeselect, false) }
        if !toSelect.isEmpty || !toDeselect.isEmpty { reconfigureVisibleCells() }
    }

    /// Near the top or bottom edge the grid scrolls by itself, faster the closer the finger.
    private func updateAutoScroll(viewY: CGFloat) {
        let zone: CGFloat = 80
        let top = contentInsets.top + zone
        let bottom = view.bounds.height - contentInsets.bottom - zone
        if viewY < top {
            autoScrollSpeed = -min(1, (top - viewY) / zone) * 900
        } else if viewY > bottom {
            autoScrollSpeed = min(1, (viewY - bottom) / zone) * 900
        } else {
            autoScrollSpeed = 0
        }
        if autoScrollSpeed != 0, autoScrollLink == nil {
            let link = CADisplayLink(target: AutoScrollProxy(self), selector: #selector(AutoScrollProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            autoScrollLink = link
        } else if autoScrollSpeed == 0 {
            stopAutoScroll()
        }
    }

    fileprivate func autoScrollTick(duration: CFTimeInterval) {
        guard dragSelection != nil, autoScrollSpeed != 0 else {
            stopAutoScroll()
            return
        }
        let insets = collectionView.contentInset
        let minY = -insets.top
        let maxY = max(minY, collectionView.contentSize.height - collectionView.bounds.height + insets.bottom)
        let previous = collectionView.contentOffset.y
        let next = min(max(previous + autoScrollSpeed * CGFloat(duration), minY), maxY)
        guard next != previous else { return }
        collectionView.contentOffset.y = next
        // The finger stays put on screen while the content moves under it.
        dragSelection?.location.y += next - previous
        updateDragSelection()
    }

    private func stopAutoScroll() {
        autoScrollLink?.invalidate()
        autoScrollLink = nil
        autoScrollSpeed = 0
    }

    @MainActor
    private final class AutoScrollProxy: NSObject {
        weak var owner: PhotoGridViewController?
        init(_ owner: PhotoGridViewController) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) { owner?.autoScrollTick(duration: link.targetTimestamp - link.timestamp) }
    }
}
