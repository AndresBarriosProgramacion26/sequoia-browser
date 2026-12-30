import AppKit
import Foundation
import WebKit
import XCTest
@testable import SequoiaBrowser

private actor MockMediaCaptureAuthorizer: MediaCaptureAuthorizing {
    var statusByResource: [MediaCaptureResource: SystemMediaAuthorizationStatus] = [:]
    var requestAccessResult: Bool = true
    var requestAccessCallCount: Int = 0

    func setStatus(_ status: SystemMediaAuthorizationStatus, for resource: MediaCaptureResource) {
        statusByResource[resource] = status
    }

    func setRequestAccessResult(_ allowed: Bool) {
        requestAccessResult = allowed
    }

    func authorizationStatus(for resource: MediaCaptureResource) async -> SystemMediaAuthorizationStatus {
        statusByResource[resource] ?? .authorized
    }

    func requestAccess(for resource: MediaCaptureResource) async -> Bool {
        requestAccessCallCount += 1
        return requestAccessResult
    }
}

private actor RecordingPhase61Storage: BrowserStorageManaging {
    var permissionsBySpace: [UUID: [SiteMediaPermissionRecord]] = [:]
    var upsertPermissionCallCount = 0
    var deletePermissionCallCount = 0

    var recoveryNotice: DatabaseRecoveryNotice? { nil }
    var availabilityState: StorageAvailabilityState { .ready }

    func loadSessionSnapshot() async throws -> SessionSnapshot? { nil }
    func saveSessionSnapshot(_ snapshot: SessionSnapshot) async throws {}
    func recordHistoryVisit(spaceID: UUID, url: String, title: String, visitedAt: Date) async throws {}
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

    func clearSpaceData(spaceID: UUID, scope: DataClearingScope) async throws {
        if scope.clearSitePermissions {
            permissionsBySpace[spaceID] = []
        }
    }

    func clearAllNormalData(scope: DataClearingScope) async throws {
        if scope.clearSitePermissions {
            permissionsBySpace.removeAll()
        }
    }

    func upsertSiteMediaPermission(_ permission: SiteMediaPermissionRecord) async throws {
        upsertPermissionCallCount += 1
        var list = permissionsBySpace[permission.spaceID] ?? []
        list.removeAll { $0.origin == permission.origin && $0.resource == permission.resource }
        list.append(permission)
        permissionsBySpace[permission.spaceID] = list
    }

    func deleteSiteMediaPermission(spaceID: UUID, origin: String, resource: MediaCaptureResource) async throws {
        deletePermissionCallCount += 1
        permissionsBySpace[spaceID]?.removeAll { $0.origin == origin && $0.resource == resource }
    }

    func deleteAllSiteMediaPermissions(spaceID: UUID) async throws {
        permissionsBySpace[spaceID] = []
    }

    func listSiteMediaPermissions(spaceID: UUID) async throws -> [SiteMediaPermissionRecord] {
        permissionsBySpace[spaceID] ?? []
    }
}

@MainActor
final class Phase61HardeningTests: XCTestCase {
    private static let sharedDisposableSpaces = BrowserSpace.makeMultiSpaceDisposableTestSeeds()
    private static let sharedDisposableSpaceIDs = Set(sharedDisposableSpaces.map(\.id))

    private var registriesToCleanup: [WebViewRegistry] = []
    private var enginesToShutdown: [BrowserEngine] = []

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
        try await super.tearDown()
    }

    private func makeTrackedRegistry(
        runtime: RuntimeEnvironment = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
    ) -> WebViewRegistry {
        let registry = WebViewRegistry(runtime: runtime)
        registriesToCleanup.append(registry)
        return registry
    }

    @discardableResult
    private func track(_ engine: BrowserEngine) -> BrowserEngine {
        enginesToShutdown.append(engine)
        return engine
    }

    func testWebViewStageSingleStageZeroReparentingHitTestingAndFullscreenGuard() {
        let registry = makeTrackedRegistry()
        let spaceID = Self.sharedDisposableSpaces[0].id
        let videoTab = BrowserTab(identity: .space(spaceID))
        let otherTab = BrowserTab(identity: .space(spaceID))
        let videoView = registry.webView(for: videoTab)
        let otherView = registry.webView(for: otherTab)
        defer {
            registry.removeWebView(for: videoTab.id)
            registry.removeWebView(for: otherTab.id)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let stage = WebViewStageNSView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        window.contentView = stage

        // 1. Inline video view.
        stage.syncStage(
            activeWebView: videoView,
            isActiveWebViewVisible: true,
            floatingWebView: nil,
            floatingFrame: nil,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: false,
            backgroundPiPWebView: nil
        )
        XCTAssertTrue(videoView.superview === stage)
        XCTAssertEqual(videoView.frame, stage.bounds)
        XCTAssertEqual(stage.removeFromSuperviewCount, 0)

        // 2. Inline -> Floating (zero removeFromSuperview on videoView!).
        let floatingRect = CGRect(x: 942, y: 602, width: 320, height: 180)
        stage.syncStage(
            activeWebView: otherView,
            isActiveWebViewVisible: true,
            floatingWebView: videoView,
            floatingFrame: floatingRect,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: false,
            backgroundPiPWebView: nil
        )
        XCTAssertTrue(videoView.superview === stage)
        XCTAssertTrue(otherView.superview === stage)
        XCTAssertEqual(videoView.frame, floatingRect)
        XCTAssertEqual(videoView.layer?.cornerRadius, 12)
        XCTAssertEqual(videoView.layer?.masksToBounds, true)
        XCTAssertEqual(stage.removeFromSuperviewCount, 0)
        XCTAssertTrue(stage.subviews.last === videoView, "Floating video must stay topmost")

        // Hit-test inside floating rect passes through (`nil`) when Sequoia owns controls (`floatingAllowsHitTesting == false`).
        let insideFloatInSuperview = stage.convert(NSPoint(x: 1000, y: 650), to: stage.superview)
        XCTAssertNil(stage.hitTest(insideFloatInSuperview))

        // Hit-test inside floating rect routes into `videoView` when Interactive / Page Controls mode is enabled (A97).
        stage.syncStage(
            activeWebView: otherView,
            isActiveWebViewVisible: true,
            floatingWebView: videoView,
            floatingFrame: floatingRect,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: true,
            backgroundPiPWebView: nil
        )
        let pageHit = stage.hitTest(insideFloatInSuperview)
        XCTAssertNotNil(pageHit)
        XCTAssertTrue(pageHit === videoView || pageHit?.isDescendant(of: videoView) == true)

        // When activeWebView is hidden (Start Page visible underneath), clicks outside floating rect pass through (`nil`).
        stage.syncStage(
            activeWebView: otherView,
            isActiveWebViewVisible: false,
            floatingWebView: videoView,
            floatingFrame: floatingRect,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: false,
            backgroundPiPWebView: nil
        )
        let outsideFloatInSuperview = stage.convert(NSPoint(x: 100, y: 100), to: stage.superview)
        XCTAssertNil(stage.hitTest(outsideFloatInSuperview), "Start Page underneath must remain clickable")

        // 3. Floating -> Background System PiP parking (zero removeFromSuperview on videoView!).
        stage.syncStage(
            activeWebView: otherView,
            isActiveWebViewVisible: true,
            floatingWebView: nil,
            floatingFrame: nil,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: false,
            backgroundPiPWebView: videoView
        )
        XCTAssertTrue(videoView.superview === stage)
        XCTAssertFalse(videoView.isHidden)
        XCTAssertEqual(videoView.alphaValue, 0.001, accuracy: 0.0005)
        XCTAssertEqual(stage.removeFromSuperviewCount, 0)
        XCTAssertTrue(stage.subviews.first === videoView, "Background PiP view must sit at bottom of z-order")

        // 4. Hard Fullscreen Guard (A109): stage NEVER steals a WKWebView owned by WebKit fullscreen!
        let fullscreenHost = NSView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        videoView.removeFromSuperview()
        fullscreenHost.addSubview(videoView)
        stage.fullscreenStateOverride = { view in
            view === videoView ? .inFullscreen : .notInFullscreen
        }

        stage.syncStage(
            activeWebView: videoView,
            isActiveWebViewVisible: true,
            floatingWebView: nil,
            floatingFrame: nil,
            floatingCornerRadius: 12,
            floatingAllowsHitTesting: false,
            backgroundPiPWebView: nil
        )
        XCTAssertTrue(
            videoView.superview === fullscreenHost,
            "Hard fullscreen guard must refuse to reparent a WKWebView in fullscreen"
        )

        stage.fullscreenStateOverride = nil
        stage.dismantleAllNonFullscreenViews()
    }

    func testVideoPresentationModeExclusivityA95TrustedIntentA97ModeAndA112BoundedRecovery() async {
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
        engine.videoDiagnosticsEnabled = true

        let videoTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/phase61/youtube-watch")!,
            title: "YouTube Fixture"
        )
        // A122: Cancel loopback port-1 provisional load immediately so async connection errors never race test state.
        registry.existingWebView(for: videoTab.id)?.stopLoading()
        let otherTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/docs")!,
            title: "Docs",
            activate: false,
            isPendingLazyLoad: true
        )

        // A95: Untrusted unmuted autoplay (`hasTrustedMediaIntent: false`) MUST NOT auto-float!
        let untrustedSnapshot = WebMediaSnapshot(
            tabID: videoTab.id,
            identity: videoTab.identity,
            documentGeneration: 1,
            origin: "http://127.0.0.1:1",
            title: "Autoplay Banner",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 5,
            duration: 120,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: false,
            hasTrustedMediaIntent: false
        )
        engine.handleValidatedMediaSnapshot(untrustedSnapshot)
        engine.selectTab(id: otherTab.id)
        XCTAssertNil(engine.floatingVideoSession, "Untrusted unmuted autoplay must not auto-float (A95)")
        XCTAssertEqual(engine.videoPresentationMode, .inline)

        // Trusted playback activates floating mode + records anonymous opt-in diagnostics.
        engine.selectTab(id: videoTab.id)
        let trustedSnapshot = WebMediaSnapshot(
            tabID: videoTab.id,
            identity: videoTab.identity,
            documentGeneration: 1,
            origin: "http://127.0.0.1:1",
            title: "Trusted Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 10,
            duration: 120,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            hasTrustedMediaIntent: true
        )
        engine.handleValidatedMediaSnapshot(trustedSnapshot)
        engine.selectTab(id: otherTab.id)
        XCTAssertEqual(engine.floatingVideoSession?.sourceTabID, videoTab.id)
        if case .floating(let session) = engine.videoPresentationMode {
            XCTAssertEqual(session.sourceTabID, videoTab.id)
        } else {
            XCTFail("Expected .floating presentation mode, got \(engine.videoPresentationMode)")
        }

        // A97: Interaction mode toggles cleanly and resets to `.sequoiaControls` on dismissal.
        XCTAssertEqual(engine.floatingInteractionMode, .sequoiaControls)
        engine.toggleFloatingInteractionMode()
        XCTAssertEqual(engine.floatingInteractionMode, .pageControls)

        // A110: System PiP snapshot transitions exclusively to `.systemPiP` and parks source WebView via `backgroundSystemPiPWebView`.
        let pipSnapshot = WebMediaSnapshot(
            tabID: videoTab.id,
            identity: videoTab.identity,
            documentGeneration: 1,
            origin: "http://127.0.0.1:1",
            title: "Trusted Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 12,
            duration: 120,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isSystemPiP: true,
            isUserInitiated: true,
            hasTrustedMediaIntent: true
        )
        engine.handleValidatedMediaSnapshot(pipSnapshot)
        XCTAssertNil(engine.floatingVideoSession)
        XCTAssertEqual(engine.floatingInteractionMode, .sequoiaControls)
        XCTAssertEqual(engine.systemPiPTabID, videoTab.id)
        XCTAssertTrue(engine.backgroundSystemPiPWebView === registry.existingWebView(for: videoTab.id))
        XCTAssertEqual(engine.videoPresentationMode, .systemPiP(tabID: videoTab.id, identity: videoTab.identity))

        // A112: Bounded recovery stops at max 2 attempts per document generation (never loops infinitely).
        // Stop any racing loopback port-1 provisional load so documentGeneration stays constant across the 3 attempts.
        registry.existingWebView(for: videoTab.id)?.stopLoading()
        let docGenBeforeRecovery = engine.mediaBridgeCoordinator.currentDocumentGeneration(for: videoTab.id)
        _ = await engine.recoverVideoPresentation(for: videoTab.id)
        _ = await engine.recoverVideoPresentation(for: videoTab.id)
        let thirdAttempt = await engine.recoverVideoPresentation(for: videoTab.id)
        XCTAssertEqual(engine.mediaBridgeCoordinator.currentDocumentGeneration(for: videoTab.id), docGenBeforeRecovery)
        XCTAssertFalse(thirdAttempt, "Third recovery attempt in same document generation must stop cleanly")
        if case .unavailable(let tabID, let reason) = engine.videoPresentationMode {
            XCTAssertEqual(tabID, videoTab.id)
            XCTAssertTrue(reason.contains("limit"))
        } else {
            XCTFail("Expected .unavailable after bounded recovery attempts exhausted, got \(engine.videoPresentationMode)")
        }
        XCTAssertFalse(engine.videoDiagnosticEvents.isEmpty)
        XCTAssertTrue(engine.videoDiagnosticEvents.allSatisfy { !$0.detail.contains("http://") })
    }

    func testA96MediaBridgeTypedAsyncCommandDispatchDecodingAndDirtyFormParsing() async {
        let coordinator = MediaBridgeCoordinator()
        let tabID = UUID()
        let spaceID = Self.sharedDisposableSpaces[0].id
        let pageURL = URL(string: "http://127.0.0.1:8765/editor")!
        let origin = "http://127.0.0.1:8765"

        // 1. All new Phase 6.1 commands encode cleanly.
        for (cmd, expectedAction) in [
            (MediaBridgeCommand.exitFullscreen, "exitFullscreen"),
            (MediaBridgeCommand.exitSystemPiP, "exitSystemPiP"),
            (MediaBridgeCommand.reconcilePresentation, "reconcilePresentation"),
            (MediaBridgeCommand.probeVideoFrames, "probeVideoFrames"),
            (MediaBridgeCommand.probeDirtyFormState, "probeDirtyFormState"),
        ] {
            let encoded = MediaBridgeCoordinator.encodeCommandArguments(cmd)
            XCTAssertEqual(encoded?.action, expectedAction)
        }

        // 2. Typed decoding handles structured statuses, probe metrics, and Promise rejections.
        let okResult = MediaBridgeCoordinator.decodeCommandResult(
            .success([
                "status": "success",
                "presentationMode": "inline",
                "isPlaying": true,
                "totalVideoFrames": 42,
                "videoRectValid": true,
                "hasUnsavedChanges": true,
                "hasBeforeUnloadHandler": false,
            ] as [String: Any])
        )
        XCTAssertTrue(okResult.isSuccess)
        XCTAssertEqual(okResult.presentationMode, "inline")
        XCTAssertEqual(okResult.totalVideoFrames, 42)
        XCTAssertEqual(okResult.videoRectValid, true)
        XCTAssertEqual(okResult.hasUnsavedChanges, true)
        XCTAssertEqual(okResult.hasBeforeUnloadHandler, false)

        let activationErr = NSError(
            domain: "WKErrorDomain",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "NotAllowedError: user gesture required"]
        )
        let activationResult = MediaBridgeCoordinator.decodeCommandResult(.failure(activationErr))
        XCTAssertEqual(activationResult.status, .userActivationRequired)

        let genericErr = NSError(
            domain: "WKErrorDomain",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Promise rejected"]
        )
        XCTAssertEqual(MediaBridgeCoordinator.decodeCommandResult(.failure(genericErr)).status, .rejectedPromise)

        // 3. Stale expectedDocumentGeneration returns `.expiredDocument` immediately without evaluating JS.
        let registry = makeTrackedRegistry()
        let probeTab = BrowserTab(identity: .space(spaceID))
        let webView = registry.webView(for: probeTab)
        defer {
            registry.removeWebView(for: probeTab.id)
        }
        _ = coordinator.advanceDocumentGeneration(for: tabID)
        _ = coordinator.advanceDocumentGeneration(for: tabID)
        let expiredResult = await coordinator.dispatchAsync(
            .probeVideoFrames,
            to: webView,
            expectedTabID: tabID,
            expectedDocumentGeneration: 1
        )
        XCTAssertEqual(expiredResult.status, .expiredDocument)

        // 4. `dirtyForm` message strictly requires booleans and never accepts string values.
        let dirtyAccepted = coordinator.validateAndParse(
            payload: [
                "type": "dirtyForm",
                "origin": origin,
                "documentGeneration": 2,
                "hasUnsavedChanges": true,
                "hasBeforeUnloadHandler": false,
            ],
            tabID: tabID,
            identity: .space(spaceID),
            webViewMatches: true,
            isMainFrame: true,
            expectedWebViewURL: pageURL
        )
        if case .accepted(.dirtyForm(let parsedTabID, let state)) = dirtyAccepted {
            XCTAssertEqual(parsedTabID, tabID)
            XCTAssertTrue(state.hasUnsavedChanges)
            XCTAssertFalse(state.hasBeforeUnloadHandler)
            XCTAssertTrue(state.requiresConfirmation)
        } else {
            XCTFail("Expected accepted dirtyForm event, got \(dirtyAccepted)")
        }

        let dirtyBadType = coordinator.validateAndParse(
            payload: [
                "type": "dirtyForm",
                "origin": origin,
                "documentGeneration": 2,
                "hasUnsavedChanges": "secret form text",
                "hasBeforeUnloadHandler": false,
            ],
            tabID: tabID,
            identity: .space(spaceID),
            webViewMatches: true,
            isMainFrame: true,
            expectedWebViewURL: pageURL
        )
        if case .rejected = dirtyBadType {} else {
            XCTFail("Non-boolean dirtyForm payload must be rejected")
        }
    }

    func testA93UnsavedWorkProtectionPromptsOnDirtyTabsAndNeverFalsePromptsOnCleanTabs() {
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

        // Clean tab closes directly with zero false prompt.
        let cleanTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/clean")!,
            title: "Clean"
        )
        engine.requestCloseTab(id: cleanTab.id)
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertNil(engine.tabStore.tab(withID: cleanTab.id))

        // Dirty tab prompts on close; "Stay on Page" preserves live tab & WebView; "Leave Page" closes cleanly.
        let dirtyTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/draft")!,
            title: "Draft"
        )
        engine.handleDirtyFormState(
            TabDirtyFormState(hasUnsavedChanges: true, hasBeforeUnloadHandler: false),
            for: dirtyTab.id
        )
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges)
        XCTAssertEqual(engine.tabStore.tab(withID: dirtyTab.id)?.hasUnsavedChanges, true)

        engine.requestCloseTab(id: dirtyTab.id)
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.title, "Leave this page?")
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.message, "Changes you made may not be saved.")
        XCTAssertNotNil(engine.tabStore.tab(withID: dirtyTab.id))
        XCTAssertNotNil(registry.existingWebView(for: dirtyTab.id))

        engine.cancelPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertNotNil(engine.tabStore.tab(withID: dirtyTab.id))
        XCTAssertNotNil(registry.existingWebView(for: dirtyTab.id))

        engine.requestCloseTab(id: dirtyTab.id)
        XCTAssertNotNil(engine.pendingUnsavedWorkPrompt)
        engine.confirmPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertNil(engine.tabStore.tab(withID: dirtyTab.id))

        // `clearAllDirtyFormStatesForTermination()` clears dirty flags across all tabs.
        let quitDirtyTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/draft2")!,
            title: "Draft 2"
        )
        engine.handleDirtyFormState(TabDirtyFormState(hasUnsavedChanges: true), for: quitDirtyTab.id)
        XCTAssertTrue(engine.hasAnyTabWithUnsavedChanges)
        engine.clearAllDirtyFormStatesForTermination()
        XCTAssertFalse(engine.hasAnyTabWithUnsavedChanges)
        XCTAssertEqual(engine.tabStore.tab(withID: quitDirtyTab.id)?.hasUnsavedChanges, false)
    }

    func testA94CameraAndMicrophonePermissionStateMachineWithMockAuthorizer() async throws {
        let storage = RecordingPhase61Storage()
        let mockAuthorizer = MockMediaCaptureAuthorizer()
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let designSpace = spaces[1].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry,
                storage: storage,
                mediaCaptureAuthorizer: mockAuthorizer
            )
        )

        let engTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "https://meet.example.test/room")!,
            title: "Meet"
        )
        let designTab = engine.openNewTab(
            in: .space(designSpace),
            url: URL(string: "https://meet.example.test/room")!,
            title: "Meet Design",
            activate: false
        )

        // 1. Insecure HTTP non-loopback origin is denied immediately without prompting.
        var insecureDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: engTab.id,
            originString: "http://insecure.example.test",
            resource: .camera,
            completion: OnceCompletion(fallback: .deny) { insecureDecision = $0 }
        )
        XCTAssertEqual(insecureDecision, .deny)
        XCTAssertNil(engine.pendingMediaPermissionPrompt)

        // 2. Default Ask -> Allow Once is ephemeral (grants once, does NOT persist to storage).
        let allowOnceExp = expectation(description: "allowOnce")
        var allowOnceDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: engTab.id,
            originString: "https://meet.example.test",
            resource: .microphone,
            completion: OnceCompletion(fallback: .deny) { decision in
                allowOnceDecision = decision
                allowOnceExp.fulfill()
            }
        )
        XCTAssertEqual(engine.pendingMediaPermissionPrompt?.resource, .microphone)
        engine.resolveMediaPermissionPrompt(decision: .allowOnce)
        await fulfillment(of: [allowOnceExp], timeout: 2.0)
        XCTAssertEqual(allowOnceDecision, .grant)
        await engine.flushPendingPersistenceWrites()
        let upsertsAfterAllowOnce = await storage.upsertPermissionCallCount
        XCTAssertEqual(upsertsAfterAllowOnce, 0, "Allow Once must stay ephemeral and never persist")

        // 3. Allow for Site persists in Engineering ONLY; subsequent Engineering request auto-grants while Design STILL prompts!
        let allowExp = expectation(description: "allowSite")
        var allowDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: engTab.id,
            originString: "https://meet.example.test",
            resource: .camera,
            completion: OnceCompletion(fallback: .deny) { decision in
                allowDecision = decision
                allowExp.fulfill()
            }
        )
        XCTAssertNotNil(engine.pendingMediaPermissionPrompt)
        engine.resolveMediaPermissionPrompt(decision: .allow)
        await fulfillment(of: [allowExp], timeout: 2.0)
        XCTAssertEqual(allowDecision, .grant)
        await engine.flushPendingPersistenceWrites()
        let savedEngPerms = try await storage.listSiteMediaPermissions(spaceID: engSpace)
        XCTAssertEqual(savedEngPerms.count, 1)
        XCTAssertEqual(savedEngPerms.first?.decision, .allow)

        let repeatEngExp = expectation(description: "repeatEng")
        var repeatEngDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: engTab.id,
            originString: "https://meet.example.test",
            resource: .camera,
            completion: OnceCompletion(fallback: .deny) { decision in
                repeatEngDecision = decision
                repeatEngExp.fulfill()
            }
        )
        XCTAssertNil(engine.pendingMediaPermissionPrompt, "Saved Allow in same Space should not re-prompt")
        await fulfillment(of: [repeatEngExp], timeout: 2.0)
        XCTAssertEqual(repeatEngDecision, .grant)

        // Design Space MUST still prompt (strict Space isolation!).
        var designDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: designTab.id,
            originString: "https://meet.example.test",
            resource: .camera,
            completion: OnceCompletion(fallback: .deny) { designDecision = $0 }
        )
        XCTAssertEqual(engine.pendingMediaPermissionPrompt?.tabID, designTab.id)
        // Resolving Don't Allow denies and persists `.deny` in Design.
        engine.resolveMediaPermissionPrompt(decision: .deny)
        XCTAssertEqual(designDecision, .deny)

        // 4. Revocation removes saved Allow in Engineering and restores Ask default.
        engine.revokeSiteMediaPermission(spaceID: engSpace, origin: "https://meet.example.test", resource: .camera)
        await engine.flushPendingPersistenceWrites()
        XCTAssertTrue(engine.siteMediaPermissions(inSpace: engSpace).isEmpty)

        // 5. Closing a tab while prompt is pending cancels safely with `.deny` strictly once.
        var closeCallCount = 0
        var closeDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: engTab.id,
            originString: "https://meet.example.test",
            resource: .camera,
            completion: OnceCompletion(fallback: .deny) { decision in
                closeCallCount += 1
                closeDecision = decision
            }
        )
        XCTAssertNotNil(engine.pendingMediaPermissionPrompt)
        engine.closeTab(id: engTab.id)
        XCTAssertEqual(closeCallCount, 1)
        XCTAssertEqual(closeDecision, .deny)
        XCTAssertNil(engine.pendingMediaPermissionPrompt)

        // 6. Private session permissions NEVER persist to storage and purge on private close.
        let upsertsBeforePrivate = await storage.upsertPermissionCallCount
        let privateSessionID = UUID()
        let privateTab = engine.openNewPrivateTab(
            sessionID: privateSessionID,
            url: URL(string: "https://meet.example.test/private")!
        )
        let privExp = expectation(description: "privateAllow")
        var privDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: privateTab.id,
            originString: "https://meet.example.test",
            resource: .microphone,
            completion: OnceCompletion(fallback: .deny) { decision in
                privDecision = decision
                privExp.fulfill()
            }
        )
        XCTAssertEqual(engine.pendingMediaPermissionPrompt?.isPrivate, true)
        XCTAssertEqual(engine.pendingMediaPermissionPrompt?.canPersistSiteChoice, false)
        engine.resolveMediaPermissionPrompt(decision: .allow)
        await fulfillment(of: [privExp], timeout: 2.0)
        XCTAssertEqual(privDecision, .grant)
        await engine.flushPendingPersistenceWrites()
        let upsertsAfterPrivate = await storage.upsertPermissionCallCount
        XCTAssertEqual(upsertsAfterPrivate, upsertsBeforePrivate, "Private permissions must NEVER touch storage")
        engine.closeActivePrivateSession()

        // 7. OS denied overrides saved site Allow cleanly.
        await mockAuthorizer.setStatus(.denied, for: .microphone)
        let osDeniedTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "https://meet.example.test/os-denied")!,
            title: "OS Denied"
        )
        let osExp = expectation(description: "osDenied")
        var osDecision: WKPermissionDecision?
        engine.evaluateMediaCapturePermissionRequest(
            tabID: osDeniedTab.id,
            originString: "https://meet.example.test",
            resource: .microphone,
            completion: OnceCompletion(fallback: .deny) { decision in
                osDecision = decision
                osExp.fulfill()
            }
        )
        engine.resolveMediaPermissionPrompt(decision: .allowOnce)
        await fulfillment(of: [osExp], timeout: 2.0)
        XCTAssertEqual(osDecision, .deny, "OS denial must prevent WebKit capture grant")
    }

    func testA98AndA99PrivateTabExplicitExclusionExpandedProtectionsAndA92IdentitySync() {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let designSpace = spaces[1].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        // A92: Active browsing identity callback stays synchronized across Space & Private switches.
        var notifiedIdentities: [BrowsingIdentity] = []
        engine.onActiveBrowsingIdentityChanged = { notifiedIdentities.append($0) }

        engine.selectSpace(id: designSpace)
        XCTAssertEqual(notifiedIdentities.last, .space(designSpace))

        let privateSessionID = UUID()
        let privateTab = engine.openNewPrivateTab(
            sessionID: privateSessionID,
            url: URL(string: "http://127.0.0.1:1/private-work")!
        )
        XCTAssertEqual(notifiedIdentities.last, .privateSession(privateSessionID))

        // Return to Engineering so `privateTab` sits idle in the background!
        engine.selectSpace(id: engSpace)
        XCTAssertEqual(notifiedIdentities.last, .space(engSpace))

        let normalIdleTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/normal-idle")!,
            title: "Normal Idle"
        )
        let dirtyTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/dirty-form")!,
            title: "Dirty Form"
        )
        engine.handleDirtyFormState(TabDirtyFormState(hasUnsavedChanges: true), for: dirtyTab.id)

        let activeTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/active")!,
            title: "Active"
        )

        // Backdate ALL tabs 60 minutes ago and mark ALL as verified idle!
        let now = Date()
        let sixtyMinAgo = now.addingTimeInterval(-60 * 60)
        for tab in engine.tabs {
            engine.tabStore.updateTab(id: tab.id) { $0.lastActiveAt = sixtyMinAgo }
        }
        let allIDs = Set(engine.tabs.map(\.id))

        // A99: Private tab gets explicit `.privateSession` protection!
        let evaluations = engine.evaluateTabHibernation(
            now: now,
            autoEvictionEnabled: true,
            verifiedIdleTabs: allIDs
        )
        let privateEval = evaluations.first(where: { $0.tabID == privateTab.id })
        XCTAssertEqual(privateEval?.isEligibleForEviction, false)
        XCTAssertTrue(privateEval?.protectionReasons.contains(.privateSession) == true)

        let dirtyEval = evaluations.first(where: { $0.tabID == dirtyTab.id })
        XCTAssertEqual(dirtyEval?.isEligibleForEviction, false)
        XCTAssertTrue(dirtyEval?.protectionReasons.contains(.unsavedFormInput) == true)

        // Memory pressure sweep evicts ONLY `normalIdleTab` and NEVER evicts `privateTab` or `dirtyTab`!
        let evicted = engine.handleSystemMemoryPressure(now: now, verifiedIdleTabs: allIDs)
        XCTAssertEqual(evicted, [normalIdleTab.id])
        XCTAssertNotNil(registry.existingWebView(for: privateTab.id), "Private tab must NEVER be hibernated even under memory pressure (A99)")
        XCTAssertNotNil(registry.existingWebView(for: dirtyTab.id))
        XCTAssertNotNil(registry.existingWebView(for: activeTab.id))
        XCTAssertNil(registry.existingWebView(for: normalIdleTab.id))
        XCTAssertEqual(engine.tabStore.tab(withID: normalIdleTab.id)?.isHibernated, true)
        XCTAssertEqual(engine.tabStore.tab(withID: normalIdleTab.id)?.isPendingLazyLoad, true)

        // Reactivating hibernated tab clears `isHibernated` and `isPendingLazyLoad`.
        engine.selectTab(id: normalIdleTab.id)
        XCTAssertEqual(engine.activeTab.isHibernated, false)
        XCTAssertEqual(engine.activeTab.isPendingLazyLoad, false)
        XCTAssertNotNil(registry.existingWebView(for: normalIdleTab.id))

        // Direct policy check for all Phase 6.1 expanded protection reasons (A98).
        let policy = TabHibernationPolicy(idleThresholdSeconds: 900)
        let baseTab = BrowserTab(
            identity: .space(engSpace),
            isStartPage: false,
            title: "Test",
            url: URL(string: "http://127.0.0.1:1/test"),
            lastActiveAt: sixtyMinAgo
        )
        XCTAssertTrue(
            policy.evaluate(
                TabHibernationInput(tab: baseTab, isActiveTab: false, hasLiveWebView: true, isSystemPiP: true, isActivityVerifiedIdle: true, autoEvictionEnabled: true),
                now: now
            ).protectionReasons.contains(.systemPiP)
        )
        XCTAssertTrue(
            policy.evaluate(
                TabHibernationInput(tab: baseTab, isActiveTab: false, hasLiveWebView: true, isElementFullscreen: true, isActivityVerifiedIdle: true, autoEvictionEnabled: true),
                now: now
            ).protectionReasons.contains(.elementFullscreen)
        )
        XCTAssertTrue(
            policy.evaluate(
                TabHibernationInput(tab: baseTab, isActiveTab: false, hasLiveWebView: true, isTransitioningMedia: true, isActivityVerifiedIdle: true, autoEvictionEnabled: true),
                now: now
            ).protectionReasons.contains(.transitioningMedia)
        )
        XCTAssertTrue(
            policy.evaluate(
                TabHibernationInput(tab: baseTab, isActiveTab: false, hasLiveWebView: true, hasActivePermissionPrompt: true, isActivityVerifiedIdle: true, autoEvictionEnabled: true),
                now: now
            ).protectionReasons.contains(.activePermissionPrompt)
        )
        XCTAssertTrue(
            policy.evaluate(
                TabHibernationInput(tab: baseTab, isActiveTab: false, hasLiveWebView: true, isNavigating: true, isActivityVerifiedIdle: true, autoEvictionEnabled: true),
                now: now
            ).protectionReasons.contains(.activeNavigation)
        )
        XCTAssertTrue(
            policy.evaluate(
                TabHibernationInput(tab: baseTab, isActiveTab: false, hasLiveWebView: true, hasScreenShareOrUpload: true, isActivityVerifiedIdle: true, autoEvictionEnabled: true),
                now: now
            ).protectionReasons.contains(.screenCaptureOrUpload)
        )
    }

    func testA113LoopingVideoRemainsEligibleNearLoopBoundary() {
        // 1. MediaBridgeCoordinator parses `"isLooping": true` and defaults missing `"isLooping"` to `false`.
        let coordinator = MediaBridgeCoordinator()
        let parseTabID = UUID()
        let parseSpaceID = UUID()
        let fixtureURL = URL(string: "http://127.0.0.1:8765/phase61/youtube-watch")!
        let origin = "http://127.0.0.1:8765"
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let loopingPayload: [String: Any] = [
            "type": "state",
            "origin": origin,
            "documentGeneration": 1,
            "title": "Looping Short",
            "isPlaying": true,
            "isMuted": false,
            "volume": 0.9,
            "currentTime": 5.85,
            "duration": 6.0,
            "hasVideo": true,
            "videoWidth": 1280,
            "videoHeight": 720,
            "isPrimaryCandidate": true,
            "isUserInitiated": true,
            "hasTrustedMediaIntent": true,
            "isLooping": true,
        ]
        if case .accepted(.snapshot(let parsedLoop)) = coordinator.validateAndParse(
            payload: loopingPayload,
            tabID: parseTabID,
            identity: .space(parseSpaceID),
            webViewMatches: true,
            isMainFrame: true,
            expectedWebViewURL: fixtureURL,
            now: t0
        ) {
            XCTAssertTrue(parsedLoop.isLooping)
        } else {
            XCTFail("Expected looping payload to parse cleanly with isLooping == true")
        }

        var missingLoopingPayload = loopingPayload
        missingLoopingPayload.removeValue(forKey: "isLooping")
        missingLoopingPayload["documentGeneration"] = 2
        if case .accepted(.snapshot(let parsedDefault)) = coordinator.validateAndParse(
            payload: missingLoopingPayload,
            tabID: parseTabID,
            identity: .space(parseSpaceID),
            webViewMatches: true,
            isMainFrame: true,
            expectedWebViewURL: fixtureURL,
            now: t0.addingTimeInterval(2)
        ) {
            XCTAssertFalse(parsedDefault.isLooping, "Missing isLooping must default to false")
        } else {
            XCTFail("Expected payload omitting isLooping to parse cleanly with isLooping == false")
        }

        // 2. BrowserEngine: non-looping video at end does NOT auto-float; looping video at 5.85/6.0 DOES auto-float!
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
            title: "Loop Fixture"
        )
        let otherTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/article")!,
            title: "Article",
            activate: false
        )

        // Non-looping video at `currentTime == 180.0, duration == 180.0` must NOT auto-float (Phase 5.1 contract).
        let nonLoopingEnded = WebMediaSnapshot(
            tabID: videoTab.id,
            identity: videoTab.identity,
            documentGeneration: 1,
            origin: "http://127.0.0.1:1",
            title: "Ended Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.85,
            currentTime: 180.0,
            duration: 180.0,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            hasTrustedMediaIntent: true,
            isLooping: false
        )
        engine.handleValidatedMediaSnapshot(nonLoopingEnded)
        engine.selectTab(id: otherTab.id)
        XCTAssertNil(engine.floatingVideoSession, "Non-looping video at/past end must not auto-float")

        // Looping video at `currentTime == 5.85, duration == 6.0` MUST remain eligible and auto-float on tab switch!
        engine.selectTab(id: videoTab.id)
        let loopingNearWrap = WebMediaSnapshot(
            tabID: videoTab.id,
            identity: videoTab.identity,
            documentGeneration: 1,
            origin: "http://127.0.0.1:1",
            title: "Looping Clip",
            isPlaying: true,
            isMuted: false,
            volume: 0.85,
            currentTime: 5.85,
            duration: 6.0,
            hasVideo: true,
            videoWidth: 1280,
            videoHeight: 720,
            isPrimaryCandidate: true,
            isUserInitiated: true,
            hasTrustedMediaIntent: true,
            isLooping: true
        )
        engine.handleValidatedMediaSnapshot(loopingNearWrap)
        engine.selectTab(id: otherTab.id)
        XCTAssertEqual(
            engine.floatingVideoSession?.sourceTabID,
            videoTab.id,
            "Actively playing looping video must remain eligible for auto-floating across its final 0.25s boundary (A113)"
        )
    }

    func testA114TabHibernationDefaultsOffForFreshAndLegacySettings() throws {
        // 1. Fresh default settings default to `.off` (explicit opt-in required).
        XCTAssertEqual(BrowserSettings.default.tabHibernationThreshold, .off)
        XCTAssertFalse(BrowserSettings.default.tabHibernationThreshold.isEnabled)
        XCTAssertNil(BrowserSettings.default.tabHibernationThreshold.idleSeconds)

        // 2. Legacy settings JSON missing `"tabHibernationThreshold"` decodes cleanly to `.off`.
        let legacyJSON = """
        {
          "theme": "dark",
          "tabArchitecture": "vertical-sidebar",
          "contentBlockerEnabled": true
        }
        """
        let decoded = try JSONDecoder().decode(BrowserSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.tabHibernationThreshold, .off)
        XCTAssertFalse(decoded.tabHibernationThreshold.isEnabled)

        // 3. BrowserEngine initialized with default settings keeps hibernation disabled until opted in.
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
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .off)

        let bgTab = engine.openNewTab(
            in: .space(spaces[0].id),
            url: URL(string: "http://127.0.0.1:1/idle-default")!,
            title: "Idle"
        )
        _ = engine.openNewTab(
            in: .space(spaces[0].id),
            url: URL(string: "http://127.0.0.1:1/active-default")!,
            title: "Active"
        )
        let now = Date()
        engine.tabStore.updateTab(id: bgTab.id) { $0.lastActiveAt = now.addingTimeInterval(-3600) }
        let swept = engine.runSafeTabHibernationSweep(
            now: now,
            autoEvictionEnabled: engine.settings.tabHibernationThreshold.isEnabled,
            verifiedIdleTabs: [bgTab.id]
        )
        XCTAssertTrue(swept.isEmpty, "Default .off threshold must not auto-hibernate tabs")
        XCTAssertNotNil(registry.existingWebView(for: bgTab.id))
    }

    func testA115UnsavedWorkGuardsCoverNavigateReloadHistoryDeleteSpaceAndDataClearing() async {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let registry = makeTrackedRegistry(runtime: runtime)
        let spaces = Self.sharedDisposableSpaces
        let engSpace = spaces[0].id
        let designSpace = spaces[1].id
        let engine = track(
            BrowserEngine(
                runtime: runtime,
                tabStore: TabStore(spaces: spaces),
                registry: registry
            )
        )

        let dirtyTab = engine.openNewTab(
            in: .space(engSpace),
            url: URL(string: "http://127.0.0.1:1/form-editor")!,
            title: "Form Editor"
        )
        // A122: Cancel loopback port-1 provisional load immediately so async connection failure never races KVO/navigation flags.
        registry.existingWebView(for: dirtyTab.id)?.stopLoading()
        engine.tabStore.updateTab(id: dirtyTab.id) {
            $0.isLoading = false
            $0.canGoBack = true
            $0.canGoForward = true
        }
        engine.handleDirtyFormState(
            TabDirtyFormState(hasUnsavedChanges: true, hasBeforeUnloadHandler: false),
            for: dirtyTab.id
        )

        XCTAssertEqual(engine.dirtyTabIDs(inSpaceID: engSpace), [dirtyTab.id])
        XCTAssertTrue(engine.dirtyTabIDs(inSpaceID: designSpace).isEmpty)
        XCTAssertEqual(engine.dirtyTabIDsAcrossAllSpaces(), [dirtyTab.id])

        // 1. Navigate prompts and cancel preserves URL & dirty state.
        engine.requestNavigate(input: "http://127.0.0.1:1/other")
        XCTAssertEqual(
            engine.pendingUnsavedWorkPrompt?.action,
            .navigateTab(dirtyTab.id, input: "http://127.0.0.1:1/other")
        )
        engine.cancelPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        XCTAssertEqual(engine.activeTab.url, URL(string: "http://127.0.0.1:1/form-editor")!)

        // 2. Reload prompts.
        engine.requestReload(hard: false)
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.action, .reloadTab(dirtyTab.id, hard: false))
        engine.cancelPendingUnsavedWorkAction()

        // 3. History Back & Forward prompt.
        engine.requestGoBack()
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.action, .goBack(dirtyTab.id))
        engine.cancelPendingUnsavedWorkAction()

        engine.requestGoForward()
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.action, .goForward(dirtyTab.id))
        engine.cancelPendingUnsavedWorkAction()

        // 4. Clearing history ONLY (without site data or tabs) does NOT prompt and succeeds immediately.
        let historyOnlyResult = await engine.requestClearCurrentSpaceData(
            spaceID: engSpace,
            scope: DataClearingScope(
                clearHistory: true,
                clearSiteData: false,
                clearDownloads: false,
                clearBookmarksAndFavorites: false,
                clearSavedTabsAndPins: false
            )
        )
        XCTAssertEqual(historyOnlyResult?.outcome, .completeSuccess)
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)

        // 5. Clearing site data in Engineering DOES prompt and returns nil without unloading dirty tab.
        let siteDataScope = DataClearingScope(
            clearHistory: false,
            clearSiteData: true,
            clearDownloads: false,
            clearBookmarksAndFavorites: false,
            clearSavedTabsAndPins: false
        )
        let siteDataDeferred = await engine.requestClearCurrentSpaceData(spaceID: engSpace, scope: siteDataScope)
        XCTAssertNil(siteDataDeferred)
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.action, .clearSpaceData(engSpace, siteDataScope))
        XCTAssertNotNil(registry.existingWebView(for: dirtyTab.id))
        engine.cancelPendingUnsavedWorkAction()

        // 6. Clearing all browsing data with site data DOES prompt and returns nil.
        let clearAllDeferred = await engine.requestClearAllBrowsingData(scope: siteDataScope)
        XCTAssertNil(clearAllDeferred)
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.action, .clearAllData(siteDataScope))
        engine.cancelPendingUnsavedWorkAction()

        // 7. Deleting Engineering Space DOES prompt, returns nil, and confirming deletes the Space cleanly.
        let deleteDeferred = await engine.requestDeleteSpace(id: engSpace)
        XCTAssertNil(deleteDeferred)
        XCTAssertEqual(engine.pendingUnsavedWorkPrompt?.action, .deleteSpace(engSpace))
        XCTAssertTrue(engine.spaces.contains(where: { $0.id == engSpace }))

        engine.confirmPendingUnsavedWorkAction()
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(engine.spaces.contains(where: { $0.id == engSpace }))
    }

    func testA92OnPrivateSessionClosedFiresWhenLastPrivateTabCloses() {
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

        var closedSessionIDs: [UUID] = []
        engine.onPrivateSessionClosed = { closedSessionIDs.append($0) }

        let session1 = UUID()
        let priv1 = engine.openNewPrivateTab(sessionID: session1, url: URL(string: "http://127.0.0.1:1/p1")!)
        let priv2 = engine.openNewPrivateTab(sessionID: session1, url: URL(string: "http://127.0.0.1:1/p2")!)

        // Closing one of two private tabs must NOT fire `onPrivateSessionClosed`.
        engine.closeTab(id: priv1.id)
        XCTAssertTrue(closedSessionIDs.isEmpty)

        // Closing the final private tab MUST fire `onPrivateSessionClosed(session1)`.
        engine.closeTab(id: priv2.id)
        XCTAssertEqual(closedSessionIDs, [session1])

        // `closeActivePrivateSession()` also fires `onPrivateSessionClosed(session2)`.
        let session2 = UUID()
        _ = engine.openNewPrivateTab(sessionID: session2, url: URL(string: "http://127.0.0.1:1/p3")!)
        engine.closeActivePrivateSession()
        XCTAssertEqual(closedSessionIDs, [session1, session2])
    }
}
