import Core
import CoreImage
import ImageIO
import MediaCache
import Persistence
import Photos
import UIKit

/// What a page needs to load its images.
struct ViewerMedia {
    let pipeline: RemoteImagePipeline
    let originals: OriginalStore
    /// True on the home network: the original (sharper, HDR) is fetched once a
    /// page has settled. Otherwise only when zooming in.
    let loadsOriginalWhenSettled: () -> Bool
    /// Photos on the phone load from PhotoKit instead.
    let phone: PhoneImages?
    /// Where a Cloud video streams from (nil while offline).
    let videoStream: (String) -> (url: URL, headers: [String: String])?
    /// A Cloud Live Photo's motion part (its asset id and file name).
    let motionPart: (String) -> (id: String, fileName: String)?
    /// A URL an AirPlay receiver can open for a Cloud video (it can't send the app's sign-in).
    let airPlayURL: (String) async throws -> URL
    /// Called when a video page goes away (temporary AirPlay links are deleted).
    let releaseAirPlay: () -> Void
}

/// Live Photos the user switched to Off (viewed as stills), kept on this phone.
enum LivePhotoSettings {
    private static let key = "viewer.liveOff"

    static func isOff(_ id: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(id)
    }

    static func setOff(_ off: Bool, id: String) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if off { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(Array(ids), forKey: key)
    }
}

/// `-VideoFetchSelfTest` lines on the console (and `-ForceStreamHold` to try the big-video path).
@MainActor
enum VideoFetchLog {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-VideoFetchSelfTest")
    static let forcesStreamHold = isEnabled && ProcessInfo.processInfo.arguments.contains("-ForceStreamHold")
    static var sawPlaying = false
    private static let start = Date.now

    static func say(_ text: String) {
        guard isEnabled else { return }
        FileHandle.standardError.write(Data(String(format: "VIDEOTEST %6.1f %@\n", Date.now.timeIntervalSince(start), text).utf8))
    }
}

/// One full-screen page: a zoomable photo that loads in stages — the grid's tile
/// image at once, then the server preview, then the original (sharp and HDR).
final class ViewerPageCell: UICollectionViewCell {
    static let reuseIdentifier = "ViewerPageCell"

    let zoomView = ZoomingImageView()
    private let playGlyph = UIImageView(image: UIImage(systemName: "play.circle.fill"))
    private let originalSpinner = UIActivityIndicatorView(style: .medium)
    /// Over a Cloud video while it's fetched (or buffered) before playing, as the system viewer
    /// does for iCloud videos: a slow server then can't make playback stutter.
    private let videoSpinner = UIActivityIndicatorView(style: .large)
    /// Under the spinner while a big video downloads ("42 %").
    private let videoProgressLabel = UILabel()
    private var videoFetch: Task<Void, Never>?
    private var isFetchingVideo = false
    /// The original's size on the server, from the synced metadata.
    private var fileBytes: Int?
    /// Replaces the spinner once a download reports progress.
    private let downloadRing = DownloadProgressRing(frame: CGRect(x: 0, y: 0, width: 22, height: 22))
    /// The download the ring shows: a RAW's full-size server preview, then the original if there's none.
    private var downloadStage: DownloadStage?

    private enum DownloadStage {
        case fullSize, original
    }

    private(set) var item: TimelineItem?
    private var fileName = ""
    private var media: ViewerMedia?
    private var previewTask: Task<Void, Never>?
    private var originalTask: Task<Void, Never>?
    private var settleWork: DispatchWorkItem?
    private var quality = Quality.none
    /// Kept so a page that scrolls away can drop its (large) original and fall back to this.
    private var previewImage: UIImage?
    private var phoneRequest: PHImageRequestID?

    private enum Quality: Int, Comparable {
        case none, placeholder, preview, original
        static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
    }

    var onPlayTapped: (() -> Void)?
    /// The page's video player, while it's the current page of a video.
    private(set) var video: VideoPlayback?
    private var live: LivePhotoPlayback?
    /// Long-press subject lift, Live Text and Look Up (VisionKit).
    private let subjectLift = SubjectLift()
    /// Press and hold plays a Live Photo (only enabled on Live Photos, so stills get subject lift).
    private let livePress = UILongPressGestureRecognizer()
    private var playerView: PlayerView?
    /// Called when the video starts, stops or advances (the viewer updates its controls).
    var onVideoChange: (() -> Void)?
    /// Single tap (after double-tap has had its chance): the viewer toggles its bars.
    var onSingleTap: (() -> Void)?
    /// Half the gap between pages; the photo is inset so neighbouring pages don't touch.
    var horizontalInset: CGFloat = 0 {
        didSet { if horizontalInset != oldValue { setNeedsLayout() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(zoomView)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(singleTapped))
        singleTap.require(toFail: zoomView.doubleTapRecognizer)
        zoomView.addGestureRecognizer(singleTap)
        // Press and hold plays a Live Photo.
        livePress.addTarget(self, action: #selector(pressed(_:)))
        livePress.minimumPressDuration = 0.25
        zoomView.addGestureRecognizer(livePress)

        playGlyph.tintColor = .white
        playGlyph.preferredSymbolConfiguration = .init(pointSize: 64, weight: .regular)
        playGlyph.layer.shadowOpacity = 0.3
        playGlyph.layer.shadowRadius = 6
        playGlyph.isUserInteractionEnabled = true
        playGlyph.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(playTapped)))
        playGlyph.isAccessibilityElement = true
        playGlyph.accessibilityLabel = String(localized: "Play video")
        playGlyph.accessibilityTraits = .button
        contentView.addSubview(playGlyph)

        originalSpinner.color = .white
        originalSpinner.hidesWhenStopped = true
        contentView.addSubview(originalSpinner)
        downloadRing.isHidden = true
        contentView.addSubview(downloadRing)

        videoSpinner.color = .white
        videoSpinner.hidesWhenStopped = true
        videoSpinner.layer.shadowOpacity = 0.35
        videoSpinner.layer.shadowRadius = 6
        videoSpinner.layer.shadowOffset = .zero
        videoSpinner.accessibilityLabel = String(localized: "Loading video")
        contentView.addSubview(videoSpinner)
        videoProgressLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        videoProgressLabel.textColor = .white
        videoProgressLabel.textAlignment = .center
        videoProgressLabel.layer.shadowOpacity = 0.4
        videoProgressLabel.layer.shadowRadius = 4
        videoProgressLabel.layer.shadowOffset = .zero
        videoProgressLabel.isHidden = true
        contentView.addSubview(videoProgressLabel)

        zoomView.onNeedsSharperImage = { [weak self] in self?.loadOriginal() }
        subjectLift.attach(to: zoomView.imageView)
        zoomView.imageView.isAccessibilityElement = true
        zoomView.imageView.accessibilityTraits = .image
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let frame = contentView.bounds.insetBy(dx: horizontalInset, dy: 0)
        if zoomView.frame != frame { zoomView.frame = frame }
        playGlyph.sizeToFit()
        playGlyph.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        videoSpinner.center = playGlyph.center
        videoProgressLabel.frame = CGRect(x: 0, y: videoSpinner.frame.maxY + 8, width: contentView.bounds.width, height: 18)
        let insets = contentView.safeAreaInsets
        originalSpinner.center = CGPoint(x: contentView.bounds.maxX - 28, y: insets.top + 64)
        downloadRing.center = originalSpinner.center
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        stopSpatial(animated: false)
        subjectLift.reset()
        stopVideo()
        stopLive()
        cancelLoads()
        item = nil
        quality = .none
        previewImage = nil
        hideOriginalLoading()
    }

    private func cancelLoads() {
        media?.phone?.cancel(phoneRequest)
        phoneRequest = nil
        previewTask?.cancel()
        previewTask = nil
        originalTask?.cancel()
        originalTask = nil
        settleWork?.cancel()
        settleWork = nil
    }

    func configure(item: TimelineItem, details: AssetDetails?, placeholder: UIImage?, media: ViewerMedia) {
        self.item = item
        self.media = media
        fileName = details?.asset.originalFileName ?? "\(item.id).jpg"
        fileBytes = details?.exif?.fileSizeInByte
        let pixelWidth = CGFloat(details?.exif?.exifImageWidth ?? details?.asset.width ?? 0)
        zoomView.prepare(aspectRatio: item.aspectRatio, fullPixelWidth: pixelWidth)
        zoomView.imageView.preferredImageDynamicRange = .standard
        zoomView.imageView.accessibilityLabel = Formatting.accessibilityLabel(for: item)
        // No play button over a video; play/pause is in the controls capsule.
        playGlyph.isHidden = true
        livePress.isEnabled = item.isLivePhoto && !LivePhotoSettings.isOff(item.id)
        quality = .none

        if let placeholder {
            zoomView.setImage(placeholder)
            quality = .placeholder
        }
        loadPreview()
    }

    private var screenPixels: Int {
        // Before the cell is in a window, assume a large phone (the preview is ~1440 px anyway).
        guard let screen = window?.windowScene?.screen else { return 2800 }
        return Int(max(screen.bounds.width, screen.bounds.height) * screen.scale)
    }

    private func loadPreview() {
        guard let item, let media else { return }
        if let localID = item.localID, let phone = media.phone {
            let id = item.id
            let side = CGFloat(screenPixels)
            phoneRequest = phone.requestImage(localID: localID, pixelSize: CGSize(width: side, height: side), fill: false, quality: .high, version: phoneVersion) { [weak self] image, degraded in
                guard let self, self.item?.id == id else { return }
                if degraded {
                    if self.quality < .placeholder { self.zoomView.setImage(image); self.quality = .placeholder }
                } else {
                    self.phoneRequest = nil
                    self.show(image, quality: .preview)
                }
            }
            return
        }
        let id = item.id
        let revision = item.thumbhash
        let size = screenPixels
        if let cached = media.pipeline.cachedImage(assetID: id, size: .preview, maxPixelSize: size) {
            show(UIImage(cgImage: cached), quality: .preview)
            return
        }
        // Kept offline (or downloaded before) and no preview on the phone: the original, at screen size.
        if !media.pipeline.isOnDisk(assetID: id, size: .preview), let file = media.originals.cachedFile(assetID: id) {
            previewTask = Task { [weak self] in
                guard let image = await Self.downsample(file, maxPixelSize: size) else { return }
                guard let self, self.item?.id == id else { return }
                self.show(image, quality: .preview)
            }
            return
        }
        previewTask = Task { [weak self] in
            do {
                let image = try await media.pipeline.image(assetID: id, size: .preview, maxPixelSize: size, revision: revision)
                guard let self, self.item?.id == id else { return }
                self.show(UIImage(cgImage: image), quality: .preview)
            } catch is CancellationError {
            } catch {
                Log.media.info("Viewer preview \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The viewer calls this when the page has stopped on screen.
    func didBecomeCurrent() {
        settleWork?.cancel()
        if item?.isVideo == true {
            startVideo(autoPlay: UserDefaults.standard.bool(forKey: PhotosSettings.autoPlayMotion))
            return
        }
        // Subject lift etc. on stills (a Live Photo's long press plays it, unless it's set to Off).
        let liveOn = item?.isLivePhoto == true && !LivePhotoSettings.isOff(item?.id ?? "")
        subjectLift.setEnabled(!liveOn)
        if !liveOn { subjectLift.analyse(zoomView.imageView.image) }
        // Prepare the Live Photo; with Auto-Play Motion, give the short preview Photos shows.
        prepareLive(preload: true, hint: UserDefaults.standard.bool(forKey: PhotosSettings.autoPlayMotion))
        // The phone's own full-resolution photo (with HDR) costs nothing from the server.
        let isPhonePhoto = item?.localID != nil && media?.phone != nil
        guard let media, isPhonePhoto || media.loadsOriginalWhenSettled() else { return }
        let work = DispatchWorkItem { [weak self] in self?.loadOriginal() }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// The viewer calls this when the page scrolls away. A decoded original is ~48 MB
    /// for 12 MP, so the page falls back to the preview until it's zoomed again.
    func didResignCurrent() {
        stopSpatial(animated: false)
        stopVideo()
        stopLive()
        settleWork?.cancel()
        originalTask?.cancel()
        originalTask = nil
        hideOriginalLoading()
        zoomView.resetZoom(animated: false)
        if quality == .original, let previewImage {
            zoomView.imageView.preferredImageDynamicRange = .standard
            zoomView.setImage(previewImage)
            quality = .preview
            zoomView.allowSharperImageRequest()
        }
    }

    private func loadOriginal() {
        guard let item, let media, !item.isVideo, quality < .original, originalTask == nil else { return }
        let id = item.id
        if let localID = item.localID, let phone = media.phone {
            originalTask = Task { [weak self] in
                defer { if self?.item?.id == id { self?.originalTask = nil } }
                do {
                    let image = try await phone.fullImage(localID: localID, version: self?.phoneVersion ?? .current)
                    guard let self, self.item?.id == id else { return }
                    self.zoomView.imageView.preferredImageDynamicRange = UserDefaults.standard.bool(forKey: PhotosSettings.fullHDR) ? .high : .standard
                    self.show(image, quality: .original)
                } catch {
                    Log.media.info("Viewer phone original \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            return
        }
        let name = fileName
        let alreadyOnDisk = media.originals.cachedFile(assetID: id) != nil
        let isRaw = Self.isRaw(fileName: name)
        let revision = item.thumbhash
        let previewSide = previewImage?.cgImage.map { max($0.width, $0.height) } ?? 0
        let triesFullSize = isRaw && !alreadyOnDisk
        if !alreadyOnDisk { originalSpinner.startAnimating() }
        downloadStage = triesFullSize ? .fullSize : .original
        let fullSizeProgress = progressReporter(assetID: id, stage: .fullSize)
        let originalProgress = progressReporter(assetID: id, stage: .original)
        originalTask = Task { [weak self] in
            defer {
                if self?.item?.id == id {
                    self?.originalTask = nil
                    self?.hideOriginalLoading()
                }
            }
            do {
                // A RAW original is large, so the server's full-size rendition comes first when it has one.
                if triesFullSize {
                    let fullSize = try await Self.serverFullSize(
                        assetID: id, pipeline: media.pipeline, revision: revision, largerThan: previewSide, progress: fullSizeProgress
                    )
                    guard let self, self.item?.id == id else { return }
                    if let fullSize {
                        self.show(fullSize, quality: .original)
                        return
                    }
                    self.downloadStage = .original
                    self.downloadRing.progress = 0
                }
                let url = try await media.originals.file(assetID: id, fileName: name, progress: originalProgress)
                let image = isRaw ? try await Self.decodeRaw(at: url) : try await Self.decodeOriginal(at: url)
                guard let self, self.item?.id == id else { return }
                self.zoomView.imageView.preferredImageDynamicRange = UserDefaults.standard.bool(forKey: PhotosSettings.fullHDR) ? .high : .standard
                self.show(image, quality: .original)
            } catch is CancellationError {
            } catch {
                Log.media.info("Viewer original \(id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static let rawExtensions: Set<String> = [
        "3fr", "arw", "cr2", "cr3", "crw", "dcr", "dng", "erf", "iiq", "k25", "kdc", "mef", "mos", "mrw",
        "nef", "nrw", "orf", "ori", "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw", "x3f",
    ]

    private static func isRaw(fileName: String) -> Bool {
        rawExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    /// Download progress arrives on a background thread, so it hops to the main actor.
    private func progressReporter(assetID: String, stage: DownloadStage) -> @Sendable (Double) -> Void {
        let page = self
        return { value in
            Task { @MainActor in page.showDownloadProgress(value, assetID: assetID, stage: stage) }
        }
    }

    /// Reports can arrive out of order, or after their download has ended or been replaced.
    private func showDownloadProgress(_ value: Double, assetID: String, stage: DownloadStage) {
        guard item?.id == assetID, originalTask != nil, downloadStage == stage else { return }
        originalSpinner.stopAnimating()
        downloadRing.isHidden = false
        downloadRing.progress = max(downloadRing.progress, value)
    }

    private func hideOriginalLoading() {
        originalSpinner.stopAnimating()
        downloadRing.isHidden = true
        downloadRing.progress = 0
        downloadStage = nil
    }

    /// A screen-sized image from a file, decoded off the main thread.
    @concurrent
    private static func downsample(_ url: URL, maxPixelSize: Int) async -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    /// The server's full-size JPEG of a RAW, or nil when it has none: Immich then sends the
    /// ordinary preview, which is no larger than the one already shown.
    @concurrent
    private static func serverFullSize(
        assetID: String, pipeline: RemoteImagePipeline, revision: String?, largerThan previewSide: Int,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> UIImage? {
        do {
            // Up to ~100 MB decoded: kept out of the memory cache, which would drop the grid's thumbnails for it.
            let image = try await pipeline.image(
                assetID: assetID, size: .fullsize, maxPixelSize: 6048, revision: revision, cachesDecodedImage: false, progress: progress
            )
            guard max(image.width, image.height) > previewSide else { return nil }
            return UIImage(cgImage: image)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Log.media.info("Viewer full-size preview \(assetID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Develops a RAW original's sensor data, capped at 6048 px. Image I/O would only give the
    /// small JPEG embedded in the file. Falls back to that when Core Image can't read the camera.
    @concurrent
    private static func decodeRaw(at url: URL) async throws -> UIImage {
        guard let filter = CIRAWFilter(imageURL: url) else { return try await decodeOriginal(at: url) }
        let longestSide = max(filter.nativeSize.width, filter.nativeSize.height)
        if longestSide > 6048 { filter.scaleFactor = Float(6048 / longestSide) }
        guard let output = filter.outputImage,
              let colorSpace = CGColorSpace(name: CGColorSpace.displayP3),
              let image = CIContext(options: [.cacheIntermediates: false])
                .createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: colorSpace)
        else { return try await decodeOriginal(at: url) }
        return UIImage(cgImage: image)
    }

    /// Reads the original with HDR (gain maps) when the file has it, prepared for
    /// display off the main thread. Very large photos are capped at 6048 px.
    @concurrent
    private static func decodeOriginal(at url: URL) async throws -> UIImage {
        var configuration = UIImageReader.Configuration()
        configuration.prefersHighDynamicRange = true
        configuration.preparesImagesForDisplay = true
        configuration.preferredThumbnailSize = CGSize(width: 6048, height: 6048)
        let reader = UIImageReader(configuration: configuration)
        guard let image = await reader.image(contentsOf: url) else {
            throw MediaError(kind: .undecodable, message: "The original couldn't be decoded.")
        }
        return image
    }

    private func show(_ image: UIImage, quality newQuality: Quality) {
        guard newQuality > quality else { return }
        quality = newQuality
        if newQuality == .preview { previewImage = image }
        UIView.transition(with: zoomView.imageView, duration: 0.18, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.zoomView.setImage(image)
        }
    }

    @objc private func singleTapped() {
        onSingleTap?()
    }

    // MARK: Portrait

    /// Portrait Off shows the photo as taken, without the depth effect's blur.
    private var phoneVersion: PHImageRequestOptionsVersion {
        item.map { PortraitSettings.isOff($0.id) } == true ? .unadjusted : .current
    }

    /// Switches a Portrait photo between its blurred and as-taken versions.
    func setPortraitOff(_ off: Bool) {
        guard let item, !item.isVideo, item.localID != nil else { return }
        PortraitSettings.setOff(off, id: item.id)
        stopSpatial(animated: true)
        cancelLoads()
        originalTask?.cancel()
        originalTask = nil
        settleWork?.cancel()
        // Keep what's on screen until the other version arrives, then cross-fade to it.
        quality = .placeholder
        previewImage = nil
        loadPreview()
        let work = DispatchWorkItem { [weak self] in self?.loadOriginal() }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    // MARK: Spatial scene

    private var spatialView: SpatialSceneView?
    private var shimmer: SpatialShimmerView?

    /// The scene on screen, if the spatial view is showing.
    var spatialSceneView: SpatialSceneView? { spatialView }

    /// Works out the photo's depth (a shimmer plays meanwhile) and shows it as a scene that
    /// shifts as the iPhone tilts. Throws if the photo can't be used; cancelling leaves it as it was.
    func startSpatial() async throws {
        guard let item, !item.isVideo else { throw SpatialError.noImage }
        guard spatialView == nil else { return }
        zoomView.resetZoom(animated: true)
        setSpatialInteraction(true)
        let shimmer = SpatialShimmerView(frame: zoomView.imageView.bounds)
        shimmer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shimmer.alpha = 0
        zoomView.imageView.addSubview(shimmer)
        self.shimmer?.removeFromSuperview()
        self.shimmer = shimmer
        UIView.animate(withDuration: 0.2) { shimmer.alpha = 1 }
        do {
            // The photo may still be loading: wait for the full preview (not the small placeholder).
            var waited = 0
            while quality < .preview, waited < 80 {
                try await Task.sleep(for: .milliseconds(100))
                waited += 1
            }
            guard let image = zoomView.imageView.image else { throw SpatialError.noImage }
            let key = "\(item.id)|\(Int(image.size.width * image.scale))"
            let scene: SpatialScene
            if let cached = SpatialSceneCache.scene(for: key) {
                scene = cached
            } else {
                scene = try await SpatialSceneFactory.scene(for: image)
                SpatialSceneCache.store(scene, for: key)
            }
            try Task.checkCancellation()
            guard self.item?.id == item.id, self.shimmer === shimmer else { throw CancellationError() }
            guard let view = SpatialSceneView(scene: scene) else { throw SpatialError.renderFailed }
            view.frame = zoomView.imageView.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.alpha = 0
            zoomView.imageView.insertSubview(view, belowSubview: shimmer)
            spatialView = view
            view.whenFirstFrameShown { [weak self, weak view, weak shimmer] in
                UIView.animate(withDuration: 0.3) {
                    view?.alpha = 1
                    shimmer?.alpha = 0
                } completion: { _ in
                    shimmer?.removeFromSuperview()
                    if self?.shimmer === shimmer { self?.shimmer = nil }
                }
            }
        } catch {
            if self.shimmer === shimmer {
                self.shimmer = nil
                if spatialView == nil { setSpatialInteraction(false) }
            }
            UIView.animate(withDuration: 0.2) { shimmer.alpha = 0 } completion: { _ in shimmer.removeFromSuperview() }
            throw error
        }
    }

    /// Back to the flat photo.
    func stopSpatial(animated: Bool) {
        shimmer?.removeFromSuperview()
        shimmer = nil
        guard let view = spatialView else { return }
        spatialView = nil
        view.shutDown()
        setSpatialInteraction(false)
        guard animated else { return view.removeFromSuperview() }
        UIView.animate(withDuration: 0.22) { view.alpha = 0 } completion: { _ in view.removeFromSuperview() }
    }

    /// While the scene shows, zooming, subject lift and Live Photo playback step aside.
    private func setSpatialInteraction(_ active: Bool) {
        zoomView.pinchGestureRecognizer?.isEnabled = !active
        zoomView.doubleTapRecognizer.isEnabled = !active
        livePress.isEnabled = !active
        if active {
            subjectLift.setEnabled(false)
        } else if let item, !item.isVideo {
            subjectLift.setEnabled(!(item.isLivePhoto && !LivePhotoSettings.isOff(item.id)))
        }
    }

    @objc private func playTapped() {
        if let video {
            video.togglePlay()
        } else {
            startVideo(autoPlay: true, byUser: true)
        }
        onPlayTapped?()
    }

    // MARK: Live Photos

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard let item, item.isLivePhoto else { return }
        switch gesture.state {
        case .began:
            prepareLive(preload: true, hint: false)
            live?.play(.full)
        case .ended, .cancelled, .failed:
            live?.stop()
        default:
            break
        }
    }

    /// Attaches the live view and loads the motion (phone: always; Cloud: on the home network or when pressed).
    private func prepareLive(preload: Bool, hint: Bool) {
        guard let item, item.isLivePhoto, !LivePhotoSettings.isOff(item.id), let media else { return }
        if live == nil {
            let playback = LivePhotoPlayback()
            playback.attach(to: zoomView.imageView)
            live = playback
        }
        guard let live, !live.isLoaded else {
            if hint { live?.play(.hint) }
            return
        }
        if let localID = item.localID, media.phone != nil {
            let side = CGFloat(screenPixels)
            live.loadPhone(localID: localID, targetSize: CGSize(width: side, height: side))
        } else if preload, let motion = media.motionPart(item.id) {
            guard media.loadsOriginalWhenSettled() || !hint else { return }
            live.loadCloud(stillID: item.id, stillName: fileName, motionID: motion.id, motionName: motion.fileName, originals: media.originals)
        }
        if hint { live.play(.hint) }
    }

    private func stopLive() {
        live?.tearDown()
        live = nil
    }

    /// The LIVE badge's Off option: back to a still.
    func setLiveOff(_ off: Bool) {
        guard let item else { return }
        LivePhotoSettings.setOff(off, id: item.id)
        livePress.isEnabled = item.isLivePhoto && !off
        subjectLift.setEnabled(off)
        if off { subjectLift.analyse(zoomView.imageView.image) }
        if off { stopLive() } else { prepareLive(preload: true, hint: true) }
    }

    // MARK: Video

    /// Creates the player inside the zoom container (so it zooms like a photo) and loads
    /// the phone's copy, or streams the Cloud original.
    /// `byUser`: started with the play button (with sound); otherwise it started by itself
    /// and stays muted until the user turns the sound on.
    func startVideo(autoPlay: Bool, byUser: Bool = false) {
        guard let item, item.isVideo, let media else { return }
        if video == nil {
            let playback = VideoPlayback()
            playback.isMuted = !(byUser || VideoPlayback.soundOn)
            let view = PlayerView(player: playback.player)
            view.frame = zoomView.imageView.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            zoomView.imageView.addSubview(view)
            playerView = view
            video = playback
            playback.onChange = { [weak self] in self?.videoChanged() }
            if let localID = item.localID, media.phone != nil {
                playback.loadPhoneVideo(localID: localID)
            } else if let file = media.originals.cachedFile(assetID: item.id) {
                // Kept offline or downloaded before: no streaming needed.
                playback.loadFile(file)
            } else if media.videoStream(item.id) != nil {
                loadCloudVideo(playback, item: item, media: media)
            }
        }
        if autoPlay { video?.play() }
        videoChanged()
    }

    /// Videos up to this size are fetched whole before they play; bigger ones play while they
    /// download, starting once the rest should arrive in time.
    static let wholeVideoLimit = 50_000_000

    /// A video that's only in Cloud. Streaming straight into playback stutters whenever the
    /// server can't keep up (a Raspberry Pi with a high-bitrate original), so the spinner shows
    /// and the original is fetched first. It then plays from the phone, seeks instantly, and
    /// opens at once next time (the originals cache keeps it).
    private func loadCloudVideo(_ playback: VideoPlayback, item: TimelineItem, media: ViewerMedia) {
        // First make room on the phone (older cached originals go). Without room, stream and
        // keep no copy, so a nearly full phone is never filled up.
        isFetchingVideo = true
        let bytes = fileBytes ?? 0
        videoFetch = Task { [weak self, weak playback] in
            let room = await media.originals.makeRoom(for: bytes)
            guard !Task.isCancelled, let self, let playback, self.video === playback else { return }
            self.isFetchingVideo = false
            if room {
                self.beginCloudVideo(playback, item: item, media: media)
            } else {
                VideoFetchLog.say("not enough free space: streaming without keeping a copy")
                self.streamCloudVideo(playback, id: item.id, media: media, holdUntil: 0.5)
            }
            self.videoChanged()
        }
    }

    private func beginCloudVideo(_ playback: VideoPlayback, item: TimelineItem, media: ViewerMedia) {
        let id = item.id
        if VideoFetchLog.forcesStreamHold {
            streamCloudVideo(playback, id: id, media: media, holdUntil: 0.5)
            return
        }
        if fileBytes.map({ $0 > Self.wholeVideoLimit }) ?? true {
            VideoFetchLog.say("downloading \((fileBytes ?? 0) / 1_000_000) MB while it plays")
            loadProgressively(playback, item: item, media: media)
            return
        }
        isFetchingVideo = true
        let name = fileName
        let started = Date.now
        VideoFetchLog.say("fetching \((fileBytes ?? 0) / 1_000_000) MB before playing")
        videoFetch = Task { [weak self, weak playback] in
            do {
                let url = try await media.originals.file(assetID: id, fileName: name)
                guard !Task.isCancelled, let self, let playback, self.video === playback else { return }
                VideoFetchLog.say(String(format: "fetched in %.1f s", Date.now.timeIntervalSince(started)))
                self.isFetchingVideo = false
                playback.loadFile(url)
                self.videoChanged()
            } catch is CancellationError {
                return
            } catch {
                // The original couldn't be fetched (e.g. a timeout): stream as before.
                guard !Task.isCancelled, let self, let playback, self.video === playback else { return }
                Log.media.error("Video fetch failed, streaming instead: \(error.localizedDescription, privacy: .public)")
                self.isFetchingVideo = false
                self.streamCloudVideo(playback, id: id, media: media, holdUntil: 0.5)
                self.videoChanged()
            }
        }
    }

    private func loadProgressively(_ playback: VideoPlayback, item: TimelineItem, media: ViewerMedia) {
        guard let stream = media.videoStream(item.id) else { return }
        let id = item.id
        let name = fileName
        let loader = ProgressiveVideoLoader(source: stream.url, headers: stream.headers)
        playback.loadProgressive(loader, expectedDuration: Double(item.durationMs ?? 0) / 1000) { [weak self, weak playback] event in
            switch event {
            case .finished(let file):
                // Complete: keep it with the other originals, so the next viewing is instant.
                Task { [weak playback] in
                    if let kept = try? await media.originals.adopt(assetID: id, fileName: name, file: file) {
                        playback?.adoptLocalCopy(kept)
                    }
                }
                VideoFetchLog.say("download complete, kept for next time")
            case .failed:
                guard let self, let playback, self.video === playback else { return }
                Log.media.error("Video download failed, streaming instead")
                self.streamCloudVideo(playback, id: id, media: media, holdUntil: 0.5)
                self.videoChanged()
            }
        }
        // On AirPlay the TV fetches the video itself, without the app's sign-in.
        playback.onExternalPlaybackChange = { [weak playback] active in
            guard active, let playback else { return }
            Task { @MainActor in
                if let url = try? await media.airPlayURL(id) { playback.switchSource(to: url) }
            }
        }
    }

    private func streamCloudVideo(_ playback: VideoPlayback, id: String, media: ViewerMedia, holdUntil fraction: Double) {
        guard let stream = media.videoStream(id) else { return }
        playback.loadStream(url: stream.url, headers: stream.headers, holdUntilBuffered: fraction)
        // On AirPlay the TV fetches the video itself, without the app's sign-in.
        playback.onExternalPlaybackChange = { [weak playback] active in
            guard active, let playback else { return }
            Task { @MainActor in
                do {
                    let url = try await media.airPlayURL(id)
                    playback.switchSource(to: url)
                    Log.media.info("AirPlay: switched \(id, privacy: .public) to a URL the receiver can open")
                } catch {
                    Log.media.error("AirPlay source failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    func stopVideo() {
        videoFetch?.cancel()
        videoFetch = nil
        isFetchingVideo = false
        videoSpinner.stopAnimating()
        videoProgressLabel.isHidden = true
        if video?.isExternal == true { media?.releaseAirPlay() }
        video?.tearDown()
        video = nil
        playerView?.removeFromSuperview()
        playerView = nil
        playGlyph.alpha = 1
        onVideoChange?()
    }

    private func videoChanged() {
        let loading = video != nil && (isFetchingVideo || video?.isHolding == true || video?.isWaitingForData == true)
        let fraction = loading ? video?.downloadFraction : nil
        videoProgressLabel.isHidden = fraction == nil || (fraction ?? 0) >= 1
        if let fraction { videoProgressLabel.text = "\(Int((fraction * 100).rounded(.down))) %" }
        if loading != videoSpinner.isAnimating {
            if loading { videoSpinner.startAnimating() } else { videoSpinner.stopAnimating() }
            VideoFetchLog.say(loading ? "spinner on" : "spinner off")
        }
        if VideoFetchLog.isEnabled, video?.isPlaying == true, !VideoFetchLog.sawPlaying {
            VideoFetchLog.sawPlaying = true
            VideoFetchLog.say("playing")
        }
        let playing = video?.isPlaying ?? false
        // The play button only shows while stopped (hidden during playback).
        if playGlyph.alpha != (playing ? 0 : 1) {
            UIView.animate(withDuration: 0.2) { self.playGlyph.alpha = playing ? 0 : 1 }
        }
        onVideoChange?()
    }
}
