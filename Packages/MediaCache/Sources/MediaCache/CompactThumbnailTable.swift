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
        /// Changes with `removeAll`, so a store that took its slot before then doesn't register it after.
        var generation = 0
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

    /// The stored squares' pixels of several photos (nil where a photo has none for its revision).
    /// A grid row's photos were stored close together, so nearby slots are read in one go.
    public func squares(for photos: [(id: String, revision: String?)]) -> [Data?] {
        let keys = photos.map { (id: Self.hash($0.id), revision: Self.hash($0.revision ?? "")) }
        let slots: [Int?] = state.withLock { state in
            keys.map { key in state.slots[key.id].flatMap { $0.revision == key.revision ? $0.index : nil } }
        }
        let order = slots.indices.compactMap { position in slots[position].map { (position: position, slot: $0) } }.sorted { $0.slot < $1.slot }
        var result = [Data?](repeating: nil, count: photos.count)
        var start = 0
        while start < order.count {
            var end = start
            while end + 1 < order.count, order[end + 1].slot - order[end].slot <= Self.largestGapInOneRead { end += 1 }
            let first = order[start].slot
            var run = Data(count: (order[end].slot - first + 1) * Self.slotBytes)
            let read = run.withUnsafeMutableBytes { buffer in
                pread(pixelsFile, buffer.baseAddress, buffer.count, off_t(first * Self.slotBytes))
            }
            if read == run.count {
                for entry in order[start...end] {
                    let offset = (entry.slot - first) * Self.slotBytes
                    result[entry.position] = run.subdata(in: offset..<offset + Self.slotBytes)
                }
            }
            start = end + 1
        }
        return result
    }

    /// Unused slots worth reading through rather than starting another read.
    private static let largestGapInOneRead = 16

    /// A stored square as an image, for drawing it at another size.
    public static func image(fromSquare pixels: Data) -> CGImage? {
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: side, height: side, bitsPerComponent: 5, bitsPerPixel: 16,
            bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    /// Writes a stored square into 32-bit pixels (xRGB in little-endian words, as in a bitmap
    /// context with `noneSkipFirst` and `byteOrder32Little`), unscaled: `destination` is its top-left pixel.
    public static func expand(_ square: Data, into destination: UnsafeMutableRawPointer, bytesPerRow destinationBytesPerRow: Int) {
        square.withUnsafeBytes { source in
            let stored = source.bindMemory(to: UInt16.self)
            for row in 0..<side {
                let output = (destination + row * destinationBytesPerRow).assumingMemoryBound(to: UInt32.self)
                for column in 0..<side {
                    let pixel = UInt32(UInt16(littleEndian: stored[row * side + column]))
                    let red = expand((pixel >> 10) & 0x1f)
                    let green = expand((pixel >> 5) & 0x1f)
                    let blue = expand(pixel & 0x1f)
                    output[column] = (0xff << 24 | red << 16 | green << 8 | blue).littleEndian
                }
            }
        }
    }

    /// 5 bits to 8, so full intensity stays full.
    private static func expand(_ value: UInt32) -> UInt32 {
        value << 3 | value >> 2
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
        let (slot, generation) = state.withLock { state in
            if let existing = state.slots[key] { return (existing.index, state.generation) }
            state.count += 1
            return (state.count - 1, state.generation)
        }
        let record = [key.littleEndian, revisionHash.littleEndian]
        let wrotePixels = pwrite(pixelsFile, bytes, Self.slotBytes, off_t(slot * Self.slotBytes)) == Self.slotBytes
        let wroteRecord = wrotePixels && record.withUnsafeBytes { buffer in
            pwrite(indexFile, buffer.baseAddress, Self.recordBytes, off_t(slot * Self.recordBytes))
        } == Self.recordBytes
        guard wroteRecord else { return nil }
        let registered = state.withLock { state in
            guard state.generation == generation else { return false }
            state.slots[key] = Slot(index: slot, revision: revisionHash)
            return true
        }
        guard registered else { return nil }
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
        state.withLock { state in
            state = State(generation: state.generation + 1)
            _ = ftruncate(pixelsFile, 0)
            _ = ftruncate(indexFile, 0)
        }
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
