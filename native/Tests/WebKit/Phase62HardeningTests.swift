import AppKit
import Foundation
import Observation
import os
import SwiftUI
import WebKit
import XCTest
@testable import SequoiaBrowser

private final class MockFaviconURLProtocol: URLProtocol {
    private struct State: Sendable {
        var requestedURLs: [URL] = []
        var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?
    }

    private static let state = OSAllocatedUnfairLock<State>(initialState: State())

    static func reset(handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))? = nil) {
        state.withLock { current in
            current.requestedURLs.removeAll()
            current.handler = handler
        }
    }

    static func recordedURLs() -> [URL] {
        state.withLock { $0.requestedURLs }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.state.withLock { current -> (@Sendable (URLRequest) -> (HTTPURLResponse, Data))? in
            current.requestedURLs.append(url)
            return current.handler
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let (response, data) = handler(request)
        if (300...399).contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location"),
           let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL
        {
            var redirectRequest = URLRequest(url: redirectURL)
            redirectRequest.httpMethod = "GET"
            client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class AtomicObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func markChanged() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var didChange: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private struct StubFileUploadChooser: FileUploadChoosing, Sendable {
    let urlsToReturn: [URL]?

    @MainActor
    func chooseFiles(allowsMultipleSelection: Bool, allowsDirectories: Bool) async -> [URL]? {
        urlsToReturn
    }
}

private actor RecordingPhase62Storage: BrowserStorageManaging {
    var saveSessionCallCount = 0
    var updateHistoryTitleCallCount = 0

    var recoveryNotice: DatabaseRecoveryNotice? { nil }
    var availabilityState: StorageAvailabilityState { .ready }

    func loadSessionSnapshot() async throws -> SessionSnapshot? { nil }
    func saveSessionSnapshot(_ snapshot: SessionSnapshot) async throws {
        saveSessionCallCount += 1
    }

    func recordHistoryVisit(spaceID: UUID, url: String, title: String, visitedAt: Date) async throws {}
    func updateHistoryTitle(spaceID: UUID, url: String, title: String) async throws {
        updateHistoryTitleCallCount += 1
    }

    func listRecentHistory(spaceID: UUID, limit: Int) async throws -> [HistoryRecord] { [] }
    func searchHistory(spaceID: UUID, query: String, limit: Int) async throws -> [HistoryRecord] { [] }
    func upsertBookmark(_ bookmark: BookmarkRecord) async throws -> BookmarkRecord { bookmark }
    func deleteBookmark(id: Int64, spaceID: UUID) async throws {}
    func deleteBookmarkByURL(spaceID: UUID, url: String) async throws {}
    func listBookmarks(spaceID: UUID) async throws -> [BookmarkRecord] { [] }
    func listStartFavorites(spaceID: UUID) async throws -> [BookmarkRecord] { [] }
    func saveStartFavorites(spaceID: UUID, slots: [FavoriteSlot]) async throws {}
    func searchBookmarks(spaceID: UUID, query: String, limit: Int) async throws -> [BookmarkRecord] { [] }
    func upsertDownload(_ download: DownloadRecord) async throws {}
    func listDownloads(spaceID: UUID) async throws -> [DownloadRecord] { [] }
    func deleteDownload(id: UUID) async throws {}
    func clearSpaceData(spaceID: UUID, scope: DataClearingScope) async throws {}
    func clearAllNormalData(scope: DataClearingScope) async throws {}
}

@MainActor
final class Phase62HardeningTests: XCTestCase {
    private static let sharedDisposableSpaces = BrowserSpace.makeMultiSpaceDisposableTestSeeds()
    private static let sharedDisposableSpaceIDs = Set(sharedDisposableSpaces.map(\.id))

    private var registriesToCleanup: [WebViewRegistry] = []
    private var enginesToShutdown: [BrowserEngine] = []
    private var disposableSpaceIDsToRemove: [UUID] = []

    override func tearDown() async throws {
        let engines = enginesToShutdown
        enginesToShutdown.removeAll()
        for engine in engines {
            await engine.shutdownAndCloseStorage()
        }
        let registries = registriesToCleanup
        registriesToCleanup.removeAll()
        for registry in registries {
            let nonSharedIDs = registry.trackedPersistentStoreIdentifiers.subtracting(Self.sharedDisposableSpaceIDs)
            for spaceID in nonSharedIDs {
                await registry.removePersistentStore(forSpace: spaceID)
            }
        }
        let extraSpaceIDs = disposableSpaceIDsToRemove
        disposableSpaceIDsToRemove.removeAll()
        if !extraSpaceIDs.isEmpty {
            let cleanupRegistry = WebViewRegistry(
                runtime: RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
            )
            for id in extraSpaceIDs {
                await cleanupRegistry.removePersistentStore(forSpace: id)
            }
        }
        try await super.tearDown()
    }

    private func makeTrackedRegistry(
        runtime: RuntimeEnvironment = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
    ) -> WebViewRegistry {
        let registry = WebViewRegistry(runtime: runtime)
        registriesToCleanup.append(registry)
        return registry
    }

    private func track(_ engine: BrowserEngine) -> BrowserEngine {
        enginesToShutdown.append(engine)
        return engine
    }

    // MARK: - A120: Truthful Video Recovery, Floating Re-Entry vs Inline Fallback, Concurrency & Health States

    func testA120MediaBridgeDecodesExtendedProbeAndUploadFields() {
        let decoded = MediaBridgeCoordinator.decodeCommandResult(
            .success([
                "status": "success",
                "presentationMode": "floating",
                "isPlaying": false,
                "isPaused": true,
                "isSeeking": true,
                "isEnded": false,
                "isLooping": true,
                "readyState": 3,
                "networkState": 2,
                "totalVideoFrames": 120,
                "videoRectValid": true,
                "hasUnsavedChanges": false,
                "hasBeforeUnloadHandler": false,
                "hasActiveUploadOrFileSelection": true,
                "hasActiveRealtimeCaptureOrRTC": true,
                "isActivityProbeComplete": true,
                "hasUncertainActivity": false,
            ] as [String: Any])
        )

        XCTAssertTrue(decoded.isSuccess)
        XCTAssertEqual(decoded.presentationMode, "floating")
        XCTAssertEqual(decoded.isPlaying, false)
        XCTAssertEqual(decoded.isPaused, true)
        XCTAssertEqual(decoded.isSeeking, true)
        XCTAssertEqual(decoded.isEnded, false)
        XCTAssertEqual(decoded.isLooping, true)
        XCTAssertEqual(decoded.readyState, 3)
        XCTAssertEqual(decoded.networkState, 2)
        XCTAssertEqual(decoded.totalVideoFrames, 120)
        XCTAssertEqual(decoded.videoRectValid, true)
        XCTAssertEqual(decoded.hasActiveUploadOrFileSelection, true)
        XCTAssertEqual(decoded.hasActiveRealtimeCaptureOrRTC, true)
        XCTAssertEqual(decoded.isActivityProbeComplete, true)
        XCTAssertEqual(decoded.hasUncertainActivity, false)
    }

    func testA120TruthfulRecoveryFloatingReentryFallbackConcurrencyStaleDocGenAndHealthStates() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        let videoTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/phase61/youtube-watch")!,
            title: "Video Tab"
        )
        registry.existingWebView(for: videoTab.id)?.stopLoading()
        let otherTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/docs")!,
            title: "Docs",
            activate: false,
            isPendingLazyLoad: true
        )

        // Activate floating video cleanly.
        engine.handleValidatedMediaSnapshot(
            WebMediaSnapshot(
                tabID: videoTab.id,
                identity: videoTab.identity,
                documentGeneration: 1,
                origin: "http://127.0.0.1:1",
                title: "Recovered Clip",
                isPlaying: true,
                isMuted: false,
                volume: 0.9,
                currentTime: 12,
                duration: 180,
                hasVideo: true,
                videoWidth: 1280,
                videoHeight: 720,
                isPrimaryCandidate: true,
                isUserInitiated: true,
                hasTrustedMediaIntent: true
            )
        )
        engine.selectTab(id: otherTab.id)
        XCTAssertEqual(engine.floatingVideoPresentation?.sourceTabID, videoTab.id)

        // 1. Floating recovery MUST explicitly execute `.exitFloatingPresentation` -> `.reconcilePresentation`
        //    -> `.enterFloatingPresentation` -> `.probeVideoFrames`, and NEVER claim `visibleFramesVerified == true`!
        var commandsRun: [MediaBridgeCommand] = []
        engine.surfaceAttachmentOverrideForTests = { _ in true }
        engine.recoveryCommandOverride = { command, _ in
            commandsRun.append(command)
            switch command {
            case .exitFloatingPresentation, .reconcilePresentation, .enterFloatingPresentation:
                return MediaBridgeCommandResult(status: .success, videoRectValid: true)
            case .probeVideoFrames:
                return MediaBridgeCommandResult(
                    status: .success,
                    isPlaying: true,
                    videoRectValid: true,
                    isPaused: false,
                    isSeeking: false,
                    isEnded: false,
                    isLooping: false,
                    readyState: 4,
                    networkState: 1
                )
            default:
                return MediaBridgeCommandResult(status: .success)
            }
        }

        let floatingSuccess = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertEqual(
            commandsRun,
            [.exitFloatingPresentation, .reconcilePresentation, .enterFloatingPresentation, .probeVideoFrames]
        )
        XCTAssertTrue(floatingSuccess.succeeded)
        XCTAssertTrue(floatingSuccess.presentationRestored)
        XCTAssertFalse(floatingSuccess.visibleFramesVerified, "Production recovery must never fabricate pixel-verified proof")
        XCTAssertEqual(floatingSuccess.healthState, .playing)
        if case .floating(let session) = floatingSuccess.restoredMode {
            XCTAssertEqual(session.sourceTabID, videoTab.id)
        } else {
            XCTFail("Expected restored .floating mode when floating re-entry succeeded")
        }

        // 2. When floating re-entry FAILS, recovery MUST fall back explicitly to `.inline` and dismiss floating!
        engine.recoveryCommandOverride = { command, _ in
            switch command {
            case .exitFloatingPresentation, .reconcilePresentation:
                return MediaBridgeCommandResult(status: .success, videoRectValid: true)
            case .enterFloatingPresentation:
                return MediaBridgeCommandResult(status: .invalidState, detail: "Cannot re-attach floating", videoRectValid: false)
            case .probeVideoFrames:
                return MediaBridgeCommandResult(
                    status: .success,
                    isPlaying: false,
                    videoRectValid: true,
                    isPaused: true,
                    readyState: 4,
                    networkState: 1
                )
            default:
                return MediaBridgeCommandResult(status: .success)
            }
        }

        let fallbackOutcome = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertTrue(fallbackOutcome.succeeded)
        XCTAssertTrue(fallbackOutcome.presentationRestored)
        XCTAssertFalse(fallbackOutcome.visibleFramesVerified)
        XCTAssertEqual(fallbackOutcome.healthState, .paused)
        XCTAssertEqual(fallbackOutcome.restoredMode, .inline)
        XCTAssertNil(engine.floatingVideoSession, "Failed floating re-entry must dismiss floating rather than lie")
        XCTAssertNil(engine.floatingVideoPresentation)

        // 3. Committed navigation prunes attempt counter for a fresh document!
        let videoWebView = try XCTUnwrap(registry.existingWebView(for: videoTab.id))
        engine.handleDidCommitNavigation(for: videoWebView)

        // 4. Detached surface returns `.surfaceDetached` and `succeeded == false` even if JS reports valid rect.
        engine.surfaceAttachmentOverrideForTests = { _ in false }
        engine.recoveryCommandOverride = { command, _ in
            switch command {
            case .probeVideoFrames:
                return MediaBridgeCommandResult(status: .success, isPlaying: true, videoRectValid: true, readyState: 4)
            default:
                return MediaBridgeCommandResult(status: .success, videoRectValid: true)
            }
        }
        let detachedOutcome = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertFalse(detachedOutcome.succeeded)
        XCTAssertEqual(detachedOutcome.healthState, .surfaceDetached)
        XCTAssertFalse(detachedOutcome.visibleFramesVerified)

        // 5. Honest health state classification across buffering/seeking/ended/looping/unsupported.
        engine.handleDidCommitNavigation(for: videoWebView)
        engine.surfaceAttachmentOverrideForTests = { _ in true }
        engine.recoveryCommandOverride = { command, _ in
            if command == .probeVideoFrames {
                return MediaBridgeCommandResult(
                    status: .success,
                    isPlaying: true,
                    videoRectValid: true,
                    isPaused: false,
                    isSeeking: false,
                    isEnded: false,
                    isLooping: true,
                    readyState: 2,
                    networkState: 2
                )
            }
            return MediaBridgeCommandResult(status: .success, videoRectValid: true)
        }
        let bufferingOutcome = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertEqual(bufferingOutcome.healthState, .buffering)
        XCTAssertTrue(bufferingOutcome.succeeded)

        engine.recoveryCommandOverride = { command, _ in
            if command == .probeVideoFrames {
                return MediaBridgeCommandResult(
                    status: .success,
                    isPlaying: true,
                    videoRectValid: true,
                    isPaused: false,
                    isSeeking: true,
                    isEnded: false,
                    isLooping: false,
                    readyState: 4,
                    networkState: 1
                )
            }
            return MediaBridgeCommandResult(status: .success, videoRectValid: true)
        }
        let seekingOutcome = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertEqual(seekingOutcome.healthState, .seeking)

        // 6. Concurrency guard rejects overlapping recovery on the same tab AND stale docGen aborts cleanly.
        engine.handleDidCommitNavigation(for: videoWebView)
        engine.recoveryCommandOverride = { [weak engine] command, _ in
            if command == .exitFloatingPresentation {
                // Trigger a concurrent recovery attempt while first recovery is suspended!
                let concurrent = await engine?.recoverVideoPresentationDetailed(for: videoTab.id)
                XCTAssertEqual(concurrent?.succeeded, false)
                XCTAssertEqual(concurrent?.healthState, .inconclusive)
                // Now advance documentGeneration to simulate navigation mid-await!
                _ = engine?.mediaBridgeCoordinator.advanceDocumentGeneration(for: videoTab.id)
            }
            return MediaBridgeCommandResult(status: .success, isPlaying: true, videoRectValid: true)
        }
        let staleAbortedOutcome = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertFalse(staleAbortedOutcome.succeeded)
        XCTAssertEqual(staleAbortedOutcome.healthState, .inconclusive)
    }

    // MARK: - A121 & Hotspot #11: Upload/WebRTC Protection, Safe Memory Pressure & Probe Backoff

    func testA121UploadWebRTCProtectionMemoryPressureOffAndProbeBackoff() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let uploadURL = URL(fileURLWithPath: "/tmp/sequoia-synthetic-upload.txt")
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry,
                fileUploadChooser: StubFileUploadChooser(urlsToReturn: [uploadURL])
            )
        )

        let uploadTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "https://upload.example.test/form")!,
            title: "Upload Tab",
            isPendingLazyLoad: true
        )
        let rtcTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "https://call.example.test/room")!,
            title: "WebRTC Tab",
            isPendingLazyLoad: true
        )
        let idleTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "https://idle.example.test/article")!,
            title: "Idle Tab",
            isPendingLazyLoad: true
        )
        let activeTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "https://active.example.test/home")!,
            title: "Active Tab",
            isPendingLazyLoad: true
        )

        // Materialize live WKWebViews with clean local HTML documents (no restricted port-1 network stall)
        // so `webView.isLoading` settles cleanly to `false`.
        let trackedTabs: [(BrowserTab, URL)] = [
            (uploadTab, URL(string: "https://upload.example.test/form")!),
            (rtcTab, URL(string: "https://call.example.test/room")!),
            (idleTab, URL(string: "https://idle.example.test/article")!),
            (activeTab, URL(string: "https://active.example.test/home")!),
        ]
        for (tab, baseURL) in trackedTabs {
            let webView = registry.webView(for: tab, inheritedConfiguration: nil)
            webView.loadHTMLString("<html><body>\(tab.title)</body></html>", baseURL: baseURL)
        }
        let settleDeadline = Date().addingTimeInterval(3.0)
        while Date() < settleDeadline {
            let allSettled = trackedTabs.allSatisfy { tab, _ in
                registry.existingWebView(for: tab.id)?.isLoading == false
            }
            if allSettled { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        for (tab, _) in trackedTabs {
            engine.tabStore.updateTab(id: tab.id) {
                $0.isPendingLazyLoad = false
                $0.isLoading = false
            }
            XCTAssertEqual(registry.existingWebView(for: tab.id)?.isLoading, false)
        }

        // 1. Selecting an upload file via `runOpenPanelWith` marks `.screenCaptureOrUpload` protection!
        let uploadExp = expectation(description: "uploadChooser")
        engine.handleFileUploadRequest(
            for: uploadTab.id,
            allowsMultipleSelection: false,
            allowsDirectories: false,
            completion: OnceCompletion(fallback: nil) { urls in
                XCTAssertEqual(urls, [uploadURL])
                uploadExp.fulfill()
            }
        )
        await fulfillment(of: [uploadExp], timeout: 2.0)

        let now = Date()
        let past = now.addingTimeInterval(-3600)
        for tab in engine.tabs {
            engine.tabStore.updateTab(id: tab.id) { $0.lastActiveAt = past }
        }

        let evals = engine.evaluateTabHibernation(
            now: now,
            autoEvictionEnabled: true,
            verifiedIdleTabs: Set(engine.tabs.map(\.id))
        )
        let uploadEval = evals.first(where: { $0.tabID == uploadTab.id })
        XCTAssertEqual(uploadEval?.isEligibleForEviction, false)
        XCTAssertTrue(uploadEval?.protectionReasons.contains(.screenCaptureOrUpload) == true)

        // 2. Default `.off` threshold -> `handleSystemMemoryPressureSafely()` is a complete no-op!
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .off)
        engine.hibernationProbeOverride = { tabID in
            if tabID == rtcTab.id {
                return MediaBridgeCommandResult(
                    status: .success,
                    hasUnsavedChanges: false,
                    hasBeforeUnloadHandler: false,
                    hasActiveUploadOrFileSelection: false,
                    hasActiveRealtimeCaptureOrRTC: true,
                    isActivityProbeComplete: true,
                    hasUncertainActivity: false
                )
            }
            return MediaBridgeCommandResult(
                status: .success,
                hasUnsavedChanges: false,
                hasBeforeUnloadHandler: false,
                hasActiveUploadOrFileSelection: false,
                hasActiveRealtimeCaptureOrRTC: false,
                isActivityProbeComplete: true,
                hasUncertainActivity: false
            )
        }
        let offEvicted = await engine.handleSystemMemoryPressureSafely(now: now)
        XCTAssertTrue(offEvicted.isEmpty, "Memory pressure must NOT evict when hibernation threshold is .off")
        XCTAssertNotNil(registry.existingWebView(for: idleTab.id))

        // 3. When enabled (`.fifteenMinutes`), `handleSystemMemoryPressureSafely()` evicts ONLY `idleTab`,
        //    protecting both `uploadTab` (file selection) and `rtcTab` (probe returned active WebRTC)!
        engine.updateTabHibernationThreshold(.fifteenMinutes)
        let onEvicted = await engine.handleSystemMemoryPressureSafely(now: now)
        XCTAssertEqual(onEvicted, [idleTab.id])
        XCTAssertNil(registry.existingWebView(for: idleTab.id))
        XCTAssertNotNil(registry.existingWebView(for: uploadTab.id), "Upload tab must remain protected")
        XCTAssertNotNil(registry.existingWebView(for: rtcTab.id), "WebRTC tab must remain protected")

        // 4. Committed navigation clears `tabsWithActiveFileSelectionOrUpload` for `uploadTab`.
        let uploadWebView = try XCTUnwrap(registry.existingWebView(for: uploadTab.id))
        engine.handleDidCommitNavigation(for: uploadWebView)
        let evalsAfterCommit = engine.evaluateTabHibernation(
            now: now,
            autoEvictionEnabled: true,
            verifiedIdleTabs: [uploadTab.id]
        )
        let uploadEvalAfterCommit = evalsAfterCommit.first(where: { $0.tabID == uploadTab.id })
        XCTAssertFalse(uploadEvalAfterCommit?.protectionReasons.contains(.screenCaptureOrUpload) == true)

        // 5. Hotspot #11 exponential probe failure backoff: 5m -> 15m -> skip until navigated!
        let docGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: uploadTab.id)
        XCTAssertFalse(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: docGen, now: now))

        engine.recordHibernationProbeFailure(for: uploadTab.id, documentGeneration: docGen, now: now)
        XCTAssertTrue(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: docGen, now: now.addingTimeInterval(4 * 60)))
        XCTAssertFalse(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: docGen, now: now.addingTimeInterval(6 * 60)))

        engine.recordHibernationProbeFailure(for: uploadTab.id, documentGeneration: docGen, now: now)
        XCTAssertTrue(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: docGen, now: now.addingTimeInterval(14 * 60)))
        XCTAssertFalse(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: docGen, now: now.addingTimeInterval(16 * 60)))

        engine.recordHibernationProbeFailure(for: uploadTab.id, documentGeneration: docGen, now: now)
        XCTAssertTrue(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: docGen, now: now.addingTimeInterval(86_400)))

        // Backoff is pruned when a new document commits.
        engine.handleDidCommitNavigation(for: uploadWebView)
        let newDocGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: uploadTab.id)
        XCTAssertFalse(engine.shouldSkipHibernationProbeDueToBackoff(for: uploadTab.id, documentGeneration: newDocGen, now: now))
    }

    // MARK: - A122: Provisional Navigation Failure Preserves Dirty Form & Stale Generation Ignored

    func testA122ProvisionalNavigationFailurePreservesDirtyFormAndStaleDocGenIgnored() throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        let editorTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/editor")!,
            title: "Editor"
        )
        let webView = try XCTUnwrap(registry.existingWebView(for: editorTab.id))
        webView.stopLoading()

        // Mark form dirty at current document generation.
        let currentGen = engine.mediaBridgeCoordinator.advanceDocumentGeneration(for: editorTab.id)
        engine.handleDirtyFormState(
            TabDirtyFormState(hasUnsavedChanges: true, hasBeforeUnloadHandler: false),
            for: editorTab.id,
            documentGeneration: currentGen
        )
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges)
        XCTAssertEqual(engine.dirtyTabIDs(inSpaceID: engSpace), [editorTab.id])

        // 1. Provisional navigation start & provisional failure MUST NOT clear dirty-form protection!
        engine.handleDidStartProvisionalNavigation(for: webView)
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges)
        XCTAssertEqual(engine.dirtyTabIDs(inSpaceID: engSpace), [editorTab.id])

        let offlineError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [NSLocalizedDescriptionKey: "Offline"]
        )
        engine.handleNavigationFailure(for: webView, error: offlineError)
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges, "Failed provisional navigation must preserve dirty form")
        XCTAssertEqual(engine.dirtyTabIDs(inSpaceID: engSpace), [editorTab.id])

        // 2. Same-document hash/SPA URL updates (no `didCommit`) preserve dirty-form protection (A142).
        engine.tabStore.updateTab(id: editorTab.id) {
            $0.url = URL(string: "http://127.0.0.1:1/editor#section-2")!
        }
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges, "Same-document hash update must preserve dirty form")
        XCTAssertEqual(engine.dirtyTabIDs(inSpaceID: engSpace), [editorTab.id])

        // 3. Stale dirtyForm update from an older documentGeneration is ignored!
        let newerGen = engine.mediaBridgeCoordinator.advanceDocumentGeneration(for: editorTab.id)
        XCTAssertGreaterThan(newerGen, currentGen)
        engine.handleDirtyFormState(
            TabDirtyFormState(hasUnsavedChanges: false, hasBeforeUnloadHandler: false),
            for: editorTab.id,
            documentGeneration: currentGen
        )
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges, "Stale documentGeneration must not overwrite dirty state")

        // 4. Committed navigation to a new document DOES clear dirty form cleanly!
        engine.handleDidCommitNavigation(for: webView)
        XCTAssertFalse(engine.hasAnyTabWithUnsavedChanges)
        XCTAssertTrue(engine.dirtyTabIDs(inSpaceID: engSpace).isEmpty)
    }

    // MARK: - A127: Battery Hotspots (#3, #4, #8, #9-engine, #10)

    func testA127BatteryHotspotsTabStoreEqualityFloatingSplitPiPParkingSessionDedupAndDownloadThrottle() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let storage = RecordingPhase62Storage()
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry,
                storage: storage
            )
        )

        // Hotspot #8: TabStore.updateTab no-op mutation must NOT invalidate `@Observable` observers!
        let activeID = engine.activeTabID
        let tabStoreFlag = AtomicObservationFlag()
        withObservationTracking {
            _ = engine.tabStore.tabs
        } onChange: {
            tabStoreFlag.markChanged()
        }
        engine.tabStore.updateTab(id: activeID) { tab in
            tab.title = tab.title // identical value
        }
        XCTAssertFalse(tabStoreFlag.didChange, "No-op TabStore.updateTab must not trigger SwiftUI invalidation")

        // Hotspot #9-engine: `selectTab(id: activeTabID)` is a no-op (zero `onSessionChanged`).
        var sessionNotifications = 0
        engine.onSessionChanged = { sessionNotifications += 1 }
        engine.selectTab(id: activeID)
        XCTAssertEqual(sessionNotifications, 0, "Selecting the already-active tab must be a no-op")

        // Hotspot #9-engine: Structural session snapshot dedup skips redundant saves when only `lastActiveAt` changes!
        await engine.persistSessionNow()
        let savesAfterFirst = await storage.saveSessionCallCount
        XCTAssertEqual(savesAfterFirst, 1)

        engine.tabStore.updateTab(id: activeID) { $0.lastActiveAt = Date().addingTimeInterval(120) }
        await engine.persistSessionNow()
        let savesAfterTimestampChurn = await storage.saveSessionCallCount
        XCTAssertEqual(savesAfterTimestampChurn, 1, "Pure lastActiveAt churn must not trigger redundant SQLite session write")

        // Hotspot #3: 1 Hz floating video progress ticks update `floatingVideoPlaybackState` WITHOUT invalidating
        // `floatingVideoPresentation` or `videoPresentationMode`!
        let videoTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/phase61/youtube-watch")!,
            title: "Battery Video"
        )
        registry.existingWebView(for: videoTab.id)?.stopLoading()
        let otherTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/other")!,
            title: "Other",
            activate: false,
            isPendingLazyLoad: true
        )

        engine.handleValidatedMediaSnapshot(
            WebMediaSnapshot(
                tabID: videoTab.id,
                identity: videoTab.identity,
                documentGeneration: 1,
                origin: "http://127.0.0.1:1",
                title: "Battery Video",
                isPlaying: true,
                isMuted: false,
                volume: 0.8,
                currentTime: 10.0,
                duration: 120.0,
                hasVideo: true,
                videoWidth: 1280,
                videoHeight: 720,
                isPrimaryCandidate: true,
                isUserInitiated: true,
                hasTrustedMediaIntent: true
            )
        )
        engine.selectTab(id: otherTab.id)
        XCTAssertEqual(engine.floatingVideoPresentation?.sourceTabID, videoTab.id)
        XCTAssertEqual(engine.floatingVideoPlaybackState.currentTime, 10.0, accuracy: 0.01)

        let structuralFlag = AtomicObservationFlag()
        withObservationTracking {
            _ = engine.floatingVideoPresentation
            _ = engine.videoPresentationMode
        } onChange: {
            structuralFlag.markChanged()
        }

        // Emit 3 volatile 1 Hz progress ticks (same structural identity & aspect ratio).
        for second in [11.0, 12.0, 13.0] {
            engine.handleValidatedMediaSnapshot(
                WebMediaSnapshot(
                    tabID: videoTab.id,
                    identity: videoTab.identity,
                    documentGeneration: 1,
                    origin: "http://127.0.0.1:1",
                    title: "Battery Video",
                    isPlaying: true,
                    isMuted: false,
                    volume: 0.8,
                    currentTime: second,
                    duration: 120.0,
                    hasVideo: true,
                    videoWidth: 1280,
                    videoHeight: 720,
                    isPrimaryCandidate: true,
                    isUserInitiated: true,
                    hasTrustedMediaIntent: true
                )
            )
        }
        XCTAssertFalse(structuralFlag.didChange, "1 Hz playback ticks must NOT invalidate floatingVideoPresentation or videoPresentationMode")
        XCTAssertEqual(engine.floatingVideoPlaybackState.currentTime, 13.0, accuracy: 0.01)
        XCTAssertEqual(engine.floatingVideoSession?.currentTime ?? 0, 13.0, accuracy: 0.01)

        // Hotspot #4: Compact `160x90` background System PiP parking in `WebViewStageNSView`.
        let stage = WebViewStageNSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let pipView = try XCTUnwrap(registry.existingWebView(for: videoTab.id))
        stage.syncStage(
            activeWebView: nil,
            isActiveWebViewVisible: false,
            floatingWebView: nil,
            floatingFrame: nil,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: false,
            backgroundPiPWebView: pipView
        )
        XCTAssertEqual(pipView.frame.width, 160, accuracy: 0.5)
        XCTAssertEqual(pipView.frame.height, 90, accuracy: 0.5)
        XCTAssertFalse(pipView.isHidden)
        XCTAssertLessThanOrEqual(pipView.alphaValue, 0.01)
        stage.dismantleAllNonFullscreenViews()

        // Hotspot #10: `DownloadManager` 4 Hz / 1% throttle + stored `hasActiveDownloads` / `hasAnyDownloads` flags!
        let dm = DownloadManager(storage: storage, runtime: runtime)
        XCTAssertFalse(dm.hasAnyDownloads)
        XCTAssertFalse(dm.hasActiveDownloads)

        let dlID = dm.registerDownload(
            wkDownload: nil,
            identity: .space(engSpace),
            sourceOrigin: "https://downloads.example.test",
            initialFilename: "archive.zip"
        )
        XCTAssertTrue(dm.hasAnyDownloads)
        XCTAssertTrue(dm.hasActiveDownloads)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // First update emits immediately (boundary).
        dm.updateProgress(for: dlID, receivedBytes: 1_000, totalBytes: 1_000_000, now: t0)
        XCTAssertEqual(dm.downloads.first?.receivedBytes, 1_000)

        // Sub-250ms & sub-1% update is throttled (no mutation!).
        dm.updateProgress(for: dlID, receivedBytes: 2_000, totalBytes: 1_000_000, now: t0.addingTimeInterval(0.05))
        XCTAssertEqual(dm.downloads.first?.receivedBytes, 1_000, "Sub-250ms / sub-1% download progress must be throttled")

        // >= 1% delta emits immediately even within 250ms.
        dm.updateProgress(for: dlID, receivedBytes: 20_000, totalBytes: 1_000_000, now: t0.addingTimeInterval(0.10))
        XCTAssertEqual(dm.downloads.first?.receivedBytes, 20_000)

        // >= 250ms elapsed emits even for < 1% delta.
        dm.updateProgress(for: dlID, receivedBytes: 21_000, totalBytes: 1_000_000, now: t0.addingTimeInterval(0.40))
        XCTAssertEqual(dm.downloads.first?.receivedBytes, 21_000)

        // 100% completion boundary always emits immediately.
        dm.updateProgress(for: dlID, receivedBytes: 1_000_000, totalBytes: 1_000_000, now: t0.addingTimeInterval(0.41))
        XCTAssertEqual(dm.downloads.first?.receivedBytes, 1_000_000)

        dm.cancelDownload(id: dlID)
        XCTAssertFalse(dm.hasActiveDownloads)
        XCTAssertTrue(dm.hasAnyDownloads)
    }

    // MARK: - A128: WKUIDelegate Exact Swift 6 Conformance & Single Resolution

    func testA128WKUIDelegateConformanceAndSingleDialogResolution() throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        let tab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/ui-delegate")!,
            title: "UI Delegate"
        )
        let webView = try XCTUnwrap(registry.existingWebView(for: tab.id))
        webView.stopLoading()

        let uiDelegate = try XCTUnwrap(webView.uiDelegate as? NSObject)
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webView(_:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:))))
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webView(_:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:))))
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webView(_:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:))))
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webView(_:requestMediaCapturePermissionFor:initiatedByFrame:type:decisionHandler:))))
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webView(_:runOpenPanelWith:initiatedByFrame:completionHandler:))))
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webView(_:createWebViewWith:for:windowFeatures:))))
        XCTAssertTrue(uiDelegate.responds(to: #selector(WKUIDelegate.webViewDidClose(_:))))

        // OnceCompletion strictly resolves once even across repeated complete/cancel calls.
        var resolutionCount = 0
        var resolvedValue: Bool?
        let once = OnceCompletion<Bool>(fallback: false) { value in
            resolutionCount += 1
            resolvedValue = value
        }
        once.complete(with: true)
        once.complete(with: false)
        once.cancel()
        XCTAssertEqual(resolutionCount, 1)
        XCTAssertEqual(resolvedValue, true)

        // Pending media permission prompt cancels strictly once on committed navigation!
        var permissionCallCount = 0
        var permissionDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: tab.id,
            originString: "https://meet.example.test",
            resource: .camera,
            completion: OnceCompletion(fallback: .deny) { decision in
                permissionCallCount += 1
                permissionDecision = decision
            }
        )
        XCTAssertNotNil(engine.pendingMediaPermissionPrompt)
        engine.handleDidCommitNavigation(for: webView)
        XCTAssertNil(engine.pendingMediaPermissionPrompt)
        XCTAssertEqual(permissionCallCount, 1)
        XCTAssertEqual(permissionDecision, .deny)

        // Pending media permission prompt cancels strictly once on user reload (A128 — never deadlocks navigation)!
        var reloadCancelCount = 0
        engine.evaluateMediaCapturePermissionRequest(
            tabID: tab.id,
            originString: "https://meet.example.test",
            resource: .microphone,
            completion: OnceCompletion(fallback: .deny) { decision in
                reloadCancelCount += 1
                XCTAssertEqual(decision, .deny)
            }
        )
        XCTAssertNotNil(engine.pendingMediaPermissionPrompt)
        engine.reload()
        webView.stopLoading()
        XCTAssertNil(engine.pendingMediaPermissionPrompt)
        XCTAssertEqual(reloadCancelCount, 1)

        // Subsequent tab close does NOT double-invoke the already-cancelled completion.
        engine.closeTab(id: tab.id)
        XCTAssertEqual(permissionCallCount, 1)
        XCTAssertEqual(reloadCancelCount, 1)
    }

    // MARK: - A131: Release & Isolated Persistent Profile Fixture-Hook Isolation

    func testA131FixtureHooksAndLoopbackYouTubeAllowlistAreStrictlyTestOnly() throws {
        let rawScript = "/* media-bridge */"
        let prodSource = MediaBridgeCoordinator.preparedBridgeScriptSource(
            rawSource: rawScript,
            allowFixtureHooks: false
        )
        XCTAssertFalse(prodSource.contains("__sequoiaAllowFixtureHooks"))

        let testSource = MediaBridgeCoordinator.preparedBridgeScriptSource(
            rawSource: rawScript,
            allowFixtureHooks: true
        )
        XCTAssertTrue(testSource.contains("globalThis.__sequoiaAllowFixtureHooks = true;"))

        // `.isolatedPersistentProfile` preserves its directory on termination while `.isolatedProfile` cleans up.
        let persistentMode = RuntimeMode.isolatedPersistentProfile(profileKey: "phase62-audit")
        XCTAssertFalse(persistentMode.shouldCleanupDirectoryOnTermination)
        XCTAssertTrue(RuntimeMode.isolatedProfile(sessionID: UUID()).shouldCleanupDirectoryOnTermination)
        XCTAssertFalse(RuntimeMode.standard.shouldCleanupDirectoryOnTermination)

        // Non-test runtimes (`.isolatedProfile`, `.isolatedPersistentProfile`) MUST NOT enable fixture hooks
        // OR loopback YouTube floating allowlists!
        for mode in [
            RuntimeMode.isolatedProfile(sessionID: UUID()),
            RuntimeMode.isolatedPersistentProfile(profileKey: "phase62-non-test"),
        ] {
            let runtime = RuntimeEnvironment(mode: mode, identity: .expected)
            XCTAssertFalse(runtime.isRunningTests)
            let registry = makeTrackedRegistry(runtime: runtime)
            let spaces = Self.sharedDisposableSpaces
            let engSpace = spaces[0].id
            let engine = track(
                BrowserEngine(
                    runtime: runtime,
                    tabStore: TabStore(spaces: spaces),
                    registry: registry
                )
            )
            XCTAssertFalse(engine.mediaBridgeCoordinator.allowFixtureHooks)

            let loopbackVideoTab = engine.openNewTab(
                in: .space(engSpace),
                url: URL(string: "http://127.0.0.1:1/phase61/youtube-watch")!,
                title: "Loopback Fixture"
            )
            let webView = try XCTUnwrap(registry.existingWebView(for: loopbackVideoTab.id))
            webView.stopLoading()
            let scripts = webView.configuration.userContentController.userScripts
            XCTAssertTrue(
                scripts.allSatisfy { !$0.source.contains("__sequoiaAllowFixtureHooks = true") },
                "Non-test runtime must never inject __sequoiaAllowFixtureHooks = true into WKUserScript"
            )
            XCTAssertTrue(
                scripts.allSatisfy { !$0.source.hasPrefix("globalThis.__sequoiaAllowFixtureHooks = true;") },
                "Non-test runtime must never prepend fixture hook enablement to WKUserScript"
            )

            let otherTab = engine.openNewTab(
                in: .space(engSpace),
                url: URL(string: "http://127.0.0.1:1/other")!,
                title: "Other",
                activate: false,
                isPendingLazyLoad: true
            )
            engine.handleValidatedMediaSnapshot(
                WebMediaSnapshot(
                    tabID: loopbackVideoTab.id,
                    identity: loopbackVideoTab.identity,
                    documentGeneration: 1,
                    origin: "http://127.0.0.1:1",
                    title: "Loopback Fixture",
                    isPlaying: true,
                    isMuted: false,
                    volume: 0.9,
                    currentTime: 5,
                    duration: 120,
                    hasVideo: true,
                    videoWidth: 1280,
                    videoHeight: 720,
                    isPrimaryCandidate: true,
                    isUserInitiated: true,
                    hasTrustedMediaIntent: true
                )
            )
            engine.selectTab(id: otherTab.id)
            XCTAssertNil(
                engine.floatingVideoSession,
                "Non-test runtime must never allow loopback YouTube fixture URLs under .youtubeOnly"
            )
        }

        // Hosted test runtime DOES enable fixture hooks explicitly.
        let testRuntime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let testRegistry = makeTrackedRegistry(runtime: testRuntime)
        let testSpaces = Self.sharedDisposableSpaces
        let testEngine = track(
            BrowserEngine(
                runtime: testRuntime,
                tabStore: TabStore(spaces: testSpaces),
                registry: testRegistry
            )
        )
        XCTAssertTrue(testEngine.mediaBridgeCoordinator.allowFixtureHooks)
        let testTab = testEngine.openNewTab(
            in: .space(testSpaces[0].id),
            url: URL(string: "http://127.0.0.1:1/phase61/youtube-watch")!,
            title: "Hosted Test"
        )
        let testWebView = try XCTUnwrap(testRegistry.existingWebView(for: testTab.id))
        testWebView.stopLoading()
        let testScripts = testWebView.configuration.userContentController.userScripts
        if !testScripts.isEmpty {
            XCTAssertTrue(
                testScripts.contains { $0.source.contains("globalThis.__sequoiaAllowFixtureHooks = true;") },
                "Hosted test runtime should prepend fixture hook enablement to media-bridge WKUserScript"
            )
        }
    }

    // MARK: - A124: Persistent HttpOnly Cookie Survival Across WKWebsiteDataStore Teardown & Recreation

    func testA124HttpOnlyCookiePersistenceAcrossDataStoreDeallocation() async throws {
        let spaceAID = UUID()
        let spaceBID = UUID()
        disposableSpaceIDsToRemove.append(contentsOf: [spaceAID, spaceBID])
        let profileKey = "a124-unit-\(spaceAID.uuidString.prefix(8))"
        let cookieName = "sequoia_p62_unit_auth"
        let cookieValue = "unit_token_persists_ok"
        let cookie = try XCTUnwrap(
            HTTPCookie(properties: [
                .domain: "example.test",
                .path: "/",
                .name: cookieName,
                .value: cookieValue,
                .expires: Date().addingTimeInterval(86_400),
                HTTPCookiePropertyKey("HttpOnly"): "TRUE",
            ])
        )

        let libraryDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        let cookieFile = libraryDir
            .appendingPathComponent("WebKit/WebsiteDataStore", isDirectory: true)
            .appendingPathComponent(spaceAID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("Cookies/Cookies.binarycookies")

        // Cycle 1: set HttpOnly cookie in Space A, verify Space B isolation, flush to disk, and deallocate registry1.
        do {
            let runtime1 = RuntimeEnvironment(
                mode: .isolatedPersistentProfile(profileKey: profileKey),
                identity: .expected
            )
            let registry1 = WebViewRegistry(runtime: runtime1)
            let storeA1 = registry1.dataStore(for: .space(spaceAID))
            let storeB1 = registry1.dataStore(for: .space(spaceBID))

            await storeA1.httpCookieStore.setCookie(cookie)
            let cookiesA1 = await storeA1.httpCookieStore.allCookies()
            XCTAssertTrue(cookiesA1.contains(where: { $0.name == cookieName && $0.value == cookieValue }))
            let cookiesB1 = await storeB1.httpCookieStore.allCookies()
            XCTAssertTrue(cookiesB1.isEmpty, "Space B must never inherit Space A cookies")

            await registry1.flushPersistentStoresForTermination()

            // Verify real on-disk Cookies.binarycookies flush occurred for cross-process macOS relaunch survival,
            // polling briefly for WebKit's asynchronous NetworkProcess disk write under heavy test-suite load.
            let expectedCookieBytes = Data(cookieValue.utf8)
            var flushedBytes: Data?
            let flushDeadline = Date().addingTimeInterval(2.5)
            while Date() < flushDeadline {
                if let candidate = try? Data(contentsOf: cookieFile),
                   candidate.count > 32,
                   candidate.range(of: expectedCookieBytes) != nil
                {
                    flushedBytes = candidate
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let diskBytes: Data
            do {
                diskBytes = try flushedBytes ?? Data(contentsOf: cookieFile)
            } catch {
                await registry1.removePersistentStore(forSpace: spaceAID)
                await registry1.removePersistentStore(forSpace: spaceBID)
                throw error
            }
            XCTAssertGreaterThan(diskBytes.count, 32)
            XCTAssertNotNil(
                diskBytes.range(of: expectedCookieBytes),
                "flushPersistentStoresForTermination() must flush persistent cookie bytes to Cookies.binarycookies on disk"
            )
        }

        // Cycle 2: fresh WebViewRegistry against same Space UUIDs proves cookie survives restart, then clear wipes cleanly.
        do {
            let runtime2 = RuntimeEnvironment(
                mode: .isolatedPersistentProfile(profileKey: profileKey),
                identity: .expected
            )
            let registry2 = WebViewRegistry(runtime: runtime2)
            let storeA2 = registry2.dataStore(for: .space(spaceAID))
            let storeB2 = registry2.dataStore(for: .space(spaceBID))

            let restoredA2 = await storeA2.httpCookieStore.allCookies()
            XCTAssertTrue(
                restoredA2.contains(where: { $0.name == cookieName && $0.value == cookieValue }),
                "A124: Persistent cookie must survive registry teardown & recreation"
            )
            let restoredB2 = await storeB2.httpCookieStore.allCookies()
            XCTAssertTrue(restoredB2.isEmpty)

            // Explicit site-data clear wipes cookies cleanly.
            await registry2.clearWebsiteData(for: .space(spaceAID))
            let afterClear = await storeA2.httpCookieStore.allCookies()
            XCTAssertTrue(afterClear.isEmpty, "clearWebsiteData must wipe cookies completely")

            await registry2.removePersistentStore(forSpace: spaceAID)
            await registry2.removePersistentStore(forSpace: spaceBID)
        }
    }

    // MARK: - A133: SwiftUI ViewGraph Wrappers Never Strongly Retain Closed WKWebViews

    func testA133WebViewStageViewAndHostViewDoNotStronglyRetainClosedWebViews() {
        weak var weakWebView: WKWebView?
        var hostView: WebViewHostView?
        var stageView: WebViewStageView?

        autoreleasepool {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
            weakWebView = webView

            hostView = WebViewHostView(webView: webView, preserveFocusOnAttach: true)
            stageView = WebViewStageView(
                activeWebView: webView,
                isActiveWebViewVisible: true,
                floatingWebView: webView,
                floatingFrame: CGRect(x: 10, y: 10, width: 320, height: 180),
                floatingCornerRadius: 12,
                floatingAllowsHitTesting: false,
                backgroundPiPWebView: webView
            )

            XCTAssertTrue(hostView?.webView === webView)
            XCTAssertTrue(stageView?.activeWebView === webView)
            XCTAssertTrue(stageView?.floatingWebView === webView)
            XCTAssertTrue(stageView?.backgroundPiPWebView === webView)
        }

        // Even while SwiftUI representable structs remain cached in memory, the closed WKWebView must deallocate.
        XCTAssertNil(weakWebView, "WebViewHostView and WebViewStageView must never strongly retain a closed WKWebView (A133)")
        XCTAssertNil(hostView?.webView)
        XCTAssertNil(stageView?.activeWebView)
        XCTAssertNil(stageView?.floatingWebView)
        XCTAssertNil(stageView?.backgroundPiPWebView)
    }

    private func drainRunLoopSync(_ seconds: TimeInterval) {
        autoreleasepool {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
    }

    func testA134WindowMountedClosedWebViewsAndMediaBridgeCancellationReleaseCleanly() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )
        let music = MusicController(runtime: runtime, commandDispatcher: engine, enableSystemNowPlaying: false)
        let host = NSHostingView(
            rootView: BrowserShellView(
                engine: engine,
                isCommandPalettePresented: .constant(false),
                commandPaletteOpensInNewTab: .constant(false),
                isSettingsPresented: .constant(false),
                musicController: music,
                addressFocusRequestID: UUID()
            )
        )
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 680)
        let window = NSWindow(
            contentRect: NSRect(x: -2600, y: -2600, width: 1000, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        defer {
            music.shutdown()
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }

        // Open 3 tabs so 2 go background and 1 stays foreground; also set window.initialFirstResponder to the foreground WKWebView.
        var tabIDs: [UUID] = []
        var weakRefs: [() -> WKWebView?] = []
        for idx in 0..<3 {
            let tab = engine.openNewTab(
                in: .space(spaces[0].id),
                url: URL(string: "https://a134-\(idx).example.test/")!,
                title: "Tab \(idx)",
                isPendingLazyLoad: true
            )
            tabIDs.append(tab.id)
            let wv = registry.webView(for: tab, inheritedConfiguration: nil)
            wv.loadHTMLString("<html><body><h1>Tab \(idx)</h1></body></html>", baseURL: tab.url)
            engine.tabStore.updateTab(id: tab.id) { $0.isPendingLazyLoad = false }
            XCTAssertFalse(engine.mediaBridgeCoordinator.hadMediaActivity(for: tab.id))
            if idx == 2 {
                window.initialFirstResponder = wv
                window.makeFirstResponder(wv)
            }
            weakRefs.append { [weak wv] in wv }

            host.needsLayout = true
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            drainRunLoopSync(0.04)
        }

        // Verify media activity flag tracks media tabs cleanly and clears on close.
        let mediaTabID = tabIDs[1]
        engine.handleValidatedMediaSnapshot(
            WebMediaSnapshot(
                tabID: mediaTabID,
                identity: .space(spaces[0].id),
                documentGeneration: max(1, engine.mediaBridgeCoordinator.currentDocumentGeneration(for: mediaTabID)),
                origin: "https://a134-1.example.test",
                title: "Clip",
                isPlaying: true,
                isMuted: false,
                volume: 0.8,
                currentTime: 2,
                duration: 60,
                hasVideo: true,
                videoWidth: 640,
                videoHeight: 360,
                isPrimaryCandidate: true,
                isUserInitiated: true,
                hasTrustedMediaIntent: true
            )
        )
        XCTAssertTrue(engine.mediaBridgeCoordinator.hadMediaActivity(for: mediaTabID))
        XCTAssertFalse(engine.mediaBridgeCoordinator.hadMediaActivity(for: tabIDs[0]))

        // Verify cancelling an in-flight MediaBridgeCoordinator.dispatchAsync resolves immediately with .expiredDocument.
        if let mediaWV = registry.existingWebView(for: mediaTabID) {
            let start = Date()
            let dispatchTask = Task { @MainActor in
                await engine.mediaBridgeCoordinator.dispatchAsync(
                    .probeVideoFrames,
                    to: mediaWV,
                    expectedTabID: mediaTabID,
                    expectedDocumentGeneration: engine.mediaBridgeCoordinator.currentDocumentGeneration(for: mediaTabID),
                    timeoutSeconds: 3.0
                )
            }
            dispatchTask.cancel()
            let cancelledResult = await dispatchTask.value
            XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "Cancelled dispatchAsync must return immediately without waiting for timeout")
            XCTAssertTrue(
                cancelledResult.status == .expiredDocument || cancelledResult.status == .unavailableMedia || cancelledResult.isSuccess,
                "Unexpected status after immediate cancellation: \(cancelledResult.status)"
            )
        }

        try? await Task.sleep(for: .milliseconds(150))

        // Close all 3 tabs while `window` + `host` remain mounted!
        autoreleasepool {
            for id in tabIDs {
                engine.closeTab(id: id)
            }
        }
        XCTAssertNil(window.initialFirstResponder, "Closing active WKWebView must clear window.initialFirstResponder (A134)")
        XCTAssertFalse(engine.mediaBridgeCoordinator.hadMediaActivity(for: mediaTabID))

        for _ in 0..<25 {
            autoreleasepool {
                window.makeFirstResponder(nil)
                window.recalculateKeyViewLoop()
                host.needsLayout = true
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                NSApp.updateWindows()
                CATransaction.flush()
            }
            drainRunLoopSync(0.03)
            try? await Task.sleep(for: .milliseconds(25))
            if weakRefs.allSatisfy({ $0() == nil }) {
                break
            }
        }

        let leakedWhileMounted = weakRefs.filter { $0() != nil }.count
        XCTAssertEqual(leakedWhileMounted, 0, "All closed WKWebViews must deallocate while window stays mounted (A134)")
    }

    // MARK: - A136: Dismissing Unavailable Video Recovery Banner Resets Presentation Mode

    func testA136DismissFloatingVideoStatusNoticeResetsUnavailableModeToInline() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        let videoTab = engine.openNewTab(
            in: .space(spaces[0].id),
            url: URL(string: "https://video.example.test/watch")!,
            title: "Video",
            isPendingLazyLoad: true
        )
        let webView = registry.webView(for: videoTab, inheritedConfiguration: nil)
        webView.loadHTMLString("<html><body>video</body></html>", baseURL: videoTab.url)
        engine.tabStore.updateTab(id: videoTab.id) { $0.isPendingLazyLoad = false }

        // Force recovery failure so videoPresentationMode transitions to `.unavailable` with a user-visible notice.
        engine.surfaceAttachmentOverrideForTests = { _ in false }
        engine.recoveryCommandOverride = { _, _ in
            MediaBridgeCommandResult(status: .unavailableMedia, detail: "Simulated recovery failure")
        }
        let outcome = await engine.recoverVideoPresentationDetailed(for: videoTab.id)
        XCTAssertFalse(outcome.succeeded)
        if case .unavailable(let ownerID, _) = engine.videoPresentationMode {
            XCTAssertEqual(ownerID, videoTab.id)
        } else {
            XCTFail("Expected .unavailable presentation mode after failed recovery, got \(engine.videoPresentationMode)")
        }
        XCTAssertNotNil(engine.floatingVideoStatusNotice)

        // Clicking X Dismiss must clear BOTH the status notice AND `.unavailable` so the banner does not stay stuck!
        engine.dismissFloatingVideoStatusNotice()
        XCTAssertNil(engine.floatingVideoStatusNotice)
        XCTAssertEqual(engine.videoPresentationMode, .inline)
    }

    // MARK: - A137: Profile Key Sanitization Rejects Dot-Only, Dot-Prefixed, and Dot-Suffixed Keys

    func testA137SanitizeProfileKeyRejectsDotEdgeCasesAndAllowsValidKeys() {
        XCTAssertNil(RuntimeMode.sanitizeProfileKey("."))
        XCTAssertNil(RuntimeMode.sanitizeProfileKey(".."))
        XCTAssertNil(RuntimeMode.sanitizeProfileKey(".hidden"))
        XCTAssertNil(RuntimeMode.sanitizeProfileKey("bad."))
        XCTAssertNil(RuntimeMode.sanitizeProfileKey("   .   "))
        XCTAssertEqual(RuntimeMode.sanitizeProfileKey("valid-key_1.2"), "valid-key_1.2")
    }

    // MARK: - A138: Repeated Layout/Tab/Space Cycling Never Retains Inactive Closed WKWebViews on Mounted Window

    func testA138RepeatedLayoutTabAndSpaceCyclingReleasesAllClosedWebViewsWhileWindowMounted() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let primarySpaceID = spaces[0].id
        let secondarySpaceID = spaces[1].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces, activeSpaceID: primarySpaceID),
                registry: registry
            )
        )
        let music = MusicController(runtime: runtime, commandDispatcher: engine, enableSystemNowPlaying: false)
        let host = NSHostingView(
            rootView: BrowserShellView(
                engine: engine,
                isCommandPalettePresented: .constant(false),
                commandPaletteOpensInNewTab: .constant(false),
                isSettingsPresented: .constant(false),
                musicController: music,
                addressFocusRequestID: UUID()
            )
        )
        host.frame = NSRect(x: 0, y: 0, width: 1180, height: 760)
        let window = NSWindow(
            contentRect: NSRect(x: -2600, y: -2600, width: 1180, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        defer {
            music.shutdown()
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }

        // Open 1 video tab + 3 ordinary tabs (exact topology of soak test).
        let videoTab = engine.openNewTab(
            in: .space(primarySpaceID),
            url: URL(string: "http://127.0.0.1:1/phase61/youtube-realistic")!,
            title: "Video",
            isPendingLazyLoad: true
        )
        let weakVideoRef: () -> WKWebView? = {
            let wv = registry.webView(for: videoTab, inheritedConfiguration: nil)
            wv.loadHTMLString("<html><body><video></video></body></html>", baseURL: videoTab.url)
            engine.tabStore.updateTab(id: videoTab.id) { $0.isPendingLazyLoad = false }
            return { [weak wv] in wv }
        }()

        var ordinaryTabIDs: [UUID] = []
        var ordinaryWeakRefs: [() -> WKWebView?] = []
        for idx in 0..<3 {
            let tab = engine.openNewTab(
                in: .space(primarySpaceID),
                url: URL(string: "https://a138-ord-\(idx).example.test/")!,
                title: "Ordinary \(idx)",
                isPendingLazyLoad: true
            )
            let ref: () -> WKWebView? = {
                let wv = registry.webView(for: tab, inheritedConfiguration: nil)
                wv.loadHTMLString("<html><body><h1>Ordinary \(idx)</h1></body></html>", baseURL: tab.url)
                engine.tabStore.updateTab(id: tab.id) { $0.isPendingLazyLoad = false }
                return { [weak wv] in wv }
            }()
            ordinaryTabIDs.append(tab.id)
            ordinaryWeakRefs.append(ref)
        }

        // Seed trusted playing video snapshot so tab switches exercise floating video on WebViewStageNSView.
        engine.selectTab(id: videoTab.id)
        engine.handleValidatedMediaSnapshot(
            WebMediaSnapshot(
                tabID: videoTab.id,
                identity: .space(primarySpaceID),
                documentGeneration: max(1, engine.mediaBridgeCoordinator.currentDocumentGeneration(for: videoTab.id)),
                origin: "http://127.0.0.1:1",
                title: "Soak Clip",
                isPlaying: true,
                isMuted: false,
                volume: 0.8,
                currentTime: 5,
                duration: 120,
                hasVideo: true,
                videoWidth: 1280,
                videoHeight: 720,
                isPrimaryCandidate: true,
                isUserInitiated: true,
                hasTrustedMediaIntent: true
            )
        )

        func pumpLayout() {
            autoreleasepool {
                host.needsLayout = true
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                CATransaction.flush()
            }
            drainRunLoopSync(0.01)
        }

        pumpLayout()

        // Run 40 rapid cycles of tab switching + floating + 3 layout architectures + Space/Private switches!
        for cycle in 0..<40 {
            engine.selectTab(id: ordinaryTabIDs[0])
            pumpLayout()
            engine.setTabArchitecture(.compactTop)
            engine.selectTab(id: ordinaryTabIDs[1])
            pumpLayout()
            engine.setTabArchitecture(.classicTop)
            engine.selectTab(id: ordinaryTabIDs[2])
            pumpLayout()
            engine.setTabArchitecture(.verticalSidebar)
            pumpLayout()

            if cycle % 5 == 0 {
                engine.selectSpace(id: secondarySpaceID)
                pumpLayout()
                let priv = engine.openNewPrivateTab(url: nil)
                let privWV = registry.webView(for: priv, inheritedConfiguration: nil)
                privWV.loadHTMLString("<html><body>priv</body></html>", baseURL: URL(string: "https://priv.example.test/")!)
                pumpLayout()
                engine.closeActivePrivateSession()
                pumpLayout()
                engine.selectSpace(id: primarySpaceID)
                pumpLayout()
            }

            if engine.floatingVideoSession != nil {
                engine.returnToFloatingVideoSourceTab()
            } else {
                engine.selectTab(id: videoTab.id)
            }
            pumpLayout()
        }

        // Verify ordinary tabs are currently detached (`window == nil`) BEFORE closing,
        // and verify closing an inactive detached tab still scrubs `window.initialFirstResponder`!
        for (idx, ref) in ordinaryWeakRefs.enumerated() {
            XCTAssertNil(ref()?.window, "Inactive ordinary tab \(idx) should already be detached from window before closeTab")
        }
        window.initialFirstResponder = ordinaryWeakRefs[0]()

        // Close all 4 tabs while `window` + `host` remain mounted.
        autoreleasepool {
            for id in ordinaryTabIDs {
                engine.closeTab(id: id)
            }
            engine.closeTab(id: videoTab.id)
        }
        XCTAssertNil(
            window.initialFirstResponder,
            "A138: Closing an inactive detached WKWebView (`window == nil`) must still clear window.initialFirstResponder"
        )

        for _ in 0..<40 {
            autoreleasepool {
                window.makeFirstResponder(nil)
                window.recalculateKeyViewLoop()
                host.needsLayout = true
                window.layoutIfNeeded()
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                NSApp.updateWindows()
                CATransaction.flush()
            }
            drainRunLoopSync(0.025)
            try? await Task.sleep(for: .milliseconds(25))
            if weakVideoRef() == nil && ordinaryWeakRefs.allSatisfy({ $0() == nil }) {
                break
            }
        }

        let retainedOrdinary = ordinaryWeakRefs.enumerated().compactMap { idx, get -> String? in
            guard let wv = get() else { return nil }
            return "ord[\(idx)](rc=\(CFGetRetainCount(wv)),sv=\(String(describing: wv.superview)),win=\(wv.window != nil))"
        }
        let videoDiag: String
        if let v = weakVideoRef() {
            videoDiag = "video(rc=\(CFGetRetainCount(v)),sv=\(String(describing: v.superview)),win=\(v.window != nil))"
        } else {
            videoDiag = "nil"
        }
        if weakVideoRef() != nil || !retainedOrdinary.isEmpty {
            print("[A138Repro] RETAINED while mounted: video=\(videoDiag) ordinary=\(retainedOrdinary) liveCount=\(engine.registry.liveWebViewCount)")
        }

        XCTAssertNil(weakVideoRef(), "A138: video WKWebView must deallocate while window stays mounted (\(videoDiag))")
        XCTAssertTrue(retainedOrdinary.isEmpty, "A138: inactive ordinary WKWebViews must deallocate while window stays mounted (\(retainedOrdinary))")
    }

    // MARK: - A143: Positive, Complete & Current Hibernation Safety, Backoff, Completed Upload & Post-Probe Revalidation

    func testA143PositiveCompleteHibernationSafetyBackoffCompletedUploadAndPostProbeRevalidation() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let uploadURL = URL(fileURLWithPath: "/tmp/sequoia-a143-upload.bin")
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry,
                fileUploadChooser: StubFileUploadChooser(urlsToReturn: [uploadURL])
            )
        )

        // Default hibernation MUST remain `.off`!
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .off)
        engine.updateTabHibernationThreshold(.fifteenMinutes)

        func makeSettledTab(urlString: String, title: String) -> BrowserTab {
            let tab = engine.openNewTab(
                in: .space(engSpace),
                url: URL(string: urlString)!,
                title: title,
                isPendingLazyLoad: true
            )
            let wv = registry.webView(for: tab, inheritedConfiguration: nil)
            wv.loadHTMLString("<html><body>\(title)</body></html>", baseURL: tab.url)
            return tab
        }

        let missingFlagsTab = makeSettledTab(urlString: "https://missing.example.test/", title: "Missing Flags")
        let incompleteTab = makeSettledTab(urlString: "https://incomplete.example.test/", title: "Incomplete")
        let uncertainTab = makeSettledTab(urlString: "https://uncertain.example.test/", title: "Uncertain")
        let uploadTab = makeSettledTab(urlString: "https://upload-a143.example.test/", title: "Upload")
        let replacedWebViewTab = makeSettledTab(urlString: "https://replaced.example.test/", title: "Replaced")
        let navigatedTab = makeSettledTab(urlString: "https://navigated.example.test/", title: "Navigated")
        let dirtyRaceTab = makeSettledTab(urlString: "https://dirtyrace.example.test/", title: "Dirty Race")
        let activeTab = makeSettledTab(urlString: "https://active-a143.example.test/", title: "Active")

        let allTrackedTabs = [
            missingFlagsTab, incompleteTab, uncertainTab, uploadTab,
            replacedWebViewTab, navigatedTab, dirtyRaceTab, activeTab,
        ]
        let settleDeadline = Date().addingTimeInterval(3.0)
        while Date() < settleDeadline {
            if allTrackedTabs.allSatisfy({ registry.existingWebView(for: $0.id)?.isLoading == false }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let now = Date()
        let past = now.addingTimeInterval(-3600)
        for tab in allTrackedTabs {
            engine.tabStore.updateTab(id: tab.id) {
                $0.isPendingLazyLoad = false
                $0.isLoading = false
                $0.lastActiveAt = past
            }
        }
        engine.selectTab(id: activeTab.id)

        // Mark `uploadTab` via file chooser so it starts protected.
        let uploadExp = expectation(description: "a143UploadChooser")
        engine.handleFileUploadRequest(
            for: uploadTab.id,
            allowsMultipleSelection: false,
            allowsDirectories: false,
            completion: OnceCompletion(fallback: nil) { urls in
                XCTAssertEqual(urls, [uploadURL])
                uploadExp.fulfill()
            }
        )
        await fulfillment(of: [uploadExp], timeout: 2.0)

        // 1. Missing (`nil`) flags, `isActivityProbeComplete == false`, and `hasUncertainActivity == true`
        //    MUST fail closed (zero eviction) and record backoff!
        let missingGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: missingFlagsTab.id)
        let incompleteGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: incompleteTab.id)
        let uncertainGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: uncertainTab.id)

        engine.hibernationProbeOverride = { [weak engine] tabID in
            if tabID == missingFlagsTab.id {
                // Missing `isActivityProbeComplete` and `hasUncertainActivity` (nil) -> MUST NOT evict!
                return MediaBridgeCommandResult(
                    status: .success,
                    hasUnsavedChanges: false,
                    hasBeforeUnloadHandler: false,
                    hasActiveUploadOrFileSelection: false,
                    hasActiveRealtimeCaptureOrRTC: false,
                    isActivityProbeComplete: nil,
                    hasUncertainActivity: nil
                )
            }
            if tabID == incompleteTab.id {
                return MediaBridgeCommandResult(
                    status: .success,
                    hasUnsavedChanges: false,
                    hasBeforeUnloadHandler: false,
                    hasActiveUploadOrFileSelection: false,
                    hasActiveRealtimeCaptureOrRTC: false,
                    isActivityProbeComplete: false,
                    hasUncertainActivity: false
                )
            }
            if tabID == uncertainTab.id {
                return MediaBridgeCommandResult(
                    status: .success,
                    hasUnsavedChanges: false,
                    hasBeforeUnloadHandler: false,
                    hasActiveUploadOrFileSelection: false,
                    hasActiveRealtimeCaptureOrRTC: false,
                    isActivityProbeComplete: true,
                    hasUncertainActivity: true
                )
            }
            if tabID == dirtyRaceTab.id {
                // Simulate concurrent state changes on ALREADY-probed tabs while probing a later tab:
                // (a) Replace `replacedWebViewTab`'s live WKWebView (keep `oldWebView` alive across
                // allocation so malloc freelist reuse cannot return the same ObjectIdentifier address).
                if let replacedTab = engine?.tabStore.tab(withID: replacedWebViewTab.id) {
                    let oldWebView = registry.existingWebView(for: replacedTab.id)
                    registry.removeWebView(for: replacedTab.id)
                    let newWebView = registry.webView(for: replacedTab, inheritedConfiguration: nil)
                    XCTAssertFalse(oldWebView === newWebView, "Test setup must allocate a distinct WKWebView instance")
                    withExtendedLifetime(oldWebView) {}
                }
                // (b) Advance `navigatedTab`'s documentGeneration.
                _ = engine?.mediaBridgeCoordinator.advanceDocumentGeneration(for: navigatedTab.id)
                // (c) Mark `dirtyRaceTab` dirty via native dirty-form signal.
                if let engine {
                    let gen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: dirtyRaceTab.id)
                    engine.handleDirtyFormState(
                        TabDirtyFormState(hasUnsavedChanges: true, hasBeforeUnloadHandler: false),
                        for: dirtyRaceTab.id,
                        documentGeneration: gen
                    )
                }
            }
            return MediaBridgeCommandResult(
                status: .success,
                hasUnsavedChanges: false,
                hasBeforeUnloadHandler: false,
                hasActiveUploadOrFileSelection: false,
                hasActiveRealtimeCaptureOrRTC: false,
                isActivityProbeComplete: true,
                hasUncertainActivity: false
            )
        }

        let evicted = await engine.performScheduledHibernationCheck(now: now)
        XCTAssertTrue(evicted.isEmpty, "A143: Missing/incomplete/uncertain probes, active uploads, and mid-probe mutations must all defer eviction, got \(evicted)")
        XCTAssertNotNil(registry.existingWebView(for: missingFlagsTab.id))
        XCTAssertNotNil(registry.existingWebView(for: incompleteTab.id))
        XCTAssertNotNil(registry.existingWebView(for: uncertainTab.id))
        XCTAssertNotNil(registry.existingWebView(for: uploadTab.id))
        XCTAssertNotNil(registry.existingWebView(for: replacedWebViewTab.id))
        XCTAssertNotNil(registry.existingWebView(for: navigatedTab.id))
        XCTAssertNotNil(registry.existingWebView(for: dirtyRaceTab.id))

        XCTAssertTrue(engine.shouldSkipHibernationProbeDueToBackoff(for: missingFlagsTab.id, documentGeneration: missingGen, now: now.addingTimeInterval(60)))
        XCTAssertTrue(engine.shouldSkipHibernationProbeDueToBackoff(for: incompleteTab.id, documentGeneration: incompleteGen, now: now.addingTimeInterval(60)))
        XCTAssertTrue(engine.shouldSkipHibernationProbeDueToBackoff(for: uncertainTab.id, documentGeneration: uncertainGen, now: now.addingTimeInterval(60)))

        // 2. Completed upload clears protection cleanly after bounded cooldown when a complete positive probe confirms idle!
        let afterCooldown = now.addingTimeInterval(BrowserEngine.uploadSignalReprobeCooldownSeconds + 10)
        engine.hibernationProbeOverride = { tabID in
            if tabID == uploadTab.id {
                return MediaBridgeCommandResult(
                    status: .success,
                    hasUnsavedChanges: false,
                    hasBeforeUnloadHandler: false,
                    hasActiveUploadOrFileSelection: false,
                    hasActiveRealtimeCaptureOrRTC: false,
                    isActivityProbeComplete: true,
                    hasUncertainActivity: false
                )
            }
            return MediaBridgeCommandResult(
                status: .success,
                hasUnsavedChanges: false,
                hasBeforeUnloadHandler: false,
                hasActiveUploadOrFileSelection: false,
                hasActiveRealtimeCaptureOrRTC: false,
                isActivityProbeComplete: true,
                hasUncertainActivity: true
            )
        }
        let evictedAfterCooldown = await engine.performScheduledHibernationCheck(now: afterCooldown)
        XCTAssertEqual(evictedAfterCooldown, [uploadTab.id], "A143: Completed upload must clear protection and hibernate safely after positive complete re-probe")
        XCTAssertNil(registry.existingWebView(for: uploadTab.id))
    }

    // MARK: - A144: Live Web Media Owner Validation

    func testA144LiveWebMediaOwnerRejectsClosedStaleMismatchedAndEndedPrivateWhileAcceptingBackgroundSpaceTab() throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let spaceA = spaces[0].id
        let spaceB = spaces[1].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces, activeSpaceID: spaceA),
                registry: registry
            )
        )

        let mediaTab = engine.openNewTab(
            in: .space(spaceA),
            url: URL(string: "https://media.example.test/watch")!,
            title: "Media Tab",
            isPendingLazyLoad: true
        )
        let mediaWebView = registry.webView(for: mediaTab, inheritedConfiguration: nil)
        engine.tabStore.updateTab(id: mediaTab.id) { $0.isPendingLazyLoad = false }

        // Simulate committed navigation so navigationEpoch advances (`currentDocumentGeneration == 2`).
        engine.handleDidCommitNavigation(for: mediaWebView)
        let expectedGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: mediaTab.id)
        XCTAssertGreaterThanOrEqual(expectedGen, 2)

        // Validate through MediaBridgeCoordinator — must stamp snapshot.documentGeneration == currentDocumentGeneration.
        let parsedResult = engine.mediaBridgeCoordinator.validateAndParse(
            payload: [
                "type": "state",
                "origin": "https://media.example.test",
                "documentGeneration": 1,
                "title": "Podcast Episode",
                "isPlaying": true,
                "isMuted": false,
                "volume": 0.8,
                "currentTime": 14.0,
                "duration": 1800.0,
                "hasVideo": false,
            ] as [String: Any],
            tabID: mediaTab.id,
            identity: .space(spaceA),
            webViewMatches: true,
            isMainFrame: true,
            expectedWebViewURL: mediaTab.url,
            frameOrigin: "https://media.example.test"
        )
        guard case .accepted(.snapshot(let liveSnapshot)) = parsedResult else {
            XCTFail("Expected accepted snapshot, got \(parsedResult)")
            return
        }
        XCTAssertEqual(liveSnapshot.documentGeneration, expectedGen)

        // 1. Live tab in Space A stays valid even while user switches to Space B (background open Space).
        engine.selectSpace(id: spaceB)
        XCTAssertTrue(engine.isLiveWebMediaOwner(liveSnapshot), "A144: Open background Space tab with live WebView & matching docGen must remain a valid owner")

        // 2. Mismatched browsing identity MUST be rejected.
        let wrongIdentitySnapshot = WebMediaSnapshot(
            tabID: mediaTab.id,
            identity: .space(spaceB),
            documentGeneration: expectedGen,
            origin: "https://media.example.test",
            title: "Spoofed",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 14,
            duration: 1800
        )
        XCTAssertFalse(engine.isLiveWebMediaOwner(wrongIdentitySnapshot))

        // 3. Stale documentGeneration (after navigating to a new document) MUST be rejected.
        engine.handleDidCommitNavigation(for: mediaWebView)
        XCTAssertFalse(engine.isLiveWebMediaOwner(liveSnapshot), "A144: Replaced document must invalidate prior snapshot")

        // 4. Hibernated/unloaded tab (no live WKWebView) MUST be rejected.
        let refreshedGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: mediaTab.id)
        let refreshedSnapshot = WebMediaSnapshot(
            tabID: mediaTab.id,
            identity: .space(spaceA),
            documentGeneration: refreshedGen,
            origin: "https://media.example.test",
            title: "Refreshed",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 1,
            duration: 100
        )
        XCTAssertTrue(engine.isLiveWebMediaOwner(refreshedSnapshot))
        registry.removeWebView(for: mediaTab.id)
        XCTAssertFalse(engine.isLiveWebMediaOwner(refreshedSnapshot), "A144: Tab without a live WKWebView must be rejected")

        // 5. Closed tab MUST be rejected.
        engine.closeTab(id: mediaTab.id)
        XCTAssertFalse(engine.isLiveWebMediaOwner(refreshedSnapshot))

        // 6. Private session tab is valid while open and rejected immediately once the private session closes.
        let privateTab = engine.openNewPrivateTab(url: nil)
        engine.tabStore.updateTab(id: privateTab.id) {
            $0.isStartPage = false
            $0.url = URL(string: "https://private-audio.example.test/track")!
            $0.isPendingLazyLoad = false
        }
        let updatedPrivateTab = try XCTUnwrap(engine.tabStore.tab(withID: privateTab.id))
        let privateWV = registry.webView(for: updatedPrivateTab, inheritedConfiguration: nil)
        engine.handleDidCommitNavigation(for: privateWV)
        let privateGen = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: privateTab.id)
        let privateSnapshot = WebMediaSnapshot(
            tabID: privateTab.id,
            identity: updatedPrivateTab.identity,
            documentGeneration: privateGen,
            origin: "https://private-audio.example.test",
            title: "Private Track",
            isPlaying: true,
            isMuted: false,
            volume: 0.7,
            currentTime: 5,
            duration: 240
        )
        XCTAssertTrue(engine.isLiveWebMediaOwner(privateSnapshot))

        engine.closeActivePrivateSession()
        XCTAssertFalse(engine.isLiveWebMediaOwner(privateSnapshot), "A144: Closed private session must reject snapshots immediately")
    }

    // MARK: - Phase 6.4: Start Page Templates, 12-Slot Favorites & FaviconCacheStore Isolation

    func testPhase64StartPageTemplates12SlotFavoritesAndFaviconCacheIsolation() async {
        // 1. Default Spaces reduced from 3 to 1; multi-Space disposable factory provides 3 Spaces.
        XCTAssertEqual(BrowserSpace.defaultSeeds.count, 1)
        XCTAssertEqual(BrowserSpace.defaultSeeds.first?.id, BrowserSpace.engineeringID)
        XCTAssertEqual(BrowserSpace.makeDisposableTestSeeds().count, 1)
        XCTAssertEqual(BrowserSpace.makeMultiSpaceDisposableTestSeeds().count, 3)

        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        // 2. Template & wallpaper helpers update settings cleanly without overwriting each other unexpectedly.
        XCTAssertEqual(engine.settings.startPageTemplateID, .twilightClassic)
        XCTAssertEqual(engine.settings.startPageWallpaperID, .twilightHorizon)

        engine.applyStartPageTemplate(.sequoiaCanopyBento)
        XCTAssertEqual(engine.settings.startPageTemplateID, .sequoiaCanopyBento)
        XCTAssertEqual(engine.settings.startPageWallpaperID, .sequoiaCanopy)

        engine.applyStartPageWallpaper(.midnightOcean)
        XCTAssertEqual(engine.settings.startPageWallpaperID, .midnightOcean)
        XCTAssertEqual(
            engine.settings.startPageTemplateID,
            .sequoiaCanopyBento,
            "Applying a standalone wallpaper must preserve the selected Start Page template"
        )

        // 3. `addFavoriteShortcut` fills sequential empty slots up to 12 and rejects unsafe inputs cleanly.
        XCTAssertEqual(engine.activeSpaceFavorites.count, FavoriteSlot.defaultSlotCount)
        XCTAssertEqual(engine.activeSpaceFavorites.count, 12)
        XCTAssertTrue(engine.activeSpaceFavorites.allSatisfy(\.isEmpty))

        XCTAssertFalse(
            engine.addFavoriteShortcut(title: "JS Exploit", url: "javascript:alert(1)"),
            "Disallowed schemes must be rejected without occupying a favorite slot"
        )
        XCTAssertEqual(engine.lastRejectionNotice, .disallowedScheme("javascript"))
        XCTAssertTrue(engine.activeSpaceFavorites.allSatisfy(\.isEmpty))

        XCTAssertFalse(
            engine.addFavoriteShortcut(title: "Credentials", url: "https://user:pass@example.org/secret"),
            "Credential-bearing URLs must be rejected without occupying a favorite slot"
        )
        XCTAssertTrue(engine.activeSpaceFavorites.allSatisfy(\.isEmpty))

        for slotIndex in 0..<FavoriteSlot.defaultSlotCount {
            let added = engine.addFavoriteShortcut(
                title: "Shortcut \(slotIndex + 1)",
                url: "https://site\(slotIndex + 1).example.test/"
            )
            XCTAssertTrue(added, "Expected empty slot \(slotIndex) to accept valid HTTPS shortcut")
            XCTAssertEqual(engine.activeSpaceFavorites[slotIndex].title, "Shortcut \(slotIndex + 1)")
            XCTAssertEqual(engine.activeSpaceFavorites[slotIndex].url, "https://site\(slotIndex + 1).example.test/")
        }

        XCTAssertFalse(
            engine.addFavoriteShortcut(title: "Overflow 13", url: "https://overflow.example.test/"),
            "13th shortcut must return false once all 12 slots are occupied"
        )

        // 4. FaviconCacheStore strictly ignores `isPrivate: true` and `runtime.isRunningTests == true`.
        let testFaviconCache = engine.faviconCache
        let activeSpaceID = engine.activeSpaceID
        let initialRevision = testFaviconCache.cacheRevision
        testFaviconCache.loadIconIfNeeded(forURLString: "https://example.test/", spaceID: activeSpaceID, isPrivate: false)
        testFaviconCache.loadIconIfNeeded(forURLString: "https://private.example.test/", spaceID: activeSpaceID, isPrivate: true)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(testFaviconCache.cachedImage(forURLString: "https://example.test/", spaceID: activeSpaceID))
        XCTAssertNil(testFaviconCache.cachedImage(forURLString: "https://private.example.test/", spaceID: activeSpaceID))
        XCTAssertEqual(
            testFaviconCache.cacheRevision,
            initialRevision,
            "Hosted test runtime must never fetch or mutate FaviconCacheStore"
        )

        // Even under a non-test isolated runtime, `isPrivate: true` must strictly no-op with zero caching.
        let nonTestIsolatedRuntime = RuntimeEnvironment(
            mode: .isolatedProfile(sessionID: UUID()),
            identity: .expected
        )
        XCTAssertFalse(nonTestIsolatedRuntime.isRunningTests)
        let isolatedFaviconCache = FaviconCacheStore(runtime: nonTestIsolatedRuntime)
        let isolatedInitialRev = isolatedFaviconCache.cacheRevision
        isolatedFaviconCache.loadIconIfNeeded(
            forURLString: "https://example.com/private-site",
            spaceID: activeSpaceID,
            isPrivate: true
        )
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(isolatedFaviconCache.cachedImage(forURLString: "https://example.com/private-site", spaceID: activeSpaceID))
        XCTAssertEqual(
            isolatedFaviconCache.cacheRevision,
            isolatedInitialRev,
            "Private browsing must never fetch or cache favicons even outside test runtime"
        )
        isolatedFaviconCache.clearAll()
        await isolatedFaviconCache.flushPendingDiskOperations()
    }

    private static func makeSyntheticFaviconPNG(width: Int = 32, height: Int = 32, fillByte: UInt8 = 180) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        )!
        if let ptr = rep.bitmapData {
            let totalBytes = width * height * 4
            for i in stride(from: 0, to: totalBytes, by: 4) {
                ptr[i] = fillByte
                ptr[i + 1] = 120
                ptr[i + 2] = 220
                ptr[i + 3] = 255
            }
        }
        return rep.representation(using: .png, properties: [:])!
    }

    func testPhase64FaviconCacheSSRFBlockingCrossOriginLinkFilteringAndRedirectValidation() async throws {
        // 1. SSRF / private / loopback / obfuscated IP blocking.
        let blockedHosts = [
            "localhost",
            "foo.local",
            "127.0.0.1",
            "127.42.0.1",
            "::1",
            "169.254.169.254",
            "10.0.0.5",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.1.1",
            "0.0.0.0",
            "fc00::1",
            "fd12::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "::ffff:169.254.169.254",
            "2130706433",
            "0177.0.0.1",
        ]
        for host in blockedHosts {
            XCTAssertTrue(
                FaviconCacheStore.isBlockedHostOrIP(host),
                "Expected SSRF/private/loopback host '\(host)' to be blocked"
            )
        }

        let allowedHosts = [
            "example.com",
            "172.15.0.1",
            "172.32.0.1",
            "93.184.216.34",
        ]
        for host in allowedHosts {
            XCTAssertFalse(
                FaviconCacheStore.isBlockedHostOrIP(host),
                "Expected public host '\(host)' to be allowed"
            )
        }

        // 2. HTML `<link>` candidate parsing strictly enforces same-origin & public URLs.
        let baseURL = URL(string: "https://example.com/")!
        let html = """
        <html><head>
            <link rel="apple-touch-icon" sizes="180x180" href="https://tracker.evil/icon.png">
            <link rel="icon" sizes="192x192" href="http://example.com/downgrade.png">
            <link rel="icon" sizes="192x192" href="https://user:pass@example.com/creds.png">
            <link rel="icon" sizes="192x192" href="http://127.0.0.1/loopback.png">
            <link rel="icon" sizes="192x192" href="http://192.168.1.1/lan.png">
            <link rel="icon" sizes="64x64" href="/assets/icon-64.png">
            <link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-custom.png">
        </head></html>
        """
        let candidates = FaviconCacheStore.parseRankedIconCandidates(fromHTML: html, baseURL: baseURL)
        XCTAssertEqual(
            candidates.map(\.absoluteString),
            [
                "https://example.com/apple-touch-custom.png",
                "https://example.com/assets/icon-64.png",
            ],
            "Cross-origin, HTTPS->HTTP downgrade, credentialed, and loopback/RFC1918 icon links must be dropped"
        )

        // 3. Mock URLProtocol redirect validation tests (same-origin OK, cross-origin/SSRF blocked, >3 hops blocked).
        let pngData = Self.makeSyntheticFaviconPNG(width: 48, height: 48)
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [MockFaviconURLProtocol.self]
        let store = FaviconCacheStore(
            runtime: runtime,
            customSessionConfiguration: mockConfig,
            allowNetworkInTests: true
        )
        defer {
            MockFaviconURLProtocol.reset()
            store.clearAll()
        }

        let spaceID = Self.sharedDisposableSpaces[0].id

        MockFaviconURLProtocol.reset { request in
            let url = request.url!
            let host = url.host?.lowercased() ?? ""
            let path = url.path

            // (a) Same-origin 302 redirect succeeds.
            if host == "redirect-ok.example.com" {
                if path == "/apple-touch-icon.png" {
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 302,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Location": "/assets/icon.png"]
                    )!
                    return (resp, Data())
                }
                if path == "/assets/icon.png" {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (resp, pngData)
                }
            }

            // (b) Cross-origin tracker redirect MUST be blocked with zero request to tracker.evil.
            if host == "redirect-evil.example.com" {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://tracker.evil/icon.png"]
                )!
                return (resp, Data())
            }

            // (c) Loopback redirect MUST be blocked with zero request to 127.0.0.1.
            if host == "redirect-loopback.example.com" {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "http://127.0.0.1/secret"]
                )!
                return (resp, Data())
            }

            // (d) Cloud metadata redirect MUST be blocked with zero request to 169.254.169.254.
            if host == "redirect-meta.example.com" {
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "http://169.254.169.254/latest/meta-data/"]
                )!
                return (resp, Data())
            }

            // (e) > 3 redirect hops MUST be rejected (4th redirect blocked before reaching /hop4.png).
            if host == "redirect-chain.example.com" {
                if path == "/apple-touch-icon.png" {
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "/hop1"])!
                    return (resp, Data())
                }
                if path == "/hop1" {
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "/hop2"])!
                    return (resp, Data())
                }
                if path == "/hop2" {
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "/hop3"])!
                    return (resp, Data())
                }
                if path == "/hop3" {
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "/hop4.png"])!
                    return (resp, Data())
                }
                if path == "/hop4.png" {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (resp, pngData)
                }
            }

            let notFound = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (notFound, Data())
        }

        // (a) Same-origin 302 succeeds & caches image in memory and on disk.
        store.loadIconIfNeeded(forURLString: "https://redirect-ok.example.com/page", spaceID: spaceID, isPrivate: false)
        let okDeadline = Date().addingTimeInterval(3.0)
        while Date() < okDeadline && store.cachedImage(forURLString: "https://redirect-ok.example.com/page", spaceID: spaceID) == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(
            store.cachedImage(forURLString: "https://redirect-ok.example.com/page", spaceID: spaceID),
            "Same-origin 302 redirect should succeed and cache normalized PNG"
        )
        await store.flushPendingDiskOperations()
        let cachedDiskPath = FaviconCacheStore.diskCacheFileURL(
            rootDirectoryURL: store.cacheDirectoryURL,
            spaceID: spaceID,
            host: "redirect-ok.example.com"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedDiskPath.path))

        // (b, c, d, e) Unsafe & excessive redirects must fail without touching forbidden targets.
        store.loadIconIfNeeded(forURLString: "https://redirect-evil.example.com/", spaceID: spaceID, isPrivate: false)
        store.loadIconIfNeeded(forURLString: "https://redirect-loopback.example.com/", spaceID: spaceID, isPrivate: false)
        store.loadIconIfNeeded(forURLString: "https://redirect-meta.example.com/", spaceID: spaceID, isPrivate: false)
        store.loadIconIfNeeded(forURLString: "https://redirect-chain.example.com/", spaceID: spaceID, isPrivate: false)
        try? await Task.sleep(for: .milliseconds(350))
        await store.flushPendingDiskOperations()

        XCTAssertNil(store.cachedImage(forURLString: "https://redirect-evil.example.com/", spaceID: spaceID))
        XCTAssertNil(store.cachedImage(forURLString: "https://redirect-loopback.example.com/", spaceID: spaceID))
        XCTAssertNil(store.cachedImage(forURLString: "https://redirect-meta.example.com/", spaceID: spaceID))
        XCTAssertNil(store.cachedImage(forURLString: "https://redirect-chain.example.com/", spaceID: spaceID))

        let allRequested = MockFaviconURLProtocol.recordedURLs()
        XCTAssertFalse(
            allRequested.contains(where: { $0.host?.lowercased() == "tracker.evil" }),
            "Cross-origin redirect target must never be requested"
        )
        XCTAssertFalse(
            allRequested.contains(where: { $0.host == "127.0.0.1" }),
            "Loopback SSRF redirect target must never be requested"
        )
        XCTAssertFalse(
            allRequested.contains(where: { $0.host == "169.254.169.254" }),
            "Link-local metadata SSRF redirect target must never be requested"
        )
        XCTAssertFalse(
            allRequested.contains(where: { $0.path == "/hop4.png" }),
            "Redirect chain exceeding 3 hops must stop before hop 4"
        )

        store.clearAll()
        await store.flushPendingDiskOperations()
    }

    func testPhase64FaviconCachePerSpaceIsolationClearSpaceAndDeleteSpaceCleanup() async throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let spaceA = spaces[0].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces, activeSpaceID: spaceA),
                registry: registry
            )
        )
        let spaceB = try XCTUnwrap(
            engine.createSpace(
                name: "Favicon Isolation Space",
                colorPreset: SpaceColorPreset.allPresets[2],
                activate: false
            )
        ).id
        defer {
            engine.faviconCache.clearAll()
        }

        let pngA = Self.makeSyntheticFaviconPNG(width: 32, height: 32, fillByte: 200)
        let pngB = Self.makeSyntheticFaviconPNG(width: 32, height: 32, fillByte: 90)

        await engine.faviconCache.seedDiskAndMemoryForTests(pngData: pngA, host: "example.com", spaceID: spaceA)
        await engine.faviconCache.seedDiskAndMemoryForTests(pngData: pngB, host: "swift.org", spaceID: spaceB)

        // Seed a legacy unpartitioned root PNG directly inside `FaviconCache/` to verify cleanup.
        let legacyRootFile = engine.faviconCache.cacheDirectoryURL.appendingPathComponent("legacy-unpartitioned.png")
        try pngA.write(to: legacyRootFile, options: .atomic)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyRootFile.path))

        // Verify strict per-Space read isolation.
        XCTAssertNotNil(engine.faviconCache.cachedImage(forURLString: "https://example.com/", spaceID: spaceA))
        XCTAssertNil(engine.faviconCache.cachedImage(forURLString: "https://example.com/", spaceID: spaceB))
        XCTAssertNotNil(engine.faviconCache.cachedImage(forURLString: "https://swift.org/", spaceID: spaceB))
        XCTAssertNil(engine.faviconCache.cachedImage(forURLString: "https://swift.org/", spaceID: spaceA))

        let fileA = FaviconCacheStore.diskCacheFileURL(
            rootDirectoryURL: engine.faviconCache.cacheDirectoryURL,
            spaceID: spaceA,
            host: "example.com"
        )
        let fileB = FaviconCacheStore.diskCacheFileURL(
            rootDirectoryURL: engine.faviconCache.cacheDirectoryURL,
            spaceID: spaceB,
            host: "swift.org"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        // Clearing Space A site data wipes Space A memory + disk directory + legacy root PNG, leaving Space B intact.
        _ = await engine.clearCurrentSpaceData(
            spaceID: spaceA,
            scope: DataClearingScope(
                clearHistory: false,
                clearSiteData: true,
                clearDownloads: false,
                clearBookmarksAndFavorites: false,
                clearSavedTabsAndPins: false
            )
        )
        await engine.faviconCache.flushPendingDiskOperations()

        XCTAssertNil(engine.faviconCache.cachedImage(forURLString: "https://example.com/", spaceID: spaceA))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyRootFile.path))
        XCTAssertNotNil(engine.faviconCache.cachedImage(forURLString: "https://swift.org/", spaceID: spaceB))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))

        // Deleting Space B wipes Space B memory + disk directory completely.
        let deletion = await engine.deleteSpaceConfirmed(id: spaceB)
        XCTAssertTrue(deletion.succeeded)
        await engine.faviconCache.flushPendingDiskOperations()

        XCTAssertNil(engine.faviconCache.cachedImage(forURLString: "https://swift.org/", spaceID: spaceB))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileB.path))
        let spaceBDir = FaviconCacheStore.spaceDirectoryURL(
            rootDirectoryURL: engine.faviconCache.cacheDirectoryURL,
            spaceID: spaceB
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: spaceBDir.path))
    }

    func testPhase64FaviconCacheOnDiskLRUEvictionCountAndByteCaps() async throws {
        let png = Self.makeSyntheticFaviconPNG(width: 32, height: 32, fillByte: 150)
        let spaceID = Self.sharedDisposableSpaces[0].id

        func listDiskPNGs(under root: URL) -> [URL] {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }
            var found: [URL] = []
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "png" {
                found.append(url)
            }
            return found
        }

        // Part A: File-count LRU cap (`maxDiskFileCount: 3`), preserving touched hot host #1.
        let countRuntime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let countStore = FaviconCacheStore(
            runtime: countRuntime,
            maxDiskFileCount: 3,
            maxDiskTotalBytes: 100_000
        )
        defer { countStore.clearAll() }

        let baseTime = Date().addingTimeInterval(-600)
        await countStore.seedDiskAndMemoryForTests(pngData: png, host: "h1.example.com", spaceID: spaceID, modificationDate: baseTime)
        await countStore.seedDiskAndMemoryForTests(pngData: png, host: "h2.example.com", spaceID: spaceID, modificationDate: baseTime.addingTimeInterval(60))
        await countStore.seedDiskAndMemoryForTests(pngData: png, host: "h3.example.com", spaceID: spaceID, modificationDate: baseTime.addingTimeInterval(120))

        // Touch `h1.example.com` via disk read so its mtime refreshes to `now` (hot under LRU).
        let readH1 = await countStore.touchDiskEntryForTests(host: "h1.example.com", spaceID: spaceID)
        XCTAssertNotNil(readH1)

        await countStore.seedDiskAndMemoryForTests(pngData: png, host: "h4.example.com", spaceID: spaceID, modificationDate: baseTime.addingTimeInterval(180))
        await countStore.seedDiskAndMemoryForTests(pngData: png, host: "h5.example.com", spaceID: spaceID, modificationDate: baseTime.addingTimeInterval(240))
        await countStore.flushPendingDiskOperations()

        let remainingCountFiles = listDiskPNGs(under: countStore.cacheDirectoryURL)
        XCTAssertEqual(remainingCountFiles.count, 3, "Disk file count must never exceed maxDiskFileCount")

        let fileH1 = FaviconCacheStore.diskCacheFileURL(rootDirectoryURL: countStore.cacheDirectoryURL, spaceID: spaceID, host: "h1.example.com")
        let fileH2 = FaviconCacheStore.diskCacheFileURL(rootDirectoryURL: countStore.cacheDirectoryURL, spaceID: spaceID, host: "h2.example.com")
        let fileH3 = FaviconCacheStore.diskCacheFileURL(rootDirectoryURL: countStore.cacheDirectoryURL, spaceID: spaceID, host: "h3.example.com")
        let fileH4 = FaviconCacheStore.diskCacheFileURL(rootDirectoryURL: countStore.cacheDirectoryURL, spaceID: spaceID, host: "h4.example.com")
        let fileH5 = FaviconCacheStore.diskCacheFileURL(rootDirectoryURL: countStore.cacheDirectoryURL, spaceID: spaceID, host: "h5.example.com")

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileH1.path), "Touched hot host h1 must survive LRU eviction")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileH2.path), "Oldest untouched host h2 must be evicted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileH3.path), "Second-oldest untouched host h3 must be evicted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileH4.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileH5.path))

        countStore.clearAll()
        await countStore.flushPendingDiskOperations()

        // Part B: Byte-budget LRU cap (`maxDiskTotalBytes` fits at most 2 PNGs).
        let byteCap = Int64(png.count * 2 + 16)
        let byteRuntime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let byteStore = FaviconCacheStore(
            runtime: byteRuntime,
            maxDiskFileCount: 10,
            maxDiskTotalBytes: byteCap
        )
        defer { byteStore.clearAll() }

        for idx in 1...4 {
            await byteStore.seedDiskAndMemoryForTests(
                pngData: png,
                host: "byte\(idx).example.com",
                spaceID: spaceID,
                modificationDate: baseTime.addingTimeInterval(TimeInterval(idx * 60))
            )
        }
        await byteStore.flushPendingDiskOperations()

        let remainingByteFiles = listDiskPNGs(under: byteStore.cacheDirectoryURL)
        let totalBytes = remainingByteFiles.reduce(Int64(0)) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + Int64(size)
        }
        XCTAssertLessThanOrEqual(totalBytes, byteCap, "Total on-disk favicon bytes must stay within maxDiskTotalBytes")
        XCTAssertEqual(remainingByteFiles.count, 2)

        byteStore.clearAll()
        await byteStore.flushPendingDiskOperations()
    }
}
