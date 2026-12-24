import AppKit
import Foundation
import Testing
@testable import SkiagrafiaMac

/// Previews are decoded once, small, and away from the main thread.
struct LocalImageLoaderTests {
    private func makePNG(width: Int, height: Int) throws -> URL {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("loader-\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }

    /// Catches: a grid of cards each holding a full-size source image.
    @Test func aPreviewIsNoLargerThanItWasAskedToBe() async throws {
        let url = try makePNG(width: 800, height: 400)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(await LocalImageLoader().image(for: .init(url: url, maxPixelSize: 100)))
        #expect(image.width == 100)
        #expect(image.height == 50)
    }

    /// Catches: a mask overlay losing resolution to the preview path.
    @Test func anUnboundedRequestKeepsEveryPixel() async throws {
        let url = try makePNG(width: 800, height: 400)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try #require(await LocalImageLoader().image(for: .init(url: url, maxPixelSize: nil)))
        #expect(image.width == 800)
    }

    /// Catches: decoding again on every redraw, which is what the cards did.
    @Test func aSecondRequestIsServedFromMemory() async throws {
        let url = try makePNG(width: 80, height: 40)
        defer { try? FileManager.default.removeItem(at: url) }
        let loader = LocalImageLoader()
        let first = try #require(await loader.image(for: .init(url: url, maxPixelSize: 40)))
        #expect(loader.cachedImage(for: .init(url: url, maxPixelSize: 40)) === first)
    }

    /// Catches: an image edited on disk keeping its old preview.
    @Test func aFileThatChangedIsReadAgain() async throws {
        let url = try makePNG(width: 80, height: 40)
        defer { try? FileManager.default.removeItem(at: url) }
        let loader = LocalImageLoader()
        _ = await loader.image(for: .init(url: url, maxPixelSize: 40))
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
        #expect(loader.cachedImage(for: .init(url: url, maxPixelSize: 40)) == nil)
    }
}
