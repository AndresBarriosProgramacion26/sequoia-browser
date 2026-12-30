import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Observation
import os
import UniformTypeIdentifiers

// MARK: - Strict Redirect Validator Delegate (Same-Origin, Non-SSRF, Max 3 Hops, Zero Cookies)

private final class FaviconRedirectValidatorDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let maxRedirectHops = 3
    private let hopCounts = OSAllocatedUnfairLock(initialState: [Int: Int]())

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let hops = hopCounts.withLock { counts -> Int in
            let next = (counts[task.taskIdentifier] ?? 0) + 1
            counts[task.taskIdentifier] = next
            return next
        }

        guard hops <= Self.maxRedirectHops,
              let originalURL = task.originalRequest?.url,
              let newURL = request.url,
              FaviconCacheStore.isSafePublicHTTPURL(newURL),
              FaviconCacheStore.isSameOriginIconTarget(newURL, targetOriginURL: originalURL)
        else {
            task.cancel()
            completionHandler(nil)
            return
        }

        var sanitizedRequest = request
        sanitizedRequest.httpShouldHandleCookies = false
        completionHandler(sanitizedRequest)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        _ = hopCounts.withLock { counts in
            counts.removeValue(forKey: task.taskIdentifier)
        }
    }
}

// MARK: - Serialized Per-Space LRU Disk Coordinator

/// Serialized off-main disk coordinator for normalized per-Space favicon PNG files with
/// bounded file-count and total-byte LRU eviction. Never blocks `@MainActor`.
private actor FaviconDiskCoordinator {
    private let cacheRootDirectoryURL: URL
    private let maxDiskFileCount: Int
    private let maxDiskTotalBytes: Int64

    init(
        cacheRootDirectoryURL: URL,
        maxDiskFileCount: Int,
        maxDiskTotalBytes: Int64
    ) {
        self.cacheRootDirectoryURL = cacheRootDirectoryURL
        self.maxDiskFileCount = max(1, maxDiskFileCount)
        self.maxDiskTotalBytes = max(1, maxDiskTotalBytes)
    }

    func readPNGData(at fileURL: URL) -> Data? {
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        // Touch modification date so actively read icons stay hot under LRU eviction.
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: fileURL.path
        )
        return data
    }

    func writePNGData(
        _ data: Data,
        to fileURL: URL,
        spaceDirectoryURL: URL,
        modificationDate: Date? = nil
    ) {
        do {
            try FileManager.default.createDirectory(
                at: spaceDirectoryURL,
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            if let modificationDate {
                try? FileManager.default.setAttributes(
                    [.modificationDate: modificationDate],
                    ofItemAtPath: fileURL.path
                )
            }
            enforceLRUBudget(protecting: fileURL)
        } catch {
            // Best-effort disk cache write; in-memory icon still remains usable.
        }
    }

    func removeSpace(_ spaceID: UUID) {
        let fm = FileManager.default
        let spaceDir = cacheRootDirectoryURL.appendingPathComponent(spaceID.uuidString, isDirectory: true)
        try? fm.removeItem(at: spaceDir)

        // Clean up any legacy unpartitioned root `*.png` files left directly inside `FaviconCache/`.
        if let rootEntries = try? fm.contentsOfDirectory(
            at: cacheRootDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in rootEntries {
                let isRegular = (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                if isRegular && entry.pathExtension.lowercased() == "png" {
                    try? fm.removeItem(at: entry)
                }
            }
        }
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: cacheRootDirectoryURL)
    }

    func barrier() {
        // Actor serialization barrier ensuring all prior disk writes/removals have completed.
    }

    private func enforceLRUBudget(protecting protectedFileURL: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: cacheRootDirectoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct DiskEntry {
            let url: URL
            let size: Int64
            let mtime: Date
        }

        var entries: [DiskEntry] = []
        var totalBytes: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension.lowercased() == "png" else { continue }
            guard let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            ), values.isRegularFile == true else {
                continue
            }
            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate ?? .distantPast
            entries.append(DiskEntry(url: fileURL, size: size, mtime: mtime))
            totalBytes += size
        }

        var remainingCount = entries.count
        if remainingCount <= maxDiskFileCount && totalBytes <= maxDiskTotalBytes {
            return
        }

        let protectedStandardizedPath = protectedFileURL.standardizedFileURL.path
        let sortedOldestFirst = entries.sorted { lhs, rhs in
            if lhs.mtime != rhs.mtime {
                return lhs.mtime < rhs.mtime
            }
            return lhs.url.path < rhs.url.path
        }

        // First evict oldest non-protected files until within both count and byte caps.
        for entry in sortedOldestFirst {
            if remainingCount <= maxDiskFileCount && totalBytes <= maxDiskTotalBytes {
                break
            }
            if entry.url.standardizedFileURL.path == protectedStandardizedPath {
                continue
            }
            if (try? fm.removeItem(at: entry.url)) != nil {
                remainingCount -= 1
                totalBytes = max(0, totalBytes - entry.size)
            }
        }

        // If the newly written file ALONE violates the cap, evict it as well.
        if remainingCount > maxDiskFileCount || totalBytes > maxDiskTotalBytes {
            if let protectedEntry = sortedOldestFirst.first(where: {
                $0.url.standardizedFileURL.path == protectedStandardizedPath
            }) {
                if (try? fm.removeItem(at: protectedEntry.url)) != nil {
                    remainingCount -= 1
                    totalBytes = max(0, totalBytes - protectedEntry.size)
                }
            }
        }

        // Prune any empty Space subdirectories left behind.
        if let subdirs = try? fm.contentsOfDirectory(
            at: cacheRootDirectoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for subdir in subdirs {
                let isDir = (try? subdir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                if let contents = try? fm.contentsOfDirectory(atPath: subdir.path), contents.isEmpty {
                    try? fm.removeItem(at: subdir)
                }
            }
        }
    }
}

// MARK: - Shared Zero-Cookie Ephemeral URLSession + Bounded Concurrency Coordinator

private actor FaviconFetchCoordinator {
    private let maxConcurrentFetches: Int
    private let session: URLSession
    private var activeCount: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(
        userAgent: String,
        maxConcurrentFetches: Int,
        customSessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.maxConcurrentFetches = max(1, maxConcurrentFetches)
        let config: URLSessionConfiguration
        if let customSessionConfiguration {
            config = customSessionConfiguration
        } else {
            config = URLSessionConfiguration.ephemeral
        }
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 6.0
        config.timeoutIntervalForResource = 8.0
        var headers = config.httpAdditionalHeaders ?? [:]
        headers["User-Agent"] = userAgent
        config.httpAdditionalHeaders = headers

        let redirectDelegate = FaviconRedirectValidatorDelegate()
        self.session = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
    }

    deinit {
        for waiter in waiters {
            waiter.continuation.resume(returning: false)
        }
        session.invalidateAndCancel()
    }

    func fetchNormalizedPNGData(originURL: URL) async -> Data? {
        guard await acquireSlot() else {
            return nil
        }
        defer { releaseSlot() }

        guard !Task.isCancelled else { return nil }
        return await FaviconCacheStore.fetchDirectOriginIconPNG(originURL: originURL, session: session)
    }

    private func acquireSlot() async -> Bool {
        if Task.isCancelled {
            return false
        }
        if activeCount < maxConcurrentFetches {
            activeCount += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if activeCount < maxConcurrentFetches {
                    activeCount += 1
                    continuation.resume(returning: true)
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(returning: false)
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        activeCount = max(0, activeCount - 1)
    }
}

// MARK: - Per-(Space, Host) Observable Slot Box (Zero Global SwiftUI Fan-Out)

@MainActor
@Observable
private final class FaviconSlotBox {
    var image: NSImage?
}

// MARK: - FaviconCacheStore

/// Privacy-first, per-Space partitioned, zero-cookie favicon cache & direct-origin fetcher.
///
/// Security, Privacy & Performance Invariants:
/// - **Per-Space partitioning:** Memory keys, negative-cache entries, in-flight tasks, and disk
///   subdirectories (`FaviconCache/<spaceID>/<sha256(host)>.png`) are strictly isolated per Space.
/// - **Private & test isolation:** Never fetches, reads, or caches favicons when `isPrivate == true`
///   or (unless explicitly injected via `internal` mock-session init) when `runtime.isRunningTests == true`.
/// - **SSRF & cross-origin hardening:** Blocks loopback, RFC1918, link-local (`169.254.0.0/16`, `fe80::/10`),
///   CGNAT (`100.64.0.0/10`), ULA (`fc00::/7`), IPv4-mapped IPv6, multicast/reserved IPs, obfuscated numeric
///   IPv4 literals (`2130706433`, `0177.0.0.1`, hex), `.local`/`.internal`/`.localhost` hosts, cross-origin
///   `<link>` targets, HTTPS->HTTP downgrades, credentials, and unsafe or `> 3`-hop HTTP redirects.
/// - **Bounded resources:** Shared zero-cookie ephemeral `URLSession` with max-4 concurrent fetches,
///   per-host SwiftUI `@Observable` slots (zero global view fan-out), and on-disk LRU eviction cap.
@MainActor
@Observable
public final class FaviconCacheStore {
    public nonisolated static let defaultMaxDiskFileCount = 256
    public nonisolated static let defaultMaxDiskTotalBytes: Int64 = 16 * 1024 * 1024
    public nonisolated static let defaultMaxConcurrentFetches = 4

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
    private let allowNetworkInTests: Bool

    @ObservationIgnored
    internal let cacheDirectoryURL: URL

    @ObservationIgnored
    private let memoryCache: NSCache<NSString, NSImage>

    @ObservationIgnored
    private var slotsByKey: [String: FaviconSlotBox] = [:]

    @ObservationIgnored
    private let diskCoordinator: FaviconDiskCoordinator

    @ObservationIgnored
    private let fetchCoordinator: FaviconFetchCoordinator

    @ObservationIgnored
    private var inFlightTasksByKey: [String: Task<Void, Never>] = [:]

    @ObservationIgnored
    private var negativeCacheByKey: [String: Date] = [:]

    @ObservationIgnored
    private var globalClearGeneration: UInt64 = 0

    @ObservationIgnored
    private var clearGenerationBySpace: [UUID: UInt64] = [:]

    public init(
        runtime: RuntimeEnvironment,
        maxDiskFileCount: Int = FaviconCacheStore.defaultMaxDiskFileCount,
        maxDiskTotalBytes: Int64 = FaviconCacheStore.defaultMaxDiskTotalBytes,
        maxConcurrentFetches: Int = FaviconCacheStore.defaultMaxConcurrentFetches
    ) {
        self.runtime = runtime
        self.allowNetworkInTests = false
        let rootDir = runtime
            .storageDirectoryURL()
            .appendingPathComponent("FaviconCache", isDirectory: true)
        self.cacheDirectoryURL = rootDir
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = Self.memoryCacheCountLimit
        self.memoryCache = cache
        self.diskCoordinator = FaviconDiskCoordinator(
            cacheRootDirectoryURL: rootDir,
            maxDiskFileCount: maxDiskFileCount,
            maxDiskTotalBytes: maxDiskTotalBytes
        )
        self.fetchCoordinator = FaviconFetchCoordinator(
            userAgent: "SequoiaBrowser/\(runtime.identity.shortVersion)",
            maxConcurrentFetches: maxConcurrentFetches
        )
    }

    /// Internal test initializer supporting injected `URLProtocol` configurations without weakening
    /// production `runtime.isRunningTests` isolation on the public initializer.
    internal init(
        runtime: RuntimeEnvironment,
        customSessionConfiguration: URLSessionConfiguration,
        allowNetworkInTests: Bool = true,
        maxDiskFileCount: Int = FaviconCacheStore.defaultMaxDiskFileCount,
        maxDiskTotalBytes: Int64 = FaviconCacheStore.defaultMaxDiskTotalBytes,
        maxConcurrentFetches: Int = FaviconCacheStore.defaultMaxConcurrentFetches
    ) {
        self.runtime = runtime
        self.allowNetworkInTests = allowNetworkInTests
        let rootDir = runtime
            .storageDirectoryURL()
            .appendingPathComponent("FaviconCache", isDirectory: true)
        self.cacheDirectoryURL = rootDir
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = Self.memoryCacheCountLimit
        self.memoryCache = cache
        self.diskCoordinator = FaviconDiskCoordinator(
            cacheRootDirectoryURL: rootDir,
            maxDiskFileCount: maxDiskFileCount,
            maxDiskTotalBytes: maxDiskTotalBytes
        )
        self.fetchCoordinator = FaviconFetchCoordinator(
            userAgent: "SequoiaBrowser/\(runtime.identity.shortVersion)",
            maxConcurrentFetches: maxConcurrentFetches,
            customSessionConfiguration: customSessionConfiguration
        )
    }

    /// Returns a cached in-memory icon synchronously for `(spaceID, host)` without blocking `@MainActor`
    /// on disk I/O and with per-host `@Observable` granularity (zero global view fan-out).
    public func cachedImage(forURLString urlString: String?, spaceID: UUID) -> NSImage? {
        guard let parsed = Self.normalizedOriginAndHost(from: urlString) else {
            return nil
        }
        let key = Self.cacheKey(spaceID: spaceID, host: parsed.host)
        let slot = slotForKey(key)
        if let cached = memoryCache.object(forKey: key as NSString) {
            if slot.image !== cached {
                slot.image = cached
            }
            return slot.image
        }
        return slot.image
    }

    /// Asynchronously loads a Space-partitioned disk icon or fetches directly from the site's own
    /// public origin via the shared zero-cookie `URLSession`. Strictly disabled in private browsing.
    public func loadIconIfNeeded(forURLString urlString: String?, spaceID: UUID, isPrivate: Bool) {
        guard !isPrivate else {
            return
        }
        guard !runtime.isRunningTests || allowNetworkInTests else {
            return
        }
        guard let parsed = Self.normalizedOriginAndHost(from: urlString) else {
            return
        }

        let host = parsed.host
        let key = Self.cacheKey(spaceID: spaceID, host: host)
        if let cached = memoryCache.object(forKey: key as NSString) {
            let slot = slotForKey(key)
            if slot.image !== cached {
                slot.image = cached
            }
            return
        }
        if inFlightTasksByKey[key] != nil {
            return
        }
        if let failedAt = negativeCacheByKey[key],
           Date().timeIntervalSince(failedAt) < Self.negativeCacheCooldownSeconds
        {
            return
        }

        let globalGen = globalClearGeneration
        let spaceGen = clearGenerationBySpace[spaceID] ?? 0
        let spaceDir = Self.spaceDirectoryURL(rootDirectoryURL: cacheDirectoryURL, spaceID: spaceID)
        let fileURL = Self.diskCacheFileURL(rootDirectoryURL: cacheDirectoryURL, spaceID: spaceID, host: host)
        let disk = diskCoordinator
        let fetcher = fetchCoordinator
        let originURL = parsed.originURL

        let task = Task { @MainActor [weak self] in
            defer {
                if let self,
                   self.globalClearGeneration == globalGen,
                   (self.clearGenerationBySpace[spaceID] ?? 0) == spaceGen
                {
                    self.inFlightTasksByKey.removeValue(forKey: key)
                }
            }

            // 1. Check serialized per-Space disk cache first (updates LRU mtime on hit).
            let diskHitData: Data? = await Task.detached(priority: .utility) {
                guard let existing = await disk.readPNGData(at: fileURL),
                      Self.isValidDecodedRaster(existing, minimumDimension: 16)
                else {
                    return nil
                }
                return existing
            }.value

            guard let self,
                  !Task.isCancelled,
                  self.globalClearGeneration == globalGen,
                  (self.clearGenerationBySpace[spaceID] ?? 0) == spaceGen
            else {
                return
            }

            let resolvedPNGData: Data?
            if let diskHitData {
                resolvedPNGData = diskHitData
            } else {
                // 2. Fetch via shared zero-cookie ephemeral URLSession (max 4 concurrent, strict redirect guard).
                let fetchedData = await fetcher.fetchNormalizedPNGData(originURL: originURL)
                guard !Task.isCancelled,
                      self.globalClearGeneration == globalGen,
                      (self.clearGenerationBySpace[spaceID] ?? 0) == spaceGen
                else {
                    return
                }
                if let fetchedData {
                    await disk.writePNGData(fetchedData, to: fileURL, spaceDirectoryURL: spaceDir)
                }
                resolvedPNGData = fetchedData
            }

            guard !Task.isCancelled,
                  self.globalClearGeneration == globalGen,
                  (self.clearGenerationBySpace[spaceID] ?? 0) == spaceGen
            else {
                return
            }

            if let resolvedPNGData,
               let image = NSImage(data: resolvedPNGData),
               image.size.width > 0,
               image.size.height > 0
            {
                self.negativeCacheByKey.removeValue(forKey: key)
                self.memoryCache.setObject(image, forKey: key as NSString)
                self.slotForKey(key).image = image
                self.cacheRevision &+= 1
            } else {
                self.negativeCacheByKey[key] = Date()
            }
        }
        inFlightTasksByKey[key] = task
    }

    /// Clears all in-memory icons, negative caches, in-flight loads, and the on-disk subdirectory
    /// exclusively for `spaceID`, plus any legacy unpartitioned root PNGs in `FaviconCache/`.
    public func clearSpace(_ spaceID: UUID) {
        clearGenerationBySpace[spaceID, default: 0] &+= 1
        let prefix = "\(spaceID.uuidString):"

        let matchingTaskKeys = inFlightTasksByKey.keys.filter { $0.hasPrefix(prefix) }
        for key in matchingTaskKeys {
            inFlightTasksByKey.removeValue(forKey: key)?.cancel()
        }

        let matchingNegativeKeys = negativeCacheByKey.keys.filter { $0.hasPrefix(prefix) }
        for key in matchingNegativeKeys {
            negativeCacheByKey.removeValue(forKey: key)
        }

        let matchingSlotKeys = slotsByKey.keys.filter { $0.hasPrefix(prefix) }
        for key in matchingSlotKeys {
            memoryCache.removeObject(forKey: key as NSString)
            if let slot = slotsByKey.removeValue(forKey: key) {
                slot.image = nil
            }
        }

        cacheRevision &+= 1

        let disk = diskCoordinator
        Task.detached(priority: .utility) {
            await disk.removeSpace(spaceID)
        }
    }

    /// Clears all Spaces' in-memory icons, negative cache entries, in-flight loads, and removes `FaviconCache/`.
    public func clearAll() {
        globalClearGeneration &+= 1
        clearGenerationBySpace.removeAll()

        let tasks = inFlightTasksByKey.values
        inFlightTasksByKey.removeAll()
        for task in tasks {
            task.cancel()
        }

        memoryCache.removeAllObjects()
        for slot in slotsByKey.values {
            slot.image = nil
        }
        slotsByKey.removeAll()
        negativeCacheByKey.removeAll()
        cacheRevision &+= 1

        let disk = diskCoordinator
        Task.detached(priority: .utility) {
            await disk.removeAll()
        }
    }

    /// Awaits completion of all previously enqueued disk operations (deterministic test helper).
    internal func flushPendingDiskOperations() async {
        await diskCoordinator.barrier()
    }

    /// Deterministic test helper to seed a normalized icon directly into per-Space disk & memory cache.
    internal func seedDiskAndMemoryForTests(
        pngData: Data,
        host: String,
        spaceID: UUID,
        modificationDate: Date? = nil
    ) async {
        let normalizedHost = Self.normalizedHostString(from: host)
        guard !normalizedHost.isEmpty else { return }
        let key = Self.cacheKey(spaceID: spaceID, host: normalizedHost)
        let spaceDir = Self.spaceDirectoryURL(rootDirectoryURL: cacheDirectoryURL, spaceID: spaceID)
        let fileURL = Self.diskCacheFileURL(
            rootDirectoryURL: cacheDirectoryURL,
            spaceID: spaceID,
            host: normalizedHost
        )
        await diskCoordinator.writePNGData(
            pngData,
            to: fileURL,
            spaceDirectoryURL: spaceDir,
            modificationDate: modificationDate
        )
        if let image = NSImage(data: pngData), image.size.width > 0, image.size.height > 0 {
            memoryCache.setObject(image, forKey: key as NSString)
            slotForKey(key).image = image
            cacheRevision &+= 1
        }
    }

    /// Deterministic test helper to read a cached file through the LRU disk coordinator (touching mtime).
    internal func touchDiskEntryForTests(host: String, spaceID: UUID) async -> Data? {
        let normalizedHost = Self.normalizedHostString(from: host)
        let fileURL = Self.diskCacheFileURL(
            rootDirectoryURL: cacheDirectoryURL,
            spaceID: spaceID,
            host: normalizedHost
        )
        return await diskCoordinator.readPNGData(at: fileURL)
    }

    private func slotForKey(_ key: String) -> FaviconSlotBox {
        if let existing = slotsByKey[key] {
            return existing
        }
        // Keep the slot dictionary bounded so long-running sessions never grow unbounded.
        if slotsByKey.count >= Self.memoryCacheCountLimit * 2 {
            let staleKeys = slotsByKey.compactMap { entryKey, box -> String? in
                if memoryCache.object(forKey: entryKey as NSString) == nil && box.image == nil {
                    return entryKey
                }
                return nil
            }
            for staleKey in staleKeys {
                slotsByKey.removeValue(forKey: staleKey)
            }
        }
        let fresh = FaviconSlotBox()
        slotsByKey[key] = fresh
        return fresh
    }

    // MARK: - SSRF, Same-Origin & URL Security Validators

    private struct NormalizedOrigin: Sendable {
        let host: String
        let originURL: URL
    }

    private nonisolated static func cacheKey(spaceID: UUID, host: String) -> String {
        "\(spaceID.uuidString):\(host)"
    }

    private nonisolated static func normalizedHostString(from rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIndex = host.firstIndex(of: "%") {
            host = String(host[..<zoneIndex])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    /// Rejects loopback, private RFC1918, CGNAT (`100.64.0.0/10`), link-local (`169.254.0.0/16`, `fe80::/10`),
    /// ULA (`fc00::/7`), IPv4-mapped/compatible IPv6, multicast/reserved IPs, obfuscated numeric IPv4 literals
    /// (`2130706433`, `0177.0.0.1`, hex/shorthand), and local/internal DNS suffixes.
    internal nonisolated static func isBlockedHostOrIP(_ host: String) -> Bool {
        let normalized = normalizedHostString(from: host)
        guard !normalized.isEmpty else {
            return true
        }
        if normalized.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return true
        }

        if normalized == "localhost"
            || normalized.hasSuffix(".localhost")
            || normalized.hasSuffix(".local")
            || normalized.hasSuffix(".localdomain")
            || normalized.hasSuffix(".internal")
            || normalized.hasSuffix(".home.arpa")
        {
            return true
        }

        // 1. IPv6 check (`inet_pton(AF_INET6)`).
        var ipv6Addr = in6_addr()
        if normalized.withCString({ inet_pton(AF_INET6, $0, &ipv6Addr) }) == 1 {
            let bytes = withUnsafeBytes(of: ipv6Addr) { Array($0) }
            guard bytes.count == 16 else { return true }
            return isBlockedIPv6Bytes(bytes)
        }

        // 2. Strict dotted-quad IPv4 check (`inet_pton(AF_INET)`).
        var ipv4Addr = in_addr()
        if normalized.withCString({ inet_pton(AF_INET, $0, &ipv4Addr) }) == 1 {
            let bytes = withUnsafeBytes(of: ipv4Addr) { Array($0) }
            guard bytes.count == 4 else { return true }
            return isBlockedIPv4Bytes(bytes[0], bytes[1], bytes[2], bytes[3])
        }

        // 3. Reject non-standard / obfuscated numeric IPv4 literals accepted by `inet_aton`
        //    (e.g., decimal `2130706433`, hex `0x7f000001`, octal `0177.0.0.1`, shorthand `127.1`).
        var legacyIPv4 = in_addr()
        if normalized.withCString({ inet_aton($0, &legacyIPv4) }) == 1 {
            return true
        }

        // Defense-in-depth: reject any dotted host whose labels are all numeric/hex/octal tokens.
        let labels = normalized.split(separator: ".", omittingEmptySubsequences: false)
        if !labels.isEmpty && labels.allSatisfy({ isPureNumericOrHexLabel($0) }) {
            return true
        }

        return false
    }

    private nonisolated static func isPureNumericOrHexLabel(_ label: Substring) -> Bool {
        guard !label.isEmpty else { return false }
        if label.hasPrefix("0x") {
            let hexPart = label.dropFirst(2)
            return !hexPart.isEmpty && hexPart.allSatisfy(\.isHexDigit)
        }
        return label.allSatisfy(\.isNumber)
    }

    private nonisolated static func isBlockedIPv4Bytes(
        _ b0: UInt8,
        _ b1: UInt8,
        _ b2: UInt8,
        _ b3: UInt8
    ) -> Bool {
        if b0 == 0 { return true }                            // 0.0.0.0/8 (this network / unspecified)
        if b0 == 10 { return true }                           // 10.0.0.0/8 (RFC 1918)
        if b0 == 100 && (b1 & 0xC0) == 64 { return true }     // 100.64.0.0/10 (CGNAT / shared)
        if b0 == 127 { return true }                          // 127.0.0.0/8 (loopback)
        if b0 == 169 && b1 == 254 { return true }             // 169.254.0.0/16 (link-local / cloud metadata)
        if b0 == 172 && (b1 >= 16 && b1 <= 31) { return true } // 172.16.0.0/12 (RFC 1918)
        if b0 == 192 && b1 == 168 { return true }             // 192.168.0.0/16 (RFC 1918)
        if b0 >= 224 { return true }                          // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved/broadcast
        _ = (b2, b3)
        return false
    }

    private nonisolated static func isBlockedIPv6Bytes(_ bytes: [UInt8]) -> Bool {
        let allZero = bytes.allSatisfy { $0 == 0 }
        if allZero { return true } // :: (unspecified)

        let first15Zero = bytes.prefix(15).allSatisfy { $0 == 0 }
        if first15Zero && bytes[15] == 1 { return true } // ::1 (loopback)

        if (bytes[0] & 0xFE) == 0xFC { return true } // fc00::/7 (ULA)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10 (link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true } // fec0::/10 (deprecated site-local)
        if bytes[0] == 0xFF { return true } // ff00::/8 (multicast)

        // IPv4-mapped IPv6 (::ffff:a.b.c.d)
        let isIPv4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF
            && bytes[11] == 0xFF
        if isIPv4Mapped {
            return isBlockedIPv4Bytes(bytes[12], bytes[13], bytes[14], bytes[15])
        }

        // IPv4-compatible IPv6 (::a.b.c.d)
        let isIPv4Compatible = bytes.prefix(12).allSatisfy { $0 == 0 }
        if isIPv4Compatible {
            return isBlockedIPv4Bytes(bytes[12], bytes[13], bytes[14], bytes[15])
        }

        // Well-known NAT64 prefix (64:ff9b::/96)
        let isNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64
            && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isNAT64 {
            return isBlockedIPv4Bytes(bytes[12], bytes[13], bytes[14], bytes[15])
        }

        return false
    }

    internal nonisolated static func isSafePublicHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil,
              url.password == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              let rawHost = components.host,
              !isBlockedHostOrIP(rawHost)
        else {
            return false
        }
        return true
    }

    internal nonisolated static func isSameOriginIconTarget(
        _ candidateURL: URL,
        targetOriginURL: URL
    ) -> Bool {
        guard let candidateComponents = URLComponents(url: candidateURL, resolvingAgainstBaseURL: false),
              let targetComponents = URLComponents(url: targetOriginURL, resolvingAgainstBaseURL: false),
              let candidateScheme = candidateComponents.scheme?.lowercased(),
              let targetScheme = targetComponents.scheme?.lowercased(),
              (candidateScheme == "http" || candidateScheme == "https"),
              (targetScheme == "http" || targetScheme == "https"),
              let candidateRawHost = candidateComponents.host,
              let targetRawHost = targetComponents.host
        else {
            return false
        }

        let candidateHost = normalizedHostString(from: candidateRawHost)
        let targetHost = normalizedHostString(from: targetRawHost)
        guard !candidateHost.isEmpty, candidateHost == targetHost else {
            return false
        }

        // Never allow HTTPS -> HTTP downgrade.
        if targetScheme == "https" && candidateScheme != "https" {
            return false
        }

        if candidateComponents.port != targetComponents.port {
            let effectiveTargetPort = targetComponents.port ?? (targetScheme == "https" ? 443 : 80)
            let effectiveCandidatePort = candidateComponents.port ?? (candidateScheme == "https" ? 443 : 80)
            let isStandardUpgrade = (targetScheme == "http" && candidateScheme == "https")
                && effectiveTargetPort == 80
                && effectiveCandidatePort == 443
            let isSameEffectiveDefaultPort = (targetScheme == candidateScheme)
                && effectiveTargetPort == effectiveCandidatePort
            guard isStandardUpgrade || isSameEffectiveDefaultPort else {
                return false
            }
        }

        return true
    }

    private nonisolated static func normalizedOriginAndHost(from urlString: String?) -> NormalizedOrigin? {
        guard let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              isSafePublicHTTPURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host
        else {
            return nil
        }

        let host = normalizedHostString(from: rawHost)
        guard !host.isEmpty else { return nil }

        var originComponents = URLComponents()
        originComponents.scheme = scheme
        originComponents.host = rawHost.lowercased()
        originComponents.port = components.port
        originComponents.path = "/"
        guard let originURL = originComponents.url else {
            return nil
        }
        return NormalizedOrigin(host: host, originURL: originURL)
    }

    internal nonisolated static func spaceDirectoryURL(rootDirectoryURL: URL, spaceID: UUID) -> URL {
        rootDirectoryURL.appendingPathComponent(spaceID.uuidString, isDirectory: true)
    }

    internal nonisolated static func diskCacheFileURL(
        rootDirectoryURL: URL,
        spaceID: UUID,
        host: String
    ) -> URL {
        let normalized = normalizedHostString(from: host)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return spaceDirectoryURL(rootDirectoryURL: rootDirectoryURL, spaceID: spaceID)
            .appendingPathComponent("\(hex).png", isDirectory: false)
    }

    // MARK: - Direct-Origin Fetch Pipeline

    fileprivate nonisolated static func fetchDirectOriginIconPNG(
        originURL: URL,
        session: URLSession
    ) async -> Data? {
        guard isSafePublicHTTPURL(originURL) else {
            return nil
        }

        var normalizedPNG: Data?

        // Step A: Direct Apple Touch Icons (>= 32×32 px).
        let touchCandidates = [
            originURL.appendingPathComponent("apple-touch-icon.png"),
            originURL.appendingPathComponent("apple-touch-icon-precomposed.png"),
        ]
        for candidateURL in touchCandidates {
            if Task.isCancelled { return nil }
            if let data = await fetchIconData(from: candidateURL, targetOriginURL: originURL, session: session),
               let png = normalizeRasterIconToPNG(data, minimumDimension: 32)
            {
                normalizedPNG = png
                break
            }
        }

        // Step B: Parse `<link>` tags from `<origin>/` HTML (first 64 KB) and try top 3 same-origin candidates.
        if normalizedPNG == nil, !Task.isCancelled {
            if let htmlHead = await fetchHTMLHead(from: originURL, session: session) {
                let candidates = parseRankedIconCandidates(fromHTML: htmlHead, baseURL: originURL)
                for candidateURL in candidates.prefix(3) {
                    if Task.isCancelled { return nil }
                    if let data = await fetchIconData(from: candidateURL, targetOriginURL: originURL, session: session),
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
            if let data = await fetchIconData(from: fallbackURL, targetOriginURL: originURL, session: session),
               let png = normalizeRasterIconToPNG(data, minimumDimension: 16)
            {
                normalizedPNG = png
            }
        }

        return normalizedPNG
    }

    private nonisolated static func fetchIconData(
        from url: URL,
        targetOriginURL: URL,
        session: URLSession
    ) async -> Data? {
        guard isSafePublicHTTPURL(url),
              isSameOriginIconTarget(url, targetOriginURL: targetOriginURL)
        else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 6.0

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200,
                  let finalURL = httpResponse.url,
                  isSafePublicHTTPURL(finalURL),
                  isSameOriginIconTarget(finalURL, targetOriginURL: targetOriginURL),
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
        guard isSafePublicHTTPURL(originURL) else { return nil }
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
                  let finalURL = httpResponse.url,
                  isSafePublicHTTPURL(finalURL),
                  isSameOriginIconTarget(finalURL, targetOriginURL: originURL),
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

    internal nonisolated static func parseRankedIconCandidates(fromHTML html: String, baseURL: URL) -> [URL] {
        guard isSafePublicHTTPURL(baseURL),
              let tagRegex = try? NSRegularExpression(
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
                  isSafePublicHTTPURL(resolvedURL),
                  isSameOriginIconTarget(resolvedURL, targetOriginURL: baseURL)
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

    internal nonisolated static func normalizeRasterIconToPNG(_ data: Data, minimumDimension: Int) -> Data? {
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
