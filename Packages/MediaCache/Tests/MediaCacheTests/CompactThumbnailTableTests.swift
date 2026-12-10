import CoreGraphics
import Foundation
import Testing
@testable import MediaCache

@Suite struct CompactThumbnailTableTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "compact-tests-\(UUID().uuidString)")
    }

    /// Left half red, right half blue, 3:2.
    private func photo() -> CGImage {
        let context = CGContext(
            data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 60, y: 0, width: 60, height: 80))
        return context.makeImage()!
    }

    /// RGBA of the pixel at (x, y), top-left origin.
    private func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (y * image.width + x) * 4
        return Array(bytes[offset..<offset + 4])
    }

    @Test func storesACentredSquareThatSurvivesReopening() throws {
        let folder = directory()
        let table = try CompactThumbnailTable(directory: folder)
        #expect(table.squares(for: [(id: "a", revision: "r1")]) == [nil])
        #expect(table.store(photo(), id: "a", revision: "r1") != nil)

        let reopened = try CompactThumbnailTable(directory: folder)
        let square = try #require(reopened.squares(for: [(id: "a", revision: "r1")]).first ?? nil)
        let image = try #require(CompactThumbnailTable.image(fromSquare: square))
        #expect(image.width == CompactThumbnailTable.side && image.height == CompactThumbnailTable.side)
        let left = pixel(image, x: 2, y: 20)
        let right = pixel(image, x: 37, y: 20)
        #expect(left[0] > 200 && left[2] < 40)
        #expect(right[2] > 200 && right[0] < 40)
    }

    @Test func expandsASquareIntoAWiderBitmap() throws {
        let table = try CompactThumbnailTable(directory: directory())
        table.store(photo(), id: "a", revision: nil)
        let square = try #require(table.squares(for: [(id: "a", revision: nil)]).first ?? nil)
        let side = CompactThumbnailTable.side
        let bytesPerRow = side * 3 * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * side)
        pixels.withUnsafeMutableBytes { CompactThumbnailTable.expand(square, into: $0.baseAddress! + side * 4, bytesPerRow: bytesPerRow) }
        // Little-endian xRGB: bytes are blue, green, red, then the unused one. Left of the square stays empty.
        let left = (20 * bytesPerRow) + (side + 2) * 4
        let right = (20 * bytesPerRow) + (2 * side - 3) * 4
        #expect(pixels[left + 2] > 200 && pixels[left] < 40)
        #expect(pixels[right] > 200 && pixels[right + 2] < 40)
        #expect(pixels[20 * bytesPerRow + 4 * 4] == 0)
    }

    @Test func aNewRevisionReplacesTheSlot() throws {
        let table = try CompactThumbnailTable(directory: directory())
        table.store(photo(), id: "a", revision: "r1")
        table.store(photo(), id: "b", revision: nil)
        let bytes = table.byteCount
        #expect(!table.contains(id: "a", revision: "r2"))
        table.store(photo(), id: "a", revision: "r2")
        #expect(table.contains(id: "a", revision: "r2"))
        #expect(!table.contains(id: "a", revision: "r1"))
        #expect(table.byteCount == bytes)
        #expect(table.contains(id: "b", revision: nil))
    }

    @Test func readsSeveralSquaresInTheirOrder() throws {
        let table = try CompactThumbnailTable(directory: directory())
        for id in ["a", "b", "c", "d"] { table.store(photo(), id: id, revision: nil) }
        let squares = table.squares(for: [(id: "d", revision: nil), (id: "x", revision: nil), (id: "a", revision: "old"), (id: "b", revision: nil)])
        #expect(squares.map { $0 != nil } == [true, false, false, true])
    }

    @Test func removedPhotosAreGoneAfterReopening() throws {
        let folder = directory()
        let table = try CompactThumbnailTable(directory: folder)
        table.store(photo(), id: "a", revision: nil)
        table.store(photo(), id: "b", revision: nil)
        table.remove(ids: ["a"])
        #expect(!table.contains(id: "a", revision: nil))
        let reopened = try CompactThumbnailTable(directory: folder)
        #expect(!reopened.contains(id: "a", revision: nil))
        #expect(reopened.contains(id: "b", revision: nil))
        reopened.removeAll()
        #expect(reopened.byteCount == 0)
        #expect(!reopened.contains(id: "b", revision: nil))
    }
}
