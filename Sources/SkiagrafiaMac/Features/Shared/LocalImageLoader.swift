import CoreGraphics
import Foundation
import ImageIO

/// One decode of one version of a local file. The modification date is part of
/// the identity, so an image edited on disk is read again.
struct LocalImageRequest: Equatable, Sendable {
    let url: URL
    /// Longest edge in pixels, or nil for every pixel the file has.
    let maxPixelSize: Int?
    private let modified: Date?

    init(url: URL, maxPixelSize: Int?) {
        self.url = url
        self.maxPixelSize = maxPixelSize
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        modified = attributes?[.modificationDate] as? Date
    }

    fileprivate var cacheKey: NSString {
        "\(maxPixelSize ?? 0)|\(modified?.timeIntervalSinceReferenceDate ?? 0)|\(url.path)" as NSString
    }
}

/// Decodes local images away from the main thread and remembers the result.
///
/// Views used to build an `NSImage` from the file inside `body`, which read
/// and decoded the whole image on the main thread at every redraw. A running
/// batch redraws at every progress event.
final class LocalImageLoader: @unchecked Sendable {
    static let shared = LocalImageLoader()

    private static let cacheByteLimit = 512 * 1_024 * 1_024
    /// A folder of large images must not claim every core from the engine.
    private static let concurrentDecodes = 4

    /// NSCache is documented as safe to use from several threads.
    private nonisolated(unsafe) let cache = NSCache<NSString, CGImage>()
    private let queue = OperationQueue()

    init() {
        cache.totalCostLimit = Self.cacheByteLimit
        queue.maxConcurrentOperationCount = Self.concurrentDecodes
        queue.qualityOfService = .userInitiated
    }

    func cachedImage(for request: LocalImageRequest) -> CGImage? {
        cache.object(forKey: request.cacheKey)
    }

    /// Nil when the file is not a readable image, or when the calling task was
    /// cancelled before its turn came.
    func image(for request: LocalImageRequest) async -> CGImage? {
        if let cached = cachedImage(for: request) { return cached }
        // Carried in a box rather than read back from the cache, which may
        // evict a large image as soon as it is stored.
        let decoded = DecodedImage()
        let operation = BlockOperation { [self] in
            guard let image = Self.decode(request) else { return }
            cache.setObject(image, forKey: request.cacheKey, cost: image.bytesPerRow * image.height)
            decoded.value = image
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                operation.completionBlock = { continuation.resume(returning: decoded.value) }
                queue.addOperation(operation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    private static func decode(_ request: LocalImageRequest) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(request.url as CFURL, nil) else { return nil }
        guard let maxPixelSize = request.maxPixelSize else {
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            return CGImageSourceCreateImageAtIndex(source, 0, options)
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as [CFString: Any]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Written by the operation and read only by its completion block, which the
/// queue runs afterwards.
private final class DecodedImage: @unchecked Sendable {
    var value: CGImage?
}
