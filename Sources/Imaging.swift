import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers
#if PHOTOMATCH_FAST
import Vision
#endif

struct Raster {
    let width: Int
    let height: Int
    let pixels: [UInt8]

    init?(image: CGImage, maxSide: Int, upscaleTo: Int = 0) {
        let long = max(image.width, image.height)
        guard long > 0 else { return nil }
        let target = max(min(long, maxSide), min(upscaleTo, maxSide))
        let factor = Double(target) / Double(long)
        width = max(1, Int((Double(image.width) * factor).rounded()))
        height = max(1, Int((Double(image.height) * factor).rounded()))
        let w = width, h = height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let success = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let context = CGContext(data: ptr.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard success else { return nil }
        pixels = buffer
    }

    func image() -> CGImage? {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

enum ImageFiles {
    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "heic", "heif", "tif", "tiff", "bmp", "gif", "webp",
        "avif", "dng", "arw", "cr2", "cr3", "nef", "nrw", "raf", "orf", "rw2", "pef", "srw", "psd", "jxl"
    ]

    static func source(_ source: CGImageSource, maxSide: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
    static func load(_ url: URL, maxSide: Int) -> ImagePayload? {
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = source(imageSource, maxSide: maxSide) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
        var w = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? image.width
        var h = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? image.height
        if let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(orientation) { swap(&w, &h) }
        return ImagePayload(image: image, pixelWidth: w, pixelHeight: h)
    }
    static func load(data: Data, maxSide: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return source(src, maxSide: maxSide)
    }
    static func crop(_ image: CGImage, normalized r: CGRect) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = CGRect(x: r.minX * bounds.width, y: r.minY * bounds.height,
                          width: r.width * bounds.width, height: r.height * bounds.height).integral.intersection(bounds)
        guard rect.width >= 8, rect.height >= 8, !rect.isNull else { return nil }
        return image.cropping(to: rect)
    }
}

struct ImagePayload {
    let image: CGImage
    let pixelWidth: Int
    let pixelHeight: Int
}

final class MatchQuery {
    private let pointer: UnsafeMutableRawPointer
    init?(image: CGImage) {
        guard let raster = Raster(image: image, maxSide: 640, upscaleTo: 160),
            let q = raster.pixels.withUnsafeBufferPointer({ lm_create_query($0.baseAddress, Int32(raster.width), Int32(raster.height), Int32(raster.width * 4)) }) else { return nil }
        pointer = q
    }
    deinit { lm_destroy_query(pointer) }
    func scan(_ raster: Raster) -> LMMatch {
        raster.pixels.withUnsafeBufferPointer {
            lm_scan(pointer, $0.baseAddress, Int32(raster.width), Int32(raster.height), Int32(raster.width * 4))
        }
    }
    func refine(_ raster: Raster, previous: LMMatch) -> LMMatch {
        raster.pixels.withUnsafeBufferPointer {
            lm_refine(pointer, $0.baseAddress, Int32(raster.width), Int32(raster.height), Int32(raster.width * 4), previous)
        }
    }
}

extension LMMatch {
    var rect: CGRect { CGRect(x: Double(x), y: Double(y), width: Double(width), height: Double(height)) }
    var valid: Bool { loss.isFinite && loss < 1_000_000 && similarity.isFinite }
}

#if PHOTOMATCH_FAST
// The 1.0 comparison is only a ranking adjustment for promising matches.
final class VisionComparison {
    private let reference: VNFeaturePrintObservation?
    private let lock = NSLock()

    init(image: CGImage) { reference = Self.feature(image) }

    private static func feature(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision1
        request.imageCropAndScaleOption = .scaleFit
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return request.results?.first
        } catch { return nil }
    }

    func distance(image: CGImage, rect: CGRect) -> Float? {
        guard let reference, let region = ImageFiles.crop(image, normalized: rect),
              let other = Self.feature(region) else { return nil }
        return lock.withLock {
            var distance: Float = 0
            do {
                try reference.computeDistance(&distance, to: other)
                return distance.isFinite ? distance : nil
            } catch { return nil }
        }
    }
}
#endif

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var paused = false
    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return paused }
    func setPaused(_ value: Bool) { lock.lock(); paused = value && !flag; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; paused = false; lock.unlock() }
}

enum ImageFailure { case unavailableInCloud, unreadable, timedOut, cancelled }
enum LoadResult { case image(ImagePayload), failure(ImageFailure) }
enum PhotoLoadQuality { case thumbnail, detail }

private final class PhotoResponse {
    private let lock = NSLock()
    private var best: NSImage?
    private var failure: ImageFailure = .unreadable
    private var finished = false
    private let acceptFirstImage: Bool
    init(acceptFirstImage: Bool) { self.acceptFirstImage = acceptFirstImage }
    let semaphore = DispatchSemaphore(value: 0)
    func receive(_ image: NSImage?, info: [AnyHashable: Any]?) {
        let cancelled = (info?[PHImageCancelledKey] as? NSNumber)?.boolValue ?? false
        let inCloud = (info?[PHImageResultIsInCloudKey] as? NSNumber)?.boolValue ?? false
        let degraded = (info?[PHImageResultIsDegradedKey] as? NSNumber)?.boolValue ?? false
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        if let image { best = image }
        if inCloud { failure = .unavailableInCloud }
        if cancelled { failure = .cancelled }
        if (acceptFirstImage && image != nil) || !degraded || cancelled {
            finished = true
            semaphore.signal()
        }
    }
    func finish(timedOut: Bool = false) -> (NSImage?, ImageFailure) {
        lock.lock()
        defer { lock.unlock() }
        let result = (best, timedOut && failure == .unreadable ? .timedOut : failure)
        finished = true
        return result
    }
}

enum PhotosAccess {
    static func load(_ asset: PHAsset, maxSide: Int, quality: PhotoLoadQuality, allowCloud: Bool, token: CancelFlag) -> LoadResult {
        if token.isCancelled { return .failure(.cancelled) }
        let width = max(asset.pixelWidth, 1), height = max(asset.pixelHeight, 1)
        let scale = min(1, CGFloat(maxSide) / CGFloat(max(width, height)))
        let target = CGSize(width: max(1, (CGFloat(width)*scale).rounded()), height: max(1, (CGFloat(height)*scale).rounded()))
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = allowCloud
        opts.isSynchronous = false
        opts.deliveryMode = quality == .thumbnail ? .fastFormat : .highQualityFormat
        opts.resizeMode = .fast
        opts.version = .current
        let response = PhotoResponse(acceptFirstImage: quality == .thumbnail)
        let manager = PHImageManager.default()
        let id = manager.requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: opts) { image, info in
            response.receive(image, info: info)
        }
        #if PHOTOMATCH_FAST
        let timeout = allowCloud ? 25.0 : 7.0
        #else
        let timeout = allowCloud ? 20.0 : (quality == .thumbnail ? 4.0 : 6.0)
        #endif
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var timedOut = false
        while response.semaphore.wait(timeout: .now() + 0.15) == .timedOut {
            if token.isCancelled { manager.cancelImageRequest(id); _ = response.finish(); return .failure(.cancelled) }
            if ProcessInfo.processInfo.systemUptime >= deadline { timedOut = true; break }
        }
        let (image, reason) = response.finish(timedOut: timedOut)
        if timedOut || quality == .thumbnail { manager.cancelImageRequest(id) }
        if token.isCancelled { manager.cancelImageRequest(id); return .failure(.cancelled) }
        guard let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return .failure(reason) }
        return .image(ImagePayload(image: cg, pixelWidth: width, pixelHeight: height))
    }
    static func originalResource(_ asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: { $0.type == .photo })
            ?? resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .alternatePhoto })
    }
}
