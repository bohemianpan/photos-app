import MediaCache
import Persistence
import SwiftUI
import UIKit

/// Development aid (launch argument `-ZoomBench`): the Library grid with 1,500 numbered photos
/// served from the caches, for comparing pinch zoom with the Photos app's.
@MainActor
public struct ZoomBench: UIViewControllerRepresentable {
    public static var isEnabled: Bool { ProcessInfo.processInfo.arguments.contains("-ZoomBench") }

    public init() {}

    public func makeUIViewController(context: Context) -> UIViewController {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "ZoomBench")
        let thumbnails = folder.appending(path: "Thumbnails")
        let pipeline = RemoteImagePipeline(
            cacheDirectory: thumbnails,
            downloader: URLSessionDownloader(session: .shared),
            source: { nil }
        )
        let table = try? CompactThumbnailTable(directory: folder.appending(path: "Compact"))
        let disk = DiskCache(directory: thumbnails)
        let base = Date(timeIntervalSince1970: 1_798_761_600)
        let items = (1...1500).map { number in
            TimelineItem(id: "bench-\(number)", date: base + Double(number) * 60, isVideo: false, durationMs: nil,
                         isFavorite: false, isLivePhoto: false, thumbhash: nil, aspectRatio: 1)
        }
        for (offset, item) in items.enumerated() where !disk.contains(item.id + ".thumbnail") {
            let image = Self.numbered(offset + 1)
            if let data = image.jpegData(compressionQuality: 0.8) { disk.store(data, for: item.id + ".thumbnail") }
            if let cgImage = image.cgImage { table?.store(cgImage, id: item.id, revision: nil) }
        }
        let columns = UserDefaults.standard.integer(forKey: "library.columns")
        let controller = PhotoGridViewController(pipeline: pipeline, columns: columns)
        controller.compactThumbnails = table
        controller.apply(items: items, version: 1)
        return controller
    }

    public func updateUIViewController(_ controller: UIViewController, context: Context) {}

    private static func numbered(_ number: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let side: CGFloat = 256
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let hue = (Double(number) * 0.618033988749895).truncatingRemainder(dividingBy: 1)
            UIColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let text = "\(number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 96, weight: .heavy), .foregroundColor: UIColor.black]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (side - size.width) / 2, y: (side - size.height) / 2), withAttributes: attributes)
        }
    }
}
