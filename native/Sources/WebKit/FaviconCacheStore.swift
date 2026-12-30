import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Serialized off-main disk coordinator for normalized favicon PNG files so `@MainActor`
/// never blocks on filesystem I/O and `clearAll()` never races with concurrent writes.
private actor FaviconDiskCoordinator {
    func readPNGData(at fileURL: URL) -> Data? {
        try? Data(contentsOf: fileURL)
    }

    func writePNGData(_ data: Data, to fileURL: URL, directoryURL: URL) {
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Best-effort disk cache write; in-memory icon still remains usable.
        }
    }

    func removeAll(in directoryURL: URL) {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

/// Privacy-first, zero-cookie favicon cache & direct-origin fetcher for Start Page shortcuts.
///
/// Privacy & Concurrency Invariants:
/// - Never fetches, reads, or caches favicons in private browsing (`isPrivate == true`) or automated tests (`runtime.isRunningTests == true`).
/// - Never contacts third-party favicon proxy APIs — fetches exclusively from the target site's own `http`/`https` origin using an ephemeral, cookie-free `URLSession`.
/// - Rejects credential-bearing URLs, non-HTTP(S) schemes, 1×1 tracking pixels (`< 16×16` px), and oversized payloads (`> 2 MB`).
/// - Performs all disk I/O, networking, HTML `<link>` parsing, and PNG normalization off `@MainActor`.
@MainActor
@Observable
public final class FaviconCacheStore {
    private static let memoryCacheCountLimit = 128
    private nonisolated static let maxIconPayloadBytes = 2_000_000
    private nonisolated static let maxHTMLInspectBytes = 65_536
    private nonisolated static let maxHTMLDownloadBytes = 4_000_000
    private nonisolated static let maxNormalizedDimensionPx = 144
    private static let negativeCacheCooldownSeconds: TimeInterval = 600

    public private(set) var cacheRevision: UInt64 = 0

    @ObservationIgnored
    private let runtime: RuntimeEnvironment

    @ObservationIgnored
    private let cacheDirectoryURL: URL

    @ObservationIgnored
    private let memoryCache: NSCache<NSString, NSImage>

    @ObservationIgnored
    private let diskCoordinator = FaviconDiskCoordinator()

    @ObservationIgnored
    private var inFlightTasksByHost: [String: Task<Void, Never>] = [:]

    @ObservationIgnored
    private var negativeCacheByHost: [String: Date] = [:]

    @ObservationIgnored
    private var clearGeneration: UInt64 = 0

    public init(runtime: RuntimeEnvironment) {
        self.runtime = runtime
        self.cacheDirectoryURL = runtime
            .storageDirectoryURL()
            .appendingPathComponent("FaviconCache", isDirectory: true)
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = Self.memoryCacheCountLimit
        self.memoryCache = cache
    }

    /// Returns a cached in-memory icon synchronously for SwiftUI views without blocking `@MainActor`
    /// on disk I/O. Reading `cacheRevision` ensures calling views re-render once async loads finish.
    public func cachedImage(forURLString urlString: String?) -> NSImage? {
        _ = cacheRevision
        guard let parsed = Self.normalizedOriginAndHost(from: urlString) else {
            return nil
        }
        return memoryCache.object(forKey: parsed.host as NSString)
    }

    /// Asynchronously loads a cached disk icon or fetches directly from the site origin on a
    /// zero-cookie ephemeral `URLSession`. Completely disabled in private browsing and test runs.
    public func loadIconIfNeeded(forURLString urlString: String?, isPrivate: Bool) {
        guard !isPrivate, !runtime.isRunningTests else {
            return
        }
        guard let parsed = Self.normalizedOriginAndHost(from: urlString) else {
            return
        }
        let host = parsed.host
        if memoryCache.object(forKey: host as NSString) != nil {
            return
        }
        if inFlightTasksByHost[host] != nil {
            return
        }
        if let failedAt = negativeCacheByHost[host],
           Date().timeIntervalSince(failedAt) < Self.negativeCacheCooldownSeconds
        {
            return
        }

        let generation = clearGeneration
        let directoryURL = cacheDirectoryURL
        let fileURL = Self.diskCacheFileURL(in: directoryURL, host: host)
        let userAgent = "SequoiaBrowser/\(runtime.identity.shortVersion)"
        let coordinator = diskCoordinator
        let originURL = parsed.originURL

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.clearGeneration == generation {
                    self.inFlightTasksByHost.removeValue(forKey: host)
                }
            }

            let pngData: Data? = await Task.detached(priority: .utility) {
                await Self.loadOrFetchNormalizedPNGData(
                    originURL: originURL,
                    cacheDirectoryURL: directoryURL,
                    fileURL: fileURL,
                    userAgent: userAgent,
                    diskCoordinator: coordinator
                )
            }.value

            guard let self, !Task.isCancelled, self.clearGeneration == generation else {
                return
            }

            if let pngData, let image = NSImage(data: pngData), image.size.width > 0, image.size.height > 0 {
                self.negativeCacheByHost.removeValue(forKey: host)
                self.memoryCache.setObject(image, forKey: host as NSString)
                self.cacheRevision &+= 1
            } else {
                self.negativeCacheByHost[host] = Date()
            }
        }
        inFlightTasksByHost[host] = task
    }

    /// Clears all in-memory icons, negative cache entries, in-flight loads, and the on-disk `FaviconCache/` directory.
    public func clearAll() {
        clearGeneration &+= 1
        let tasks = inFlightTasksByHost.values
        inFlightTasksByHost.removeAll()
        for task in tasks {
            task.cancel()
        }
        memoryCache.removeAllObjects()
        negativeCacheByHost.removeAll()
        cacheRevision &+= 1

        let directoryURL = cacheDirectoryURL
        let coordinator = diskCoordinator
        Task.detached(priority: .utility) {
            await coordinator.removeAll(in: directoryURL)
        }
    }

    // MARK: - URL Validation & Keying

    private struct NormalizedOrigin: Sendable {
        let host: String
        let originURL: URL
    }

    private nonisolated static func normalizedOriginAndHost(from urlString: String?) -> NormalizedOrigin? {
        guard let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              isSafeHTTPURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }

        var originComponents = URLComponents()
        originComponents.scheme = scheme
        originComponents.host = rawHost
        originComponents.port = components.port
        originComponents.path = "/"
        guard let originURL = originComponents.url else {
            return nil
        }
        return NormalizedOrigin(host: rawHost, originURL: originURL)
    }

    private nonisolated static func isSafeHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil,
              url.password == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty
        else {
            return false
        }
        return true
    }

    private nonisolated static func diskCacheFileURL(in directoryURL: URL, host: String) -> URL {
        let digest = SHA256.hash(data: Data(host.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directoryURL.appendingPathComponent("\(hex).png", isDirectory: false)
    }

    // MARK: - Off-Main Fetch & Normalization Pipeline

    private nonisolated static func loadOrFetchNormalizedPNGData(
        originURL: URL,
        cacheDirectoryURL: URL,
        fileURL: URL,
        userAgent: String,
        diskCoordinator: FaviconDiskCoordinator
    ) async -> Data? {
        if Task.isCancelled {
            return nil
        }

        // 1. Check serialized disk cache first (zero network traffic on hit).
        if let cachedDiskData = await diskCoordinator.readPNGData(at: fileURL),
           isValidDecodedRaster(cachedDiskData, minimumDimension: 16)
        {
            return cachedDiskData
        }

        if Task.isCancelled {
            return nil
        }

        // 2. Fetch directly from the site origin using an ephemeral zero-cookie URLSession.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 6.0
        configuration.timeoutIntervalForResource = 8.0
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        var normalizedPNG: Data?

        // Step A: Direct Apple Touch Icons (>= 32×32 px).
        let touchCandidates = [
            originURL.appendingPathComponent("apple-touch-icon.png"),
            originURL.appendingPathComponent("apple-touch-icon-precomposed.png"),
        ]
        for candidateURL in touchCandidates {
            if Task.isCancelled { return nil }
            if let data = await fetchIconData(from: candidateURL, session: session),
               let png = normalizeRasterIconToPNG(data, minimumDimension: 32)
            {
                normalizedPNG = png
                break
            }
        }

        // Step B: Parse `<link>` tags from `<origin>/` HTML (first 64 KB) and try top 3 ranked candidates.
        if normalizedPNG == nil, !Task.isCancelled {
            if let htmlHead = await fetchHTMLHead(from: originURL, session: session) {
                let candidates = parseRankedIconCandidates(fromHTML: htmlHead, baseURL: originURL)
                for candidateURL in candidates.prefix(3) {
                    if Task.isCancelled { return nil }
                    if let data = await fetchIconData(from: candidateURL, session: session),
                       let png = normalizeRasterIconToPNG(data, minimumDimension: 16)
                    {
                        normalizedPNG = png
                        break
                    }
                }
            }
        }

        // Step C: Fallback to `<origin>/favicon.ico`.
        if normalizedPNG == nil, !Task.isCancelled {
            let fallbackURL = originURL.appendingPathComponent("favicon.ico")
            if let data = await fetchIconData(from: fallbackURL, session: session),
               let png = normalizeRasterIconToPNG(data, minimumDimension: 16)
            {
                normalizedPNG = png
            }
        }

        guard let normalizedPNG, !Task.isCancelled else {
            return nil
        }

        await diskCoordinator.writePNGData(normalizedPNG, to: fileURL, directoryURL: cacheDirectoryURL)
        return normalizedPNG
    }

    private nonisolated static func fetchIconData(from url: URL, session: URLSession) async -> Data? {
        guard isSafeHTTPURL(url) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 6.0

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200,
                  !data.isEmpty,
                  data.count <= maxIconPayloadBytes
            else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private nonisolated static func fetchHTMLHead(from originURL: URL, session: URLSession) async -> String? {
        guard isSafeHTTPURL(originURL) else { return nil }
        var request = URLRequest(url: originURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 6.0
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.1", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200,
                  !data.isEmpty,
                  data.count <= maxHTMLDownloadBytes
            else {
                return nil
            }
            let slice = data.prefix(maxHTMLInspectBytes)
            if let utf8 = String(data: slice, encoding: .utf8) {
                return utf8
            }
            return String(data: slice, encoding: .isoLatin1)
        } catch {
            return nil
        }
    }

    // MARK: - HTML `<link>` Candidate Parser

    private struct RankedIconCandidate: Sendable {
        let url: URL
        let isAppleTouchIcon: Bool
        let isRasterPreferred: Bool
        let maxDimension: Int
        let orderIndex: Int
    }

    private nonisolated static func parseRankedIconCandidates(fromHTML html: String, baseURL: URL) -> [URL] {
        guard let tagRegex = try? NSRegularExpression(
            pattern: "<link\\b[^>]*>",
            options: [.caseInsensitive]
        ),
            let attrRegex = try? NSRegularExpression(
                pattern: "([a-zA-Z0-9_-]+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'>]+))",
                options: []
            )
        else {
            return []
        }

        let nsHTML = html as NSString
        let fullRange = NSRange(location: 0, length: nsHTML.length)
        let tagMatches = tagRegex.matches(in: html, options: [], range: fullRange)

        var candidates: [RankedIconCandidate] = []
        var orderIndex = 0

        for tagMatch in tagMatches {
            let tagString = nsHTML.substring(with: tagMatch.range)
            let nsTag = tagString as NSString
            let attrMatches = attrRegex.matches(
                in: tagString,
                options: [],
                range: NSRange(location: 0, length: nsTag.length)
            )

            var attributes: [String: String] = [:]
            for attrMatch in attrMatches {
                guard attrMatch.numberOfRanges >= 5 else { continue }
                let name = nsTag.substring(with: attrMatch.range(at: 1)).lowercased()
                let value: String
                if attrMatch.range(at: 2).location != NSNotFound {
                    value = nsTag.substring(with: attrMatch.range(at: 2))
                } else if attrMatch.range(at: 3).location != NSNotFound {
                    value = nsTag.substring(with: attrMatch.range(at: 3))
                } else if attrMatch.range(at: 4).location != NSNotFound {
                    value = nsTag.substring(with: attrMatch.range(at: 4))
                } else {
                    value = ""
                }
                attributes[name] = value.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            guard let relRaw = attributes["rel"]?.lowercased(),
                  let hrefRaw = attributes["href"],
                  !hrefRaw.isEmpty
            else {
                continue
            }

            let relTokens = Set(relRaw.split(whereSeparator: \.isWhitespace).map(String.init))
            let isAppleTouch = relTokens.contains("apple-touch-icon")
                || relTokens.contains("apple-touch-icon-precomposed")
            let isStandardIcon = relTokens.contains("icon")
            guard isAppleTouch || isStandardIcon else {
                continue
            }

            let decodedHref = hrefRaw
                .replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let resolvedURL = URL(string: decodedHref, relativeTo: baseURL)?.absoluteURL,
                  isSafeHTTPURL(resolvedURL)
            else {
                continue
            }

            let typeLower = attributes["type"]?.lowercased() ?? ""
            let pathExt = resolvedURL.pathExtension.lowercased()
            let isSVG = typeLower.contains("svg") || pathExt == "svg"
            let isRaster = !isSVG
            let maxDimension = parseLargestDimension(fromSizes: attributes["sizes"])

            candidates.append(
                RankedIconCandidate(
                    url: resolvedURL,
                    isAppleTouchIcon: isAppleTouch,
                    isRasterPreferred: isRaster,
                    maxDimension: maxDimension,
                    orderIndex: orderIndex
                )
            )
            orderIndex += 1
        }

        let sorted = candidates.sorted { lhs, rhs in
            if lhs.isAppleTouchIcon != rhs.isAppleTouchIcon {
                return lhs.isAppleTouchIcon && !rhs.isAppleTouchIcon
            }
            if lhs.isRasterPreferred != rhs.isRasterPreferred {
                return lhs.isRasterPreferred && !rhs.isRasterPreferred
            }
            if lhs.maxDimension != rhs.maxDimension {
                return lhs.maxDimension > rhs.maxDimension
            }
            return lhs.orderIndex < rhs.orderIndex
        }

        var seenURLs = Set<String>()
        var deduped: [URL] = []
        for candidate in sorted {
            let key = candidate.url.absoluteString
            if seenURLs.insert(key).inserted {
                deduped.append(candidate.url)
            }
        }
        return deduped
    }

    private nonisolated static func parseLargestDimension(fromSizes rawSizes: String?) -> Int {
        guard let rawSizes, !rawSizes.isEmpty else { return 0 }
        var best = 0
        for token in rawSizes.lowercased().split(whereSeparator: \.isWhitespace) {
            let parts = token.split(separator: "x")
            guard parts.count == 2,
                  let w = Int(parts[0]),
                  let h = Int(parts[1]),
                  w > 0, h > 0,
                  w <= 1024, h <= 1024
            else {
                continue
            }
            best = max(best, max(w, h))
        }
        return best
    }

    // MARK: - Raster Validation & PNG Normalization (ImageIO + CoreGraphics)

    private nonisolated static func isValidDecodedRaster(_ data: Data, minimumDimension: Int) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let bestImage = bestCGImage(from: source)
        else {
            return false
        }
        return bestImage.width >= minimumDimension && bestImage.height >= minimumDimension
    }

    private nonisolated static func normalizeRasterIconToPNG(_ data: Data, minimumDimension: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = bestCGImage(from: source)
        else {
            return nil
        }

        let srcWidth = decoded.width
        let srcHeight = decoded.height
        guard srcWidth >= minimumDimension, srcHeight >= minimumDimension else {
            return nil
        }

        let targetImage: CGImage
        let maxSide = max(srcWidth, srcHeight)
        if maxSide > maxNormalizedDimensionPx {
            let scale = Double(maxNormalizedDimensionPx) / Double(maxSide)
            let dstWidth = max(1, Int((Double(srcWidth) * scale).rounded()))
            let dstHeight = max(1, Int((Double(srcHeight) * scale).rounded()))
            guard let resized = renderNormalizedCGImage(decoded, width: dstWidth, height: dstHeight) else {
                return nil
            }
            targetImage = resized
        } else {
            guard let normalized = renderNormalizedCGImage(decoded, width: srcWidth, height: srcHeight) else {
                return nil
            }
            targetImage = normalized
        }

        let outputData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            outputData as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, targetImage, nil)
        guard CGImageDestinationFinalize(destination), outputData.length > 0 else {
            return nil
        }
        return outputData as Data
    }

    /// Selects the highest-resolution valid frame from multi-image containers such as `.ico`.
    private nonisolated static func bestCGImage(from source: CGImageSource) -> CGImage? {
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        if count == 1 {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }

        var bestIndex = 0
        var bestArea = -1
        for index in 0..<count {
            if let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
            {
                let area = w * h
                if area > bestArea {
                    bestArea = area
                    bestIndex = index
                }
            }
        }
        return CGImageSourceCreateImageAtIndex(source, bestIndex, nil)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private nonisolated static func renderNormalizedCGImage(
        _ source: CGImage,
        width: Int,
        height: Int
    ) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
