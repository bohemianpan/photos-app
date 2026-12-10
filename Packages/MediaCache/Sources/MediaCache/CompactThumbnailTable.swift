import CoreGraphics
import Foundation
import os

/// Thumbnails for the densest grid level: one 40 × 40 square per photo in fixed-size slots
/// of a single file, like the thumbnail tables the Photos app keeps. A tile reads its slot
/// straight from disk while the grid scrolls, so nothing is decoded or downloaded on the way.
///
/// Pixels are 16-bit (5 bits per channel), 3,200 bytes per photo. The index file holds, for
/// each slot, a hash of the asset ID and of the revision (thumbhash) the pixels came from.
public final class CompactThumbnailTable: Sendable {
    public static let side = 40
    /// Decode size used to fill a slot: enough for a square crop of photos up to 3:1.
    public static let sourcePixelSize = 120

    private static let bytesPerRow = side * 2
    private static let slotBytes = side * bytesPerRow
    private static let recordBytes = 16
    private static let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGImageByteOrderInfo.order16Little.rawValue
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private struct Slot: Sendable {
        let index: Int
        let revision: UInt64
    }

    private struct State: Sendable {
        var slots: [UInt64: Slot] = [:]
        var count = 0
    }

    private let pixelsFile: Int32
    private let indexFile: Int32
    private let state: OSAllocatedUnfairLock<State>

    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pixels = open(directory.appending(path: "pixels").path, O_RDWR | O_CREAT, 0o600)
        let index = open(directory.appending(path: "index").path, O_RDWR | O_CREAT, 0o600)
        guard pixels >= 0, index >= 0 else {
            if pixels >= 0 { close(pixels) }
            if index >= 0 { close(index) }
            throw CocoaError(.fileReadUnknown)
        }
        pixelsFile = pixels
        indexFile = index
        state = OSAllocatedUnfairLock(initialState: Self.readIndex(index: index, pixels: pixels))
    }

    deinit {
        close(pixelsFile)
        close(indexFile)
    }

    /// Bytes used on disk.
    public var byteCount: Int {
        Self.fileSize(pixelsFile) + Self.fileSize(indexFile)
    }

    public func contains(id: String, revision: String?) -> Bool {
        slot(id: id, revision: revision) != nil
    }

    /// The stored square, or nil when the photo has none for this revision.
    public func image(id: String, revision: String?) -> CGImage? {
        guard let slot = slot(id: id, revision: revision) else { return nil }
        var bytes = Data(count: Self.slotBytes)
        let read = bytes.withUnsafeMutableBytes { buffer in
            pread(pixelsFile, buffer.baseAddress, Self.slotBytes, off_t(slot * Self.slotBytes))
        }
        guard read == Self.slotBytes, let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(
            width: Self.side, height: Self.side, bitsPerComponent: 5, bitsPerPixel: 16,
            bytesPerRow: Self.bytesPerRow, space: Self.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Crops `source` to a centred square, stores it and returns the stored square.
    /// A photo with a new revision reuses its slot.
    @discardableResult
    public func store(_ source: CGImage, id: String, revision: String?) -> CGImage? {
        guard source.width > 0, source.height > 0,
              let context = CGContext(
                data: nil, width: Self.side, height: Self.side, bitsPerComponent: 5,
                bytesPerRow: Self.bytesPerRow, space: Self.colorSpace, bitmapInfo: Self.bitmapInfo
              ),
              let bytes = context.data
        else { return nil }
        let scale = CGFloat(Self.side) / CGFloat(min(source.width, source.height))
        let width = CGFloat(source.width) * scale
        let height = CGFloat(source.height) * scale
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: (CGFloat(Self.side) - width) / 2, y: (CGFloat(Self.side) - height) / 2, width: width, height: height))

        let key = Self.hash(id)
        let revisionHash = Self.hash(revision ?? "")
        let slot = state.withLock { state in
            if let existing = state.slots[key] { return existing.index }
            state.count += 1
            return state.count - 1
        }
        let record = [key.littleEndian, revisionHash.littleEndian]
        let wrotePixels = pwrite(pixelsFile, bytes, Self.slotBytes, off_t(slot * Self.slotBytes)) == Self.slotBytes
        let wroteRecord = wrotePixels && record.withUnsafeBytes { buffer in
            pwrite(indexFile, buffer.baseAddress, Self.recordBytes, off_t(slot * Self.recordBytes))
        } == Self.recordBytes
        guard wroteRecord else { return nil }
        state.withLock { $0.slots[key] = Slot(index: slot, revision: revisionHash) }
        return context.makeImage()
    }

    /// Blanks these photos' slots (e.g. Hidden items when it locks).
    public func remove(ids: some Sequence<String>) {
        let keys = ids.map(Self.hash)
        let removed = state.withLock { state in keys.compactMap { state.slots.removeValue(forKey: $0)?.index } }
        let blank = [UInt8](repeating: 0, count: Self.slotBytes)
        for slot in removed {
            _ = pwrite(pixelsFile, blank, Self.slotBytes, off_t(slot * Self.slotBytes))
            _ = pwrite(indexFile, blank, Self.recordBytes, off_t(slot * Self.recordBytes))
        }
    }

    public func removeAll() {
        state.withLock { $0 = State() }
        _ = ftruncate(pixelsFile, 0)
        _ = ftruncate(indexFile, 0)
    }

    private func slot(id: String, revision: String?) -> Int? {
        let key = Self.hash(id)
        let revisionHash = Self.hash(revision ?? "")
        return state.withLock { state in
            guard let slot = state.slots[key], slot.revision == revisionHash else { return nil }
            return slot.index
        }
    }

    /// Slots whose pixels and index record were both written.
    private static func readIndex(index: Int32, pixels: Int32) -> State {
        let count = min(fileSize(index) / recordBytes, fileSize(pixels) / slotBytes)
        var records = [UInt64](repeating: 0, count: count * 2)
        let read = records.withUnsafeMutableBytes { buffer in pread(index, buffer.baseAddress, buffer.count, 0) }
        guard read == count * recordBytes else { return State() }
        var state = State()
        state.count = count
        for slot in 0..<count where records[slot * 2] != 0 {
            state.slots[UInt64(littleEndian: records[slot * 2])] = Slot(index: slot, revision: UInt64(littleEndian: records[slot * 2 + 1]))
        }
        return state
    }

    private static func fileSize(_ file: Int32) -> Int {
        var info = stat()
        return fstat(file, &info) == 0 ? Int(info.st_size) : 0
    }

    /// FNV-1a: stable across launches (Swift's `Hasher` is seeded per process). Never 0, which marks a blank slot.
    static func hash(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        return hash == 0 ? 1 : hash
    }
}
