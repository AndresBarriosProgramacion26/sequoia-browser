import AppKit
import Foundation

/// Bounded in-memory cache for bundled atmospheric Start Page wallpapers and downscaled
/// `144×81` px thumbnail swatches for the floating Customize Start Page popover.
@MainActor
public final class StartPageWallpaperCache {
    public static let shared = StartPageWallpaperCache()

    private let fullImageCache: NSCache<NSString, NSImage>
    private let thumbnailCache: NSCache<NSString, NSImage>

    public init() {
        let full = NSCache<NSString, NSImage>()
        full.countLimit = 8
        self.fullImageCache = full

        let thumb = NSCache<NSString, NSImage>()
        thumb.countLimit = 8
        self.thumbnailCache = thumb
    }

    public func image(
        for wallpaperID: StartPageWallpaperID,
        bundle: Bundle = .main
    ) -> NSImage? {
        let cacheKey = "\(bundle.bundlePath)::\(wallpaperID.resourceName)" as NSString
        if let cached = fullImageCache.object(forKey: cacheKey) {
            return cached
        }

        guard let url = resolveResourceURL(for: wallpaperID, bundle: bundle),
              let loaded = NSImage(contentsOf: url)
        else {
            return nil
        }

        fullImageCache.setObject(loaded, forKey: cacheKey)
        return loaded
    }

    public func thumbnail(
        for wallpaperID: StartPageWallpaperID,
        bundle: Bundle = .main
    ) -> NSImage? {
        let cacheKey = "\(bundle.bundlePath)::\(wallpaperID.resourceName)::thumb144x81" as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return cached
        }

        guard let source = image(for: wallpaperID, bundle: bundle),
              let downscaled = renderAspectFillThumbnail(from: source, pixelWidth: 144, pixelHeight: 81)
        else {
            return nil
        }

        thumbnailCache.setObject(downscaled, forKey: cacheKey)
        return downscaled
    }

    public func clearCache() {
        fullImageCache.removeAllObjects()
        thumbnailCache.removeAllObjects()
    }

    private func resolveResourceURL(
        for wallpaperID: StartPageWallpaperID,
        bundle: Bundle
    ) -> URL? {
        bundle.url(
            forResource: wallpaperID.resourceName,
            withExtension: "png",
            subdirectory: "StartPageWallpapers"
        ) ?? bundle.url(
            forResource: wallpaperID.resourceName,
            withExtension: "png"
        )
    }

    private func renderAspectFillThumbnail(
        from source: NSImage,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> NSImage? {
        let targetPixelSize = CGSize(width: CGFloat(pixelWidth), height: CGFloat(pixelHeight))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: targetPixelSize.width / 2.0, height: targetPixelSize.height / 2.0)

        guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        let drawBounds = NSRect(origin: .zero, size: rep.size)
        let sourceSize = source.size
        let destRect: NSRect
        if sourceSize.width > 0, sourceSize.height > 0 {
            let scale = max(drawBounds.width / sourceSize.width, drawBounds.height / sourceSize.height)
            let scaledW = sourceSize.width * scale
            let scaledH = sourceSize.height * scale
            destRect = NSRect(
                x: (drawBounds.width - scaledW) / 2.0,
                y: (drawBounds.height - scaledH) / 2.0,
                width: scaledW,
                height: scaledH
            )
        } else {
            destRect = drawBounds
        }

        source.draw(
            in: destRect,
            from: .zero,
            operation: .copy,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
        )

        NSGraphicsContext.restoreGraphicsState()

        let result = NSImage(size: rep.size)
        result.addRepresentation(rep)
        return result
    }
}
