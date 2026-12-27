import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

enum ManualCoverProcessing {
    /// Match `BookCoverCache.maxCoverBytes` so a successful encode is always
    /// storable.
    static let maxOutputBytes = 700 * 1024
    /// Refuse to even decode pathological inputs (e.g. a 200 MB TIFF).
    static let maxInputBytes = 25 * 1024 * 1024
    /// Long-edge pixel limit; covers don't need to be larger than this on
    /// any current device.
    static let thumbnailPixelSize: CGFloat = 800
    /// Largest source image (width × height) that `decodeThumbnail` will decode.
    /// ImageIO builds the full bitmap for interlaced PNGs before downscaling, so
    /// a small file can declare a huge size. 25 MP covers any realistic cover.
    static let maxDecodeSourcePixels = 25_000_000

    /// Decode image data into a bounded thumbnail so remote covers cannot
    /// allocate a full-size bitmap while SwiftUI renders a tile or preview.
    static func decodeThumbnail(_ data: Data, maxPixelSize: CGFloat = 900) -> CGImage? {
        guard !data.isEmpty, maxPixelSize.isFinite, maxPixelSize >= 1,
              let maxPixelCount = Int(exactly: maxPixelSize.rounded(.down)),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              isWithinDecodeLimit(source) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelCount,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Downsample + JPEG-encode the picked image so it fits within
    /// `maxOutputBytes`. Returns nil if the input is too large to decode,
    /// the format is unsupported, or no quality step compresses small enough.
    static func compress(_ data: Data) -> Data? {
        guard data.count > 0, data.count <= maxInputBytes else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixelSize,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return encodeJPEG(thumbnail, targetBytes: maxOutputBytes)
    }

    /// Reads the header-declared size without decoding pixels. Missing or
    /// non-positive dimensions are rejected. The product is checked by division
    /// so it cannot overflow.
    private static func isWithinDecodeLimit(_ source: CGImageSource) -> Bool {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return false }
        return width <= maxDecodeSourcePixels / height
    }

    private static func encodeJPEG(_ image: CGImage, targetBytes: Int) -> Data? {
        var quality = 0.85
        while quality >= 0.25 {
            let mutable = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(mutable as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            let result = mutable as Data
            if result.count <= targetBytes {
                return result
            }
            quality -= 0.1
        }
        return nil
    }
}

/// Serialize cover decoding and discard queued view work after its task is canceled.
actor RemoteCoverImageDecoder {
    private struct Load {
        let manualIdentifier: String?
    }

    private struct CacheState {
        static let countLimit = 200

        let images: NSCache<NSString, CGImage>
        var manualIdentifiers: [NSString: String] = [:]
        var loads: [UUID: Load] = [:]

        init() {
            images = NSCache()
            images.countLimit = Self.countLimit
            images.totalCostLimit = 32 * 1024 * 1024
        }
    }

    // All access to the cache and its invalidation state is covered by this lock.
    private let cache = OSAllocatedUnfairLock(uncheckedState: CacheState())

    nonisolated func beginLoad(for url: URL) -> UUID {
        let token = UUID()
        let load = Load(manualIdentifier: BookCoverCache.manualCoverIdentifier(from: url.absoluteString))
        cache.withLockUnchecked { $0.loads[token] = load }
        return token
    }

    nonisolated func endLoad(_ token: UUID) {
        cache.withLockUnchecked { _ = $0.loads.removeValue(forKey: token) }
    }

    nonisolated func cachedImage(for url: URL, maxPixelSize: CGFloat) -> CGImage? {
        guard let key = Self.cacheKey(url, maxPixelSize: maxPixelSize) else { return nil }
        return cache.withLockUnchecked { $0.images.object(forKey: key) }
    }

    func decode(_ data: Data, for url: URL, maxPixelSize: CGFloat, load token: UUID) -> CGImage? {
        guard !Task.isCancelled, let key = Self.cacheKey(url, maxPixelSize: maxPixelSize) else { return nil }
        // Another caller can have filled this size while this job waited for the actor.
        if let image = cache.withLockUnchecked({ $0.images.object(forKey: key) }) { return image }
        guard cache.withLockUnchecked({ $0.loads[token] != nil }),
              let image = ManualCoverProcessing.decodeThumbnail(data, maxPixelSize: maxPixelSize) else { return nil }

        return cache.withLockUnchecked { state in
            // The source bytes may predate a manual deletion or data reset.
            guard let load = state.loads[token] else { return nil }
            state.images.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
            if let manualIdentifier = load.manualIdentifier {
                state.manualIdentifiers[key] = manualIdentifier
                // NSCache evicts independently. Bound the index without retaining images.
                if state.manualIdentifiers.count >= 2 * CacheState.countLimit {
                    state.manualIdentifiers = state.manualIdentifiers.filter { state.images.object(forKey: $0.key) != nil }
                }
            }
            return image
        }
    }

    nonisolated func removeManual(identifier: String) {
        cache.withLockUnchecked { state in
            state.loads = state.loads.filter { $0.value.manualIdentifier != identifier }
            for (key, owner) in state.manualIdentifiers where owner == identifier {
                state.images.removeObject(forKey: key)
                state.manualIdentifiers.removeValue(forKey: key)
            }
        }
    }

    nonisolated func removeAll() {
        cache.withLockUnchecked { state in
            state.loads.removeAll()
            state.images.removeAllObjects()
            state.manualIdentifiers.removeAll()
        }
    }

    private nonisolated static func cacheKey(_ url: URL, maxPixelSize: CGFloat) -> NSString? {
        guard let pixels = Int(exactly: maxPixelSize.rounded(.down)), pixels > 0 else { return nil }
        return "\(url.absoluteString)#\(pixels)" as NSString
    }
}
