import Core
import MediaCache
import Persistence
import Photos
import UIKit

/// One row of the 15- and 33-column levels, drawn into a single bitmap the way the Photos app
/// draws its dense grids: a screen is a few dozen rows instead of a thousand cells. Cloud
/// photos come from the compact table (one read per row), photos on this iPhone from the
/// thumbnail PhotoKit keeps, and sharper copies replace tiles as they load.
final class PhotoRowCell: UICollectionViewCell {
    static let reuseIdentifier = "PhotoRowCell"

    /// What every row of a grid draws from.
    struct Sources {
        let pipeline: RemoteImagePipeline
        let table: CompactThumbnailTable?
        let phone: PhoneImages?
        let placeholders: PlaceholderCache
    }

    private var items: [TimelineItem] = []
    private var columns = 1
    private var sources: Sources?
    /// Pixel size a tile's image is loaded at (the table's 40 px at 33 columns, 128 at 15).
    private var pixelSize = 0
    private var images: [UIImage?] = []
    /// Tiles showing the table's square: its pixels, copied straight in when the tile is its size.
    private var squares: [Data?] = []
    private var imageSizes: [Int] = []
    private var tilesSelected: [Bool] = []
    private var bitmap: CGContext?
    private var emptyColor = UIColor.systemGray5.cgColor
    private var phoneRequests: [PHImageRequestID] = []
    private var loadTask: Task<Void, Never>?
    private var isConfiguring = false
    private var contentsUpdateScheduled = false
    /// Changes with each configuration, so late PhotoKit requests for an earlier row are dropped.
    private var generation = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.contentsGravity = .resize
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelLoading()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A new width (rotation): draw the row again at its new size.
        guard !items.isEmpty, let bitmap, bitmap.width != Int((bounds.width * scale).rounded()) else { return }
        makeBitmap()
        redrawAll()
    }

    func configure(
        items: ArraySlice<TimelineItem>, columns: Int, pixelSize: Int, sources: Sources,
        isSelected: (String) -> Bool
    ) {
        cancelLoading()
        isConfiguring = true
        generation += 1
        self.items = Array(items)
        self.columns = columns
        self.pixelSize = pixelSize
        self.sources = sources
        images = Array(repeating: nil, count: self.items.count)
        squares = Array(repeating: nil, count: self.items.count)
        imageSizes = Array(repeating: 0, count: self.items.count)
        tilesSelected = self.items.map { isSelected($0.id) }
        emptyColor = UIColor.systemGray5.resolvedColor(with: traitCollection).cgColor
        makeBitmap()

        let cloud = self.items.indices.filter { !isOnPhone(self.items[$0]) }
        // At the table's size, photos on this iPhone are read from it too, once PhotoKit has filled them in.
        let tablePhone = pixelSize <= CompactThumbnailTable.side
            ? self.items.indices.compactMap { index in phoneKey(index).map { (index: index, key: $0) } }
            : []
        let keys = cloud.map { (id: self.items[$0].id, revision: self.items[$0].thumbhash) } + tablePhone.map(\.key)
        let stored = sources.table?.squares(for: keys) ?? []
        for (position, index) in cloud.enumerated() {
            let item = self.items[index]
            let square = position < stored.count ? stored[position] : nil
            if let cached = sources.pipeline.cachedImage(assetID: item.id, size: .thumbnail, maxPixelSize: pixelSize) {
                images[index] = UIImage(cgImage: cached)
                imageSizes[index] = pixelSize
            } else if let square {
                squares[index] = square
                imageSizes[index] = CompactThumbnailTable.side
            }
        }
        for (position, entry) in tablePhone.enumerated() {
            guard cloud.count + position < stored.count, let square = stored[cloud.count + position] else { continue }
            squares[entry.index] = square
            imageSizes[entry.index] = CompactThumbnailTable.side
        }
        // Tiles are under 100 px and the stand-in rarely lasts beyond a frame: the small decode will do.
        for index in self.items.indices where images[index] == nil && squares[index] == nil {
            images[index] = sources.placeholders.image(for: self.items[index], dense: true)
        }
        redrawAll()
        isConfiguring = false
        // Photos on this iPhone a moment later, so a level change or a new row isn't held up by
        // PhotoKit (its stored thumbnails usually arrive within the same frame).
        let phoneTiles = self.items.indices.filter { isOnPhone(self.items[$0]) && imageSizes[$0] == 0 }
        if !phoneTiles.isEmpty {
            let generation = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                for index in phoneTiles { self.requestPhoneImage(at: index) }
            }
        }
        if pixelSize > CompactThumbnailTable.side { loadSharperTiles(diskOnly: true) }
    }

    /// Cloud tiles still below `pixelSize`: from the disk cache only while the grid moves, from
    /// the server too once it has settled. They also go into the table, for the 33-column level.
    func loadSharperTiles(diskOnly: Bool) {
        guard let sources else { return }
        let wanted = items.indices.filter { items[$0].isRemote && !isOnPhone(items[$0]) && imageSizes[$0] < pixelSize }
        guard !wanted.isEmpty else { return }
        loadTask?.cancel()
        let requests = wanted.map { (index: $0, item: items[$0]) }
        let pixelSize = pixelSize
        let pipeline = sources.pipeline
        let table = sources.table
        loadTask = Task { [weak self] in
            await withTaskGroup(of: (index: Int, id: String, image: CGImage?).self) { group in
                for request in requests {
                    group.addTask {
                        let image = await Self.load(request.item, pixelSize: pixelSize, diskOnly: diskOnly, pipeline: pipeline, table: table)
                        return (request.index, request.item.id, image)
                    }
                }
                for await result in group {
                    guard let self, !Task.isCancelled, let image = result.image,
                          result.index < self.items.count, self.items[result.index].id == result.id else { continue }
                    self.images[result.index] = UIImage(cgImage: image)
                    self.squares[result.index] = nil
                    self.imageSizes[result.index] = pixelSize
                    self.drawTiles([result.index])
                    self.scheduleContentsUpdate()
                }
            }
        }
    }

    /// Tints the tiles whose selection changed.
    func refreshSelection(_ isSelected: (String) -> Bool) {
        let changed = items.indices.filter { isSelected(items[$0].id) != tilesSelected[$0] }
        guard !changed.isEmpty else { return }
        for index in changed { tilesSelected[index].toggle() }
        drawTiles(changed)
        updateContents()
    }

    override var accessibilityElements: [Any]? {
        get {
            let width = bounds.width / CGFloat(max(columns, 1))
            return items.indices.map { index in
                let element = UIAccessibilityElement(accessibilityContainer: self)
                element.accessibilityLabel = Formatting.accessibilityLabel(for: items[index])
                element.accessibilityTraits = tilesSelected[index] ? [.image, .button, .selected] : [.image, .button]
                element.accessibilityFrameInContainerSpace = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
                return element
            }
        }
        set {}
    }

    // MARK: Loading

    private func isOnPhone(_ item: TimelineItem) -> Bool {
        item.localID != nil && sources?.phone != nil
    }

    private func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
        for request in phoneRequests { sources?.phone?.cancel(request) }
        phoneRequests.removeAll()
    }

    /// PhotoKit's stored thumbnail: no decoding, never from iCloud.
    private func requestPhoneImage(at index: Int) {
        guard let phone = sources?.phone, let localID = items[index].localID else { return }
        let id = items[index].id
        let size = CGSize(width: pixelSize, height: pixelSize)
        let key = pixelSize <= CompactThumbnailTable.side ? phoneKey(index) : nil
        let table = sources?.table
        let request = phone.requestImage(localID: localID, pixelSize: size, fill: true, quality: .stored) { [weak self] image, _ in
            guard let self, index < self.items.count, self.items[index].id == id else { return }
            if let key, let table, let source = image.cgImage {
                // Cropped and stored off the main thread; the tile then draws the 40-pixel square.
                let generation = self.generation
                Task.detached(priority: .userInitiated) { [weak self] in
                    guard let square = table.store(source, id: key.id, revision: key.revision) else { return }
                    await MainActor.run {
                        guard let self, self.generation == generation, index < self.items.count, self.items[index].id == id else { return }
                        self.images[index] = UIImage(cgImage: square)
                        self.squares[index] = nil
                        self.imageSizes[index] = CompactThumbnailTable.side
                        self.drawTiles([index])
                        self.scheduleContentsUpdate()
                    }
                }
                return
            }
            self.images[index] = image
            self.squares[index] = nil
            self.imageSizes[index] = self.pixelSize
            guard !self.isConfiguring else { return }
            self.drawTiles([index])
            self.scheduleContentsUpdate()
        }
        if let request { phoneRequests.append(request) }
    }

    /// The table entry for a photo on this iPhone: kept apart from the server's thumbnails, and
    /// renewed when the photo changes (edited, for one).
    private func phoneKey(_ index: Int) -> (id: String, revision: String?)? {
        guard let localID = items[index].localID, let phone = sources?.phone else { return nil }
        guard let modified = phone.asset(localID)?.modificationDate else { return nil }
        return (id: CompactThumbnailTable.phoneEntryID(localID: localID), revision: String(modified.timeIntervalSinceReferenceDate))
    }

    @concurrent
    private nonisolated static func load(
        _ item: TimelineItem, pixelSize: Int, diskOnly: Bool, pipeline: RemoteImagePipeline, table: CompactThumbnailTable?
    ) async -> CGImage? {
        let fillsTable = pixelSize <= CompactThumbnailTable.side
        let decodeSize = fillsTable ? CompactThumbnailTable.sourcePixelSize : pixelSize
        let image: CGImage
        if diskOnly {
            guard let cached = await pipeline.diskCachedImage(assetID: item.id, size: .thumbnail, maxPixelSize: decodeSize) else { return nil }
            image = cached
        } else {
            guard let loaded = try? await pipeline.image(
                assetID: item.id, size: .thumbnail, maxPixelSize: decodeSize, revision: item.thumbhash, cachesDecodedImage: !fillsTable
            ) else { return nil }
            image = loaded
        }
        guard let table, !table.contains(id: item.id, revision: item.thumbhash) else { return image }
        let square = table.store(image, id: item.id, revision: item.thumbhash)
        return fillsTable ? square ?? image : image
    }

    // MARK: Drawing

    private var scale: CGFloat {
        traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
    }

    /// Top-left origin, like UIKit drawing, so photos keep their orientation.
    private func makeBitmap() {
        let width = Int((bounds.width * scale).rounded())
        let height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0 else {
            bitmap = nil
            return
        }
        if let bitmap, bitmap.width == width, bitmap.height == height { return }
        bitmap = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGImageByteOrderInfo.order32Little.rawValue
        )
        bitmap?.translateBy(x: 0, y: CGFloat(height))
        bitmap?.scaleBy(x: 1, y: -1)
        bitmap?.interpolationQuality = .medium
    }

    private func redrawAll() {
        drawTiles(Array(items.indices))
        updateContents()
    }

    /// Each photo cropped to its square, tinted when selected.
    private func drawTiles(_ indices: [Int]) {
        guard let bitmap, let pixels = bitmap.data else { return }
        UIGraphicsPushContext(bitmap)
        defer { UIGraphicsPopContext() }
        let width = CGFloat(bitmap.width)
        let height = CGFloat(bitmap.height)
        let side = CompactThumbnailTable.side
        for index in indices {
            let minX = (CGFloat(index) * width / CGFloat(columns)).rounded()
            let maxX = (CGFloat(index + 1) * width / CGFloat(columns)).rounded()
            let tile = CGRect(x: minX, y: 0, width: maxX - minX, height: height)
            bitmap.saveGState()
            bitmap.clip(to: tile)
            if let square = squares[index], Int(tile.width) == side, Int(tile.height) == side {
                // The table's square at its own size (33 columns): copied in, no drawing.
                CompactThumbnailTable.expand(square, into: pixels + Int(tile.minX) * 4, bytesPerRow: bitmap.bytesPerRow)
            } else if let image = images[index] ?? squares[index].flatMap(CompactThumbnailTable.image(fromSquare:)).map({ UIImage(cgImage: $0) }),
                      image.size.width > 0, image.size.height > 0 {
                let fill = max(tile.width / image.size.width, tile.height / image.size.height)
                let size = CGSize(width: image.size.width * fill, height: image.size.height * fill)
                image.draw(in: CGRect(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2, width: size.width, height: size.height))
            } else {
                bitmap.setFillColor(emptyColor)
                bitmap.fill(tile)
            }
            if tilesSelected[index] {
                bitmap.setFillColor(UIColor.systemBlue.withAlphaComponent(0.45).cgColor)
                bitmap.fill(tile)
            }
            bitmap.restoreGState()
        }
    }

    /// A copy of the pixels, since tiles are written into the bitmap directly.
    private func updateContents() {
        contentsUpdateScheduled = false
        guard let bitmap, let pixels = bitmap.data,
              let provider = CGDataProvider(data: Data(bytes: pixels, count: bitmap.bytesPerRow * bitmap.height) as CFData)
        else { return }
        contentView.layer.contents = CGImage(
            width: bitmap.width, height: bitmap.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bitmap.bytesPerRow, space: bitmap.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: bitmap.bitmapInfo, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// The row's tiles as drawn, cut from what it shows, in row order.
    var shownTiles: [CGImage] {
        guard let contents = contentView.layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return [] }
        let image = contents as! CGImage
        let width = CGFloat(image.width)
        return items.indices.compactMap { index in
            let minX = (CGFloat(index) * width / CGFloat(columns)).rounded()
            let maxX = (CGFloat(index + 1) * width / CGFloat(columns)).rounded()
            return image.cropping(to: CGRect(x: minX, y: 0, width: maxX - minX, height: CGFloat(image.height)))
        }
    }

    /// Photos on this iPhone still showing their stand-in take the image the zoom canvas showed
    /// for them (by photo index; the row starts at `firstIndex`), so the canvas hands over without a flash.
    func adopt(_ shown: [Int: CGImage], firstIndex: Int) {
        let changed = items.indices.filter { isOnPhone(items[$0]) && imageSizes[$0] == 0 && shown[firstIndex + $0] != nil }
        guard !changed.isEmpty else { return }
        for index in changed {
            images[index] = shown[firstIndex + index].map { UIImage(cgImage: $0) }
            squares[index] = nil
        }
        drawTiles(changed)
        updateContents()
    }

    /// Tiles that arrive together go up in one update.
    private func scheduleContentsUpdate() {
        guard !contentsUpdateScheduled else { return }
        contentsUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.contentsUpdateScheduled else { return }
            self.updateContents()
        }
    }
}

extension CompactThumbnailTable {
    /// The table entry of a photo's copy on this iPhone, apart from the server's thumbnail of it.
    static func phoneEntryID(localID: String) -> String {
        "phone:" + localID
    }
}
