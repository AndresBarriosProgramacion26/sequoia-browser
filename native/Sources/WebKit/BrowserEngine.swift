import AppKit
import AVFoundation
import Foundation
import Observation
import WebKit

/// Default system AVFoundation camera/microphone authorizer (A94).
/// Never prompts real hardware during automated tests (`isRunningTests == true`).
public struct SystemAVCaptureAuthorizer: MediaCaptureAuthorizing, Sendable {
    private let isRunningTests: Bool

    public init(isRunningTests: Bool = false) {
        self.isRunningTests = isRunningTests
    }

    public func authorizationStatus(for resource: MediaCaptureResource) async -> SystemMediaAuthorizationStatus {
        guard !isRunningTests else { return .denied }
        switch resource {
        case .camera:
            return Self.mapStatus(AVCaptureDevice.authorizationStatus(for: .video))
        case .microphone:
            return Self.mapStatus(AVCaptureDevice.authorizationStatus(for: .audio))
        case .cameraAndMicrophone:
            let cam = Self.mapStatus(AVCaptureDevice.authorizationStatus(for: .video))
            let mic = Self.mapStatus(AVCaptureDevice.authorizationStatus(for: .audio))
            if cam == .authorized && mic == .authorized { return .authorized }
            if cam == .denied || mic == .denied { return .denied }
            if cam == .restricted || mic == .restricted { return .restricted }
            return .notDetermined
        }
    }

    public func requestAccess(for resource: MediaCaptureResource) async -> Bool {
        guard !isRunningTests else { return false }
        switch resource {
        case .camera:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .microphone:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .cameraAndMicrophone:
            let cam = await AVCaptureDevice.requestAccess(for: .video)
            let mic = await AVCaptureDevice.requestAccess(for: .audio)
            return cam && mic
        }
    }

    private static func mapStatus(_ status: AVAuthorizationStatus) -> SystemMediaAuthorizationStatus {
        switch status {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .unavailable
        }
    }
}

/// Guarantees a WebKit delegate completion/decision handler is called at most once,
/// and supports deterministic cancellation on tab closure or teardown.
@MainActor
final class OnceCompletion<Value> {
    private var handler: (@MainActor (Value) -> Void)?
    private let fallback: Value

    init(fallback: Value, handler: @escaping @MainActor (Value) -> Void) {
        self.fallback = fallback
        self.handler = handler
    }

    var isPending: Bool {
        handler != nil
    }

    func complete(with value: Value) {
        guard let handler else { return }
        self.handler = nil
        handler(value)
    }

    func cancel() {
        complete(with: fallback)
    }
}

/// Main-actor browser controller coordinating `TabStore`, `WebViewRegistry`, `URLResolver`,
/// `BrowserSettings`, and WebKit navigation/UI delegates.
@MainActor
@Observable
public final class BrowserEngine: WebMediaCommandDispatching {
    public static let minimumZoom: Double = 0.5
    public static let maximumZoom: Double = 3.0
    public static let zoomStep: Double = 0.1

    private static let popupRateWindowSeconds: TimeInterval = 1.5
    private static let maxPopupsPerWindow = 2
    private static let maxAlertMessageLength = 2_000

    public let runtime: RuntimeEnvironment
    public private(set) var tabStore: TabStore
    public let registry: WebViewRegistryManaging
    public let urlResolver: URLResolving
    public let commandSearch: CommandSearching
    public let storage: BrowserStorageManaging
    private let contentBlocker: ContentBlockingManaging
    public let downloadManager: DownloadManager
    public var settings: BrowserSettings

    /// Phase 4 content-blocker compilation/protection status (strictly honest; never fabricates blocked counts).
    public private(set) var contentBlockerStatus: ContentBlockerStatus

    public var activeRuleSummary: ContentBlockerRuleSummary? { contentBlocker.activeRuleSummary }
    public var isContentBlockerEnabled: Bool { settings.contentBlockerEnabled }
    public var canDeleteSpace: Bool { tabStore.spaces.count > 1 }

    /// Surfaces storage initialization, recovery, or degraded temporary-session status (A03/A21/A30).
    public private(set) var storageAvailabilityState: StorageAvailabilityState

    /// Explicit session restoration lifecycle state guarding against overwriting unread data (A69).
    public private(set) var sessionRestoreStatus: SessionRestoreStatus

    /// True when normal-Space session mutations have occurred since the last successful flush (A67/A73).
    public private(set) var hasUnsavedNormalSessionChanges: Bool = false

    /// Surfaces database corruption recovery information from Phase 3 GRDB storage when present.
    public var databaseRecoveryNotice: DatabaseRecoveryNotice?

    /// Surfaces the most recent non-cancelled persistence failure (A10/A62).
    public var lastPersistenceError: String?

    /// Pending tab ID awaiting explicit user confirmation to promote into a cross-Space `GlobalPin` (A12).
    public var pendingSharePinConfirmationTabID: UUID?

    /// Phase 5 isolated-world web media bridge coordinator & safe hibernation policy.
    public let mediaBridgeCoordinator: MediaBridgeCoordinator
    public private(set) var hibernationPolicy: TabHibernationPolicy

    /// Phase 6.4 privacy-first, zero-cookie Start Page favicon cache & direct-origin fetcher.
    public let faviconCache: FaviconCacheStore

    /// Validated per-tab web media snapshots keyed by tab UUID (non-observable to eliminate 1 Hz SwiftUI invalidations; A127 #3).
    @ObservationIgnored
    public private(set) var webMediaSnapshots: [UUID: WebMediaSnapshot] = [:]

    /// Volatile 1 Hz floating-video playback state observed exclusively by isolated overlay controls (A127 #3).
    public let floatingVideoPlaybackState = FloatingVideoPlaybackState()

    /// Structural floating-video session observed by shell layout — mutated ONLY on start, dismiss,
    /// source tab change, aspect ratio change, document generation change, or source origin change (A127 #3).
    public private(set) var floatingVideoPresentation: FloatingVideoSession?

    /// Latest floating-video session including volatile playback fields (non-observable storage; A127 #3).
    @ObservationIgnored
    private var latestFloatingVideoSession: FloatingVideoSession?

    /// Backward-compatible view of the active floating session including latest playback fields.
    /// Reading this registers observation on structural `floatingVideoPresentation` only.
    public var floatingVideoSession: FloatingVideoSession? {
        _ = floatingVideoPresentation
        return latestFloatingVideoSession
    }

    /// Phase 6.1 unified single-owner video presentation state machine (A107–A112).
    public private(set) var videoPresentationMode: VideoPresentationMode = .inline
    public private(set) var floatingInteractionMode: FloatingVideoInteractionMode = .sequoiaControls
    public private(set) var floatingVideoStatusNotice: String? = nil
    public private(set) var activeFullscreenTabID: UUID? = nil
    public private(set) var systemPiPTabID: UUID? = nil
    public var videoDiagnosticsEnabled: Bool = false
    public private(set) var videoDiagnosticEvents: [VideoDiagnosticEvent] = []
    public private(set) var lastVideoRecoveryOutcome: VideoRecoveryOutcome? = nil

    /// Phase 6.1 unsaved work confirmation prompt (A93) & camera/microphone permission prompt (A94).
    public private(set) var pendingUnsavedWorkPrompt: PendingUnsavedWorkPrompt?
    public private(set) var pendingMediaPermissionPrompt: PendingMediaPermissionPrompt?

    /// Returns the live source `WKWebView` for the active floating video ONLY when viewing a different
    /// tab within the exact same browsing identity.
    public var floatingVideoWebView: WKWebView? {
        guard let session = floatingVideoPresentation,
              session.sourceTabID != activeTabID,
              session.identity == activeTab.identity
        else {
            return nil
        }
        return registry.existingWebView(for: session.sourceTabID)
    }

    /// Returns a background `WKWebView` currently hosting native macOS System PiP so `WebViewStageNSView`
    /// keeps it window-attached (preventing black-screen PiP teardown while viewing another tab or Start Page).
    public var backgroundSystemPiPWebView: WKWebView? {
        guard let pipID = systemPiPTabID,
              pipID != activeTabID,
              pipID != floatingVideoPresentation?.sourceTabID
        else {
            return nil
        }
        return registry.existingWebView(for: pipID)
    }

    /// True whenever any live tab is currently in or transitioning through WebKit element fullscreen.
    public var isAnyWebViewInElementFullscreen: Bool {
        if activeFullscreenTabID != nil { return true }
        return tabStore.tabs.contains { tab in
            if let webView = registry.existingWebView(for: tab.id) {
                return webView.fullscreenState != .notInFullscreen
            }
            return false
        }
    }

    public var hasAnyTabWithUnsavedChanges: Bool {
        tabStore.tabs.contains { tab in
            dirtyFormStateByTab[tab.id]?.requiresConfirmation == true || tab.hasUnsavedChanges
        }
    }

    /// Phase 5 audio-control availability backed by the isolated-world media bridge.
    public var isTabAudioControlAvailable: Bool { true }

    /// Native Find in Page state backed by public `WKWebView.find(_:configuration:)`.
    public var findState: FindInPageState = FindInPageState()

    /// Editable 12-slot Start Page favorites per normal Space (empty by default; never populated with demo mocks).
    public var favoritesBySpace: [UUID: [FavoriteSlot]]

    /// In-memory bookmarks and history snapshots for the active Space (populated by Phase 3 storage).
    public var bookmarksForActiveSpace: [BookmarkRecord] = []
    public var recentHistoryForActiveSpace: [HistoryRecord] = []

    /// Surfaces the most recent URL validation rejection (`javascript:`, `file:`, credentials, malformed URL).
    public var lastRejectionNotice: URLRejectionReason?
    /// Optional status notice when an unsolicited popup storm is suppressed.
    public var lastPopupBlockedNotice: String?

    /// Phase 3 persistence hook fired on committed normal-Space navigations (never fired for private tabs).
    @ObservationIgnored
    public var onNavigationCommitted: (@MainActor (BrowserTab, URL, String) -> Void)?

    /// Phase 3 persistence hook fired when normal-Space session topology changes (never fired for private tabs).
    @ObservationIgnored
    public var onSessionChanged: (@MainActor () -> Void)?

    /// Phase 3 persistence hook fired when `settings` is mutated through settings helpers.
    @ObservationIgnored
    public var onSettingsChanged: (@MainActor (BrowserSettings) -> Void)?

    /// Phase 3 persistence hook fired when a Space's 12 editable Start Page favorite slots change.
    @ObservationIgnored
    public var onFavoritesChanged: (@MainActor (UUID, [FavoriteSlot]) -> Void)?

    /// Phase 5 media bridge callbacks fired on validated snapshots and tab media clear events.
    @ObservationIgnored
    public var onWebMediaSnapshot: (@MainActor (WebMediaSnapshot) -> Void)?

    @ObservationIgnored
    public var onWebMediaCleared: (@MainActor (UUID) -> Void)?

    /// Phase 6.1 active browsing identity sync callback (A92) for keeping Music/Now Playing authorization locked.
    @ObservationIgnored
    public var onActiveBrowsingIdentityChanged: (@MainActor (BrowsingIdentity) -> Void)?

    /// Phase 6.1 defense-in-depth hook fired when a private session closes completely (A92).
    @ObservationIgnored
    public var onPrivateSessionClosed: (@MainActor (UUID) -> Void)?

    /// Internal test hook fired whenever `sendMediaCommand(_:to:)` dispatches a command to a live tab.
    @ObservationIgnored
    internal var onMediaCommandDispatched: (@MainActor (MediaBridgeCommand, UUID) -> Void)?

    /// Internal test hooks for deterministic Phase 6.2 recovery, surface attachment, and hibernation probe testing.
    @ObservationIgnored
    internal var recoveryCommandOverride: (@MainActor (MediaBridgeCommand, UUID) async -> MediaBridgeCommandResult)?

    @ObservationIgnored
    internal var surfaceAttachmentOverrideForTests: (@MainActor (WKWebView) -> Bool)?

    @ObservationIgnored
    internal var hibernationProbeOverride: (@MainActor (UUID) async -> MediaBridgeCommandResult)?

    @ObservationIgnored
    private var delegateCoordinator: WebKitDelegateCoordinator?

    @ObservationIgnored
    private var observationsByTab: [UUID: [NSKeyValueObservation]] = [:]

    @ObservationIgnored
    private var tabIDByWebView: [ObjectIdentifier: UUID] = [:]

    @ObservationIgnored
    private var registeredCleanupTabIDs: Set<UUID> = []

    @ObservationIgnored
    private var pendingDialogCancellations: [UUID: [UUID: @MainActor () -> Void]] = [:]

    @ObservationIgnored
    private var popupTimestampsByOpener: [UUID: [Date]] = [:]

    @ObservationIgnored
    private var lastCommittedURLByTab: [UUID: URL] = [:]

    @ObservationIgnored
    private let fileUploadChooser: FileUploadChoosing

    @ObservationIgnored
    private var findGeneration: UInt64 = 0

    private struct ScopedWriteToken: Sendable, Equatable {
        let category: PersistenceWriteCategory
        let spaceID: UUID?
        let globalGeneration: UInt64
        let spaceGeneration: UInt64
    }

    private struct StructuralSessionFingerprint: Sendable, Equatable {
        struct TabKey: Sendable, Equatable {
            let id: UUID
            let spaceID: UUID
            let pinID: UUID?
            let isPinned: Bool
            let title: String
            let url: String?
            let sortOrder: Int
        }

        let spaces: [BrowserSpace]
        let globalPins: [GlobalPin]
        let savedTabs: [TabKey]
        let selectedTabBySpace: [UUID: UUID]
        let activeSpaceID: UUID

        init(snapshot: SessionSnapshot) {
            self.spaces = snapshot.spaces
            self.globalPins = snapshot.globalPins
            self.savedTabs = snapshot.savedTabs.map {
                TabKey(
                    id: $0.id,
                    spaceID: $0.spaceID,
                    pinID: $0.pinID,
                    isPinned: $0.isPinned,
                    title: $0.title,
                    url: $0.url,
                    sortOrder: $0.sortOrder
                )
            }
            self.selectedTabBySpace = snapshot.selectedTabBySpace
            self.activeSpaceID = snapshot.activeSpaceID
        }
    }

    @ObservationIgnored
    private var pendingSessionSaveTask: Task<Void, Never>?

    @ObservationIgnored
    private var pendingSessionSaveIsStructural = false

    @ObservationIgnored
    private var lastPersistedSessionFingerprint: StructuralSessionFingerprint?

    @ObservationIgnored
    private var lastPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var pendingPersistenceCount: Int = 0

    @ObservationIgnored
    private var isCapturingFlushErrors: Bool = false

    private struct UnresolvedPersistenceEntry {
        let key: String
        let token: ScopedWriteToken
        let reason: String
        let retryOperation: @Sendable () async throws -> Void
    }

    @ObservationIgnored
    private var flushCapturedErrors: [String] = []

    @ObservationIgnored
    private var unresolvedPersistenceFailures: [String: UnresolvedPersistenceEntry] = [:]

    public var hasUnresolvedPersistenceFailures: Bool {
        !unresolvedPersistenceFailures.isEmpty || downloadManager.hasUnresolvedPersistenceFailures
    }

    @ObservationIgnored
    private var globalWriteGenByCategory: [PersistenceWriteCategory: UInt64] = [:]

    @ObservationIgnored
    private var spaceWriteGenByCategory: [PersistenceWriteCategory: [UUID: UInt64]] = [:]

    @ObservationIgnored
    private var metadataRefreshGeneration: UInt64 = 0

    @ObservationIgnored
    private var hasBootstrappedSession = false

    @ObservationIgnored
    private var hasCompletedInitialRestore = false

    @ObservationIgnored
    private var inFlightBootstrapTask: Task<Void, Never>?

    @ObservationIgnored
    private var userTouchedTabIDsBeforeRestore: Set<UUID> = []

    @ObservationIgnored
    private var userSelectedSpaceBeforeRestore: UUID?

    @ObservationIgnored
    private var userPerformedPreRestoreActivity = false

    @ObservationIgnored
    private var lastRecordedHistoryURLByTab: [UUID: String] = [:]

    @ObservationIgnored
    private var lastRecordedHistoryTitleByTab: [UUID: String] = [:]

    @ObservationIgnored
    private var bookmarksCacheBySpace: [UUID: [BookmarkRecord]] = [:]

    @ObservationIgnored
    private var historyCacheBySpace: [UUID: [HistoryRecord]] = [:]

    /// Per-Space normalized hosts where content blocking is paused (persisted in SQLite for normal Spaces).
    private var siteExceptionsBySpace: [UUID: Set<String>] = [:]

    /// Per-private-session normalized hosts where content blocking is paused (strictly in-memory; never persisted).
    private var privateSiteExceptionsBySession: [UUID: Set<String>] = [:]

    /// Navigations held because initial content-blocker compilation failed (`.unavailable`) until explicit user decision.
    private var pendingBlockedNavigationByTab: [UUID: URL] = [:]

    @ObservationIgnored
    private var deletedSpaceIDs: Set<UUID> = []

    @ObservationIgnored
    private var contentBlockerPrepareTask: Task<Void, Never>?

    @ObservationIgnored
    private var pendingProtectedLoadTasksByTab: [UUID: Task<Void, Never>] = [:]

    @ObservationIgnored
    private var unprotectedAllowedHostByTab: [UUID: String] = [:]

    @ObservationIgnored
    private var appliedRulesStateByTab: [UUID: Bool] = [:]

    @ObservationIgnored
    private var suppressedAutoFloatTabIDs: Set<UUID> = []

    @ObservationIgnored
    private var floatingVideoEndedDismissTask: Task<Void, Never>?

    @ObservationIgnored
    private var userSelectedMediaOrder: [UUID: Date] = [:]

    @ObservationIgnored
    private let diagnosticRunID = UUID()

    @ObservationIgnored
    private var videoTransitionGeneration: UInt64 = 0

    @ObservationIgnored
    private var activeVideoTransitionToken: UUID?

    @ObservationIgnored
    private var activeVideoTransitionOwnerTabID: UUID?

    @ObservationIgnored
    private var activeVideoTransitionTask: Task<Void, Never>?

    @ObservationIgnored
    private var inFlightFloatingCommandTasksByTab: [UUID: [UUID: Task<Void, Never>]] = [:]

    @ObservationIgnored
    private var videoRecoveryAttemptsByDocKey: [String: Int] = [:]

    @ObservationIgnored
    private var activeRecoveryTabs: Set<UUID> = []

    @ObservationIgnored
    private var lastNotifiedActiveIdentity: BrowsingIdentity?

    @ObservationIgnored
    private var dirtyFormStateByTab: [UUID: TabDirtyFormState] = [:]

    /// Tabs with an active file selection, upload, or WebRTC/realtime capture signal (A121/A143).
    /// Cleared on committed navigation, process termination, tab closure, or when a later complete
    /// positive activity probe confirms no active upload/file-selection/RTC remains.
    @ObservationIgnored
    private var tabsWithActiveFileSelectionOrUpload: Set<UUID> = []

    /// Timestamp of the last active upload/file-selection/RTC signal per tab so completed uploads
    /// can be re-probed after a bounded cooldown without thrashing background tabs (A143).
    @ObservationIgnored
    private var lastUploadSignalAtByTab: [UUID: Date] = [:]

    internal static let uploadSignalReprobeCooldownSeconds: TimeInterval = 5 * 60

    /// Exponential probe failure/timeout backoff per `(tabID, docGen)` (A121 / Hotspot #11).
    @ObservationIgnored
    private var hibernationProbeBackoffByDocKey: [String: (failures: Int, nextAllowedAt: Date)] = [:]

    private var siteMediaPermissionsBySpace: [UUID: [SiteMediaPermissionRecord]] = [:]

    @ObservationIgnored
    private var privateMediaPermissionsBySession: [UUID: [String: [MediaCaptureResource: SitePermissionDecision]]] = [:]

    @ObservationIgnored
    private var pendingMediaPermissionResolution: (@MainActor (SitePermissionDecision) -> Void)?

    @ObservationIgnored
    private var pendingMediaPermissionCancelKey: (tabID: UUID, dialogID: UUID)?

    @ObservationIgnored
    private let mediaCaptureAuthorizer: any MediaCaptureAuthorizing

    @ObservationIgnored
    private var didFlushPersistentStoresForTermination = false

    @ObservationIgnored
    private var hibernationSchedulerTask: Task<Void, Never>?

    public init(
        runtime: RuntimeEnvironment = RuntimeEnvironment.detect(),
        tabStore: TabStore? = nil,
        registry: WebViewRegistryManaging? = nil,
        urlResolver: URLResolving = URLResolver(),
        commandSearch: CommandSearching = CommandSearchEngine(),
        storage: BrowserStorageManaging = NoOpBrowserStorage(),
        contentBlocker: ContentBlockingManaging = NoOpContentBlocker(status: .disabled),
        destinationChooser: DownloadDestinationChoosing? = nil,
        fileUploadChooser: FileUploadChoosing? = nil,
        mediaCaptureAuthorizer: (any MediaCaptureAuthorizing)? = nil,
        settings: BrowserSettings = .default,
        initialStorageState: StorageAvailabilityState? = nil
    ) {
        let resolvedTabStore = tabStore ?? TabStore(
            spaces: runtime.isDisposableProfile
                ? BrowserSpace.makeDisposableTestSeeds()
                : BrowserSpace.defaultSeeds
        )
        let resolvedRegistry = registry ?? WebViewRegistry(runtime: runtime)
        let resolvedStorageState: StorageAvailabilityState
        if let initialStorageState {
            resolvedStorageState = initialStorageState
        } else if String(describing: type(of: storage)).contains("ManagedBrowserStorage") {
            resolvedStorageState = .initializing
        } else {
            resolvedStorageState = .ready
        }

        var initialFavorites: [UUID: [FavoriteSlot]] = [:]
        for space in resolvedTabStore.spaces {
            initialFavorites[space.id] = FavoriteSlot.emptySlots(for: space.id)
        }

        self.runtime = runtime
        self.tabStore = resolvedTabStore
        self.registry = resolvedRegistry
        self.urlResolver = urlResolver
        self.commandSearch = commandSearch
        self.storage = storage
        self.contentBlocker = contentBlocker
        self.contentBlockerStatus = settings.contentBlockerEnabled ? contentBlocker.status : .disabled
        self.storageAvailabilityState = resolvedStorageState
        self.sessionRestoreStatus = (resolvedStorageState == .initializing) ? .notStarted : .emptyInitial
        self.downloadManager = DownloadManager(
            storage: storage,
            destinationChooser: destinationChooser,
            runtime: runtime
        )
        self.fileUploadChooser = fileUploadChooser ?? SystemFileUploadChooser(runtime: runtime)
        self.mediaCaptureAuthorizer = mediaCaptureAuthorizer ?? SystemAVCaptureAuthorizer(isRunningTests: runtime.isRunningTests)
        self.settings = settings
        self.favoritesBySpace = initialFavorites
        self.faviconCache = FaviconCacheStore(runtime: runtime)
        let mediaBridge = MediaBridgeCoordinator(allowFixtureHooks: runtime.isRunningTests)
        self.mediaBridgeCoordinator = mediaBridge
        self.hibernationPolicy = TabHibernationPolicy(
            idleThresholdSeconds: settings.tabHibernationThreshold.idleSeconds ?? TabHibernationPolicy.defaultIdleThresholdSeconds
        )
        self.delegateCoordinator = WebKitDelegateCoordinator(engine: self)
        if let concreteRegistry = resolvedRegistry as? WebViewRegistry {
            concreteRegistry.mediaBridgeCoordinator = mediaBridge
        }
        mediaBridge.resolveTabContext = { [weak self] webView in
            guard let self,
                  let tabID = self.lookupTabID(for: webView),
                  let tab = self.tabStore.tab(withID: tabID),
                  let expectedWebView = self.registry.existingWebView(for: tabID)
            else {
                return nil
            }
            return (
                context: MediaBridgeCoordinator.TabContext(
                    tabID: tabID,
                    identity: tab.identity,
                    expectedURL: tab.url
                ),
                expectedWebView: expectedWebView
            )
        }
        mediaBridge.onSnapshot = { [weak self] snapshot in
            self?.handleValidatedMediaSnapshot(snapshot)
        }
        mediaBridge.onCleared = { [weak self] tabID in
            self?.handleMediaBridgeCleared(for: tabID)
        }
        mediaBridge.onDirtyFormState = { [weak self] tabID, dirtyState in
            self?.handleDirtyFormState(dirtyState, for: tabID)
        }
        self.downloadManager.onPersistenceError = { [weak self] message in
            self?.lastPersistenceError = message
        }
        if !runtime.isRunningTests && settings.tabHibernationThreshold.isEnabled {
            startHibernationScheduler()
        }
    }

    // MARK: - Observed Convenience State

    public var spaces: [BrowserSpace] { tabStore.spaces }
    public var activeSpaceID: UUID { tabStore.activeSpaceID }
    public var activeSpace: BrowserSpace { tabStore.activeSpace }
    public var tabs: [BrowserTab] { tabStore.tabs }
    public var activeVisibleTabs: [BrowserTab] { tabStore.activeVisibleTabs }
    public var activeTabID: UUID { tabStore.activeTabID }
    public var activeTab: BrowserTab { tabStore.activeTab }
    public var globalPins: [GlobalPin] { tabStore.globalPins }
    public var canReopenClosedTab: Bool { tabStore.canReopenClosedTab() }
    public var hasActivePrivateSession: Bool { tabStore.hasActivePrivateSession }
    public var privateTabCount: Int { tabStore.privateTabCount }
    public var lastDownloadActionError: DownloadActionError? { downloadManager.lastActionError }

    public var canOpenActivePageExternally: Bool {
        !activeTab.isStartPage && PrivacyBoundary.isSafeForExternalBrowserHandoff(url: activeTab.url)
    }

    /// One-shot async storage initialization and session restoration (A03/A21/A30/A69/A70).
    /// Gates early session writes until restoration finishes and preserves any pre-restore user activity.
    public func bootstrapStorageAndRestoreSession() async {
        if let inFlight = inFlightBootstrapTask {
            await inFlight.value
            return
        }
        guard !hasBootstrappedSession else { return }
        hasBootstrappedSession = true

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.settings.contentBlockerEnabled {
                await self.prepareContentBlockerIfNeeded()
            } else {
                self.contentBlockerStatus = .disabled
            }
            let state = await self.storage.initializeStorageIfNeeded()
            self.storageAvailabilityState = state
            self.databaseRecoveryNotice = state.recoveryNotice

            if state.isPersistent {
                await self.restoreSession()
            } else {
                await self.refreshSpaceMetadata()
            }
        }
        inFlightBootstrapTask = task
        await task.value
        inFlightBootstrapTask = nil
    }

    public func retryStorageInitialization() async {
        if let inFlight = inFlightBootstrapTask {
            await inFlight.value
        }

        let state = await storage.retryStorageInitialization()
        storageAvailabilityState = state
        databaseRecoveryNotice = state.recoveryNotice

        if state.isPersistent {
            lastPersistenceError = nil
            let hadTemporaryActivity = userPerformedPreRestoreActivity || hasUnsavedNormalSessionChanges
            if !hasCompletedInitialRestore {
                await restoreSession()
                if sessionRestoreStatus.allowsSessionOverwrite && (hadTemporaryActivity || hasUnsavedNormalSessionChanges) {
                    await persistSessionNow()
                }
            } else {
                await persistSessionNow()
                await refreshSpaceMetadata()
            }
        }
    }

    // MARK: - Explicit Shutdown & Bounded Termination Flush (A67 / A73)

    /// Flushes pending normal persistence writes within a bounded timeout and reports the exact
    /// outcome honestly so app termination can warn the user instead of silently dropping writes.
    public func prepareForTermination(timeoutSeconds: TimeInterval = 5.0) async -> TerminationFlushReport {
        let deadline = Date().addingTimeInterval(max(0.05, timeoutSeconds))
        let remainingSeconds: () -> TimeInterval = {
            max(0.0, deadline.timeIntervalSinceNow)
        }

        if let bootstrap = inFlightBootstrapTask {
            let bootstrapResult = await awaitWithTimeout(seconds: remainingSeconds()) {
                await bootstrap.value
                return []
            }
            if !bootstrapResult.completed {
                let remaining = max(1, pendingPersistenceCount + downloadManager.pendingPersistenceOperationCount)
                return TerminationFlushReport(
                    outcome: .timedOut(pendingCount: remaining),
                    pendingOperationsRemaining: remaining
                )
            }
        }

        if case .degradedTemporary(_, let reason, _) = storageAvailabilityState,
           hasUnsavedNormalSessionChanges
        {
            return TerminationFlushReport(
                outcome: .degradedStorage(reason: reason),
                pendingOperationsRemaining: max(1, pendingPersistenceCount + downloadManager.pendingPersistenceOperationCount)
            )
        }

        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = nil

        flushCapturedErrors.removeAll()
        isCapturingFlushErrors = true
        defer { isCapturingFlushErrors = false }

        let waitResult = await awaitWithTimeout(seconds: remainingSeconds()) { [weak self] in
            guard let self else { return [] }
            if let task = self.lastPersistenceTask {
                await task.value
            }

            // A80: Retry all still-current unresolved pre-termination engine write failures
            // (pruning any whose scoped generation was invalidated by explicit clearing or Space deletion).
            self.unresolvedPersistenceFailures = self.unresolvedPersistenceFailures.filter {
                let token = $0.value.token
                let isDeletedSpace = token.spaceID.map { self.deletedSpaceIDs.contains($0) } ?? false
                return !isDeletedSpace && self.isWriteTokenCurrent(token)
            }

            var collectedErrors: [String] = []
            let pendingEntries = Array(self.unresolvedPersistenceFailures)
            for (key, entry) in pendingEntries {
                let isDeletedSpace = entry.token.spaceID.map { self.deletedSpaceIDs.contains($0) } ?? false
                guard !isDeletedSpace, self.isWriteTokenCurrent(entry.token) else {
                    self.unresolvedPersistenceFailures.removeValue(forKey: key)
                    continue
                }
                do {
                    try await entry.retryOperation()
                    self.unresolvedPersistenceFailures.removeValue(forKey: key)
                } catch is CancellationError {
                    collectedErrors.append("Persistence retry was cancelled.")
                } catch {
                    let message = error.localizedDescription
                    self.unresolvedPersistenceFailures[key] = UnresolvedPersistenceEntry(
                        key: entry.key,
                        token: entry.token,
                        reason: message,
                        retryOperation: entry.retryOperation
                    )
                    collectedErrors.append(message)
                }
            }

            // A80: Retry unresolved download persistence failures cleanly without resurrecting cleared downloads.
            let downloadErrors = await self.downloadManager.retryUnresolvedPersistenceFailuresCapturingErrors()
            for err in downloadErrors where !collectedErrors.contains(err) {
                collectedErrors.append(err)
            }

            // Save final normal session snapshot when persistent and restore status allows overwrite.
            if self.storageAvailabilityState.isPersistent && self.sessionRestoreStatus.allowsSessionOverwrite {
                let snapshot = self.makeSessionSnapshot()
                let sessionToken = self.captureWriteToken(category: .sessionSnapshot, spaceID: nil)
                let storage = self.storage
                do {
                    try await storage.saveSessionSnapshot(snapshot)
                    self.unresolvedPersistenceFailures.removeValue(forKey: "session")
                } catch is CancellationError {
                    collectedErrors.append("Session snapshot save was cancelled.")
                } catch {
                    let message = error.localizedDescription
                    self.lastPersistenceError = message
                    self.unresolvedPersistenceFailures["session"] = UnresolvedPersistenceEntry(
                        key: "session",
                        token: sessionToken,
                        reason: message,
                        retryOperation: {
                            try await storage.saveSessionSnapshot(snapshot)
                        }
                    )
                    if !collectedErrors.contains(message) {
                        collectedErrors.append(message)
                    }
                }
            }

            // A124: Synchronize persistent WebKit cookie jars / website data stores before WebView teardown.
            if !self.runtime.mode.shouldCleanupDirectoryOnTermination,
               let concreteRegistry = self.registry as? WebViewRegistry
            {
                await concreteRegistry.flushPersistentStoresForTermination()
                self.didFlushPersistentStoresForTermination = true
            }

            for err in self.flushCapturedErrors where !collectedErrors.contains(err) {
                if self.hasUnresolvedPersistenceFailures {
                    collectedErrors.append(err)
                }
            }
            return collectedErrors
        }

        if !waitResult.completed {
            let remaining = max(
                1,
                pendingPersistenceCount
                    + downloadManager.pendingPersistenceOperationCount
                    + unresolvedPersistenceFailures.count
            )
            return TerminationFlushReport(
                outcome: .timedOut(pendingCount: remaining),
                pendingOperationsRemaining: remaining
            )
        }

        if !waitResult.errors.isEmpty || hasUnresolvedPersistenceFailures {
            let reasons = waitResult.errors.isEmpty
                ? Array(unresolvedPersistenceFailures.values.map(\.reason))
                : waitResult.errors
            return TerminationFlushReport(
                outcome: .failed(reasons: reasons),
                pendingOperationsRemaining: max(
                    1,
                    pendingPersistenceCount
                        + downloadManager.pendingPersistenceOperationCount
                        + unresolvedPersistenceFailures.count
                )
            )
        }

        hasUnsavedNormalSessionChanges = false
        lastPersistenceError = nil
        return TerminationFlushReport(outcome: .succeeded, pendingOperationsRemaining: 0)
    }

    public func discardUnresolvedPersistenceFailures() {
        unresolvedPersistenceFailures.removeAll()
        downloadManager.discardUnresolvedPersistenceFailures()
        lastPersistenceError = nil
        hasUnsavedNormalSessionChanges = false
    }

    /// A84: Tears down live WebViews, removes disposable profile stores if in `.isolatedProfile`,
    /// and closes SQLite storage within a bounded timeout, surfacing errors/timeouts honestly.
    @discardableResult
    public func closeStorageForTermination(timeoutSeconds: TimeInterval = 3.0) async -> TerminationFlushReport {
        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = nil
        inFlightBootstrapTask?.cancel()
        inFlightBootstrapTask = nil
        contentBlockerPrepareTask?.cancel()
        contentBlockerPrepareTask = nil
        for task in pendingProtectedLoadTasksByTab.values {
            task.cancel()
        }
        pendingProtectedLoadTasksByTab.removeAll()
        pendingBlockedNavigationByTab.removeAll()
        unprotectedAllowedHostByTab.removeAll()
        appliedRulesStateByTab.removeAll()
        stopHibernationScheduler()
        activeVideoTransitionTask?.cancel()
        activeVideoTransitionTask = nil
        activeVideoTransitionToken = nil
        dismissFloatingVideo(pauseSource: false)
        systemPiPTabID = nil
        activeFullscreenTabID = nil
        videoPresentationMode = .inline
        cancelPendingMediaPermissionPrompt()
        pendingUnsavedWorkPrompt = nil
        dirtyFormStateByTab.removeAll()
        tabsWithActiveFileSelectionOrUpload.removeAll()
        lastUploadSignalAtByTab.removeAll()
        hibernationProbeBackoffByDocKey.removeAll()
        activeRecoveryTabs.removeAll()
        lastRecordedHistoryTitleByTab.removeAll()
        suppressedAutoFloatTabIDs.removeAll()
        userSelectedMediaOrder.removeAll()
        downloadManager.cancelAllActiveDownloads()

        // A124: If `prepareForTermination` was not already called, synchronize persistent cookies
        // to disk BEFORE tearing down live WebViews.
        if !runtime.mode.shouldCleanupDirectoryOnTermination,
           !didFlushPersistentStoresForTermination,
           let concreteRegistry = registry as? WebViewRegistry
        {
            let flushTimeout = min(timeoutSeconds, 1.5)
            _ = await awaitWithTimeout(seconds: flushTimeout) {
                await concreteRegistry.flushPersistentStoresForTermination()
                return []
            }
        }
        didFlushPersistentStoresForTermination = false

        for tab in tabStore.tabs {
            teardownTabResources(for: tab.id)
        }

        if runtime.mode.shouldCleanupDirectoryOnTermination {
            await registry.removeAllTrackedPersistentStores()
        }

        let storage = self.storage
        let closeResult = await awaitWithTimeout(seconds: timeoutSeconds) {
            do {
                try await storage.closeStorage()
                return []
            } catch {
                return [error.localizedDescription]
            }
        }

        if !closeResult.completed {
            return TerminationFlushReport(
                outcome: .timedOut(pendingCount: 1),
                pendingOperationsRemaining: 1
            )
        }
        if !closeResult.errors.isEmpty {
            return TerminationFlushReport(
                outcome: .failed(reasons: closeResult.errors),
                pendingOperationsRemaining: 1
            )
        }
        return TerminationFlushReport(outcome: .succeeded, pendingOperationsRemaining: 0)
    }

    public func shutdownAndCloseStorage() async {
        _ = await prepareForTermination(timeoutSeconds: 2.0)
        _ = await closeStorageForTermination(timeoutSeconds: 2.0)
    }

    private func awaitWithTimeout(
        seconds: TimeInterval,
        operation: @escaping @MainActor () async -> [String]
    ) async -> (completed: Bool, errors: [String]) {
        guard seconds > 0 else {
            return (false, [])
        }
        return await withCheckedContinuation { continuation in
            var resumed = false
            var timerTask: Task<Void, Never>?

            Task { @MainActor in
                let errors = await operation()
                if !resumed {
                    resumed = true
                    timerTask?.cancel()
                    continuation.resume(returning: (true, errors))
                }
            }

            timerTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(max(0.01, seconds)))
                if !resumed {
                    resumed = true
                    continuation.resume(returning: (false, []))
                }
            }
        }
    }

    public func dismissDownloadActionError() {
        downloadManager.dismissActionError()
    }

    /// Opens the active page in Safari or the user's default browser after verifying it is safe
    /// (refuses transient auth-secret callback URLs per A48 / SECURITY.md).
    @discardableResult
    public func openActivePageInExternalBrowser(preferSafari: Bool = true) -> Bool {
        guard !activeTab.isStartPage, let url = activeTab.url else {
            return false
        }
        guard PrivacyBoundary.isSafeForExternalBrowserHandoff(url: url) else {
            if PrivacyBoundary.containsAuthSecret(in: url) {
                lastRejectionNotice = .authSecretNotPersistable
            }
            return false
        }
        guard !runtime.isRunningTests else {
            return true
        }

        if preferSafari,
           let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari")
        {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: safariURL, configuration: config)
            return true
        }
        return NSWorkspace.shared.open(url)
    }

    public var activeDisplayDomain: String {
        urlResolver.displayDomain(for: activeTab.url)
    }

    public var activeDisplayURLString: String {
        urlResolver.displayURLString(for: activeTab.url)
    }

    public var activeSpaceFavorites: [FavoriteSlot] {
        favoritesBySpace[activeSpaceID] ?? FavoriteSlot.emptySlots(for: activeSpaceID)
    }

    /// Count of hibernated normal-Space tabs across the browser (displayed in Start Page Privacy & Memory card).
    public var hibernatedNormalTabCount: Int {
        tabStore.tabs.filter { !$0.isPrivate && $0.isHibernated }.count
    }

    /// Count of visible tabs in the currently active Space or private session.
    public var activeSpaceOpenTabCount: Int {
        activeVisibleTabs.count
    }

    /// Normalized hosts where content-blocking shields are currently paused in the active Space.
    public var activeSpacePausedShieldHosts: [String] {
        siteExceptions(inSpace: activeSpaceID)
    }

    public func applyStartPageTemplate(_ templateID: StartPageTemplateID) {
        updateSettings {
            $0.startPageTemplateID = templateID
            $0.startPageWallpaperID = templateID.pairedWallpaper
        }
    }

    public func applyStartPageWallpaper(_ wallpaperID: StartPageWallpaperID) {
        updateSettings {
            $0.startPageWallpaperID = wallpaperID
        }
    }

    // MARK: - Start Page Favorites, Command Search & Settings Helpers (Phase 2 & 6.4)

    @discardableResult
    public func addFavoriteShortcut(spaceID: UUID? = nil, title: String, url: String) -> Bool {
        let targetSpaceID = spaceID ?? activeSpaceID
        guard !deletedSpaceIDs.contains(targetSpaceID) else { return false }
        let slots = favoritesBySpace[targetSpaceID] ?? FavoriteSlot.emptySlots(for: targetSpaceID)
        guard let emptySlot = slots.first(where: \.isEmpty) else {
            return false
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            lastRejectionNotice = .malformedURL
            return false
        }
        let resolution = urlResolver.resolve(trimmedURL, searchConfig: settings.searchProvider)
        switch resolution {
        case .navigate(let validatedURL):
            guard PrivacyBoundary.isEligibleForPersistence(url: validatedURL) else {
                lastRejectionNotice = .authSecretNotPersistable
                return false
            }
            updateFavoriteSlot(
                spaceID: targetSpaceID,
                slotIndex: emptySlot.slotIndex,
                title: title,
                url: validatedURL.absoluteString
            )
            return true
        case .rejected(let reason):
            lastRejectionNotice = reason
            return false
        case .startPage, .search:
            lastRejectionNotice = .malformedURL
            return false
        }
    }

    public func updateFavoriteSlot(
        spaceID: UUID? = nil,
        slotIndex: Int,
        title: String,
        url: String?
    ) {
        let targetSpaceID = spaceID ?? activeSpaceID
        guard !deletedSpaceIDs.contains(targetSpaceID) else { return }
        var slots = favoritesBySpace[targetSpaceID] ?? FavoriteSlot.emptySlots(for: targetSpaceID)
        guard slots.indices.contains(slotIndex) else { return }

        let trimmedURL = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedURL.isEmpty {
            slots[slotIndex] = FavoriteSlot(slotIndex: slotIndex, spaceID: targetSpaceID)
            favoritesBySpace[targetSpaceID] = slots
            onFavoritesChanged?(targetSpaceID, slots)
            persistStartFavorites(spaceID: targetSpaceID, slots: slots)
            return
        }

        let resolution = urlResolver.resolve(trimmedURL, searchConfig: settings.searchProvider)
        switch resolution {
        case .navigate(let validatedURL):
            guard PrivacyBoundary.isEligibleForPersistence(url: validatedURL) else {
                lastRejectionNotice = .authSecretNotPersistable
                return
            }
            lastRejectionNotice = nil
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = trimmedTitle.isEmpty
                ? urlResolver.displayDomain(for: validatedURL)
                : trimmedTitle
            let sanitizedTitle = PrivacyBoundary.sanitizedTitle(resolvedTitle, fallbackURL: validatedURL)
            slots[slotIndex] = FavoriteSlot(
                slotIndex: slotIndex,
                spaceID: targetSpaceID,
                title: sanitizedTitle,
                url: validatedURL.absoluteString,
                bookmarkID: slots[slotIndex].bookmarkID
            )
            favoritesBySpace[targetSpaceID] = slots
            onFavoritesChanged?(targetSpaceID, slots)
            persistStartFavorites(spaceID: targetSpaceID, slots: slots)

        case .rejected(let reason):
            lastRejectionNotice = reason

        case .startPage, .search:
            lastRejectionNotice = .malformedURL
        }
    }

    public func clearFavoriteSlot(spaceID: UUID? = nil, slotIndex: Int) {
        updateFavoriteSlot(spaceID: spaceID, slotIndex: slotIndex, title: "", url: nil)
    }

    public func searchCommands(query: String, openInNewTab: Bool) -> [CommandPaletteItem] {
        commandSearch.search(
            query: query,
            openTabs: activeVisibleTabs,
            favorites: activeSpaceFavorites,
            bookmarks: bookmarksForActiveSpace,
            history: recentHistoryForActiveSpace,
            activeIdentity: activeTab.identity,
            openInNewTab: openInNewTab,
            searchConfig: settings.searchProvider
        )
    }

    /// Asynchronously merges FTS5 bookmarks & history from `storage` with open tabs & favorites.
    /// Private sessions bypass persistent storage completely (zero normal-profile suggestions).
    public func searchCommandsAsync(query: String, openInNewTab: Bool) async -> [CommandPaletteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if activeTab.isPrivate || trimmed.isEmpty {
            return searchCommands(query: query, openInNewTab: openInNewTab)
        }

        let spaceID = activeSpaceID
        let storage = self.storage
        async let dbBookmarksTask: [BookmarkRecord] = (try? await storage.searchBookmarks(
            spaceID: spaceID,
            query: trimmed,
            limit: 25
        )) ?? []
        async let dbHistoryTask: [HistoryRecord] = (try? await storage.searchHistory(
            spaceID: spaceID,
            query: trimmed,
            limit: 25
        )) ?? []

        let (dbBookmarks, dbHistory) = await (dbBookmarksTask, dbHistoryTask)
        guard !Task.isCancelled else {
            return []
        }

        // A75: Keep merge strictly bounded so 1,000+ bookmarks & 10,000+ history stay fast per keystroke.
        var mergedBookmarks = dbBookmarks
        var seenBookmarkURLs = Set(mergedBookmarks.map(\.url))
        for record in bookmarksForActiveSpace.prefix(50) where seenBookmarkURLs.insert(record.url).inserted {
            mergedBookmarks.append(record)
        }

        var mergedHistory = dbHistory
        var seenHistoryURLs = Set(mergedHistory.map(\.url))
        let fallbackHistoryCap = dbHistory.isEmpty ? 50 : 20
        for record in recentHistoryForActiveSpace.prefix(fallbackHistoryCap)
        where seenHistoryURLs.insert(record.url).inserted
        {
            mergedHistory.append(record)
        }

        return commandSearch.search(
            query: query,
            openTabs: activeVisibleTabs,
            favorites: activeSpaceFavorites,
            bookmarks: mergedBookmarks,
            history: mergedHistory,
            activeIdentity: activeTab.identity,
            openInNewTab: openInNewTab,
            searchConfig: settings.searchProvider
        )
    }

    // MARK: - Downloads Facade (Phase 3 / A23 / A27)

    public var downloads: [DownloadRecord] {
        downloadManager.downloads(for: activeTab.identity)
    }

    public var hasActiveDownloads: Bool {
        downloadManager.hasActiveDownloads(for: activeTab.identity)
    }

    public func cancelDownload(id: UUID) {
        downloadManager.cancelDownload(id: id)
    }

    public func removeDownloadRecord(id: UUID) {
        downloadManager.removeDownloadRecord(id: id)
    }

    @discardableResult
    public func openDownloadedFileExplicitly(id: UUID) -> Result<Void, DownloadActionError> {
        downloadManager.openDownloadedFileExplicitly(id: id)
    }

    @discardableResult
    public func openDownloadedFile(id: UUID) -> Result<Void, DownloadActionError> {
        openDownloadedFileExplicitly(id: id)
    }

    @discardableResult
    public func revealDownloadedFileInFinder(id: UUID) -> Result<Void, DownloadActionError> {
        downloadManager.revealDownloadedFileInFinder(id: id)
    }

    // MARK: - Find in Page (Public WKWebView.find API — Honest matchFound)

    public func presentFindBar() {
        findState.isPresented = true
    }

    public func dismissFindBar() {
        findGeneration &+= 1
        let previousCaseSensitive = findState.caseSensitive
        findState = FindInPageState(
            isPresented: false,
            query: "",
            matchFound: nil,
            caseSensitive: previousCaseSensitive
        )
    }

    public func performFind(query: String) {
        findState.isPresented = true
        findState.query = query
        executeFind(backwards: false)
    }

    public func findNext() {
        guard !findState.query.isEmpty else {
            findState.matchFound = nil
            return
        }
        executeFind(backwards: false)
    }

    public func findPrevious() {
        guard !findState.query.isEmpty else {
            findState.matchFound = nil
            return
        }
        executeFind(backwards: true)
    }

    private func executeFind(backwards: Bool) {
        findGeneration &+= 1
        let generation = findGeneration
        let query = findState.query

        guard !query.isEmpty, !activeTab.isStartPage, let webView = activeWebView else {
            findState.matchFound = nil
            return
        }

        let expectedTabID = activeTabID
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.caseSensitive = findState.caseSensitive
        config.wraps = true

        webView.find(query, configuration: config) { [weak self, weak webView] result in
            Task { @MainActor [weak self, weak webView] in
                guard let self,
                      self.findGeneration == generation,
                      self.activeTabID == expectedTabID,
                      let webView,
                      self.activeWebView === webView
                else {
                    return
                }
                self.findState.matchFound = result.matchFound
            }
        }
    }

    private func resetTransientTabState(dismissFindBar shouldDismissFindBar: Bool) {
        if shouldDismissFindBar {
            dismissFindBar()
        } else {
            findGeneration &+= 1
        }
        lastRejectionNotice = nil
        lastPopupBlockedNotice = nil
    }

    // MARK: - Bookmarks & Space Metadata Persistence (Normal Spaces Only)

    public var isCurrentTabBookmarked: Bool {
        guard !activeTab.isPrivate, !activeTab.isStartPage, let urlString = activeTab.url?.absoluteString else {
            return false
        }
        return bookmarksForActiveSpace.contains(where: { $0.url == urlString })
    }

    public func toggleBookmarkForCurrentTab() {
        guard !activeTab.isPrivate,
              !activeTab.isStartPage,
              let spaceID = activeTab.identity.spaceID,
              let url = activeTab.url
        else {
            return
        }

        let urlString = url.absoluteString
        let storage = self.storage

        if bookmarksForActiveSpace.contains(where: { $0.url == urlString }) {
            bookmarksForActiveSpace.removeAll(where: { $0.url == urlString })
            bookmarksCacheBySpace[spaceID] = bookmarksForActiveSpace
            enqueuePersistenceWrite(
                category: .bookmarksAndFavorites,
                spaceID: spaceID,
                failureKey: "bookmark:\(spaceID.uuidString):\(urlString)"
            ) { [weak self] in
                try await storage.deleteBookmarkByURL(spaceID: spaceID, url: urlString)
                await self?.refreshBookmarksAndFavorites(for: spaceID)
            }
        } else {
            guard PrivacyBoundary.isEligibleForPersistence(url: url) else {
                lastRejectionNotice = .authSecretNotPersistable
                return
            }
            let rawTitle = activeTab.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? urlResolver.displayDomain(for: url)
                : activeTab.title
            let cleanTitle = PrivacyBoundary.sanitizedTitle(rawTitle, fallbackURL: url)
            let record = BookmarkRecord(
                spaceID: spaceID,
                title: cleanTitle,
                url: urlString,
                isStartFavorite: false,
                sortOrder: bookmarksForActiveSpace.count
            )
            bookmarksForActiveSpace.append(record)
            bookmarksCacheBySpace[spaceID] = bookmarksForActiveSpace
            enqueuePersistenceWrite(
                category: .bookmarksAndFavorites,
                spaceID: spaceID,
                failureKey: "bookmark:\(spaceID.uuidString):\(urlString)"
            ) { [weak self] in
                _ = try await storage.upsertBookmark(record)
                await self?.refreshBookmarksAndFavorites(for: spaceID)
            }
        }
    }

    public func removeBookmark(id: Int64) {
        guard !activeTab.isPrivate, let spaceID = activeTab.identity.spaceID else { return }
        bookmarksForActiveSpace.removeAll(where: { $0.id == id })
        bookmarksCacheBySpace[spaceID] = bookmarksForActiveSpace
        let storage = self.storage
        enqueuePersistenceWrite(
            category: .bookmarksAndFavorites,
            spaceID: spaceID,
            failureKey: "bookmark-id:\(spaceID.uuidString):\(id)"
        ) { [weak self] in
            try await storage.deleteBookmark(id: id, spaceID: spaceID)
            await self?.refreshBookmarksAndFavorites(for: spaceID)
        }
    }

    public func refreshSpaceMetadata() async {
        metadataRefreshGeneration &+= 1
        let expectedGeneration = metadataRefreshGeneration
        let spaceID = activeSpaceID

        await refreshBookmarksAndFavorites(for: spaceID, expectedGeneration: expectedGeneration)
        let recent = (try? await storage.listRecentHistory(spaceID: spaceID, limit: 100)) ?? []
        let exceptions = (try? await storage.listSiteExceptions(spaceID: spaceID)) ?? []
        let permissions = (try? await storage.listSiteMediaPermissions(spaceID: spaceID)) ?? []
        guard !deletedSpaceIDs.contains(spaceID) else { return }
        historyCacheBySpace[spaceID] = recent
        siteExceptionsBySpace[spaceID] = Set(
            exceptions.filter(\.isProtectionDisabled).compactMap { SiteProtectionException.normalizeHost($0.host) }
        )
        siteMediaPermissionsBySpace[spaceID] = permissions
        if activeSpaceID == spaceID && metadataRefreshGeneration == expectedGeneration {
            recentHistoryForActiveSpace = recent
        }
        reapplyContentRules(in: .space(spaceID))
        await downloadManager.loadNormalDownloads(for: spaceID)
    }

    /// Strict throwing metadata refresh used after destructive clearing so read failures are
    /// reported honestly in `DataClearingResult` instead of swallowed (A72).
    private func refreshSpaceMetadataStrict(for spaceID: UUID) async throws {
        metadataRefreshGeneration &+= 1
        let expectedGeneration = metadataRefreshGeneration

        let bookmarks = try await storage.listBookmarks(spaceID: spaceID)
        let startFavorites = try await storage.listStartFavorites(spaceID: spaceID)
        let recent = try await storage.listRecentHistory(spaceID: spaceID, limit: 100)
        let exceptions = try await storage.listSiteExceptions(spaceID: spaceID)
        let permissions = try await storage.listSiteMediaPermissions(spaceID: spaceID)
        guard !deletedSpaceIDs.contains(spaceID) else { return }

        var slots = FavoriteSlot.emptySlots(for: spaceID)
        for favorite in startFavorites {
            let idx = favorite.sortOrder
            if slots.indices.contains(idx) {
                slots[idx] = FavoriteSlot(
                    slotIndex: idx,
                    spaceID: spaceID,
                    title: favorite.title,
                    url: favorite.url,
                    bookmarkID: favorite.id
                )
            }
        }
        favoritesBySpace[spaceID] = slots
        bookmarksCacheBySpace[spaceID] = bookmarks
        historyCacheBySpace[spaceID] = recent
        siteExceptionsBySpace[spaceID] = Set(
            exceptions.filter(\.isProtectionDisabled).compactMap { SiteProtectionException.normalizeHost($0.host) }
        )
        siteMediaPermissionsBySpace[spaceID] = permissions

        if activeSpaceID == spaceID && metadataRefreshGeneration == expectedGeneration {
            bookmarksForActiveSpace = bookmarks
            recentHistoryForActiveSpace = recent
        }
        reapplyContentRules(in: .space(spaceID))
        await downloadManager.loadNormalDownloads(for: spaceID)
    }

    private func refreshBookmarksAndFavorites(
        for spaceID: UUID,
        expectedGeneration: UInt64? = nil
    ) async {
        let generation = expectedGeneration ?? metadataRefreshGeneration
        let bookmarks = (try? await storage.listBookmarks(spaceID: spaceID)) ?? []
        let startFavorites = (try? await storage.listStartFavorites(spaceID: spaceID)) ?? []
        guard !deletedSpaceIDs.contains(spaceID) else { return }

        // A19: Always rebuild all 12 FavoriteSlots from authoritative storage even when empty.
        var slots = FavoriteSlot.emptySlots(for: spaceID)
        for favorite in startFavorites {
            let idx = favorite.sortOrder
            if slots.indices.contains(idx) {
                slots[idx] = FavoriteSlot(
                    slotIndex: idx,
                    spaceID: spaceID,
                    title: favorite.title,
                    url: favorite.url,
                    bookmarkID: favorite.id
                )
            }
        }
        favoritesBySpace[spaceID] = slots
        bookmarksCacheBySpace[spaceID] = bookmarks

        if activeSpaceID == spaceID && metadataRefreshGeneration == generation {
            bookmarksForActiveSpace = bookmarks
        }
    }

    private func persistStartFavorites(spaceID: UUID, slots: [FavoriteSlot]) {
        let storage = self.storage
        enqueuePersistenceWrite(
            category: .bookmarksAndFavorites,
            spaceID: spaceID,
            failureKey: "favorites:\(spaceID.uuidString)"
        ) {
            try await storage.saveStartFavorites(spaceID: spaceID, slots: slots)
        }
    }

    // MARK: - Session Persistence & Restoration (Normal Spaces Only)

    /// Produces a normal-browsing-only `SessionSnapshot`.
    /// Private tabs and transient auth-secret callback URLs are NEVER persisted (A06/A14/A45/A63).
    public func makeSessionSnapshot() -> SessionSnapshot {
        let normalSpaces = tabStore.spaces
        var savedTabs: [SavedTabRecord] = []
        var validNormalTabIDsBySpace: [UUID: Set<UUID>] = [:]

        for space in normalSpaces {
            let spaceTabs = tabStore.tabs(inSpace: space.id)
            var idSet = Set<UUID>()
            for (index, tab) in spaceTabs.enumerated() where !tab.isPrivate {
                idSet.insert(tab.id)
                let persistedURL: String?
                let persistedTitle: String
                if tab.isStartPage {
                    persistedURL = nil
                    persistedTitle = "Start Page"
                } else if let url = tab.url, PrivacyBoundary.isEligibleForPersistence(url: url) {
                    persistedURL = url.absoluteString
                    persistedTitle = PrivacyBoundary.sanitizedTitle(tab.title, fallbackURL: url)
                } else {
                    persistedURL = nil
                    persistedTitle = "Start Page"
                }
                savedTabs.append(
                    SavedTabRecord(
                        id: tab.id,
                        spaceID: space.id,
                        pinID: tab.isPinned ? tab.pinID : nil,
                        isPinned: tab.isPinned,
                        title: persistedTitle,
                        url: persistedURL,
                        sortOrder: index,
                        lastActiveAt: tab.lastActiveAt
                    )
                )
            }
            validNormalTabIDsBySpace[space.id] = idSet
        }

        var selectedNormalBySpace: [UUID: UUID] = [:]
        for (spaceID, tabID) in tabStore.selectedTabBySpace {
            if validNormalTabIDsBySpace[spaceID]?.contains(tabID) == true {
                selectedNormalBySpace[spaceID] = tabID
            }
        }

        let cleanGlobalPins = tabStore.globalPins.filter { pin in
            PrivacyBoundary.isEligibleForSharedPin(url: URL(string: pin.url))
        }

        return SessionSnapshot(
            spaces: normalSpaces,
            globalPins: cleanGlobalPins,
            savedTabs: savedTabs,
            selectedTabBySpace: selectedNormalBySpace,
            activeSpaceID: tabStore.activeSpaceID
        )
    }

    public func persistSessionNow() async {
        await persistSessionNow(force: false)
    }

    private func persistSessionNow(force: Bool) async {
        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = nil
        pendingSessionSaveIsStructural = false
        if storageAvailabilityState.isPersistent && sessionRestoreStatus.allowsSessionOverwrite {
            let snapshot = makeSessionSnapshot()
            let fingerprint = StructuralSessionFingerprint(snapshot: snapshot)
            if force || fingerprint != lastPersistedSessionFingerprint || unresolvedPersistenceFailures["session"] != nil {
                let storage = self.storage
                enqueuePersistenceWrite(category: .sessionSnapshot, spaceID: nil, failureKey: "session") { [weak self] in
                    try await storage.saveSessionSnapshot(snapshot)
                    await MainActor.run { [weak self] in
                        self?.lastPersistedSessionFingerprint = fingerprint
                    }
                }
            }
        }
        await flushPendingPersistenceWrites(saveSnapshotIfPending: false)
    }

    public func flushPendingPersistenceWrites() async {
        await flushPendingPersistenceWrites(saveSnapshotIfPending: true)
    }

    private func flushPendingPersistenceWrites(saveSnapshotIfPending: Bool) async {
        let hadDebouncedSave = (pendingSessionSaveTask != nil)
        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = nil
        pendingSessionSaveIsStructural = false

        if saveSnapshotIfPending && hadDebouncedSave && storageAvailabilityState.isPersistent && sessionRestoreStatus.allowsSessionOverwrite {
            let snapshot = makeSessionSnapshot()
            let fingerprint = StructuralSessionFingerprint(snapshot: snapshot)
            if fingerprint != lastPersistedSessionFingerprint || unresolvedPersistenceFailures["session"] != nil {
                let storage = self.storage
                enqueuePersistenceWrite(category: .sessionSnapshot, spaceID: nil, failureKey: "session") { [weak self] in
                    try await storage.saveSessionSnapshot(snapshot)
                    await MainActor.run { [weak self] in
                        self?.lastPersistedSessionFingerprint = fingerprint
                    }
                }
            }
        }

        if let task = lastPersistenceTask {
            await task.value
        }
        await downloadManager.flushPendingPersistenceWrites()
        if lastPersistenceError == nil && storageAvailabilityState.isPersistent && sessionRestoreStatus.allowsSessionOverwrite {
            hasUnsavedNormalSessionChanges = false
        }
    }

    /// Restores the saved normal-browsing session with strict read-error distinction (A69) and
    /// merges any pre-restore / temporary-session user tabs & live Private tabs cleanly (A70).
    public func restoreSession() async {
        sessionRestoreStatus = .inProgress
        databaseRecoveryNotice = await storage.recoveryNotice
        let currentState = await storage.availabilityState
        storageAvailabilityState = currentState

        let snapshot: SessionSnapshot?
        do {
            snapshot = try await storage.loadSessionSnapshot()
        } catch is CancellationError {
            sessionRestoreStatus = .notStarted
            return
        } catch {
            // A69: Distinguish failed read from empty DB — NEVER overwrite unread saved session data!
            let kind = BrowserDatabase.classifyOpenFailure(error)
            sessionRestoreStatus = .failed(kind: kind, reason: error.localizedDescription)
            storageAvailabilityState = .degradedTemporary(
                kind: kind,
                reason: "Could not restore saved session: \(error.localizedDescription)",
                canRetry: true
            )
            hasCompletedInitialRestore = false
            return
        }

        guard let snapshot, !snapshot.spaces.isEmpty else {
            sessionRestoreStatus = .emptyInitial
            hasCompletedInitialRestore = true
            await refreshSpaceMetadata()
            return
        }

        // A70: Capture any live Private tabs and pre-restore / temporary user-touched normal tabs
        // so delayed startup restoration or storage retry NEVER discards user activity!
        let wasViewingPrivate = tabStore.activeTab.isPrivate
        let preRestoreActiveTabID = tabStore.activeTabID
        let preRestoreSpacesByID = Dictionary(uniqueKeysWithValues: tabStore.spaces.map { ($0.id, $0) })
        let preservedPrivateTabs = tabStore.tabs.filter(\.isPrivate)
        let preservedNormalTabs = tabStore.tabs.filter { tab in
            guard !tab.isPrivate else { return false }
            return userTouchedTabIDsBeforeRestore.contains(tab.id) || (!tab.isStartPage && tab.url != nil)
        }
        let preservedTabIDs = Set(preservedPrivateTabs.map(\.id) + preservedNormalTabs.map(\.id))

        // Tear down ONLY unpreserved initial placeholder tabs; keep live user & private WebViews intact.
        for existingTab in tabStore.tabs where !preservedTabIDs.contains(existingTab.id) {
            teardownTabResources(for: existingTab.id)
        }

        let resolvedActiveSpaceID: UUID
        if snapshot.spaces.contains(where: { $0.id == snapshot.activeSpaceID }) {
            resolvedActiveSpaceID = snapshot.activeSpaceID
        } else {
            resolvedActiveSpaceID = snapshot.spaces[0].id
        }

        let sortedSaved = snapshot.savedTabs.sorted { lhs, rhs in
            if lhs.spaceID != rhs.spaceID {
                return lhs.spaceID.uuidString < rhs.spaceID.uuidString
            }
            return lhs.sortOrder < rhs.sortOrder
        }

        let savedInActiveSpace = sortedSaved.filter { $0.spaceID == resolvedActiveSpaceID }
        let foregroundTabID: UUID?
        if let remembered = snapshot.selectedTabBySpace[resolvedActiveSpaceID],
           savedInActiveSpace.contains(where: { $0.id == remembered })
        {
            foregroundTabID = remembered
        } else {
            foregroundTabID = savedInActiveSpace.first?.id
        }

        let userKeptPreRestoreFocus = wasViewingPrivate
            || (userPerformedPreRestoreActivity && (preservedTabIDs.contains(preRestoreActiveTabID) || userSelectedSpaceBeforeRestore != nil))

        var restoredTabs: [BrowserTab] = []
        restoredTabs.reserveCapacity(sortedSaved.count + preservedNormalTabs.count + preservedPrivateTabs.count)
        let preservedNormalIDs = Set(preservedNormalTabs.map(\.id))

        for saved in sortedSaved where !preservedNormalIDs.contains(saved.id) {
            var validatedURL: URL?
            if let rawURL = saved.url, !rawURL.isEmpty {
                if case .navigate(let safeURL) = urlResolver.resolve(rawURL, searchConfig: settings.searchProvider),
                   PrivacyBoundary.isEligibleForPersistence(url: safeURL)
                {
                    validatedURL = safeURL
                }
            }

            let isForeground = !userKeptPreRestoreFocus && (saved.id == foregroundTabID)
            let shouldLazyLoad = (validatedURL != nil) && !isForeground
            let tab = BrowserTab(
                id: saved.id,
                identity: .space(saved.spaceID),
                pinID: saved.pinID,
                isPinned: saved.isPinned,
                isStartPage: validatedURL == nil,
                title: saved.title,
                url: validatedURL,
                isPendingLazyLoad: shouldLazyLoad,
                lastActiveAt: saved.lastActiveAt
            )
            restoredTabs.append(tab)
        }

        // Map preserved pre-restore normal tabs into valid restored Spaces.
        let restoredSpaceIDs = Set(snapshot.spaces.map(\.id))
        var mappedPreservedActiveID = preRestoreActiveTabID
        var mappedPreservedNormalTabs: [BrowserTab] = []
        for tab in preservedNormalTabs {
            let sourceSpaceID = tab.identity.spaceID
            let targetSpaceID: UUID
            if let sourceSpaceID, restoredSpaceIDs.contains(sourceSpaceID) {
                targetSpaceID = sourceSpaceID
            } else if let sourceSpaceID,
                      let oldName = preRestoreSpacesByID[sourceSpaceID]?.name,
                      let matchedByName = snapshot.spaces.first(where: { $0.name == oldName })
            {
                targetSpaceID = matchedByName.id
            } else {
                targetSpaceID = resolvedActiveSpaceID
            }

            if tab.identity == .space(targetSpaceID) {
                mappedPreservedNormalTabs.append(tab)
            } else {
                // Live WebView cannot cross identities; recreate tab entry cleanly in the target Space.
                teardownTabResources(for: tab.id)
                let migrated = BrowserTab(
                    id: UUID(),
                    identity: .space(targetSpaceID),
                    pinID: nil,
                    isPinned: tab.isPinned,
                    isStartPage: tab.isStartPage,
                    title: tab.title,
                    url: tab.url,
                    isPendingLazyLoad: !tab.isStartPage && tab.url != nil,
                    lastActiveAt: tab.lastActiveAt
                )
                if tab.id == preRestoreActiveTabID {
                    mappedPreservedActiveID = migrated.id
                }
                mappedPreservedNormalTabs.append(migrated)
            }
        }

        let targetInitialActiveSpaceID: UUID
        if let userSpace = userSelectedSpaceBeforeRestore, restoredSpaceIDs.contains(userSpace) {
            targetInitialActiveSpaceID = userSpace
        } else if let userSpace = userSelectedSpaceBeforeRestore,
                  let oldName = preRestoreSpacesByID[userSpace]?.name,
                  let matched = snapshot.spaces.first(where: { $0.name == oldName })
        {
            targetInitialActiveSpaceID = matched.id
        } else {
            targetInitialActiveSpaceID = resolvedActiveSpaceID
        }

        let restoredStore = TabStore(
            spaces: snapshot.spaces,
            initialTabs: restoredTabs + mappedPreservedNormalTabs + preservedPrivateTabs,
            activeSpaceID: targetInitialActiveSpaceID,
            globalPins: snapshot.globalPins
        )
        restoredStore.syncGlobalPinsAcrossNormalSpaces()

        for (spaceID, selectedID) in snapshot.selectedTabBySpace {
            if restoredStore.tab(withID: selectedID)?.identity == .space(spaceID) {
                restoredStore.selectTab(id: selectedID)
            }
        }

        if wasViewingPrivate && restoredStore.tab(withID: preRestoreActiveTabID) != nil {
            restoredStore.selectTab(id: preRestoreActiveTabID)
        } else if userPerformedPreRestoreActivity && restoredStore.tab(withID: mappedPreservedActiveID) != nil {
            restoredStore.selectTab(id: mappedPreservedActiveID)
        } else {
            restoredStore.selectSpace(id: targetInitialActiveSpaceID)
        }

        let hadPreservedNormalActivity = !mappedPreservedNormalTabs.isEmpty
        self.tabStore = restoredStore
        self.sessionRestoreStatus = .restored
        self.hasCompletedInitialRestore = true
        self.lastPersistedSessionFingerprint = hadPreservedNormalActivity
            ? nil
            : StructuralSessionFingerprint(snapshot: makeSessionSnapshot())

        var updatedFavorites: [UUID: [FavoriteSlot]] = [:]
        for space in restoredStore.spaces {
            updatedFavorites[space.id] = favoritesBySpace[space.id] ?? FavoriteSlot.emptySlots(for: space.id)
        }
        self.favoritesBySpace = updatedFavorites

        userTouchedTabIDsBeforeRestore.removeAll()
        userSelectedSpaceBeforeRestore = nil
        userPerformedPreRestoreActivity = false
        if hadPreservedNormalActivity {
            hasUnsavedNormalSessionChanges = true
        }

        // Preload per-Space site protection exceptions & site media permissions BEFORE loading
        // the foreground restored tab so shields and camera/mic permissions are accurate immediately.
        var restoredExceptions: [UUID: Set<String>] = [:]
        var restoredPermissions: [UUID: [SiteMediaPermissionRecord]] = [:]
        for space in restoredStore.spaces {
            let rows = (try? await storage.listSiteExceptions(spaceID: space.id)) ?? []
            let hosts = Set(
                rows.filter(\.isProtectionDisabled).compactMap { SiteProtectionException.normalizeHost($0.host) }
            )
            if !hosts.isEmpty {
                restoredExceptions[space.id] = hosts
            }
            let permRows = (try? await storage.listSiteMediaPermissions(spaceID: space.id)) ?? []
            if !permRows.isEmpty {
                restoredPermissions[space.id] = permRows
            }
        }
        self.siteExceptionsBySpace = restoredExceptions
        self.siteMediaPermissionsBySpace = restoredPermissions
        notifyActiveBrowsingIdentityIfChanged()

        // Load ONLY the foreground active tab if it has a non-nil URL and no live WebView yet.
        let foregroundTab = self.activeTab
        if !foregroundTab.isStartPage,
           let url = foregroundTab.url,
           registry.existingWebView(for: foregroundTab.id) == nil
        {
            tabStore.updateTab(id: foregroundTab.id) { $0.isPendingLazyLoad = false }
            loadValidatedURL(url, in: foregroundTab.id)
        }

        await refreshSpaceMetadata()
    }

    // MARK: - Destructive Browsing Data Clearing (A04 / A05 / A65 / A66 / A68 / A71 / A72)

    @discardableResult
    public func clearCurrentSpaceData(
        spaceID: UUID? = nil,
        clearHistory: Bool = true,
        clearSiteData: Bool = true,
        clearDownloads: Bool = true
    ) async -> DataClearingResult {
        await clearCurrentSpaceData(
            spaceID: spaceID,
            scope: DataClearingScope(
                clearHistory: clearHistory,
                clearSiteData: clearSiteData,
                clearDownloads: clearDownloads,
                clearBookmarksAndFavorites: false,
                clearSavedTabsAndPins: false
            )
        )
    }

    @discardableResult
    public func clearCurrentSpaceData(
        spaceID: UUID? = nil,
        scope: DataClearingScope
    ) async -> DataClearingResult {
        // A71: Capture confirmed target Space synchronously BEFORE the first `await`.
        let targetSpaceID = spaceID ?? activeSpaceID

        guard !scope.isEmpty else {
            return DataClearingResult(
                outcome: .completeSuccess,
                clearedCategories: [],
                failedCategories: [],
                errorMessages: []
            )
        }

        // A68: Invalidate ONLY the exact (category, targetSpaceID) write generations being cleared
        // so unrelated queued writes (other Spaces or unselected categories) drain and commit cleanly.
        var categoriesToInvalidate: [PersistenceWriteCategory] = []
        if scope.clearHistory { categoriesToInvalidate.append(.history) }
        if scope.clearBookmarksAndFavorites { categoriesToInvalidate.append(.bookmarksAndFavorites) }
        if scope.clearSavedTabsAndPins { categoriesToInvalidate.append(.sessionSnapshot) }
        if scope.clearSiteExceptions { categoriesToInvalidate.append(.siteExceptions) }
        if scope.clearSitePermissions { categoriesToInvalidate.append(.sitePermissions) }
        invalidateWrites(categories: categoriesToInvalidate, spaceID: targetSpaceID)

        if scope.clearSavedTabsAndPins || scope.clearSiteData {
            pendingSessionSaveTask?.cancel()
            pendingSessionSaveTask = nil
        }
        if let inFlight = lastPersistenceTask {
            await inFlight.value
        }
        await downloadManager.flushPendingPersistenceWrites()

        var clearedCategories: [String] = []
        var failedCategories: [String] = []
        var errorMessages: [String] = []

        if scope.clearDownloads {
            downloadManager.clearNormalDownloadRecords(for: targetSpaceID)
        }

        // A65, A66, A78, A82: Distinguish closing tabs (`clearSavedTabsAndPins`) vs unloading live WebViews
        // while preserving saved tabs, UUIDs, pins, order, selection, globalPins, and other Spaces' closed tabs.
        if scope.clearSavedTabsAndPins {
            let currentActiveSpace = tabStore.activeSpaceID
            let currentActiveTab = tabStore.activeTabID
            let wasActiveInTargetSpace = (tabStore.activeTab.identity == .space(targetSpaceID))

            for tab in tabStore.tabs(inSpace: targetSpaceID) {
                teardownTabResources(for: tab.id)
            }
            let remainingOtherTabs = tabStore.tabs.filter { $0.identity != .space(targetSpaceID) }
            let freshStart = BrowserTab(identity: .space(targetSpaceID))
            // A78/A82: Drop only targetSpaceID's closed tabs while preserving every other Space's undo stack.
            var preservedClosedTabs = tabStore.closedTabsBySpace
            preservedClosedTabs.removeValue(forKey: targetSpaceID)
            // A66: Current-Space clearing NEVER deletes globalPins shared with other Spaces!
            let rebuiltStore = TabStore(
                spaces: tabStore.spaces,
                initialTabs: remainingOtherTabs + [freshStart],
                activeSpaceID: currentActiveSpace,
                globalPins: tabStore.globalPins,
                closedTabsBySpace: preservedClosedTabs
            )
            for (otherSpaceID, tabID) in tabStore.selectedTabBySpace where otherSpaceID != targetSpaceID {
                if rebuiltStore.tab(withID: tabID)?.identity == .space(otherSpaceID) {
                    rebuiltStore.selectTab(id: tabID)
                }
            }
            if wasActiveInTargetSpace {
                rebuiltStore.selectTab(id: freshStart.id)
            } else if rebuiltStore.tab(withID: currentActiveTab) != nil {
                rebuiltStore.selectTab(id: currentActiveTab)
            } else {
                rebuiltStore.selectSpace(id: currentActiveSpace)
            }
            self.tabStore = rebuiltStore
        } else {
            if scope.unloadsLiveWebViewsWhilePreservingTabs {
                unloadLiveWebViewsPreservingTabs(inSpaceIDs: [targetSpaceID])
            }
            if scope.clearHistory {
                tabStore.clearClosedTabs(inSpace: targetSpaceID)
            }
        }

        let dbCategories: [String] = [
            scope.clearHistory ? "browsing history" : nil,
            scope.clearDownloads ? "download records" : nil,
            scope.clearBookmarksAndFavorites ? "bookmarks and Start Page favorites" : nil,
            scope.clearSiteExceptions ? "site protection exceptions" : nil,
            scope.clearSitePermissions ? "camera and microphone permissions" : nil,
            scope.clearSavedTabsAndPins ? "open/saved tabs and local pins" : nil,
        ].compactMap { $0 }

        if !dbCategories.isEmpty {
            do {
                try await storage.clearSpaceData(spaceID: targetSpaceID, scope: scope)
                clearedCategories.append(contentsOf: dbCategories)
            } catch {
                failedCategories.append(contentsOf: dbCategories)
                errorMessages.append(error.localizedDescription)
            }
        }

        if scope.clearHistory {
            historyCacheBySpace[targetSpaceID] = []
            if activeSpaceID == targetSpaceID {
                recentHistoryForActiveSpace = []
            }
        }
        if scope.clearBookmarksAndFavorites {
            bookmarksCacheBySpace[targetSpaceID] = []
            favoritesBySpace[targetSpaceID] = FavoriteSlot.emptySlots(for: targetSpaceID)
            if activeSpaceID == targetSpaceID {
                bookmarksForActiveSpace = []
            }
        }
        if scope.clearSiteExceptions {
            siteExceptionsBySpace.removeValue(forKey: targetSpaceID)
            reapplyContentRules(in: .space(targetSpaceID))
        }
        if scope.clearSitePermissions {
            siteMediaPermissionsBySpace.removeValue(forKey: targetSpaceID)
            if pendingMediaPermissionPrompt?.identity == .space(targetSpaceID) {
                cancelPendingMediaPermissionPrompt()
            }
            for tab in tabStore.tabs(inSpace: targetSpaceID) {
                stopActiveMediaCapture(for: tab.id)
            }
        }
        if scope.clearSiteData {
            await registry.clearWebsiteData(for: .space(targetSpaceID))
            clearedCategories.append("cookies and cached site data")
        }
        if scope.clearSiteData || scope.clearBookmarksAndFavorites {
            faviconCache.clearSpace(targetSpaceID)
        }

        // A72: Surface post-clear session snapshot & metadata refresh errors honestly!
        if storageAvailabilityState.isPersistent
            && sessionRestoreStatus.allowsSessionOverwrite
            && (scope.clearSavedTabsAndPins || scope.clearSiteData)
        {
            lastPersistedSessionFingerprint = nil
            do {
                let snapshot = makeSessionSnapshot()
                try await storage.saveSessionSnapshot(snapshot)
                lastPersistedSessionFingerprint = StructuralSessionFingerprint(snapshot: snapshot)
            } catch {
                failedCategories.append("session snapshot update")
                errorMessages.append(error.localizedDescription)
            }
        }

        do {
            try await refreshSpaceMetadataStrict(for: targetSpaceID)
        } catch {
            failedCategories.append("metadata refresh")
            errorMessages.append(error.localizedDescription)
        }

        return makeClearingResult(
            clearedCategories: clearedCategories,
            failedCategories: failedCategories,
            errorMessages: errorMessages
        )
    }

    @discardableResult
    public func clearAllBrowsingData() async -> DataClearingResult {
        await clearAllBrowsingData(
            scope: DataClearingScope(
                clearHistory: true,
                clearSiteData: true,
                clearDownloads: true,
                clearBookmarksAndFavorites: false,
                clearSavedTabsAndPins: false
            )
        )
    }

    @discardableResult
    public func clearAllBrowsingData(scope: DataClearingScope) async -> DataClearingResult {
        guard !scope.isEmpty else {
            return DataClearingResult(
                outcome: .completeSuccess,
                clearedCategories: [],
                failedCategories: [],
                errorMessages: []
            )
        }

        // A68: Bump ONLY the global generation counters for selected categories.
        var categoriesToInvalidate: [PersistenceWriteCategory] = []
        if scope.clearHistory { categoriesToInvalidate.append(.history) }
        if scope.clearBookmarksAndFavorites { categoriesToInvalidate.append(.bookmarksAndFavorites) }
        if scope.clearSavedTabsAndPins { categoriesToInvalidate.append(.sessionSnapshot) }
        if scope.clearSiteExceptions { categoriesToInvalidate.append(.siteExceptions) }
        if scope.clearSitePermissions { categoriesToInvalidate.append(.sitePermissions) }
        invalidateWrites(categories: categoriesToInvalidate, spaceID: nil)

        if scope.clearSavedTabsAndPins || scope.clearSiteData {
            pendingSessionSaveTask?.cancel()
            pendingSessionSaveTask = nil
        }
        if let inFlight = lastPersistenceTask {
            await inFlight.value
        }
        await downloadManager.flushPendingPersistenceWrites()

        let currentSpaces = tabStore.spaces
        let currentActiveSpace = tabStore.activeSpaceID
        let allNormalSpaceIDs = Set(currentSpaces.map(\.id))
        var clearedCategories: [String] = []
        var failedCategories: [String] = []
        var errorMessages: [String] = []

        if scope.clearDownloads {
            downloadManager.clearNormalDownloadRecords(for: nil)
        }

        if scope.clearSavedTabsAndPins {
            let privateTabs = tabStore.tabs.filter(\.isPrivate)
            let wasViewingPrivate = tabStore.activeTab.isPrivate
            let previousActiveTab = tabStore.activeTabID

            for tab in tabStore.tabs where !tab.isPrivate {
                teardownTabResources(for: tab.id)
            }
            let freshStart = BrowserTab(identity: .space(currentActiveSpace))
            let rebuiltStore = TabStore(
                spaces: currentSpaces,
                initialTabs: [freshStart] + privateTabs,
                activeSpaceID: currentActiveSpace,
                globalPins: [],
                closedTabsBySpace: [:]
            )
            if wasViewingPrivate, rebuiltStore.tab(withID: previousActiveTab) != nil {
                rebuiltStore.selectTab(id: previousActiveTab)
            }
            self.tabStore = rebuiltStore
        } else {
            if scope.unloadsLiveWebViewsWhilePreservingTabs {
                unloadLiveWebViewsPreservingTabs(inSpaceIDs: allNormalSpaceIDs)
            }
            if scope.clearHistory {
                tabStore.clearClosedTabs(inSpace: nil)
            }
        }

        let dbCategories: [String] = [
            scope.clearHistory ? "browsing history" : nil,
            scope.clearDownloads ? "download records" : nil,
            scope.clearBookmarksAndFavorites ? "bookmarks and Start Page favorites" : nil,
            scope.clearSiteExceptions ? "site protection exceptions" : nil,
            scope.clearSitePermissions ? "camera and microphone permissions" : nil,
            scope.clearSavedTabsAndPins ? "open/saved tabs, local pins, and shared cross-Space pins" : nil,
        ].compactMap { $0 }

        if !dbCategories.isEmpty {
            do {
                try await storage.clearAllNormalData(scope: scope)
                clearedCategories.append(contentsOf: dbCategories)
            } catch {
                failedCategories.append(contentsOf: dbCategories)
                errorMessages.append(error.localizedDescription)
            }
        }

        if scope.clearHistory {
            historyCacheBySpace.removeAll()
            recentHistoryForActiveSpace = []
        }
        if scope.clearBookmarksAndFavorites {
            bookmarksCacheBySpace.removeAll()
            bookmarksForActiveSpace = []
            var resetFavorites: [UUID: [FavoriteSlot]] = [:]
            for space in currentSpaces {
                resetFavorites[space.id] = FavoriteSlot.emptySlots(for: space.id)
            }
            favoritesBySpace = resetFavorites
        }
        if scope.clearSiteExceptions {
            siteExceptionsBySpace.removeAll()
            reapplyContentRulesToAllLiveWebViews()
        }
        if scope.clearSitePermissions {
            siteMediaPermissionsBySpace.removeAll()
            if pendingMediaPermissionPrompt?.isPrivate == false {
                cancelPendingMediaPermissionPrompt()
            }
            for tab in tabStore.tabs where !tab.isPrivate {
                stopActiveMediaCapture(for: tab.id)
            }
        }
        if scope.clearSiteData {
            for space in currentSpaces {
                await registry.clearWebsiteData(for: .space(space.id))
            }
            clearedCategories.append("cookies and cached site data")
        }
        if scope.clearSiteData || scope.clearBookmarksAndFavorites {
            faviconCache.clearAll()
        }

        // A72: Surface post-clear snapshot & metadata refresh errors honestly!
        if storageAvailabilityState.isPersistent
            && sessionRestoreStatus.allowsSessionOverwrite
            && (scope.clearSavedTabsAndPins || scope.clearSiteData)
        {
            lastPersistedSessionFingerprint = nil
            do {
                let snapshot = makeSessionSnapshot()
                try await storage.saveSessionSnapshot(snapshot)
                lastPersistedSessionFingerprint = StructuralSessionFingerprint(snapshot: snapshot)
            } catch {
                failedCategories.append("session snapshot update")
                errorMessages.append(error.localizedDescription)
            }
        }

        do {
            try await refreshSpaceMetadataStrict(for: activeSpaceID)
        } catch {
            failedCategories.append("metadata refresh")
            errorMessages.append(error.localizedDescription)
        }

        return makeClearingResult(
            clearedCategories: clearedCategories,
            failedCategories: failedCategories,
            errorMessages: errorMessages
        )
    }

    /// A65: Tears down all live `WKWebView` instances in the specified normal Spaces while
    /// preserving every genuine Start Page and eligible non-StartPage tab's exact UUID, URL,
    /// pins, order, selection, and `globalPins`.
    /// Retained eligible non-StartPage tabs are marked `isPendingLazyLoad = true` (no immediate reload);
    /// transient unsafe/auth-secret or blank-popup tabs are dropped cleanly (spawning a single Start
    /// Page only if that Space would otherwise become empty) so secrets never persist or linger in undo stacks.
    private func unloadLiveWebViewsPreservingTabs(inSpaceIDs spaceIDs: Set<UUID>) {
        var unsafeTabIDs = Set<UUID>()
        var spacesWithTabsBefore = Set<UUID>()

        for tab in tabStore.tabs {
            guard case .space(let sid) = tab.identity, spaceIDs.contains(sid) else {
                continue
            }
            spacesWithTabsBefore.insert(sid)
            teardownTabResources(for: tab.id)
            guard !tab.isStartPage else { continue }

            if let url = tab.url, PrivacyBoundary.isEligibleForPersistence(url: url) {
                let cleanTitle = PrivacyBoundary.sanitizedTitle(tab.title, fallbackURL: url)
                tabStore.updateTab(id: tab.id) { current in
                    current.title = cleanTitle
                    current.isPendingLazyLoad = true
                    current.isLoading = false
                    current.estimatedProgress = 0
                    current.canGoBack = false
                    current.canGoForward = false
                    current.lastError = nil
                    current.isWebContentTerminated = false
                }
            } else {
                unsafeTabIDs.insert(tab.id)
            }
        }

        guard !unsafeTabIDs.isEmpty else {
            return
        }

        let previousActiveSpaceID = tabStore.activeSpaceID
        let previousActiveTabID = tabStore.activeTabID
        let previousSelectedBySpace = tabStore.selectedTabBySpace
        var retainedTabs = tabStore.tabs.filter { !unsafeTabIDs.contains($0.id) }

        // Spawn a single clean Start Page ONLY for an affected Space that lost its last tab.
        for sid in spacesWithTabsBefore {
            if !retainedTabs.contains(where: { $0.identity == .space(sid) }) {
                retainedTabs.append(BrowserTab(identity: .space(sid)))
            }
        }

        let rebuiltStore = TabStore(
            spaces: tabStore.spaces,
            initialTabs: retainedTabs,
            activeSpaceID: previousActiveSpaceID,
            globalPins: tabStore.globalPins,
            closedTabsBySpace: tabStore.closedTabsBySpace
        )
        for (sid, selectedID) in previousSelectedBySpace {
            if rebuiltStore.tab(withID: selectedID)?.identity == .space(sid) {
                rebuiltStore.selectTab(id: selectedID)
            }
        }
        if rebuiltStore.tab(withID: previousActiveTabID) != nil {
            rebuiltStore.selectTab(id: previousActiveTabID)
        } else {
            rebuiltStore.selectSpace(id: previousActiveSpaceID)
        }
        self.tabStore = rebuiltStore
    }

    private func makeClearingResult(
        clearedCategories: [String],
        failedCategories: [String],
        errorMessages: [String]
    ) -> DataClearingResult {
        let outcome: DataClearingOutcome
        if failedCategories.isEmpty {
            outcome = .completeSuccess
        } else if clearedCategories.isEmpty {
            outcome = .failed
        } else {
            outcome = .partialSuccess
        }
        return DataClearingResult(
            outcome: outcome,
            clearedCategories: clearedCategories,
            failedCategories: failedCategories,
            errorMessages: errorMessages
        )
    }

    private func captureWriteToken(
        category: PersistenceWriteCategory,
        spaceID: UUID?
    ) -> ScopedWriteToken {
        let globalGen = globalWriteGenByCategory[category] ?? 0
        let spaceGen = spaceID.flatMap { spaceWriteGenByCategory[category]?[$0] } ?? 0
        return ScopedWriteToken(
            category: category,
            spaceID: spaceID,
            globalGeneration: globalGen,
            spaceGeneration: spaceGen
        )
    }

    private func isWriteTokenCurrent(_ token: ScopedWriteToken) -> Bool {
        guard (globalWriteGenByCategory[token.category] ?? 0) == token.globalGeneration else {
            return false
        }
        if let spaceID = token.spaceID {
            return (spaceWriteGenByCategory[token.category]?[spaceID] ?? 0) == token.spaceGeneration
        }
        return true
    }

    private func invalidateWrites(categories: [PersistenceWriteCategory], spaceID: UUID?) {
        for category in categories {
            if let spaceID {
                spaceWriteGenByCategory[category, default: [:]][spaceID, default: 0] &+= 1
            } else {
                globalWriteGenByCategory[category, default: 0] &+= 1
            }
        }
        // A80: Prune any unresolved persistence failures whose scoped generation was invalidated
        // so explicitly cleared data is NEVER resurrected on later retry or termination.
        unresolvedPersistenceFailures = unresolvedPersistenceFailures.filter {
            isWriteTokenCurrent($0.value.token)
        }
    }

    private func enqueuePersistenceWrite(
        category: PersistenceWriteCategory,
        spaceID: UUID?,
        failureKey: String? = nil,
        token: ScopedWriteToken? = nil,
        operation: @escaping @Sendable () async throws -> Void
    ) {
        if let spaceID, deletedSpaceIDs.contains(spaceID) {
            return
        }
        let expectedToken = token ?? captureWriteToken(category: category, spaceID: spaceID)
        pendingPersistenceCount += 1
        let previous = lastPersistenceTask
        let next = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.pendingPersistenceCount = max(0, self.pendingPersistenceCount - 1)
                }
            }
            if let previous {
                await previous.value
            }
            guard let self,
                  !Task.isCancelled,
                  self.isWriteTokenCurrent(expectedToken),
                  spaceID.map({ !self.deletedSpaceIDs.contains($0) }) ?? true
            else {
                return
            }
            do {
                try await operation()
                if let failureKey {
                    self.unresolvedPersistenceFailures.removeValue(forKey: failureKey)
                }
            } catch is CancellationError {
                return
            } catch let storageError as StorageRuntimeError {
                if case .rejectedByPrivacyPolicy = storageError {
                    return
                }
                let message = storageError.localizedDescription
                self.lastPersistenceError = message
                self.hasUnsavedNormalSessionChanges = true
                if let failureKey {
                    self.unresolvedPersistenceFailures[failureKey] = UnresolvedPersistenceEntry(
                        key: failureKey,
                        token: expectedToken,
                        reason: message,
                        retryOperation: operation
                    )
                }
                if self.isCapturingFlushErrors {
                    self.flushCapturedErrors.append(message)
                }
            } catch {
                let message = error.localizedDescription
                self.lastPersistenceError = message
                self.hasUnsavedNormalSessionChanges = true
                if let failureKey {
                    self.unresolvedPersistenceFailures[failureKey] = UnresolvedPersistenceEntry(
                        key: failureKey,
                        token: expectedToken,
                        reason: message,
                        retryOperation: operation
                    )
                }
                if self.isCapturingFlushErrors {
                    self.flushCapturedErrors.append(message)
                }
            }
        }
        lastPersistenceTask = next
    }

    private func recordPreRestoreUserActivity(tabID: UUID? = nil, spaceID: UUID? = nil) {
        let shouldTrack = (!hasCompletedInitialRestore && !sessionRestoreStatus.allowsSessionOverwrite)
            || !storageAvailabilityState.isPersistent
        guard shouldTrack else { return }
        userPerformedPreRestoreActivity = true
        if let tabID {
            userTouchedTabIDsBeforeRestore.insert(tabID)
        }
        if let spaceID {
            userSelectedSpaceBeforeRestore = spaceID
        }
    }

    private func notifyNormalSessionChanged(isSelectionOnly: Bool = false) {
        hasUnsavedNormalSessionChanges = true
        onSessionChanged?()
        guard !runtime.isRunningTests,
              storageAvailabilityState.isPersistent,
              sessionRestoreStatus.allowsSessionOverwrite
        else {
            return
        }
        let delayMilliseconds = (pendingSessionSaveIsStructural && isSelectionOnly)
            ? 250
            : (isSelectionOnly ? 1_500 : 250)
        if !isSelectionOnly {
            pendingSessionSaveIsStructural = true
        }
        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard let self, !Task.isCancelled else { return }
            self.pendingSessionSaveIsStructural = false
            await self.persistSessionNow(force: false)
        }
    }

    public func updateSettings(_ transform: (inout BrowserSettings) -> Void) {
        var updated = settings
        transform(&updated)
        if updated.searchProvider.engine == .custom {
            let template = updated.searchProvider.customTemplate ?? ""
            guard urlResolver.validateCustomSearchTemplate(template) else {
                lastRejectionNotice = .invalidCustomSearchTemplate
                return
            }
        }
        settings = updated
        onSettingsChanged?(updated)
    }

    @discardableResult
    public func setSearchProvider(_ provider: SearchProviderConfig) -> Bool {
        if provider.engine == .custom {
            guard urlResolver.validateCustomSearchTemplate(provider.customTemplate ?? "") else {
                lastRejectionNotice = .invalidCustomSearchTemplate
                return false
            }
        }
        lastRejectionNotice = nil
        updateSettings { $0.searchProvider = provider }
        return true
    }

    public func toggleTabPosition() {
        updateSettings { $0 = $0.toggledTabPosition() }
    }

    public func setTabArchitecture(_ arch: TabArchitecture) {
        updateSettings { current in
            current.tabArchitecture = arch
            switch arch {
            case .compactTop:
                current.preferredTopLayout = .compactTop
            case .classicTop:
                current.preferredTopLayout = .classicTop
            case .verticalSidebar:
                current.sidebarCollapsed = false
            }
        }
    }

    public func toggleSidebarCollapsed() {
        updateSettings { current in
            if current.tabArchitecture == .verticalSidebar {
                current.sidebarCollapsed.toggle()
            } else {
                current.tabArchitecture = .verticalSidebar
                current.sidebarCollapsed = false
            }
        }
    }

    public func cycleTabArchitecture() {
        updateSettings { $0 = $0.cycledTabArchitecture() }
    }

    public func toggleTheme() {
        updateSettings { current in
            switch current.theme {
            case .dark:
                current.theme = .light
            case .light:
                current.theme = .dark
            case .system:
                current.theme = .light
            }
        }
    }

    /// Returns the live `WKWebView` for the active tab, or `nil` when the active tab is on Start Page.
    public var activeWebView: WKWebView? {
        let tab = activeTab
        guard !tab.isStartPage else { return nil }
        return registry.existingWebView(for: tab.id)
    }

    public func webView(for tabID: UUID) -> WKWebView? {
        guard let tab = tabStore.tab(withID: tabID), !tab.isStartPage else {
            return nil
        }
        return registry.existingWebView(for: tabID)
    }

    // MARK: - Navigation

    @discardableResult
    public func navigate(input: String, inNewTab: Bool = false) -> NavigationInputResolution {
        lastRejectionNotice = nil
        let resolution = urlResolver.resolve(input, searchConfig: settings.searchProvider)

        switch resolution {
        case .startPage:
            if inNewTab {
                openNewTab(in: activeTab.identity, url: nil, activate: true)
            } else {
                navigateActiveTabToStartPage(preserveForward: false)
            }

        case .navigate(let url), .search(_, let url):
            if inNewTab {
                openNewTab(in: activeTab.identity, url: url, activate: true)
            } else {
                loadValidatedURL(url, in: activeTabID)
            }

        case .rejected(let reason):
            lastRejectionNotice = reason
        }

        return resolution
    }

    /// Routes an already-constructed URL (e.g. dragged, restored, bookmarked, or externally opened)
    /// through the same top-level HTTP(S) validation gate before loading.
    @discardableResult
    public func navigate(url: URL, in tabID: UUID? = nil) -> NavigationInputResolution {
        lastRejectionNotice = nil
        let resolution = urlResolver.resolve(url.absoluteString, searchConfig: settings.searchProvider)
        switch resolution {
        case .navigate(let validatedURL):
            loadValidatedURL(validatedURL, in: tabID ?? activeTabID)
        case .rejected(let reason):
            lastRejectionNotice = reason
        case .startPage, .search:
            lastRejectionNotice = .malformedURL
        }
        return resolution
    }

    public func goBack() {
        let tab = activeTab
        guard !tab.isStartPage else { return }
        // A128: Never allow a pending JS modal dialog to deadlock user navigation.
        cancelPendingDialogs(for: tab.id)

        if let webView = registry.existingWebView(for: tab.id), webView.canGoBack {
            tabStore.updateTab(id: tab.id) { current in
                current.lastError = nil
                current.isWebContentTerminated = false
            }
            webView.goBack()
            return
        }

        // Cross the native Start Page back boundary cleanly.
        if tab.hasStartPageBackBoundary {
            registry.existingWebView(for: tab.id)?.stopLoading()
            navigateActiveTabToStartPage(preserveForward: true)
            if !tab.isPrivate {
                notifyNormalSessionChanged()
            }
        }
    }

    public func goForward() {
        let tab = activeTab
        // A128: Never allow a pending JS modal dialog to deadlock user navigation.
        cancelPendingDialogs(for: tab.id)

        if tab.isStartPage {
            guard tab.hasWebForwardFromStartPage else { return }
            let existingView = registry.existingWebView(for: tab.id)
            let restoredURL = existingView?.url ?? lastCommittedURLByTab[tab.id]
            guard let restoredURL else {
                tabStore.updateTab(id: tab.id) { $0.hasWebForwardFromStartPage = false }
                return
            }

            let restoredTitle: String
            if let pageTitle = existingView?.title, !pageTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                restoredTitle = pageTitle
            } else {
                restoredTitle = urlResolver.displayDomain(for: restoredURL)
            }

            tabStore.updateTab(id: tab.id) { current in
                current.isStartPage = false
                current.url = restoredURL
                current.title = restoredTitle
                current.hasWebForwardFromStartPage = false
                current.canGoBack = existingView?.canGoBack ?? false
                current.canGoForward = existingView?.canGoForward ?? false
                current.lastError = nil
                current.isWebContentTerminated = false
            }
            if existingView == nil {
                loadValidatedURL(restoredURL, in: tab.id)
            }
            if !tab.isPrivate {
                notifyNormalSessionChanged()
            }
            return
        }

        if let webView = registry.existingWebView(for: tab.id), webView.canGoForward {
            tabStore.updateTab(id: tab.id) { current in
                current.lastError = nil
                current.isWebContentTerminated = false
            }
            webView.goForward()
        }
    }

    public func reload() {
        let tab = activeTab
        guard !tab.isStartPage else { return }
        // A128: Never allow a pending JS modal dialog to deadlock user reload.
        cancelPendingDialogs(for: tab.id)

        if pendingBlockedNavigationByTab[tab.id] != nil {
            retryPendingProtectedNavigation()
            return
        }

        tabStore.updateTab(id: tab.id) { current in
            current.lastError = nil
            current.isWebContentTerminated = false
        }

        // A81: Explicit reload on a lazy-unloaded active tab materializes its WebView and loads cleanly.
        if tab.isPendingLazyLoad && registry.existingWebView(for: tab.id) == nil, let url = tab.url {
            tabStore.updateTab(id: tab.id) {
                $0.isPendingLazyLoad = false
                $0.isHibernated = false
            }
            loadValidatedURL(url, in: tab.id)
            return
        }

        if let webView = registry.existingWebView(for: tab.id) {
            applyContentRules(for: tab.id, targetURL: webView.url ?? tab.url)
            if webView.url != nil {
                webView.reload()
            } else if let url = tab.url {
                webView.load(URLRequest(url: url))
            }
        } else if let url = tab.url {
            loadValidatedURL(url, in: tab.id)
        }
    }

    public func hardReload() {
        let tab = activeTab
        guard !tab.isStartPage else { return }
        // A128: Never allow a pending JS modal dialog to deadlock user reload.
        cancelPendingDialogs(for: tab.id)

        if pendingBlockedNavigationByTab[tab.id] != nil {
            retryPendingProtectedNavigation()
            return
        }

        tabStore.updateTab(id: tab.id) { current in
            current.lastError = nil
            current.isWebContentTerminated = false
        }

        // A81: Explicit hard reload on a lazy-unloaded active tab materializes its WebView and loads cleanly.
        if tab.isPendingLazyLoad && registry.existingWebView(for: tab.id) == nil, let url = tab.url {
            tabStore.updateTab(id: tab.id) {
                $0.isPendingLazyLoad = false
                $0.isHibernated = false
            }
            loadValidatedURL(url, in: tab.id)
            return
        }

        if let webView = registry.existingWebView(for: tab.id) {
            applyContentRules(for: tab.id, targetURL: webView.url ?? tab.url)
            if webView.url != nil {
                webView.reloadFromOrigin()
            } else if let url = tab.url {
                webView.load(URLRequest(url: url))
            }
        } else if let url = tab.url {
            loadValidatedURL(url, in: tab.id)
        }
    }

    public func stopLoading() {
        let tab = activeTab
        registry.existingWebView(for: tab.id)?.stopLoading()
        tabStore.updateTab(id: tab.id) { current in
            current.isLoading = false
        }
    }

    public func retryFailedNavigation() {
        let tab = activeTab
        if pendingBlockedNavigationByTab[tab.id] != nil {
            retryPendingProtectedNavigation()
            return
        }
        let targetURL = tab.lastError?.failingURL ?? tab.url
        tabStore.updateTab(id: tab.id) { current in
            current.lastError = nil
            current.isWebContentTerminated = false
        }
        guard let targetURL else { return }
        loadValidatedURL(targetURL, in: tab.id)
    }

    // MARK: - Zoom Controls

    public func setZoom(delta: Double, for tabID: UUID? = nil) {
        let targetID = tabID ?? activeTabID
        guard let tab = tabStore.tab(withID: targetID) else { return }
        let clamped = min(Self.maximumZoom, max(Self.minimumZoom, (tab.pageZoom + delta).rounded(toPlaces: 2)))
        applyZoom(clamped, to: targetID)
    }

    public func zoomIn(for tabID: UUID? = nil) {
        setZoom(delta: Self.zoomStep, for: tabID)
    }

    public func zoomOut(for tabID: UUID? = nil) {
        setZoom(delta: -Self.zoomStep, for: tabID)
    }

    public func resetZoom(for tabID: UUID? = nil) {
        applyZoom(1.0, to: tabID ?? activeTabID)
    }

    private func applyZoom(_ zoom: Double, to tabID: UUID) {
        let clamped = min(Self.maximumZoom, max(Self.minimumZoom, zoom))
        tabStore.updateTab(id: tabID) { $0.pageZoom = clamped }
        registry.existingWebView(for: tabID)?.pageZoom = clamped
    }

    // MARK: - Tab & Space Operations

    @discardableResult
    public func openNewTab(
        in identity: BrowsingIdentity? = nil,
        url: URL? = nil,
        title: String? = nil,
        activate: Bool = true,
        isPendingLazyLoad: Bool = false
    ) -> BrowserTab {
        let previousActive = activeTabID
        let targetIdentity = identity ?? activeTab.identity
        if activate {
            resetTransientTabState(dismissFindBar: true)
        }
        var validatedURL: URL?
        if let url {
            if case .navigate(let safeURL) = urlResolver.resolve(url.absoluteString, searchConfig: settings.searchProvider) {
                validatedURL = safeURL
            } else {
                lastRejectionNotice = .malformedURL
                validatedURL = nil
            }
        }

        let created = tabStore.openNewTab(
            in: targetIdentity,
            url: validatedURL,
            title: title,
            activate: activate,
            isPendingLazyLoad: isPendingLazyLoad
        )

        recordPreRestoreUserActivity(tabID: created.id)

        if activate {
            handleActiveTabTransition(from: previousActive, to: activeTabID)
        }

        if let validatedURL, !isPendingLazyLoad {
            loadValidatedURL(validatedURL, in: created.id)
        }

        if !created.isPrivate {
            notifyNormalSessionChanged()
        }
        return tabStore.tab(withID: created.id) ?? created
    }

    @discardableResult
    public func openNewPrivateTab(sessionID: UUID? = nil, url: URL? = nil) -> BrowserTab {
        let targetSessionID = sessionID ?? tabStore.activePrivateSessionID ?? UUID()
        return openNewTab(in: .privateSession(targetSessionID), url: url, activate: true)
    }

    @discardableResult
    public func switchToActivePrivateSession() -> BrowserTab? {
        guard tabStore.hasActivePrivateSession else { return nil }
        let previousActive = activeTabID
        resetTransientTabState(dismissFindBar: true)
        let selected = tabStore.switchToActivePrivateSession()
        handleActiveTabTransition(from: previousActive, to: activeTabID)
        ensureActiveTabLoadedIfPending()
        return selected
    }

    public func closeActivePrivateSession() {
        guard let sessionID = tabStore.activePrivateSessionID else { return }
        let previousActive = activeTabID
        resetTransientTabState(dismissFindBar: true)
        privateSiteExceptionsBySession.removeValue(forKey: sessionID)
        privateMediaPermissionsBySession.removeValue(forKey: sessionID)
        if pendingMediaPermissionPrompt?.identity == .privateSession(sessionID) {
            cancelPendingMediaPermissionPrompt()
        }
        downloadManager.clearPrivateDownloads(for: sessionID)
        let removed = tabStore.closePrivateSession(sessionID: sessionID)
        for tab in removed {
            teardownTabResources(for: tab.id)
        }
        Task { @MainActor [weak self] in
            await self?.registry.destroyPrivateSession(sessionID)
        }
        onPrivateSessionClosed?(sessionID)
        handleActiveTabTransition(from: previousActive, to: activeTabID)
        notifyActiveBrowsingIdentityIfChanged()
        ensureActiveTabLoadedIfPending()
    }

    public func closeTab(id: UUID? = nil) {
        let previousActive = activeTabID
        let targetID = id ?? activeTabID
        if targetID == activeTabID {
            resetTransientTabState(dismissFindBar: true)
        }
        teardownTabResources(for: targetID)
        guard let result = tabStore.closeTab(id: targetID) else {
            return
        }

        if let emptiedSessionID = result.emptiedPrivateSessionID {
            privateSiteExceptionsBySession.removeValue(forKey: emptiedSessionID)
            privateMediaPermissionsBySession.removeValue(forKey: emptiedSessionID)
            if pendingMediaPermissionPrompt?.identity == .privateSession(emptiedSessionID) {
                cancelPendingMediaPermissionPrompt()
            }
            downloadManager.clearPrivateDownloads(for: emptiedSessionID)
            Task { @MainActor [weak self] in
                await self?.registry.destroyPrivateSession(emptiedSessionID)
            }
            onPrivateSessionClosed?(emptiedSessionID)
        }

        handleActiveTabTransition(from: previousActive, to: activeTabID)
        notifyActiveBrowsingIdentityIfChanged()
        ensureActiveTabLoadedIfPending()

        if !result.closedTab.isPrivate {
            notifyNormalSessionChanged()
        }
    }

    @discardableResult
    public func reopenClosedTab() -> BrowserTab? {
        guard !activeTab.isPrivate else { return nil }
        let previousActive = activeTabID
        resetTransientTabState(dismissFindBar: true)
        guard let reopened = tabStore.reopenLastClosedTab(in: activeSpaceID) else {
            return nil
        }
        handleActiveTabTransition(from: previousActive, to: activeTabID)
        if let url = reopened.url {
            loadValidatedURL(url, in: reopened.id)
        }
        notifyNormalSessionChanged()
        return tabStore.tab(withID: reopened.id) ?? reopened
    }

    @discardableResult
    public func duplicateTab(id: UUID? = nil) -> BrowserTab? {
        let previousActive = activeTabID
        let targetID = id ?? activeTabID
        resetTransientTabState(dismissFindBar: true)
        guard let duplicated = tabStore.duplicateTab(id: targetID) else {
            return nil
        }
        recordPreRestoreUserActivity(tabID: duplicated.id)
        handleActiveTabTransition(from: previousActive, to: activeTabID)
        if let url = duplicated.url {
            loadValidatedURL(url, in: duplicated.id)
        }
        if !duplicated.isPrivate {
            notifyNormalSessionChanged()
        }
        return tabStore.tab(withID: duplicated.id) ?? duplicated
    }

    public func togglePin(tabID: UUID? = nil) {
        let targetID = tabID ?? activeTabID
        guard let updated = tabStore.togglePin(tabID: targetID) else { return }
        recordPreRestoreUserActivity(tabID: updated.id)
        if !updated.isPrivate {
            notifyNormalSessionChanged()
        }
    }

    public func canSharePinAcrossSpaces(tabID: UUID? = nil) -> Bool {
        let targetID = tabID ?? activeTabID
        guard let tab = tabStore.tab(withID: targetID),
              !tab.isPrivate,
              !tab.isStartPage,
              !tab.isSharedPin,
              let url = tab.url
        else {
            return false
        }
        return PrivacyBoundary.isEligibleForSharedPin(url: url)
    }

    public func requestSharePinAcrossSpaces(tabID: UUID) {
        guard let tab = tabStore.tab(withID: tabID),
              !tab.isPrivate,
              !tab.isStartPage,
              let url = tab.url
        else {
            return
        }
        guard PrivacyBoundary.isEligibleForSharedPin(url: url) else {
            lastRejectionNotice = .authSecretNotPersistable
            return
        }
        pendingSharePinConfirmationTabID = tabID
    }

    public func confirmPendingSharePinAcrossSpaces() {
        guard let tabID = pendingSharePinConfirmationTabID else { return }
        pendingSharePinConfirmationTabID = nil
        sharePinAcrossSpaces(tabID: tabID)
    }

    public func cancelPendingSharePinAcrossSpaces() {
        pendingSharePinConfirmationTabID = nil
    }

    public func sharePinAcrossSpaces(tabID: UUID) {
        guard let tab = tabStore.tab(withID: tabID) else { return }
        guard !tab.isPrivate, !tab.isStartPage, PrivacyBoundary.isEligibleForSharedPin(url: tab.url) else {
            if let url = tab.url, !PrivacyBoundary.isEligibleForSharedPin(url: url) {
                lastRejectionNotice = .authSecretNotPersistable
            }
            return
        }
        guard tabStore.shareTabPinAcrossSpaces(tabID: tabID) != nil else { return }
        notifyNormalSessionChanged()
    }

    public func unshareGlobalPin(pinID: UUID) {
        tabStore.unshareGlobalPin(pinID: pinID)
        notifyNormalSessionChanged()
    }

    public func reorderTabs(sourceID: UUID, targetID: UUID) {
        guard tabStore.reorderTab(sourceID: sourceID, targetID: targetID) else { return }
        if !activeTab.isPrivate {
            notifyNormalSessionChanged()
        }
    }

    public func selectTab(id: UUID) {
        if id == activeTabID {
            ensureActiveTabLoadedIfPending()
            return
        }
        let previousActive = activeTabID
        guard tabStore.selectTab(id: id) != nil else { return }
        resetTransientTabState(dismissFindBar: true)
        handleActiveTabTransition(from: previousActive, to: activeTabID)
        ensureActiveTabLoadedIfPending()
        if !activeTab.isPrivate {
            notifyNormalSessionChanged(isSelectionOnly: true)
        }
    }

    public func selectTabAtNumberKey(_ number: Int) {
        let previousActive = activeTabID
        guard tabStore.selectTabAtNumberKey(number) != nil else { return }
        if previousActive != activeTabID {
            resetTransientTabState(dismissFindBar: true)
            handleActiveTabTransition(from: previousActive, to: activeTabID)
        }
        ensureActiveTabLoadedIfPending()
        if !activeTab.isPrivate {
            notifyNormalSessionChanged(isSelectionOnly: true)
        }
    }

    public func selectNextTab() {
        let previousActive = activeTabID
        guard tabStore.selectNextTab() != nil else { return }
        if previousActive != activeTabID {
            resetTransientTabState(dismissFindBar: true)
            handleActiveTabTransition(from: previousActive, to: activeTabID)
        }
        ensureActiveTabLoadedIfPending()
        if !activeTab.isPrivate {
            notifyNormalSessionChanged(isSelectionOnly: true)
        }
    }

    public func selectPreviousTab() {
        let previousActive = activeTabID
        guard tabStore.selectPreviousTab() != nil else { return }
        if previousActive != activeTabID {
            resetTransientTabState(dismissFindBar: true)
            handleActiveTabTransition(from: previousActive, to: activeTabID)
        }
        ensureActiveTabLoadedIfPending()
        if !activeTab.isPrivate {
            notifyNormalSessionChanged(isSelectionOnly: true)
        }
    }

    public func selectSpace(id spaceID: UUID) {
        let previousSpace = activeSpaceID
        let previousActive = activeTabID
        guard tabStore.selectSpace(id: spaceID) != nil else { return }
        recordPreRestoreUserActivity(spaceID: spaceID)
        if previousSpace != spaceID || previousActive != activeTabID {
            resetTransientTabState(dismissFindBar: true)
            handleActiveTabTransition(from: previousActive, to: activeTabID)
        }
        // A18: Immediately clear/swap active Space metadata to prevent stale cross-Space display.
        metadataRefreshGeneration &+= 1
        bookmarksForActiveSpace = bookmarksCacheBySpace[spaceID] ?? []
        recentHistoryForActiveSpace = historyCacheBySpace[spaceID] ?? []
        ensureActiveTabLoadedIfPending()
        notifyNormalSessionChanged(isSelectionOnly: true)
        Task { @MainActor [weak self] in
            await self?.refreshSpaceMetadata()
        }
    }

    public func toggleMute(tabID: UUID? = nil) {
        let targetID = tabID ?? activeTabID
        guard let currentTab = tabStore.tab(withID: targetID) else { return }
        let newMuted = !currentTab.isMuted
        tabStore.updateTab(id: targetID) { tab in
            tab.isMuted = newMuted
        }
        sendMediaCommand(.setMuted(newMuted), to: targetID)
    }

    // MARK: - Phase 5 & 6.1 Web Media Bridge Dispatch, Unified Video Coordinator & Hardening

    public func sendMediaCommand(_ command: MediaBridgeCommand, to tabID: UUID) {
        guard let tab = tabStore.tab(withID: tabID),
              !tab.isStartPage,
              let webView = registry.existingWebView(for: tabID)
        else {
            return
        }
        if mediaBridgeCoordinator.dispatch(command, to: webView) {
            onMediaCommandDispatched?(command, tabID)
        }
    }

    public func sendMediaCommandAsync(_ command: MediaBridgeCommand, to tabID: UUID) async -> MediaBridgeCommandResult {
        await sendMediaCommandAsync(command, to: tabID, notifyDispatchedHook: true)
    }

    private func sendMediaCommandAsync(
        _ command: MediaBridgeCommand,
        to tabID: UUID,
        notifyDispatchedHook: Bool
    ) async -> MediaBridgeCommandResult {
        guard let tab = tabStore.tab(withID: tabID),
              !tab.isStartPage,
              let webView = registry.existingWebView(for: tabID)
        else {
            return MediaBridgeCommandResult(status: .unavailableMedia, detail: "No live WebView for tab.")
        }
        if notifyDispatchedHook {
            onMediaCommandDispatched?(command, tabID)
        }
        let expectedGen = mediaBridgeCoordinator.currentDocumentGeneration(for: tabID)
        return await mediaBridgeCoordinator.dispatchAsync(
            command,
            to: webView,
            expectedTabID: tabID,
            expectedDocumentGeneration: expectedGen
        )
    }

    /// A144: Validates that `snapshot` belongs to a currently live tab, open browsing identity,
    /// live `WKWebView`, and current document generation before ingestion or caching.
    public func isLiveWebMediaOwner(_ snapshot: WebMediaSnapshot) -> Bool {
        guard let tab = tabStore.tab(withID: snapshot.tabID),
              tab.identity == snapshot.identity,
              !tab.isStartPage,
              registry.existingWebView(for: snapshot.tabID) != nil,
              mediaBridgeCoordinator.currentDocumentGeneration(for: snapshot.tabID) == snapshot.documentGeneration
        else {
            return false
        }
        if case .privateSession(let sessionID) = snapshot.identity {
            let hasOpenPrivateTab = tabStore.tabs.contains { $0.identity == .privateSession(sessionID) }
            guard hasOpenPrivateTab else {
                return false
            }
        }
        return true
    }

    internal func handleValidatedMediaSnapshot(_ snapshot: WebMediaSnapshot) {
        guard let tab = tabStore.tab(withID: snapshot.tabID),
              tab.identity == snapshot.identity,
              mediaBridgeCoordinator.syncAcceptedSnapshotGeneration(snapshot.documentGeneration, for: snapshot.tabID)
        else {
            return
        }
        webMediaSnapshots[snapshot.tabID] = snapshot
        if snapshot.hasVideo || snapshot.isPlaying || snapshot.isSystemPiP || snapshot.isElementFullscreen {
            mediaBridgeCoordinator.markMediaActivity(for: snapshot.tabID)
        }
        // A progress tick updates the player, but usually leaves the tab strip unchanged.
        if tab.isPlayingAudio != snapshot.isPlaying || tab.isMuted != snapshot.isMuted {
            tabStore.updateTab(id: snapshot.tabID) { tab in
                tab.isPlayingAudio = snapshot.isPlaying
                tab.isMuted = snapshot.isMuted
            }
        }
        handleFloatingVideoMediaSnapshot(snapshot)
        onWebMediaSnapshot?(snapshot)
    }

    internal func handleMediaBridgeCleared(for tabID: UUID) {
        clearWebMediaState(for: tabID, advanceGeneration: true, preservePayloadGenerationFloor: true)
    }

    private func clearWebMediaState(
        for tabID: UUID,
        advanceGeneration: Bool,
        preservePayloadGenerationFloor: Bool = false,
        sendBridgeCommands: Bool = true
    ) {
        if latestFloatingVideoSession?.sourceTabID == tabID {
            dismissFloatingVideo(pauseSource: false, sendBridgeCommands: sendBridgeCommands)
        }
        if systemPiPTabID == tabID {
            systemPiPTabID = nil
            if videoPresentationMode.ownerTabID == tabID {
                videoPresentationMode = .inline
            }
        }
        if activeFullscreenTabID == tabID {
            activeFullscreenTabID = nil
            if videoPresentationMode.ownerTabID == tabID {
                videoPresentationMode = .inline
            }
        }
        if advanceGeneration {
            _ = mediaBridgeCoordinator.resetForNewDocument(
                for: tabID,
                preservePayloadGenerationFloor: preservePayloadGenerationFloor
            )
        }
        webMediaSnapshots.removeValue(forKey: tabID)
        tabStore.updateTab(id: tabID) { tab in
            tab.isPlayingAudio = false
        }
        onWebMediaCleared?(tabID)
    }

    // MARK: - Phase 5.1 & 6.1 Unified Video Presentation Coordinator & Controls (A95–A97, A107–A112)

    public func toggleFloatingInteractionMode() {
        floatingInteractionMode = (floatingInteractionMode == .sequoiaControls) ? .pageControls : .sequoiaControls
    }

    public func setFloatingInteractionMode(_ mode: FloatingVideoInteractionMode) {
        floatingInteractionMode = mode
    }

    public func dismissFloatingVideoStatusNotice() {
        floatingVideoStatusNotice = nil
        if case .unavailable = videoPresentationMode {
            videoPresentationMode = .inline
        }
    }

    public func clearVideoDiagnostics() {
        videoDiagnosticEvents.removeAll()
    }

    private func recordVideoDiagnostic(
        tabID: UUID,
        transitionID: UUID? = nil,
        kind: String,
        detail: String
    ) {
        guard videoDiagnosticsEnabled else { return }
        let event = VideoDiagnosticEvent(
            runID: diagnosticRunID,
            tabID: tabID,
            documentGeneration: mediaBridgeCoordinator.currentDocumentGeneration(for: tabID),
            transitionID: transitionID,
            kind: kind,
            detail: detail
        )
        videoDiagnosticEvents.append(event)
        if videoDiagnosticEvents.count > 200 {
            videoDiagnosticEvents.removeFirst(videoDiagnosticEvents.count - 200)
        }
    }

    private func cancelActiveVideoTransition(ifOwnedBy tabID: UUID? = nil) {
        if let tabID,
           activeVideoTransitionOwnerTabID != tabID,
           videoPresentationMode.ownerTabID != tabID
        {
            return
        }
        activeVideoTransitionTask?.cancel()
        activeVideoTransitionTask = nil
        activeVideoTransitionToken = nil
        activeVideoTransitionOwnerTabID = nil
    }

    private func cancelInFlightFloatingCommandTasks(for tabID: UUID) {
        guard let tasks = inFlightFloatingCommandTasksByTab.removeValue(forKey: tabID) else {
            return
        }
        for task in tasks.values {
            task.cancel()
        }
    }

    private func enqueueFloatingCommandTask(
        for tabID: UUID,
        operation: @escaping @MainActor (BrowserEngine) async -> Void
    ) {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.inFlightFloatingCommandTasksByTab[tabID]?.removeValue(forKey: taskID)
                if self?.inFlightFloatingCommandTasksByTab[tabID]?.isEmpty == true {
                    self?.inFlightFloatingCommandTasksByTab.removeValue(forKey: tabID)
                }
            }
            guard let self, !Task.isCancelled else { return }
            await operation(self)
        }
        inFlightFloatingCommandTasksByTab[tabID, default: [:]][taskID] = task
    }

    @discardableResult
    private func beginVideoTransition(for tabID: UUID, mode: VideoPresentationMode) -> UUID {
        cancelActiveVideoTransition()
        videoTransitionGeneration &+= 1
        let token = UUID()
        activeVideoTransitionToken = token
        activeVideoTransitionOwnerTabID = tabID
        videoPresentationMode = mode
        recordVideoDiagnostic(tabID: tabID, transitionID: token, kind: "transitionStart", detail: String(describing: mode))
        return token
    }

    private func handleWebViewFullscreenStateChanged(_ state: WKWebView.FullscreenState, for tabID: UUID) {
        switch state {
        case .enteringFullscreen, .inFullscreen:
            if floatingVideoSession != nil {
                dismissFloatingVideo(pauseSource: false)
            }
            activeFullscreenTabID = tabID
            if let tab = tabStore.tab(withID: tabID) {
                videoPresentationMode = .elementFullscreen(tabID: tabID, identity: tab.identity)
            }
            recordVideoDiagnostic(tabID: tabID, kind: "fullscreenState", detail: "entered")

        case .exitingFullscreen:
            if activeFullscreenTabID == tabID {
                let token = UUID()
                videoPresentationMode = .exitingFullscreen(tabID: tabID, token: token)
            }

        case .notInFullscreen:
            if activeFullscreenTabID == tabID {
                activeFullscreenTabID = nil
            }
            if videoPresentationMode.isElementFullscreenActiveOrTransitioning && videoPresentationMode.ownerTabID == tabID {
                videoPresentationMode = .inline
                recordVideoDiagnostic(tabID: tabID, kind: "fullscreenState", detail: "exited")
            }

        @unknown default:
            break
        }
    }

    /// Updates the active floating video session while strictly separating structural presentation changes
    /// (`floatingVideoPresentation`) from volatile 1 Hz playback fields (`floatingVideoPlaybackState` &
    /// `latestFloatingVideoSession`) so `BrowserShellView` never redraws on 1 Hz ticks (A127 #3).
    @discardableResult
    private func setFloatingVideoSession(_ newSession: FloatingVideoSession?) -> Bool {
        guard let newSession else {
            let hadPresentation = (floatingVideoPresentation != nil)
            latestFloatingVideoSession = nil
            if hadPresentation {
                floatingVideoPresentation = nil
            }
            floatingVideoPlaybackState.reset()
            return hadPresentation
        }

        let structuralChanged: Bool
        if let existing = floatingVideoPresentation {
            structuralChanged = existing.sourceTabID != newSession.sourceTabID
                || existing.identity != newSession.identity
                || existing.documentGeneration != newSession.documentGeneration
                || existing.sourceOrigin != newSession.sourceOrigin
                || abs(existing.aspectRatio - newSession.aspectRatio) > 0.0005
        } else {
            structuralChanged = true
        }

        latestFloatingVideoSession = newSession
        floatingVideoPlaybackState.sync(from: newSession)
        if structuralChanged {
            floatingVideoPresentation = newSession
        }
        return structuralChanged
    }

    public func updateFloatingVideoSettings(_ transform: (inout FloatingVideoSettings) -> Void) {
        updateSettings { current in
            transform(&current.floatingVideo)
            current.floatingVideo.preferredWidthPt = FloatingVideoSettings.clampedPreferredWidth(
                current.floatingVideo.preferredWidthPt
            )
        }

        if let session = latestFloatingVideoSession {
            if !settings.floatingVideo.autoShowOnTabSwitch {
                dismissFloatingVideo(pauseSource: false)
            } else if let sourceTab = tabStore.tab(withID: session.sourceTabID),
                      !FloatingVideoEligibility.isEligibleURL(
                          sourceTab.url,
                          scope: settings.floatingVideo.websiteScope,
                          allowLoopbackYouTubeFixture: runtime.isRunningTests
                      )
            {
                dismissFloatingVideo(pauseSource: false)
            }
        }
    }

    public func resetFloatingVideoPositionAndSize() {
        updateFloatingVideoSettings { $0.resetPositionAndSize() }
    }

    public func returnToFloatingVideoSourceTab() {
        guard let sourceTabID = latestFloatingVideoSession?.sourceTabID else { return }
        selectTab(id: sourceTabID)
    }

    public func closeFloatingVideoPlayer() {
        guard let session = latestFloatingVideoSession else { return }
        suppressedAutoFloatTabIDs.insert(session.sourceTabID)
        dismissFloatingVideo(pauseSource: settings.floatingVideo.pauseOnClose)
    }

    public func toggleFloatingVideoPlayPause() {
        guard let session = latestFloatingVideoSession else { return }
        let sourceTabID = session.sourceTabID
        if !session.isPlaying {
            floatingVideoEndedDismissTask?.cancel()
            floatingVideoEndedDismissTask = nil
        }
        onMediaCommandDispatched?(.togglePlayPause, sourceTabID)
        enqueueFloatingCommandTask(for: sourceTabID) { engine in
            let result = await engine.sendMediaCommandAsync(.togglePlayPause, to: sourceTabID, notifyDispatchedHook: false)
            guard !Task.isCancelled else { return }
            engine.surfaceFloatingCommandFailureIfNeeded(result, for: sourceTabID)
        }
    }

    public func toggleFloatingVideoMute() {
        guard var session = latestFloatingVideoSession else { return }
        let sourceTabID = session.sourceTabID
        let previousMuted = session.isMuted
        let nextMuted = !previousMuted
        session.isMuted = nextMuted
        setFloatingVideoSession(session)
        tabStore.updateTab(id: sourceTabID) { $0.isMuted = nextMuted }
        onMediaCommandDispatched?(.setMuted(nextMuted), sourceTabID)

        enqueueFloatingCommandTask(for: sourceTabID) { engine in
            let result = await engine.sendMediaCommandAsync(.setMuted(nextMuted), to: sourceTabID, notifyDispatchedHook: false)
            guard !Task.isCancelled else { return }
            if result.status == .rejectedPromise || result.status == .permissionDenied || result.status == .invalidState {
                if var current = engine.latestFloatingVideoSession, current.sourceTabID == sourceTabID {
                    current.isMuted = previousMuted
                    engine.setFloatingVideoSession(current)
                }
                engine.tabStore.updateTab(id: sourceTabID) { $0.isMuted = previousMuted }
            }
        }
    }

    public func setFloatingVideoVolume(_ volume: Double) {
        guard var session = latestFloatingVideoSession, volume.isFinite, !volume.isNaN else { return }
        let sourceTabID = session.sourceTabID
        let previousVolume = session.volume
        let previousMuted = session.isMuted
        let clamped = min(1.0, max(0.0, volume))
        session.volume = clamped
        session.isMuted = (clamped == 0)
        setFloatingVideoSession(session)
        tabStore.updateTab(id: sourceTabID) { $0.isMuted = (clamped == 0) }
        onMediaCommandDispatched?(.setVolume(clamped), sourceTabID)

        enqueueFloatingCommandTask(for: sourceTabID) { engine in
            let result = await engine.sendMediaCommandAsync(.setVolume(clamped), to: sourceTabID, notifyDispatchedHook: false)
            guard !Task.isCancelled else { return }
            if result.status == .rejectedPromise || result.status == .permissionDenied || result.status == .invalidState {
                if var current = engine.latestFloatingVideoSession, current.sourceTabID == sourceTabID {
                    current.volume = previousVolume
                    current.isMuted = previousMuted
                    engine.setFloatingVideoSession(current)
                }
                engine.tabStore.updateTab(id: sourceTabID) { $0.isMuted = previousMuted }
            }
        }
    }

    public func seekFloatingVideo(by deltaSeconds: Double) {
        guard let session = latestFloatingVideoSession,
              session.canSeek,
              deltaSeconds.isFinite,
              !deltaSeconds.isNaN
        else {
            return
        }
        let sourceTabID = session.sourceTabID
        let command = MediaBridgeCommand.seekBy(deltaSeconds)
        onMediaCommandDispatched?(command, sourceTabID)
        enqueueFloatingCommandTask(for: sourceTabID) { engine in
            let result = await engine.sendMediaCommandAsync(command, to: sourceTabID, notifyDispatchedHook: false)
            guard !Task.isCancelled else { return }
            engine.surfaceFloatingCommandFailureIfNeeded(result, for: sourceTabID)
        }
    }

    public func seekFloatingVideo(to seconds: Double) {
        guard let session = latestFloatingVideoSession,
              session.canSeek,
              seconds.isFinite,
              !seconds.isNaN
        else {
            return
        }
        let sourceTabID = session.sourceTabID
        let command = MediaBridgeCommand.seekTo(max(0.0, seconds))
        onMediaCommandDispatched?(command, sourceTabID)
        enqueueFloatingCommandTask(for: sourceTabID) { engine in
            let result = await engine.sendMediaCommandAsync(command, to: sourceTabID, notifyDispatchedHook: false)
            guard !Task.isCancelled else { return }
            engine.surfaceFloatingCommandFailureIfNeeded(result, for: sourceTabID)
        }
    }

    private func surfaceFloatingCommandFailureIfNeeded(
        _ result: MediaBridgeCommandResult,
        for sourceTabID: UUID
    ) {
        guard latestFloatingVideoSession?.sourceTabID == sourceTabID else { return }
        switch result.status {
        case .permissionDenied, .rejectedPromise, .unsupported, .userActivationRequired, .platformRestriction:
            floatingVideoStatusNotice = result.detail
                ?? "This site restricted playback control — click Return to Tab to control playback directly."
        case .success, .unavailableMedia, .changedSource, .expiredDocument, .invalidState, .timeout:
            break
        }
    }

    /// A109-2: Ordered fullscreen transition — returns to source tab, exits floating CSS, yields one
    /// layout pass so `WebViewStageNSView` restores full bounds, then requests fullscreen cleanly.
    public func requestFloatingVideoFullscreen() {
        guard let session = latestFloatingVideoSession else { return }
        let sourceTabID = session.sourceTabID
        let transitionToken = beginVideoTransition(
            for: sourceTabID,
            mode: .enteringFullscreen(tabID: sourceTabID, token: UUID())
        )

        activeVideoTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.selectTab(id: sourceTabID)
            _ = await self.sendMediaCommandAsync(.exitFloatingPresentation, to: sourceTabID, notifyDispatchedHook: false)
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(32))
            guard !Task.isCancelled,
                  self.activeVideoTransitionToken == transitionToken,
                  self.activeTabID == sourceTabID
            else {
                return
            }

            let result = await self.sendMediaCommandAsync(.requestFullscreen, to: sourceTabID)
            guard !Task.isCancelled, self.activeVideoTransitionToken == transitionToken else {
                return
            }

            if result.isSuccess {
                if let tab = self.tabStore.tab(withID: sourceTabID) {
                    self.activeFullscreenTabID = sourceTabID
                    self.videoPresentationMode = .elementFullscreen(tabID: sourceTabID, identity: tab.identity)
                }
                self.floatingVideoStatusNotice = nil
            } else {
                self.videoPresentationMode = .inline
                self.floatingVideoStatusNotice = "Returned to tab — click the video's Fullscreen button (or press F) to enter fullscreen."
            }
            self.recordVideoDiagnostic(
                tabID: sourceTabID,
                transitionID: transitionToken,
                kind: "requestFullscreen",
                detail: result.status.rawValue
            )
        }
    }

    /// A110: Coordinated System PiP transition — keeps the working floating overlay visible until
    /// native PiP confirms, then parks the source `WKWebView` via `backgroundSystemPiPWebView`.
    public func requestFloatingVideoSystemPiP() {
        guard let session = latestFloatingVideoSession else { return }
        let sourceTabID = session.sourceTabID
        let sourceIdentity = session.identity
        let transitionToken = beginVideoTransition(
            for: sourceTabID,
            mode: .enteringSystemPiP(tabID: sourceTabID, token: UUID())
        )
        onMediaCommandDispatched?(.requestSystemPiP, sourceTabID)

        activeVideoTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.sendMediaCommandAsync(.requestSystemPiP, to: sourceTabID, notifyDispatchedHook: false)
            guard !Task.isCancelled, self.activeVideoTransitionToken == transitionToken else {
                return
            }

            if result.isSuccess || self.webMediaSnapshots[sourceTabID]?.isSystemPiP == true {
                self.systemPiPTabID = sourceTabID
                self.setFloatingVideoSession(nil)
                self.floatingInteractionMode = .sequoiaControls
                self.videoPresentationMode = .systemPiP(tabID: sourceTabID, identity: sourceIdentity)
                self.floatingVideoStatusNotice = nil
                _ = await self.sendMediaCommandAsync(.exitFloatingPresentation, to: sourceTabID, notifyDispatchedHook: false)
            } else {
                if let activeSession = self.floatingVideoPresentation, activeSession.sourceTabID == sourceTabID {
                    self.videoPresentationMode = .floating(activeSession)
                } else {
                    self.videoPresentationMode = .inline
                }
                self.floatingVideoStatusNotice = result.status == .userActivationRequired
                    ? "Native Picture-in-Picture requires a direct click on the video — switch to Interactive mode or return to the tab."
                    : "Native Picture-in-Picture is unavailable for this video."
            }
            self.recordVideoDiagnostic(
                tabID: sourceTabID,
                transitionID: transitionToken,
                kind: "requestSystemPiP",
                detail: result.status.rawValue
            )
        }
    }

    /// A112 / A120: Bounded video presentation recovery (max 2 attempts per document generation,
    /// concurrent-safe, revalidates after every await, explicitly re-enters floating or falls back to
    /// inline honestly, checks surface attachment, and never fabricates pixel-verified proof).
    public func recoverVideoPresentation(for tabID: UUID) async -> Bool {
        await recoverVideoPresentationDetailed(for: tabID).succeeded
    }

    public func recoverVideoPresentationDetailed(for tabID: UUID) async -> VideoRecoveryOutcome {
        guard activeRecoveryTabs.insert(tabID).inserted else {
            return VideoRecoveryOutcome(
                succeeded: false,
                presentationRestored: false,
                visibleFramesVerified: false,
                healthState: .inconclusive,
                restoredMode: videoPresentationMode,
                detail: "Recovery already in progress for tab."
            )
        }
        defer { activeRecoveryTabs.remove(tabID) }

        let expectedDocGen = mediaBridgeCoordinator.currentDocumentGeneration(for: tabID)
        let docKey = "\(tabID.uuidString):\(expectedDocGen)"
        let attempts = videoRecoveryAttemptsByDocKey[docKey, default: 0]
        guard attempts < 2 else {
            let unavailable = VideoPresentationMode.unavailable(
                tabID: tabID,
                reason: "Automatic recovery limit reached."
            )
            videoPresentationMode = unavailable
            floatingVideoStatusNotice = "Video could not recover automatically. Reload the tab to restore playback."
            recordVideoDiagnostic(tabID: tabID, kind: "recoveryExhausted", detail: "maxAttemptsReached")
            let outcome = VideoRecoveryOutcome(
                succeeded: false,
                presentationRestored: false,
                visibleFramesVerified: false,
                healthState: .inconclusive,
                restoredMode: unavailable,
                detail: "Automatic recovery limit reached."
            )
            lastVideoRecoveryOutcome = outcome
            return outcome
        }

        let attemptNumber = attempts + 1
        videoRecoveryAttemptsByDocKey[docKey] = attemptNumber

        if tabStore.tab(withID: tabID)?.isWebContentTerminated == true {
            let unavailable = VideoPresentationMode.unavailable(
                tabID: tabID,
                reason: "Web content process terminated."
            )
            videoPresentationMode = unavailable
            floatingVideoStatusNotice = "The video tab stopped unexpectedly. Reload the tab to restore playback."
            recordVideoDiagnostic(tabID: tabID, kind: "recoveryTerminated", detail: "attempt-\(attemptNumber)")
            let outcome = VideoRecoveryOutcome(
                succeeded: false,
                presentationRestored: false,
                visibleFramesVerified: false,
                healthState: .processTerminated,
                restoredMode: unavailable,
                detail: "Web content process terminated."
            )
            lastVideoRecoveryOutcome = outcome
            return outcome
        }

        guard let expectedWebView = registry.existingWebView(for: tabID) else {
            let unavailable = VideoPresentationMode.unavailable(
                tabID: tabID,
                reason: "No live WebView for tab."
            )
            videoPresentationMode = unavailable
            floatingVideoStatusNotice = "Video could not recover automatically. Reload the tab to restore playback."
            recordVideoDiagnostic(tabID: tabID, kind: "recoveryNoWebView", detail: "attempt-\(attemptNumber)")
            let outcome = VideoRecoveryOutcome(
                succeeded: false,
                presentationRestored: false,
                visibleFramesVerified: false,
                healthState: .surfaceDetached,
                restoredMode: unavailable,
                detail: "No live WebView for tab."
            )
            lastVideoRecoveryOutcome = outcome
            return outcome
        }

        let wasFloating = (latestFloatingVideoSession?.sourceTabID == tabID)
        let expectedSession = wasFloating ? latestFloatingVideoSession : nil
        videoTransitionGeneration &+= 1
        let transitionToken = UUID()
        activeVideoTransitionToken = transitionToken
        activeVideoTransitionOwnerTabID = tabID
        videoPresentationMode = .recovering(tabID: tabID, attempt: attemptNumber)
        recordVideoDiagnostic(tabID: tabID, transitionID: transitionToken, kind: "recoveryStart", detail: "attempt-\(attemptNumber)")

        func isStillValid() -> Bool {
            !Task.isCancelled
                && activeVideoTransitionToken == transitionToken
                && tabStore.tab(withID: tabID) != nil
                && tabStore.tab(withID: tabID)?.isWebContentTerminated != true
                && registry.existingWebView(for: tabID) === expectedWebView
                && mediaBridgeCoordinator.currentDocumentGeneration(for: tabID) == expectedDocGen
        }

        func abortedOutcome() -> VideoRecoveryOutcome {
            let isTerminated = tabStore.tab(withID: tabID)?.isWebContentTerminated == true
            let health: VideoPlaybackHealthState = isTerminated ? .processTerminated : .inconclusive
            let detail = isTerminated
                ? "Web content process terminated during recovery."
                : "Recovery aborted because tab, document, or transition changed."
            let outcome = VideoRecoveryOutcome(
                succeeded: false,
                presentationRestored: false,
                visibleFramesVerified: false,
                healthState: health,
                restoredMode: videoPresentationMode,
                detail: detail
            )
            lastVideoRecoveryOutcome = outcome
            recordVideoDiagnostic(tabID: tabID, transitionID: transitionToken, kind: "recoveryAborted", detail: detail)
            return outcome
        }

        func runCommand(_ command: MediaBridgeCommand) async -> MediaBridgeCommandResult {
            if let override = recoveryCommandOverride {
                return await override(command, tabID)
            }
            return await sendMediaCommandAsync(command, to: tabID)
        }

        _ = await runCommand(.exitFloatingPresentation)
        guard isStillValid() else { return abortedOutcome() }

        let reconcile = await runCommand(.reconcilePresentation)
        guard isStillValid() else { return abortedOutcome() }

        var restoredMode: VideoPresentationMode = .inline
        var presentationRestored = reconcile.isSuccess
        var fellBackToInline = false

        if wasFloating, let expectedSession, latestFloatingVideoSession?.sourceTabID == tabID {
            let reenter = await runCommand(.enterFloatingPresentation)
            guard isStillValid() else { return abortedOutcome() }
            if reenter.isSuccess && (reenter.videoRectValid ?? true) {
                restoredMode = .floating(expectedSession)
                presentationRestored = true
            } else {
                // Never leave JS inline while claiming `.floating(session)` — explicitly fall back to `.inline`!
                fellBackToInline = true
                dismissFloatingVideo(pauseSource: false)
                restoredMode = .inline
                presentationRestored = reconcile.isSuccess
            }
        }

        let probe = await runCommand(.probeVideoFrames)
        guard isStillValid() else { return abortedOutcome() }

        let isSurfaceAttached: Bool
        if let surfaceOverride = surfaceAttachmentOverrideForTests {
            isSurfaceAttached = surfaceOverride(expectedWebView)
        } else {
            isSurfaceAttached = expectedWebView.window != nil
                && expectedWebView.bounds.width >= 1
                && expectedWebView.bounds.height >= 1
        }

        let healthState = classifyVideoHealthState(
            tabID: tabID,
            webView: expectedWebView,
            isSurfaceAttached: isSurfaceAttached,
            probe: probe,
            snapshot: webMediaSnapshots[tabID]
        )

        if healthState == .systemPiP, let tab = tabStore.tab(withID: tabID) {
            restoredMode = .systemPiP(tabID: tabID, identity: tab.identity)
        } else if healthState == .elementFullscreen, let tab = tabStore.tab(withID: tabID) {
            restoredMode = .elementFullscreen(tabID: tabID, identity: tab.identity)
        }

        let isHealthyState: Bool
        switch healthState {
        case .playing, .paused, .buffering, .seeking, .ended, .looping, .systemPiP, .elementFullscreen:
            isHealthyState = true
        case .stalled, .frozen, .blackOutput, .surfaceDetached, .processTerminated, .unsupported, .inconclusive:
            isHealthyState = false
        }

        let probeSurfaceValid = (healthState == .systemPiP || healthState == .elementFullscreen)
            || (probe.isSuccess && probe.videoRectValid == true)
        let succeeded = presentationRestored && isHealthyState && probeSurfaceValid

        if succeeded {
            videoPresentationMode = restoredMode
            floatingVideoStatusNotice = fellBackToInline
                ? "Floating video could not be re-attached and returned to inline playback."
                : nil
            let detail = fellBackToInline
                ? "Recovered inline after floating re-entry fallback (\(healthState.rawValue))."
                : "Recovered presentation (\(healthState.rawValue))."
            let outcome = VideoRecoveryOutcome(
                succeeded: true,
                presentationRestored: true,
                visibleFramesVerified: false,
                healthState: healthState,
                restoredMode: restoredMode,
                detail: detail
            )
            lastVideoRecoveryOutcome = outcome
            recordVideoDiagnostic(tabID: tabID, transitionID: transitionToken, kind: "recoverySuccess", detail: healthState.rawValue)
            return outcome
        }

        let reason = probe.detail ?? reconcile.detail ?? "Video surface did not recover (\(healthState.rawValue))."
        let unavailable = VideoPresentationMode.unavailable(tabID: tabID, reason: reason)
        videoPresentationMode = unavailable
        floatingVideoStatusNotice = "Video playback could not recover automatically. Reload the tab to restore playback."
        let outcome = VideoRecoveryOutcome(
            succeeded: false,
            presentationRestored: presentationRestored,
            visibleFramesVerified: false,
            healthState: healthState,
            restoredMode: unavailable,
            detail: reason
        )
        lastVideoRecoveryOutcome = outcome
        recordVideoDiagnostic(tabID: tabID, transitionID: transitionToken, kind: "recoveryFailed", detail: "\(healthState.rawValue):\(reason)")
        return outcome
    }

    private func classifyVideoHealthState(
        tabID: UUID,
        webView: WKWebView,
        isSurfaceAttached: Bool,
        probe: MediaBridgeCommandResult,
        snapshot: WebMediaSnapshot?
    ) -> VideoPlaybackHealthState {
        if tabStore.tab(withID: tabID)?.isWebContentTerminated == true {
            return .processTerminated
        }
        if activeFullscreenTabID == tabID
            || webView.fullscreenState != .notInFullscreen
            || snapshot?.isElementFullscreen == true
            || probe.presentationMode == "elementFullscreen"
        {
            return .elementFullscreen
        }
        if systemPiPTabID == tabID
            || snapshot?.isSystemPiP == true
            || probe.presentationMode == "systemPiP"
        {
            return .systemPiP
        }
        if probe.status == .unsupported {
            return .unsupported
        }
        if !isSurfaceAttached {
            return .surfaceDetached
        }
        guard probe.isSuccess else {
            return (probe.status == .timeout) ? .stalled : .inconclusive
        }
        guard probe.videoRectValid == true else {
            return .surfaceDetached
        }
        if probe.isEnded == true {
            return .ended
        }
        if probe.isSeeking == true {
            return .seeking
        }
        if probe.isPaused == true || probe.isPlaying == false {
            return .paused
        }
        if let readyState = probe.readyState, readyState <= 2 {
            return .buffering
        }
        if probe.networkState == 2 && (probe.readyState ?? 4) < 3 {
            return .buffering
        }
        if probe.isLooping == true || snapshot?.isLooping == true {
            return .looping
        }
        if probe.isPlaying == true {
            return .playing
        }
        if let snapshot {
            if snapshot.isPlaying {
                return snapshot.isLooping ? .looping : .playing
            }
            return .paused
        }
        return .inconclusive
    }

    public func dismissFloatingVideo(pauseSource: Bool = false) {
        dismissFloatingVideo(pauseSource: pauseSource, sendBridgeCommands: true)
    }

    private func dismissFloatingVideo(pauseSource: Bool, sendBridgeCommands: Bool) {
        floatingVideoEndedDismissTask?.cancel()
        floatingVideoEndedDismissTask = nil
        floatingInteractionMode = .sequoiaControls
        guard let session = latestFloatingVideoSession else { return }
        if !videoPresentationMode.isElementFullscreenActiveOrTransitioning,
           !videoPresentationMode.isSystemPiPActiveOrTransitioning,
           !activeRecoveryTabs.contains(session.sourceTabID)
        {
            cancelActiveVideoTransition(ifOwnedBy: session.sourceTabID)
        }
        cancelInFlightFloatingCommandTasks(for: session.sourceTabID)
        setFloatingVideoSession(nil)
        if videoPresentationMode.ownerTabID == session.sourceTabID,
           !videoPresentationMode.isSystemPiPActiveOrTransitioning,
           !videoPresentationMode.isElementFullscreenActiveOrTransitioning
        {
            videoPresentationMode = .inline
        }

        if sendBridgeCommands, registry.existingWebView(for: session.sourceTabID) != nil {
            sendMediaCommand(.exitFloatingPresentation, to: session.sourceTabID)
            if pauseSource {
                sendMediaCommand(.pause, to: session.sourceTabID)
            }
        }
        recordVideoDiagnostic(tabID: session.sourceTabID, kind: "dismissFloating", detail: pauseSource ? "paused" : "inline")
    }

    private func notifyActiveBrowsingIdentityIfChanged() {
        let current = activeTab.identity
        if lastNotifiedActiveIdentity != current {
            lastNotifiedActiveIdentity = current
            onActiveBrowsingIdentityChanged?(current)
        }
    }

    private func handleActiveTabTransition(from previousTabID: UUID, to newActiveTabID: UUID) {
        defer { notifyActiveBrowsingIdentityIfChanged() }
        guard previousTabID != newActiveTabID else { return }

        // Cancel any in-flight video presentation transition owned by a previous tab.
        if let owner = videoPresentationMode.ownerTabID,
           videoPresentationMode.isTransitioning,
           owner != newActiveTabID
        {
            cancelActiveVideoTransition(ifOwnedBy: owner)
        }

        // Cancel pending media permission prompt if user switched to a different Space/identity.
        if let prompt = pendingMediaPermissionPrompt, prompt.identity != activeTab.identity {
            cancelPendingMediaPermissionPrompt()
        }

        // 1. Returned to the floating video's source tab -> restore inline seamlessly.
        if let current = floatingVideoSession, current.sourceTabID == newActiveTabID {
            dismissFloatingVideo(pauseSource: false)
            if let snap = webMediaSnapshots[newActiveTabID], snap.isPlaying {
                suppressedAutoFloatTabIDs.remove(newActiveTabID)
            }
            return
        }

        // 2. Existing floating video session while navigating among other tabs or Spaces.
        if let current = floatingVideoSession {
            if activeTab.identity != current.identity {
                // Strict privacy isolation: never float across Spaces or between Private and Normal sessions.
                dismissFloatingVideo(pauseSource: false)
                return
            }
            // Same Space: transfer ownership only if user just left a more recently user-selected eligible video tab.
            if previousTabID != current.sourceTabID,
               let candidate = makeEligibleFloatingSession(for: previousTabID)
            {
                let previousSelectedAt = userSelectedMediaOrder[previousTabID] ?? .distantPast
                let currentSelectedAt = userSelectedMediaOrder[current.sourceTabID] ?? current.activatedAt
                if previousSelectedAt >= currentSelectedAt {
                    activateFloatingVideoSession(candidate)
                }
            }
            return
        }

        // 3. No active floating video yet: evaluate previous tab for automatic activation.
        if let candidate = makeEligibleFloatingSession(for: previousTabID) {
            activateFloatingVideoSession(candidate)
        }
    }

    private func makeEligibleFloatingSession(for tabID: UUID) -> FloatingVideoSession? {
        guard settings.floatingVideo.autoShowOnTabSwitch else { return nil }
        guard tabID != activeTabID,
              activeFullscreenTabID != tabID,
              systemPiPTabID != tabID,
              let tab = tabStore.tab(withID: tabID),
              !tab.isPrivate,
              !tab.isStartPage,
              tab.identity == activeTab.identity,
              !suppressedAutoFloatTabIDs.contains(tabID),
              let snapshot = webMediaSnapshots[tabID],
              snapshot.hasVideo,
              snapshot.isPlaying,
              snapshot.isPrimaryCandidate,
              !snapshot.isSystemPiP,
              !snapshot.isElementFullscreen,
              snapshot.hasTrustedMediaIntent,
              registry.existingWebView(for: tabID) != nil
        else {
            return nil
        }

        // Never auto-float muted autoplay previews that were not explicitly user-initiated.
        let isMutedOrSilent = snapshot.isMuted || snapshot.volume <= 0.0001
        if isMutedOrSilent && !snapshot.isUserInitiated {
            return nil
        }

        // A113: Do not auto-float a non-looping video at/past its end; looping videos (e.g. YouTube Shorts / loops)
        // wrap cleanly back to 0 and must remain eligible during their final quarter-second.
        if !snapshot.isLive, !snapshot.isLooping, let d = snapshot.duration, d > 0, snapshot.currentTime >= d - 0.25 {
            return nil
        }

        guard FloatingVideoEligibility.isEligibleURL(
            tab.url,
            scope: settings.floatingVideo.websiteScope,
            allowLoopbackYouTubeFixture: runtime.isRunningTests
        ) else {
            return nil
        }

        let safeTitle = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? tab.title
            : snapshot.title

        return FloatingVideoSession(
            sourceTabID: tab.id,
            identity: tab.identity,
            documentGeneration: snapshot.documentGeneration,
            sourceOrigin: snapshot.origin,
            title: safeTitle,
            isPlaying: snapshot.isPlaying,
            isMuted: snapshot.isMuted,
            volume: snapshot.volume,
            currentTime: snapshot.currentTime,
            duration: snapshot.duration,
            isLive: snapshot.isLive,
            aspectRatio: FloatingVideoSession.clampedAspectRatio(snapshot.aspectRatio),
            canControl: snapshot.canControl
        )
    }

    private func activateFloatingVideoSession(_ session: FloatingVideoSession) {
        if let previous = latestFloatingVideoSession, previous.sourceTabID != session.sourceTabID {
            dismissFloatingVideo(pauseSource: false)
        }
        cancelActiveVideoTransition()
        floatingVideoEndedDismissTask?.cancel()
        floatingVideoEndedDismissTask = nil
        floatingInteractionMode = .sequoiaControls
        floatingVideoStatusNotice = nil
        setFloatingVideoSession(session)
        videoPresentationMode = .floating(session)

        let sourceTabID = session.sourceTabID
        videoTransitionGeneration &+= 1
        let transitionToken = UUID()
        activeVideoTransitionToken = transitionToken
        activeVideoTransitionOwnerTabID = sourceTabID
        onMediaCommandDispatched?(.enterFloatingPresentation, sourceTabID)
        recordVideoDiagnostic(tabID: sourceTabID, transitionID: transitionToken, kind: "activateFloating", detail: "entered")

        activeVideoTransitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.sendMediaCommandAsync(
                .enterFloatingPresentation,
                to: sourceTabID,
                notifyDispatchedHook: false
            )
            guard !Task.isCancelled,
                  self.activeVideoTransitionToken == transitionToken,
                  self.latestFloatingVideoSession?.sourceTabID == sourceTabID
            else {
                return
            }
            if result.videoRectValid == false
                || result.status == .rejectedPromise
                || result.status == .invalidState
                || result.status == .permissionDenied
            {
                _ = await self.recoverVideoPresentation(for: sourceTabID)
            }
        }
    }

    private func handleFloatingVideoMediaSnapshot(_ snapshot: WebMediaSnapshot) {
        if snapshot.tabID == activeTabID
            && snapshot.hasVideo
            && snapshot.isPlaying
            && snapshot.isPrimaryCandidate
        {
            userSelectedMediaOrder[snapshot.tabID] = Date()
            suppressedAutoFloatTabIDs.remove(snapshot.tabID)
        }

        // Track System PiP across any tab so `backgroundSystemPiPWebView` keeps the WKWebView window-attached (A110).
        if snapshot.isSystemPiP {
            systemPiPTabID = snapshot.tabID
            if latestFloatingVideoSession?.sourceTabID == snapshot.tabID {
                floatingVideoEndedDismissTask?.cancel()
                floatingVideoEndedDismissTask = nil
                setFloatingVideoSession(nil)
                floatingInteractionMode = .sequoiaControls
                sendMediaCommand(.exitFloatingPresentation, to: snapshot.tabID)
            }
            videoPresentationMode = .systemPiP(tabID: snapshot.tabID, identity: snapshot.identity)
            return
        } else if systemPiPTabID == snapshot.tabID {
            systemPiPTabID = nil
            if videoPresentationMode.isSystemPiPActiveOrTransitioning && videoPresentationMode.ownerTabID == snapshot.tabID {
                videoPresentationMode = .inline
            }
        }

        if snapshot.isElementFullscreen {
            if latestFloatingVideoSession?.sourceTabID == snapshot.tabID {
                dismissFloatingVideo(pauseSource: false)
            }
            activeFullscreenTabID = snapshot.tabID
            videoPresentationMode = .elementFullscreen(tabID: snapshot.tabID, identity: snapshot.identity)
            return
        }

        guard var session = latestFloatingVideoSession, session.sourceTabID == snapshot.tabID else {
            return
        }

        if !snapshot.hasVideo {
            dismissFloatingVideo(pauseSource: false)
            return
        }

        session.title = snapshot.title
        session.isPlaying = snapshot.isPlaying
        session.isMuted = snapshot.isMuted
        session.volume = snapshot.volume
        session.currentTime = snapshot.currentTime
        session.duration = snapshot.duration
        session.isLive = snapshot.isLive
        if let ratio = snapshot.aspectRatio {
            session.aspectRatio = FloatingVideoSession.clampedAspectRatio(ratio)
        }
        session.canControl = snapshot.canControl
        let structuralChanged = setFloatingVideoSession(session)
        // A127 #3: Only mutate `videoPresentationMode` on structural changes (never on 1 Hz progress ticks!).
        let isAlreadyFloating: Bool
        if case .floating = videoPresentationMode {
            isAlreadyFloating = true
        } else {
            isAlreadyFloating = false
        }
        if structuralChanged || !isAlreadyFloating {
            videoPresentationMode = .floating(session)
        }

        if snapshot.isPlaying {
            floatingVideoEndedDismissTask?.cancel()
            floatingVideoEndedDismissTask = nil
        } else if !snapshot.isLive,
                  !snapshot.isLooping,
                  let dur = snapshot.duration, dur > 0,
                  snapshot.currentTime >= dur - 0.35
        {
            let sourceTabID = session.sourceTabID
            floatingVideoEndedDismissTask?.cancel()
            floatingVideoEndedDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1200))
                guard let self, !Task.isCancelled else { return }
                if let current = self.latestFloatingVideoSession,
                   current.sourceTabID == sourceTabID,
                   !current.isPlaying,
                   !current.isLive,
                   let activeDuration = current.duration, activeDuration > 0,
                   current.currentTime >= activeDuration - 0.35
                {
                    self.dismissFloatingVideo(pauseSource: false)
                }
            }
        }
    }

    // MARK: - Phase 6.1 Unsaved Work Protection (A93 / A122)

    internal func handleDirtyFormState(
        _ state: TabDirtyFormState,
        for tabID: UUID,
        documentGeneration: Int? = nil
    ) {
        guard tabStore.tab(withID: tabID) != nil else { return }
        if let documentGeneration,
           documentGeneration < mediaBridgeCoordinator.currentDocumentGeneration(for: tabID)
        {
            return
        }
        dirtyFormStateByTab[tabID] = state
        tabStore.updateTab(id: tabID) { $0.hasUnsavedChanges = state.requiresConfirmation }
    }

    private func isTabDirty(_ tabID: UUID) -> Bool {
        if dirtyFormStateByTab[tabID]?.requiresConfirmation == true {
            return true
        }
        return tabStore.tab(withID: tabID)?.hasUnsavedChanges == true
    }

    /// A115: Returns all tab IDs in `spaceID` currently reporting unsaved form changes or `beforeunload`.
    public func dirtyTabIDs(inSpaceID spaceID: UUID) -> [UUID] {
        tabStore.tabs(inSpace: spaceID)
            .filter { isTabDirty($0.id) }
            .map(\.id)
    }

    /// A115: Returns all normal-Space tab IDs across every Space currently reporting unsaved work.
    public func dirtyTabIDsAcrossAllSpaces() -> [UUID] {
        tabStore.tabs
            .filter { !$0.isPrivate && isTabDirty($0.id) }
            .map(\.id)
    }

    /// A115: Guarded Space deletion that prompts before discarding unsaved form work in that Space.
    @discardableResult
    public func requestDeleteSpace(id spaceID: UUID) async -> SpaceDeletionResult? {
        let dirtyIDs = dirtyTabIDs(inSpaceID: spaceID)
        if !dirtyIDs.isEmpty {
            pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                action: .deleteSpace(spaceID),
                affectedTabIDs: dirtyIDs
            )
            return nil
        }
        return await deleteSpaceConfirmed(id: spaceID)
    }

    /// A115: Guarded single-Space data clearing that prompts when clearing tabs or site data would
    /// unload/close tabs containing unsaved form work.
    @discardableResult
    public func requestClearCurrentSpaceData(
        spaceID: UUID? = nil,
        scope: DataClearingScope
    ) async -> DataClearingResult? {
        let targetID = spaceID ?? activeSpaceID
        if scope.clearSavedTabsAndPins || scope.clearSiteData {
            let dirtyIDs = dirtyTabIDs(inSpaceID: targetID)
            if !dirtyIDs.isEmpty {
                pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                    action: .clearSpaceData(targetID, scope),
                    affectedTabIDs: dirtyIDs
                )
                return nil
            }
        }
        return await clearCurrentSpaceData(spaceID: targetID, scope: scope)
    }

    /// A115: Guarded all-Spaces data clearing that prompts when clearing tabs or site data would
    /// unload/close normal-Space tabs containing unsaved form work.
    @discardableResult
    public func requestClearAllBrowsingData(scope: DataClearingScope) async -> DataClearingResult? {
        if scope.clearSavedTabsAndPins || scope.clearSiteData {
            let dirtyIDs = dirtyTabIDsAcrossAllSpaces()
            if !dirtyIDs.isEmpty {
                pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                    action: .clearAllData(scope),
                    affectedTabIDs: dirtyIDs
                )
                return nil
            }
        }
        return await clearAllBrowsingData(scope: scope)
    }

    public func requestCloseTab(id: UUID? = nil) {
        let targetID = id ?? activeTabID
        if isTabDirty(targetID) {
            pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                action: .closeTab(targetID),
                affectedTabIDs: [targetID]
            )
            return
        }
        closeTab(id: targetID)
    }

    public func requestReload(hard: Bool = false) {
        let targetID = activeTabID
        if isTabDirty(targetID) {
            pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                action: .reloadTab(targetID, hard: hard),
                affectedTabIDs: [targetID]
            )
            return
        }
        if hard {
            hardReload()
        } else {
            reload()
        }
    }

    public func requestGoBack() {
        let targetID = activeTabID
        if isTabDirty(targetID) && activeTab.effectiveCanGoBack {
            pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                action: .goBack(targetID),
                affectedTabIDs: [targetID]
            )
            return
        }
        goBack()
    }

    public func requestGoForward() {
        let targetID = activeTabID
        if isTabDirty(targetID) && activeTab.effectiveCanGoForward {
            pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                action: .goForward(targetID),
                affectedTabIDs: [targetID]
            )
            return
        }
        goForward()
    }

    public func requestNavigate(input: String) {
        let targetID = activeTabID
        if isTabDirty(targetID) {
            pendingUnsavedWorkPrompt = PendingUnsavedWorkPrompt(
                action: .navigateTab(targetID, input: input),
                affectedTabIDs: [targetID]
            )
            return
        }
        _ = navigate(input: input)
    }

    public func confirmPendingUnsavedWorkAction() {
        guard let prompt = pendingUnsavedWorkPrompt else { return }
        pendingUnsavedWorkPrompt = nil
        for tabID in prompt.affectedTabIDs {
            dirtyFormStateByTab.removeValue(forKey: tabID)
            tabStore.updateTab(id: tabID) { $0.hasUnsavedChanges = false }
        }

        switch prompt.action {
        case .closeTab(let tabID):
            closeTab(id: tabID)
        case .closeTabs(let tabIDs):
            for id in tabIDs {
                closeTab(id: id)
            }
        case .reloadTab(let tabID, let hard):
            if activeTabID != tabID {
                selectTab(id: tabID)
            }
            if hard { hardReload() } else { reload() }
        case .goBack(let tabID):
            if activeTabID != tabID {
                selectTab(id: tabID)
            }
            goBack()
        case .goForward(let tabID):
            if activeTabID != tabID {
                selectTab(id: tabID)
            }
            goForward()
        case .navigateTab(let tabID, let input):
            if activeTabID != tabID {
                selectTab(id: tabID)
            }
            _ = navigate(input: input)
        case .deleteSpace(let spaceID):
            Task { @MainActor [weak self] in
                _ = await self?.deleteSpaceConfirmed(id: spaceID)
            }
        case .clearSpaceData(let spaceID, let scope):
            Task { @MainActor [weak self] in
                _ = await self?.clearCurrentSpaceData(spaceID: spaceID, scope: scope)
            }
        case .clearAllData(let scope):
            Task { @MainActor [weak self] in
                _ = await self?.clearAllBrowsingData(scope: scope)
            }
        case .terminateApplication:
            clearAllDirtyFormStatesForTermination()
        }
    }

    public func cancelPendingUnsavedWorkAction() {
        pendingUnsavedWorkPrompt = nil
    }

    public func clearAllDirtyFormStatesForTermination() {
        dirtyFormStateByTab.removeAll()
        pendingUnsavedWorkPrompt = nil
        for tab in tabStore.tabs where tab.hasUnsavedChanges {
            tabStore.updateTab(id: tab.id) { $0.hasUnsavedChanges = false }
        }
    }

    // MARK: - Phase 6.1 Secure Camera & Microphone Permission Engine (A94)

    fileprivate func handleMediaCapturePermissionRequest(
        for webView: WKWebView,
        origin: WKSecurityOrigin,
        frame: WKFrameInfo,
        type: WKMediaCaptureType,
        completion: OnceCompletion<WKPermissionDecision>
    ) {
        guard let tabID = lookupTabID(for: webView),
              let tab = tabStore.tab(withID: tabID)
        else {
            completion.complete(with: .deny)
            return
        }

        let normalizedOrigin = MediaBridgeCoordinator.normalizedOrigin(from: origin)
            ?? MediaBridgeCoordinator.normalizedOrigin(from: webView.url ?? tab.url)
        guard let normalizedOrigin else {
            completion.complete(with: .deny)
            return
        }

        let resource: MediaCaptureResource
        switch type {
        case .camera:
            resource = .camera
        case .microphone:
            resource = .microphone
        case .cameraAndMicrophone:
            resource = .cameraAndMicrophone
        @unknown default:
            completion.complete(with: .deny)
            return
        }

        evaluateMediaCapturePermissionRequest(
            tabID: tabID,
            originString: normalizedOrigin,
            resource: resource,
            completion: completion
        )
    }

    internal func evaluateMediaCapturePermissionRequest(
        tabID: UUID,
        originString: String,
        resource: MediaCaptureResource,
        completion: OnceCompletion<WKPermissionDecision>
    ) {
        guard let tab = tabStore.tab(withID: tabID),
              SiteMediaPermissionRecord.isSecureCaptureOrigin(originString)
        else {
            completion.complete(with: .deny)
            return
        }

        let normalizedOrigin = originString.lowercased()
        let savedDecision = storedMediaPermissionDecision(
            for: normalizedOrigin,
            resource: resource,
            in: tab.identity
        )

        switch savedDecision {
        case .deny:
            completion.complete(with: .deny)
            return

        case .allow:
            authorizeWithOSAndComplete(tabID: tabID, resource: resource, completion: completion)
            return

        case .ask, .allowOnce:
            break
        }

        // Default `.ask`: cancel any stale prompt, register cancellation on tab close/navigation, and publish prompt.
        cancelPendingMediaPermissionPrompt()

        let dialogID = UUID()
        let prompt = PendingMediaPermissionPrompt(
            tabID: tabID,
            identity: tab.identity,
            origin: normalizedOrigin,
            resource: resource,
            isPrivate: tab.isPrivate
        )

        pendingMediaPermissionCancelKey = (tabID: tabID, dialogID: dialogID)
        pendingDialogCancellations[tabID, default: [:]][dialogID] = { [weak self] in
            if self?.pendingMediaPermissionPrompt?.id == prompt.id {
                self?.pendingMediaPermissionPrompt = nil
                self?.pendingMediaPermissionResolution = nil
                self?.pendingMediaPermissionCancelKey = nil
            }
            completion.cancel()
        }

        pendingMediaPermissionResolution = { [weak self] decision in
            guard let self else {
                completion.cancel()
                return
            }
            self.pendingDialogCancellations[tabID]?.removeValue(forKey: dialogID)
            self.pendingMediaPermissionCancelKey = nil

            switch decision {
            case .deny:
                self.recordMediaPermissionDecision(.deny, for: normalizedOrigin, resource: resource, in: tab.identity)
                completion.complete(with: .deny)

            case .allowOnce:
                // Ephemeral single-request grant: NEVER persisted to SQLite or session defaults.
                self.authorizeWithOSAndComplete(tabID: tabID, resource: resource, completion: completion)

            case .allow:
                self.recordMediaPermissionDecision(.allow, for: normalizedOrigin, resource: resource, in: tab.identity)
                self.authorizeWithOSAndComplete(tabID: tabID, resource: resource, completion: completion)

            case .ask:
                completion.complete(with: .deny)
            }
        }
        pendingMediaPermissionPrompt = prompt
    }

    public func resolveMediaPermissionPrompt(decision: SitePermissionDecision) {
        guard let resolution = pendingMediaPermissionResolution else {
            pendingMediaPermissionPrompt = nil
            return
        }
        pendingMediaPermissionPrompt = nil
        pendingMediaPermissionResolution = nil
        resolution(decision)
    }

    private func cancelPendingMediaPermissionPrompt() {
        if let key = pendingMediaPermissionCancelKey {
            pendingMediaPermissionCancelKey = nil
            if let cancel = pendingDialogCancellations[key.tabID]?.removeValue(forKey: key.dialogID) {
                cancel()
                return
            }
        }
        pendingMediaPermissionPrompt = nil
        let resolution = pendingMediaPermissionResolution
        pendingMediaPermissionResolution = nil
        resolution?(.ask)
    }

    private func authorizeWithOSAndComplete(
        tabID: UUID,
        resource: MediaCaptureResource,
        completion: OnceCompletion<WKPermissionDecision>
    ) {
        let authorizer = self.mediaCaptureAuthorizer
        let dialogID = UUID()
        let task = Task { @MainActor [weak self] in
            let currentStatus = await authorizer.authorizationStatus(for: resource)
            let granted: Bool
            switch currentStatus {
            case .authorized:
                granted = true
            case .notDetermined:
                granted = await authorizer.requestAccess(for: resource)
            case .denied, .restricted, .unavailable:
                granted = false
            }
            self?.pendingDialogCancellations[tabID]?.removeValue(forKey: dialogID)
            guard !Task.isCancelled else {
                completion.cancel()
                return
            }
            completion.complete(with: granted ? .grant : .deny)
        }
        pendingDialogCancellations[tabID, default: [:]][dialogID] = {
            task.cancel()
            completion.cancel()
        }
    }

    private func storedMediaPermissionDecision(
        for origin: String,
        resource: MediaCaptureResource,
        in identity: BrowsingIdentity
    ) -> SitePermissionDecision {
        let atomics = resource.atomicResources
        var decisions: [SitePermissionDecision] = []

        switch identity {
        case .space(let spaceID):
            let records = siteMediaPermissionsBySpace[spaceID] ?? []
            for atomic in atomics {
                let match = records.first(where: { $0.origin == origin && $0.resource == atomic })?.decision ?? .ask
                decisions.append(match)
            }
        case .privateSession(let sessionID):
            let originMap = privateMediaPermissionsBySession[sessionID]?[origin] ?? [:]
            for atomic in atomics {
                decisions.append(originMap[atomic] ?? .ask)
            }
        }

        if decisions.contains(.deny) {
            return .deny
        }
        if !decisions.isEmpty && decisions.allSatisfy({ $0 == .allow }) {
            return .allow
        }
        return .ask
    }

    private func recordMediaPermissionDecision(
        _ decision: SitePermissionDecision,
        for origin: String,
        resource: MediaCaptureResource,
        in identity: BrowsingIdentity
    ) {
        guard decision == .allow || decision == .deny else { return }

        switch identity {
        case .space(let spaceID):
            guard !deletedSpaceIDs.contains(spaceID) else { return }
            let storage = self.storage
            for atomic in resource.atomicResources {
                let record = SiteMediaPermissionRecord(
                    spaceID: spaceID,
                    origin: origin,
                    resource: atomic,
                    decision: decision
                )
                var current = siteMediaPermissionsBySpace[spaceID] ?? []
                current.removeAll { $0.origin == origin && $0.resource == atomic }
                current.append(record)
                siteMediaPermissionsBySpace[spaceID] = current

                enqueuePersistenceWrite(
                    category: .sitePermissions,
                    spaceID: spaceID,
                    failureKey: "site-permission:\(spaceID.uuidString):\(origin):\(atomic.rawValue)"
                ) {
                    try await storage.upsertSiteMediaPermission(record)
                }
            }

        case .privateSession(let sessionID):
            // Strictly in-memory for the active private session — never persisted to SQLite!
            for atomic in resource.atomicResources {
                privateMediaPermissionsBySession[sessionID, default: [:]][origin, default: [:]][atomic] = decision
            }
        }
    }

    public func siteMediaPermissions(inSpace spaceID: UUID) -> [SiteMediaPermissionRecord] {
        (siteMediaPermissionsBySpace[spaceID] ?? []).sorted { lhs, rhs in
            if lhs.origin != rhs.origin {
                return lhs.origin < rhs.origin
            }
            return lhs.resource.rawValue < rhs.resource.rawValue
        }
    }

    public func revokeSiteMediaPermission(
        spaceID: UUID,
        origin: String,
        resource: MediaCaptureResource
    ) {
        guard !deletedSpaceIDs.contains(spaceID) else { return }
        let normalizedOrigin = origin.lowercased()
        let atomics = resource.atomicResources
        siteMediaPermissionsBySpace[spaceID]?.removeAll {
            $0.origin == normalizedOrigin && atomics.contains($0.resource)
        }
        let storage = self.storage
        for atomic in atomics {
            enqueuePersistenceWrite(
                category: .sitePermissions,
                spaceID: spaceID,
                failureKey: "site-permission:\(spaceID.uuidString):\(normalizedOrigin):\(atomic.rawValue)"
            ) {
                try await storage.deleteSiteMediaPermission(
                    spaceID: spaceID,
                    origin: normalizedOrigin,
                    resource: atomic
                )
            }
        }
        // Stop active capture immediately on any live tab in that Space matching the revoked origin.
        for tab in tabStore.tabs(inSpace: spaceID) {
            if MediaBridgeCoordinator.normalizedOrigin(from: tab.url) == normalizedOrigin {
                stopActiveMediaCapture(for: tab.id)
            }
        }
    }

    public func resetAllSiteMediaPermissions(inSpace spaceID: UUID) {
        guard !deletedSpaceIDs.contains(spaceID) else { return }
        siteMediaPermissionsBySpace.removeValue(forKey: spaceID)
        let storage = self.storage
        enqueuePersistenceWrite(
            category: .sitePermissions,
            spaceID: spaceID,
            failureKey: "site-permissions-reset:\(spaceID.uuidString)"
        ) {
            try await storage.deleteAllSiteMediaPermissions(spaceID: spaceID)
        }
        for tab in tabStore.tabs(inSpace: spaceID) {
            stopActiveMediaCapture(for: tab.id)
        }
    }

    public func stopActiveMediaCapture(for tabID: UUID? = nil) {
        let targetID = tabID ?? activeTabID
        if let webView = registry.existingWebView(for: targetID) {
            webView.setCameraCaptureState(.none)
            webView.setMicrophoneCaptureState(.none)
        }
        tabStore.updateTab(id: targetID) {
            $0.isCapturingCamera = false
            $0.isCapturingMicrophone = false
        }
    }

    // MARK: - Phase 6.1 / 6.2 Production Tab Hibernation Scheduler & Memory Pressure (A98, A99, A121, Hotspot #11)

    public func updateTabHibernationThreshold(_ threshold: TabHibernationThreshold) {
        let previous = settings.tabHibernationThreshold
        updateSettings { $0.tabHibernationThreshold = threshold }
        if let idleSeconds = threshold.idleSeconds {
            hibernationPolicy = TabHibernationPolicy(idleThresholdSeconds: idleSeconds)
        }
        if !runtime.isRunningTests && threshold.isEnabled {
            if previous != threshold {
                stopHibernationScheduler()
            }
            startHibernationScheduler()
        } else {
            stopHibernationScheduler()
        }
    }

    public func startHibernationScheduler() {
        guard !runtime.isRunningTests, settings.tabHibernationThreshold.isEnabled else {
            return
        }
        // Hotspot #11: Strict idempotency — never cancel/recreate an already-running scheduler loop.
        guard hibernationSchedulerTask == nil else {
            return
        }
        guard nextHibernationCheckDelay() != nil else {
            return
        }
        hibernationSchedulerTask = Task { @MainActor [weak self] in
            defer {
                if let self, !Task.isCancelled {
                    self.hibernationSchedulerTask = nil
                }
            }
            while !Task.isCancelled {
                guard let self, self.settings.tabHibernationThreshold.isEnabled else { return }
                guard let delaySeconds = self.nextHibernationCheckDelay() else {
                    // Suspend completely when <= 1 live WebView or no non-skipped background tabs exist.
                    return
                }
                try? await Task.sleep(for: .seconds(delaySeconds), tolerance: .seconds(10))
                guard !Task.isCancelled, self.settings.tabHibernationThreshold.isEnabled else { return }
                await self.performScheduledHibernationCheck()
            }
        }
    }

    public func stopHibernationScheduler() {
        hibernationSchedulerTask?.cancel()
        hibernationSchedulerTask = nil
    }

    internal var isHibernationSchedulerRunning: Bool {
        hibernationSchedulerTask != nil
    }

    private func wakeHibernationSchedulerIfNeeded() {
        guard !runtime.isRunningTests,
              settings.tabHibernationThreshold.isEnabled,
              hibernationSchedulerTask == nil,
              registry.liveWebViewCount > 1
        else {
            return
        }
        startHibernationScheduler()
    }

    /// Computes the next dynamic scheduler sleep interval (`>= 60s`), or `nil` when `liveWebViewCount <= 1`
    /// or no non-skipped background candidates exist so the scheduler suspends cleanly (Hotspot #11).
    internal func nextHibernationCheckDelay(now: Date = Date()) -> TimeInterval? {
        guard settings.tabHibernationThreshold.isEnabled,
              let idleLimit = settings.tabHibernationThreshold.idleSeconds,
              registry.liveWebViewCount > 1
        else {
            return nil
        }

        var earliestRemaining: TimeInterval?
        for tab in tabStore.tabs {
            guard tab.id != activeTabID,
                  !tab.isPrivate,
                  !tab.isPinned,
                  !tab.isStartPage,
                  tab.url != nil,
                  registry.existingWebView(for: tab.id) != nil
            else {
                continue
            }
            let docGen = mediaBridgeCoordinator.currentDocumentGeneration(for: tab.id)
            let docKey = "\(tab.id.uuidString):\(docGen)"
            var dueAt = tab.lastActiveAt.addingTimeInterval(idleLimit)
            if tabsWithActiveFileSelectionOrUpload.contains(tab.id),
               let lastUploadAt = lastUploadSignalAtByTab[tab.id]
            {
                dueAt = max(dueAt, lastUploadAt.addingTimeInterval(Self.uploadSignalReprobeCooldownSeconds))
            }
            if let backoff = hibernationProbeBackoffByDocKey[docKey] {
                if backoff.failures >= 3 {
                    // Permanently skipped for this document until navigated.
                    continue
                }
                dueAt = max(dueAt, backoff.nextAllowedAt)
            }
            let remaining = max(0, dueAt.timeIntervalSince(now))
            earliestRemaining = earliestRemaining.map { min($0, remaining) } ?? remaining
        }

        guard let earliestRemaining else {
            return nil
        }
        return max(60.0, earliestRemaining)
    }

    internal func recordHibernationProbeFailure(
        for tabID: UUID,
        documentGeneration: Int,
        now: Date = Date()
    ) {
        let docKey = "\(tabID.uuidString):\(documentGeneration)"
        let nextFailures = (hibernationProbeBackoffByDocKey[docKey]?.failures ?? 0) + 1
        let nextAllowedAt: Date
        switch nextFailures {
        case 1:
            nextAllowedAt = now.addingTimeInterval(5 * 60)
        case 2:
            nextAllowedAt = now.addingTimeInterval(15 * 60)
        default:
            nextAllowedAt = .distantFuture
        }
        hibernationProbeBackoffByDocKey[docKey] = (failures: nextFailures, nextAllowedAt: nextAllowedAt)
    }

    internal func shouldSkipHibernationProbeDueToBackoff(
        for tabID: UUID,
        documentGeneration: Int,
        now: Date = Date()
    ) -> Bool {
        let docKey = "\(tabID.uuidString):\(documentGeneration)"
        guard let entry = hibernationProbeBackoffByDocKey[docKey] else {
            return false
        }
        return entry.failures >= 3 || now < entry.nextAllowedAt
    }

    @discardableResult
    internal func performScheduledHibernationCheck(now: Date = Date()) async -> [UUID] {
        guard let idleLimit = settings.tabHibernationThreshold.idleSeconds else { return [] }
        // Do not wake background WebContent processes just to query a form on
        // a tab already protected by playback, capture, navigation, or another rule.
        // Tabs protected solely by a previous upload/file-selection signal may be re-probed
        // once the bounded cooldown elapses so completed uploads are not permanently pinned (A143).
        let candidates = evaluateTabHibernation(now: now, autoEvictionEnabled: true)
        var verifiedCandidates: [UUID: (webViewID: ObjectIdentifier, documentGeneration: Int)] = [:]
        for candidate in candidates {
            let reasonSet = Set(candidate.protectionReasons)
            let isUncertainOnly = (reasonSet == [.uncertainActivity])
            let isCooldownEligibleUpload: Bool = {
                guard reasonSet == [.screenCaptureOrUpload, .uncertainActivity],
                      tabsWithActiveFileSelectionOrUpload.contains(candidate.tabID),
                      let lastSignalAt = lastUploadSignalAtByTab[candidate.tabID]
                else {
                    return false
                }
                return now.timeIntervalSince(lastSignalAt) >= Self.uploadSignalReprobeCooldownSeconds
            }()
            guard isUncertainOnly || isCooldownEligibleUpload else {
                continue
            }

            guard !Task.isCancelled else { return [] }
            guard let tab = tabStore.tab(withID: candidate.tabID),
                  !tab.isPrivate, !tab.isStartPage, tab.url != nil, !tab.isPinned,
                  tab.id != activeTabID, !tab.isLoading,
                  now.timeIntervalSince(tab.lastActiveAt) >= idleLimit,
                  let webView = registry.existingWebView(for: tab.id),
                  !webView.isLoading,
                  webView.cameraCaptureState == .none,
                  webView.microphoneCaptureState == .none
            else {
                continue
            }
            let webViewID = ObjectIdentifier(webView)
            let generation = mediaBridgeCoordinator.currentDocumentGeneration(for: tab.id)
            if shouldSkipHibernationProbeDueToBackoff(for: tab.id, documentGeneration: generation, now: now) {
                continue
            }
            let probe: MediaBridgeCommandResult
            if let override = hibernationProbeOverride {
                probe = await override(tab.id)
            } else {
                probe = await mediaBridgeCoordinator.dispatchAsync(
                    .probeDirtyFormState,
                    to: webView,
                    expectedTabID: tab.id,
                    expectedDocumentGeneration: generation,
                    timeoutSeconds: 1.0
                )
            }

            // A143: Treat any probe error conservatively — never evict and apply backoff.
            guard probe.isSuccess else {
                recordHibernationProbeFailure(for: tab.id, documentGeneration: generation, now: now)
                continue
            }

            // A121/A143: Protect tabs while file inputs, uploads, screen capture, or WebRTC remain active.
            if probe.hasActiveUploadOrFileSelection == true || probe.hasActiveRealtimeCaptureOrRTC == true {
                tabsWithActiveFileSelectionOrUpload.insert(tab.id)
                lastUploadSignalAtByTab[tab.id] = now
                continue
            }

            // A143: Require positive, complete, and current evidence across EVERY safety flag.
            // Any missing (`nil`), incomplete (`isActivityProbeComplete != true`), or uncertain
            // (`hasUncertainActivity != false`) result fails closed and enters backoff.
            guard probe.isActivityProbeComplete == true,
                  probe.hasUncertainActivity == false,
                  probe.hasActiveUploadOrFileSelection == false,
                  probe.hasActiveRealtimeCaptureOrRTC == false
            else {
                recordHibernationProbeFailure(for: tab.id, documentGeneration: generation, now: now)
                continue
            }

            // Positive complete probe confirmed no active upload/file selection/RTC remains — clear stale protection.
            tabsWithActiveFileSelectionOrUpload.remove(tab.id)
            lastUploadSignalAtByTab.removeValue(forKey: tab.id)

            if probe.hasUnsavedChanges == true || probe.hasBeforeUnloadHandler == true {
                continue
            }

            guard probe.hasUnsavedChanges == false,
                  probe.hasBeforeUnloadHandler == false
            else {
                recordHibernationProbeFailure(for: tab.id, documentGeneration: generation, now: now)
                continue
            }

            hibernationProbeBackoffByDocKey.removeValue(forKey: "\(tab.id.uuidString):\(generation)")
            verifiedCandidates[tab.id] = (webViewID: webViewID, documentGeneration: generation)
        }

        // A143: Full post-probe revalidation right before eviction. A navigation, WebView replacement,
        // camera/mic capture activation, dirty form edit, pin/activation change, or threshold change
        // may occur while a later tab is being probed — never apply an earlier verdict to a changed tab.
        guard !Task.isCancelled, settings.tabHibernationThreshold.idleSeconds == idleLimit else { return [] }
        let verifiedIdle = Set(verifiedCandidates.compactMap { id, verified -> UUID? in
            guard id != activeTabID,
                  let tab = tabStore.tab(withID: id),
                  !tab.isPinned,
                  !tab.isPrivate,
                  !tab.isStartPage,
                  tab.url != nil,
                  !tab.isLoading,
                  !tab.hasUnsavedChanges,
                  !tabsWithActiveFileSelectionOrUpload.contains(id),
                  dirtyFormStateByTab[id]?.hasUnsavedChanges != true,
                  dirtyFormStateByTab[id]?.hasBeforeUnloadHandler != true,
                  let webView = registry.existingWebView(for: id),
                  ObjectIdentifier(webView) == verified.webViewID,
                  !webView.isLoading,
                  webView.cameraCaptureState == .none,
                  webView.microphoneCaptureState == .none,
                  mediaBridgeCoordinator.currentDocumentGeneration(for: id) == verified.documentGeneration
            else {
                return nil
            }
            return id
        })
        guard !verifiedIdle.isEmpty else { return [] }
        return runSafeTabHibernationSweep(
            now: now,
            autoEvictionEnabled: true,
            verifiedIdleTabs: verifiedIdle
        )
    }

    /// A121: Safe OS memory-pressure handler wired from `DispatchSource.makeMemoryPressureSource`.
    /// Immediately returns when automatic tab hibernation is disabled (`.off`), and otherwise runs the
    /// full revalidated probe & eviction path preserving all safety protections including `.privateSession` (A99).
    @discardableResult
    public func handleSystemMemoryPressureSafely(now: Date = Date()) async -> [UUID] {
        guard settings.tabHibernationThreshold.isEnabled else {
            return []
        }
        return await performScheduledHibernationCheck(now: now)
    }

    /// Runs a memory-pressure hibernation sweep while STILL enforcing EVERY safety protection,
    /// including explicit `.privateSession` exclusion (A99), active media, forms, uploads, and downloads.
    @discardableResult
    public func handleSystemMemoryPressure(
        now: Date = Date(),
        verifiedIdleTabs: Set<UUID> = []
    ) -> [UUID] {
        runSafeTabHibernationSweep(
            now: now,
            autoEvictionEnabled: true,
            verifiedIdleTabs: verifiedIdleTabs
        )
    }

    public func evaluateTabHibernation(
        now: Date = Date(),
        autoEvictionEnabled: Bool = false,
        verifiedIdleTabs: Set<UUID> = [],
        unsavedFormTabs: Set<UUID> = [],
        floatingVideoTabID: UUID? = nil
    ) -> [TabHibernationEvaluation] {
        let openerTabIDsWithLivePopups = Set(tabStore.tabs.compactMap(\.openerTabID))
        let effectiveFloatingID = floatingVideoTabID ?? latestFloatingVideoSession?.sourceTabID

        return tabStore.tabs.map { tab in
            let existingWebView = registry.existingWebView(for: tab.id)
            let isCapturing = existingWebView.map {
                $0.cameraCaptureState != .none || $0.microphoneCaptureState != .none
            } ?? false
            let hasActiveDownload = downloadManager.hasActiveDownloads(for: tab.identity)
            let hasAuthPopup = (tab.openerTabID != nil) || openerTabIDsWithLivePopups.contains(tab.id)
            let isElementFS = (activeFullscreenTabID == tab.id)
                || (existingWebView.map { $0.fullscreenState != .notInFullscreen } ?? false)
                || (webMediaSnapshots[tab.id]?.isElementFullscreen == true)
            let isPiP = (systemPiPTabID == tab.id)
                || (webMediaSnapshots[tab.id]?.isSystemPiP == true)
            let isTransitioning = videoPresentationMode.isTransitioning && videoPresentationMode.ownerTabID == tab.id
            let hasPermissionPrompt = pendingMediaPermissionPrompt?.tabID == tab.id
            let hasDirtyForm = unsavedFormTabs.contains(tab.id)
                || (dirtyFormStateByTab[tab.id]?.requiresConfirmation == true)
                || tab.hasUnsavedChanges
            let hasUploadOrRealtime = tabsWithActiveFileSelectionOrUpload.contains(tab.id)

            let input = TabHibernationInput(
                tab: tab,
                isActiveTab: tab.id == activeTabID,
                hasLiveWebView: existingWebView != nil,
                mediaSnapshot: webMediaSnapshots[tab.id],
                isCapturingCameraOrMicrophone: isCapturing,
                hasActiveDownloadForIdentity: hasActiveDownload,
                hasUnsavedFormInput: hasDirtyForm,
                hasActiveAuthPopupRelationship: hasAuthPopup,
                isFloatingVideoSource: effectiveFloatingID == tab.id,
                isSystemPiP: isPiP,
                isElementFullscreen: isElementFS,
                isTransitioningMedia: isTransitioning,
                hasActivePermissionPrompt: hasPermissionPrompt,
                isNavigating: tab.isLoading && !verifiedIdleTabs.contains(tab.id),
                hasScreenShareOrUpload: hasUploadOrRealtime,
                isActivityVerifiedIdle: verifiedIdleTabs.contains(tab.id),
                autoEvictionEnabled: autoEvictionEnabled
            )
            return hibernationPolicy.evaluate(input, now: now)
        }
    }

    /// Evicts ONLY tabs positively verified as safe & eligible by `TabHibernationPolicy`,
    /// preserving URL, title, pins, order, zoom, and identity so revisiting reloads cleanly.
    @discardableResult
    public func runSafeTabHibernationSweep(
        now: Date = Date(),
        autoEvictionEnabled: Bool = false,
        verifiedIdleTabs: Set<UUID> = [],
        unsavedFormTabs: Set<UUID> = [],
        floatingVideoTabID: UUID? = nil
    ) -> [UUID] {
        let evaluations = evaluateTabHibernation(
            now: now,
            autoEvictionEnabled: autoEvictionEnabled,
            verifiedIdleTabs: verifiedIdleTabs,
            unsavedFormTabs: unsavedFormTabs,
            floatingVideoTabID: floatingVideoTabID
        )

        var evictedIDs: [UUID] = []
        for evaluation in evaluations where evaluation.isEligibleForEviction {
            guard let tab = tabStore.tab(withID: evaluation.tabID),
                  !tab.isPrivate,
                  !tab.isStartPage,
                  tab.url != nil,
                  registry.existingWebView(for: tab.id) != nil
            else {
                continue
            }
            teardownTabResources(for: tab.id)
            tabStore.updateTab(id: tab.id) { current in
                current.isPendingLazyLoad = true
                current.isHibernated = true
                current.isLoading = false
                current.estimatedProgress = 0
                current.isPlayingAudio = false
                current.lastError = nil
                current.isWebContentTerminated = false
            }
            evictedIDs.append(tab.id)
        }
        return evictedIDs
    }

    public func clearWebsiteData(for identity: BrowsingIdentity) async {
        await registry.clearWebsiteData(for: identity)
    }

    /// Ensures a restored lazy-loaded or hibernated tab loads its URL when activated.
    public func ensureActiveTabLoadedIfPending() {
        let tab = activeTab
        guard tab.isPendingLazyLoad, let url = tab.url else { return }
        tabStore.updateTab(id: tab.id) {
            $0.isPendingLazyLoad = false
            $0.isHibernated = false
        }
        loadValidatedURL(url, in: tab.id)
    }

    // MARK: - Phase 4 Content Blocking & Per-Space / Private Site Exceptions

    public func prepareContentBlockerIfNeeded() async {
        if !settings.contentBlockerEnabled {
            contentBlockerStatus = .disabled
            reapplyContentRulesToAllLiveWebViews()
            return
        }
        if let existingTask = contentBlockerPrepareTask {
            await existingTask.value
            return
        }
        contentBlockerStatus = .compiling
        let blocker = self.contentBlocker
        let task = Task { @MainActor [weak self] in
            let resultingStatus = await blocker.prepareIfNeeded()
            guard let self else { return }
            if !self.settings.contentBlockerEnabled {
                self.contentBlockerStatus = .disabled
            } else {
                self.contentBlockerStatus = resultingStatus
                if resultingStatus.isActive {
                    self.unprotectedAllowedHostByTab.removeAll()
                }
            }
            self.reapplyContentRulesToAllLiveWebViews()
        }
        contentBlockerPrepareTask = task
        await task.value
        contentBlockerPrepareTask = nil
    }

    public func setContentBlockerEnabled(_ enabled: Bool) {
        updateSettings { $0.contentBlockerEnabled = enabled }
        if !enabled {
            contentBlockerStatus = .disabled
            reapplyContentRulesToAllLiveWebViews()
            if let pendingURL = pendingBlockedNavigationByTab.removeValue(forKey: activeTabID) {
                loadValidatedURL(pendingURL, in: activeTabID, allowUnprotectedWhenUnavailable: true)
            } else if !activeTab.isStartPage && registry.existingWebView(for: activeTabID) != nil {
                reload()
            }
            return
        }

        if contentBlocker.status.isActive && contentBlocker.compiledRuleList != nil {
            contentBlockerStatus = contentBlocker.status
            unprotectedAllowedHostByTab.removeAll()
            reapplyContentRulesToAllLiveWebViews()
            if !activeTab.isStartPage && registry.existingWebView(for: activeTabID) != nil {
                reload()
            }
            return
        }

        contentBlockerStatus = .compiling
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.prepareContentBlockerIfNeeded()
            if self.settings.contentBlockerEnabled,
               self.contentBlockerStatus.isActive,
               !self.activeTab.isStartPage,
               self.registry.existingWebView(for: self.activeTabID) != nil
            {
                self.reload()
            }
        }
    }

    public func activeTabShieldState() -> ActiveTabShieldState {
        let tab = activeTab
        let pendingURL = pendingBlockedNavigationByTab[tab.id]
        let effectiveURL = tab.isStartPage ? pendingURL : (tab.url ?? pendingURL)
        let host = SiteProtectionException.normalizeHost(for: effectiveURL)
        let isPaused = host.map { isProtectionPaused(for: $0, in: tab.identity) } ?? false
        let isAwaitingDecision = pendingURL != nil
            && settings.contentBlockerEnabled
            && contentBlockerStatus.isUnavailable
        let isApplying = !tab.isStartPage
            && effectiveURL != nil
            && !isAwaitingDecision
            && shouldApplyRules(for: effectiveURL, identity: tab.identity)

        return ActiveTabShieldState(
            host: host,
            isPrivate: tab.isPrivate,
            globalEnabled: settings.contentBlockerEnabled,
            isSitePaused: isPaused,
            blockerStatus: settings.contentBlockerEnabled ? contentBlockerStatus : .disabled,
            isApplyingToCurrentTab: isApplying,
            isAwaitingInitialProtectionDecision: isAwaitingDecision
        )
    }

    public func isProtectionPaused(for host: String, in identity: BrowsingIdentity) -> Bool {
        guard let normalized = SiteProtectionException.normalizeHost(host) else {
            return false
        }
        switch identity {
        case .space(let spaceID):
            return siteExceptionsBySpace[spaceID]?.contains(normalized) ?? false
        case .privateSession(let sessionID):
            return privateSiteExceptionsBySession[sessionID]?.contains(normalized) ?? false
        }
    }

    public func toggleSiteProtectionForActiveTab() {
        let tab = activeTab
        let effectiveURL = tab.url ?? pendingBlockedNavigationByTab[tab.id]
        guard let host = SiteProtectionException.normalizeHost(for: effectiveURL) else {
            return
        }
        let currentlyPaused = isProtectionPaused(for: host, in: tab.identity)
        setSiteProtectionPaused(!currentlyPaused, for: host, in: tab.identity)
    }

    public func setSiteProtectionPaused(_ paused: Bool, for host: String, in identity: BrowsingIdentity) {
        guard let normalizedHost = SiteProtectionException.normalizeHost(host) else {
            return
        }

        switch identity {
        case .space(let spaceID):
            guard !deletedSpaceIDs.contains(spaceID) else { return }
            let storage = self.storage
            if paused {
                siteExceptionsBySpace[spaceID, default: []].insert(normalizedHost)
                let exception = SiteProtectionException(
                    spaceID: spaceID,
                    host: normalizedHost,
                    isProtectionDisabled: true
                )
                enqueuePersistenceWrite(
                    category: .siteExceptions,
                    spaceID: spaceID,
                    failureKey: "site-exception:\(spaceID.uuidString):\(normalizedHost)"
                ) {
                    try await storage.upsertSiteException(exception)
                }
            } else {
                siteExceptionsBySpace[spaceID]?.remove(normalizedHost)
                if siteExceptionsBySpace[spaceID]?.isEmpty == true {
                    siteExceptionsBySpace.removeValue(forKey: spaceID)
                }
                enqueuePersistenceWrite(
                    category: .siteExceptions,
                    spaceID: spaceID,
                    failureKey: "site-exception:\(spaceID.uuidString):\(normalizedHost)"
                ) {
                    try await storage.deleteSiteException(spaceID: spaceID, host: normalizedHost)
                }
            }

        case .privateSession(let sessionID):
            // Strictly in-memory per private session — never persisted to SQLite, never touches normal Spaces.
            if paused {
                privateSiteExceptionsBySession[sessionID, default: []].insert(normalizedHost)
            } else {
                privateSiteExceptionsBySession[sessionID]?.remove(normalizedHost)
                if privateSiteExceptionsBySession[sessionID]?.isEmpty == true {
                    privateSiteExceptionsBySession.removeValue(forKey: sessionID)
                }
            }
        }

        reapplyContentRules(in: identity)

        if activeTab.identity == identity {
            let activeURL = activeTab.url ?? pendingBlockedNavigationByTab[activeTabID]
            if SiteProtectionException.normalizeHost(for: activeURL) == normalizedHost {
                if paused, let pendingURL = pendingBlockedNavigationByTab.removeValue(forKey: activeTabID) {
                    loadValidatedURL(pendingURL, in: activeTabID, allowUnprotectedWhenUnavailable: true)
                } else if !activeTab.isStartPage && registry.existingWebView(for: activeTabID) != nil {
                    reload()
                }
            }
        }
    }

    public func retryContentBlockerCompilation() {
        Task { @MainActor [weak self] in
            await self?.retryContentBlockerCompilationAsync(forTabID: nil)
        }
    }

    public func retryPendingProtectedNavigation() {
        let targetTabID = activeTabID
        Task { @MainActor [weak self] in
            await self?.retryContentBlockerCompilationAsync(forTabID: targetTabID)
        }
    }

    public func proceedUnprotectedForPendingBlockedNavigation() {
        let tabID = activeTabID
        guard let pendingURL = pendingBlockedNavigationByTab.removeValue(forKey: tabID) else {
            return
        }
        unprotectedAllowedHostByTab[tabID] = SiteProtectionException.normalizeHost(for: pendingURL) ?? "*"
        tabStore.updateTab(id: tabID) { current in
            current.lastError = nil
            current.isWebContentTerminated = false
        }
        loadValidatedURL(pendingURL, in: tabID, allowUnprotectedWhenUnavailable: true)
    }

    public func siteExceptions(inSpace spaceID: UUID) -> [String] {
        Array(siteExceptionsBySpace[spaceID] ?? []).sorted()
    }

    private func retryContentBlockerCompilationAsync(forTabID tabID: UUID?) async {
        guard settings.contentBlockerEnabled else {
            contentBlockerStatus = .disabled
            reapplyContentRulesToAllLiveWebViews()
            return
        }
        contentBlockerStatus = .compiling
        let resultingStatus = await contentBlocker.retryCompilation()
        if !settings.contentBlockerEnabled {
            contentBlockerStatus = .disabled
        } else {
            contentBlockerStatus = resultingStatus
            if resultingStatus.isActive {
                unprotectedAllowedHostByTab.removeAll()
            }
        }
        reapplyContentRulesToAllLiveWebViews()

        if let tabID, let pendingURL = pendingBlockedNavigationByTab[tabID] {
            if !settings.contentBlockerEnabled || contentBlockerStatus.isActive {
                pendingBlockedNavigationByTab.removeValue(forKey: tabID)
                loadValidatedURL(pendingURL, in: tabID)
            } else if contentBlockerStatus.isUnavailable {
                holdNavigationForUnavailableBlocker(url: pendingURL, in: tabID)
            }
        } else if contentBlockerStatus.isActive {
            // Resume any held navigation on the active tab after a global retry succeeds.
            if let pendingURL = pendingBlockedNavigationByTab.removeValue(forKey: activeTabID) {
                loadValidatedURL(pendingURL, in: activeTabID)
            }
        }
    }

    private func shouldApplyRules(for url: URL?, identity: BrowsingIdentity) -> Bool {
        guard settings.contentBlockerEnabled,
              contentBlockerStatus.isActive,
              contentBlocker.compiledRuleList != nil
        else {
            return false
        }
        if let host = SiteProtectionException.normalizeHost(for: url),
           isProtectionPaused(for: host, in: identity)
        {
            return false
        }
        return true
    }

    @discardableResult
    private func applyContentRules(for tabID: UUID, targetURL: URL? = nil) -> Bool {
        guard let tab = tabStore.tab(withID: tabID) else { return false }
        let url = targetURL ?? tab.url
        let shouldApply = shouldApplyRules(for: url, identity: tab.identity)
        let previous = appliedRulesStateByTab[tabID]
        appliedRulesStateByTab[tabID] = shouldApply
        registry.applyContentRuleList(shouldApply ? contentBlocker.compiledRuleList : nil, to: tabID)
        return previous != nil && previous != shouldApply
    }

    private func reapplyContentRules(in identity: BrowsingIdentity) {
        for tab in tabStore.tabs(in: identity) {
            if let webView = registry.existingWebView(for: tab.id) {
                applyContentRules(for: tab.id, targetURL: webView.url ?? tab.url)
            }
        }
    }

    private func reapplyContentRulesToAllLiveWebViews() {
        for tab in tabStore.tabs {
            if let webView = registry.existingWebView(for: tab.id) {
                applyContentRules(for: tab.id, targetURL: webView.url ?? tab.url)
            }
        }
    }

    private func isAllowedUnprotected(url: URL, identity: BrowsingIdentity, tabID: UUID) -> Bool {
        let trimmed = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "about:blank" {
            return true
        }
        if let host = SiteProtectionException.normalizeHost(for: url) {
            if isProtectionPaused(for: host, in: identity) {
                return true
            }
            if let allowedHost = unprotectedAllowedHostByTab[tabID],
               allowedHost == "*" || allowedHost == host
            {
                return true
            }
        } else if unprotectedAllowedHostByTab[tabID] == "*" {
            return true
        }
        return false
    }

    private func holdNavigationForUnavailableBlocker(url: URL, in tabID: UUID) {
        guard let existingTab = tabStore.tab(withID: tabID) else { return }
        let wasOnStartPage = existingTab.isStartPage
        pendingBlockedNavigationByTab[tabID] = url

        let reasonText: String
        if case .unavailable(let reason) = contentBlockerStatus {
            reasonText = "Content blocking is unavailable (\(reason)). Retry protection or continue without protection."
        } else {
            reasonText = "Content blocking is unavailable. Retry protection or continue without protection."
        }

        tabStore.updateTab(id: tabID) { tab in
            tab.isStartPage = false
            tab.url = url
            if wasOnStartPage {
                tab.hasStartPageBackBoundary = true
            }
            tab.hasWebForwardFromStartPage = false
            tab.isPendingLazyLoad = false
            tab.isWebContentTerminated = false
            tab.isLoading = false
            tab.estimatedProgress = 0
            if tab.title == "Start Page" || tab.title.isEmpty {
                tab.title = urlResolver.displayDomain(for: url)
            }
            tab.lastError = TabErrorState(
                message: reasonText,
                failingURL: url,
                isCertificateError: false,
                errorCode: 0
            )
        }
    }

    // MARK: - Phase 4 Complete Spaces Lifecycle

    @discardableResult
    public func createSpace(
        name: String,
        colorPreset: SpaceColorPreset,
        activate: Bool = true
    ) -> BrowserSpace? {
        let previousActive = activeTabID
        guard let created = tabStore.createSpace(
            name: name,
            dotColorHexDark: colorPreset.darkHex,
            dotColorHexLight: colorPreset.lightHex,
            activate: activate
        ) else {
            return nil
        }

        favoritesBySpace[created.id] = FavoriteSlot.emptySlots(for: created.id)
        bookmarksCacheBySpace[created.id] = []
        historyCacheBySpace[created.id] = []
        siteExceptionsBySpace[created.id] = []

        if activate {
            resetTransientTabState(dismissFindBar: true)
            handleActiveTabTransition(from: previousActive, to: activeTabID)
            metadataRefreshGeneration &+= 1
            bookmarksForActiveSpace = []
            recentHistoryForActiveSpace = []
        }

        let storage = self.storage
        enqueuePersistenceWrite(
            category: .sessionSnapshot,
            spaceID: created.id,
            failureKey: "space:\(created.id.uuidString)"
        ) {
            try await storage.upsertSpace(created)
        }
        notifyNormalSessionChanged()
        return created
    }

    @discardableResult
    public func renameSpace(
        id: UUID,
        newName: String,
        colorPreset: SpaceColorPreset? = nil
    ) -> Bool {
        guard !deletedSpaceIDs.contains(id) else {
            return false
        }
        guard let updated = tabStore.renameSpace(
            id: id,
            newName: newName,
            dotColorHexDark: colorPreset?.darkHex,
            dotColorHexLight: colorPreset?.lightHex
        ) else {
            return false
        }

        let storage = self.storage
        enqueuePersistenceWrite(
            category: .sessionSnapshot,
            spaceID: id,
            failureKey: "space:\(id.uuidString)"
        ) {
            try await storage.upsertSpace(updated)
        }
        notifyNormalSessionChanged()
        return true
    }

    public func deletionSummary(forSpace spaceID: UUID) async -> SpaceDeletionSummary? {
        guard tabStore.spaces.count > 1,
              !deletedSpaceIDs.contains(spaceID),
              let space = tabStore.spaces.first(where: { $0.id == spaceID })
        else {
            return nil
        }

        let spaceTabs = tabStore.tabs(inSpace: spaceID)
        let localPinCount = spaceTabs.filter { $0.isPinned && $0.pinID == nil }.count
        let dbCounts = (try? await storage.spaceDataCounts(spaceID: spaceID))
            ?? (bookmarkCount: 0, historyCount: 0, downloadCount: 0, exceptionCount: 0)
        let inMemoryExceptions = siteExceptionsBySpace[spaceID]?.count ?? 0

        return SpaceDeletionSummary(
            spaceID: spaceID,
            spaceName: space.name,
            openTabCount: spaceTabs.count,
            localPinCount: localPinCount,
            bookmarkCount: dbCounts.bookmarkCount,
            historyCount: dbCounts.historyCount,
            downloadCount: dbCounts.downloadCount,
            exceptionCount: max(dbCounts.exceptionCount, inMemoryExceptions)
        )
    }

    public func deleteSpaceConfirmed(id: UUID) async -> SpaceDeletionResult {
        guard tabStore.spaces.count > 1,
              !deletedSpaceIDs.contains(id),
              let space = tabStore.spaces.first(where: { $0.id == id })
        else {
            let spaceName = tabStore.spaces.first(where: { $0.id == id })?.name ?? "Space"
            let message = tabStore.spaces.count <= 1
                ? "Cannot delete the last remaining Space."
                : "Space no longer exists."
            return SpaceDeletionResult(
                spaceID: id,
                spaceName: spaceName,
                succeeded: false,
                warningMessage: message
            )
        }

        // Mark deleted and invalidate all queued writes for this Space BEFORE awaiting in-flight work.
        deletedSpaceIDs.insert(id)
        invalidateWrites(
            categories: [.history, .bookmarksAndFavorites, .downloads, .sessionSnapshot, .siteExceptions, .sitePermissions],
            spaceID: id
        )
        pendingSessionSaveTask?.cancel()
        pendingSessionSaveTask = nil
        if let inFlight = lastPersistenceTask {
            await inFlight.value
        }
        downloadManager.clearNormalDownloadRecords(for: id)
        await downloadManager.flushPendingPersistenceWrites()

        let previousActiveTabID = activeTabID
        guard let deletion = tabStore.deleteSpace(id: id) else {
            return SpaceDeletionResult(
                spaceID: id,
                spaceName: space.name,
                succeeded: false,
                warningMessage: "Cannot delete the last remaining Space."
            )
        }

        // Close all live WebViews for the deleted Space BEFORE removing its persistent WKWebsiteDataStore.
        for tab in deletion.removedTabs {
            teardownTabResources(for: tab.id)
        }
        favoritesBySpace.removeValue(forKey: id)
        faviconCache.clearSpace(id)
        bookmarksCacheBySpace.removeValue(forKey: id)
        historyCacheBySpace.removeValue(forKey: id)
        siteExceptionsBySpace.removeValue(forKey: id)
        siteMediaPermissionsBySpace.removeValue(forKey: id)
        if pendingMediaPermissionPrompt?.identity == .space(id) {
            cancelPendingMediaPermissionPrompt()
        }

        if previousActiveTabID != activeTabID {
            resetTransientTabState(dismissFindBar: true)
            handleActiveTabTransition(from: previousActiveTabID, to: activeTabID)
            notifyActiveBrowsingIdentityIfChanged()
            ensureActiveTabLoadedIfPending()
        }

        await registry.removePersistentStore(forSpace: id)

        var warnings: [String] = []
        do {
            try await storage.deleteSpace(
                spaceID: id,
                fallbackActiveSpaceID: deletion.fallbackActiveSpaceID
            )
        } catch {
            warnings.append("Could not remove Space records from storage: \(error.localizedDescription)")
        }

        if storageAvailabilityState.isPersistent && sessionRestoreStatus.allowsSessionOverwrite {
            lastPersistedSessionFingerprint = nil
            do {
                let snapshot = makeSessionSnapshot()
                try await storage.saveSessionSnapshot(snapshot)
                lastPersistedSessionFingerprint = StructuralSessionFingerprint(snapshot: snapshot)
            } catch {
                warnings.append("Could not update saved session snapshot: \(error.localizedDescription)")
            }
        }

        onSessionChanged?()
        await refreshSpaceMetadata()

        return SpaceDeletionResult(
            spaceID: id,
            spaceName: space.name,
            succeeded: warnings.isEmpty,
            warningMessage: warnings.isEmpty ? nil : warnings.joined(separator: " ")
        )
    }

    // MARK: - Policy & Recovery (Exposed for Focused Unit Tests)

    /// Evaluates navigation policy for a WebKit navigation action URL.
    public func navigationPolicy(for url: URL?, isMainFrame: Bool) -> WKNavigationActionPolicy {
        guard let url else {
            return .cancel
        }
        let lowerScheme = url.scheme?.lowercased() ?? ""
        let trimmedAbs = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if isMainFrame {
            // Allow blank initial documents (`about:blank` or empty NSURL emitted by WebKit for `window.open("", ...)`).
            if trimmedAbs.isEmpty || trimmedAbs == "about:blank" {
                return .allow
            }
            guard lowerScheme == "http" || lowerScheme == "https" else {
                return .cancel
            }
            guard !hasEmbeddedCredentials(url) else {
                return .cancel
            }
            return .allow
        }

        // Subframes may legitimately use `http`, `https`, blank initial documents, `about:srcdoc`, or `blob`.
        if lowerScheme == "http" || lowerScheme == "https" {
            return hasEmbeddedCredentials(url) ? .cancel : .allow
        }
        if trimmedAbs.isEmpty || trimmedAbs == "about:blank" || trimmedAbs == "about:srcdoc" || lowerScheme == "blob" {
            return .allow
        }
        return .cancel
    }

    /// Marks the tab as terminated so UI displays a visible reload recovery banner without auto-reloading.
    public func handleWebContentProcessTerminated(for tabID: UUID) {
        clearWebMediaState(for: tabID, advanceGeneration: true)
        dirtyFormStateByTab.removeValue(forKey: tabID)
        tabsWithActiveFileSelectionOrUpload.remove(tabID)
        lastUploadSignalAtByTab.removeValue(forKey: tabID)
        tabStore.updateTab(id: tabID) { tab in
            tab.isWebContentTerminated = true
            tab.isLoading = false
            tab.hasUnsavedChanges = false
            tab.isCapturingCamera = false
            tab.isCapturingMicrophone = false
        }
    }

    // MARK: - Internal WebKit Management

    private func navigateActiveTabToStartPage(preserveForward: Bool) {
        let tabID = activeTabID
        // A128: Dismiss any pending JS modal/dialog before returning to Start Page.
        cancelPendingDialogs(for: tabID)
        clearWebMediaState(for: tabID, advanceGeneration: true)
        dirtyFormStateByTab.removeValue(forKey: tabID)
        tabsWithActiveFileSelectionOrUpload.remove(tabID)
        lastUploadSignalAtByTab.removeValue(forKey: tabID)
        tabStore.updateTab(id: tabID) { tab in
            tab.isStartPage = true
            tab.url = nil
            tab.title = "Start Page"
            tab.isLoading = false
            tab.estimatedProgress = 0
            tab.hasUnsavedChanges = false
            tab.lastError = nil
            tab.isWebContentTerminated = false
            tab.hasWebForwardFromStartPage = preserveForward
            if !preserveForward {
                tab.hasStartPageBackBoundary = false
            }
        }
    }

    private func loadValidatedURL(
        _ url: URL,
        in tabID: UUID,
        allowUnprotectedWhenUnavailable: Bool = false
    ) {
        guard let existingTab = tabStore.tab(withID: tabID) else { return }
        // A128: Dismiss any pending JS modal/dialog before issuing a new load so navigation never deadlocks.
        cancelPendingDialogs(for: tabID)
        let wasOnStartPage = existingTab.isStartPage
        recordPreRestoreUserActivity(tabID: tabID)

        pendingProtectedLoadTasksByTab.removeValue(forKey: tabID)?.cancel()
        pendingBlockedNavigationByTab.removeValue(forKey: tabID)
        if !allowUnprotectedWhenUnavailable {
            unprotectedAllowedHostByTab.removeValue(forKey: tabID)
        }

        // First-request protection: if content blocking is enabled and still compiling, wait before
        // sending the very first network request so rules attach before WebKit opens connections.
        if settings.contentBlockerEnabled && contentBlockerStatus.isCompiling {
            tabStore.updateTab(id: tabID) { tab in
                tab.isStartPage = false
                tab.url = url
                if wasOnStartPage {
                    tab.hasStartPageBackBoundary = true
                }
                tab.hasWebForwardFromStartPage = false
                tab.isPendingLazyLoad = false
                tab.isWebContentTerminated = false
                tab.lastError = nil
                tab.isLoading = true
                tab.estimatedProgress = 0.05
                if tab.title == "Start Page" || tab.title.isEmpty {
                    tab.title = urlResolver.displayDomain(for: url)
                }
            }

            pendingProtectedLoadTasksByTab[tabID] = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.prepareContentBlockerIfNeeded()
                self.pendingProtectedLoadTasksByTab.removeValue(forKey: tabID)
                guard !Task.isCancelled,
                      let currentTab = self.tabStore.tab(withID: tabID),
                      currentTab.url == url
                else {
                    return
                }
                if self.settings.contentBlockerEnabled,
                   self.contentBlockerStatus.isUnavailable,
                   !allowUnprotectedWhenUnavailable,
                   !self.isAllowedUnprotected(url: url, identity: currentTab.identity, tabID: tabID)
                {
                    self.holdNavigationForUnavailableBlocker(url: url, in: tabID)
                    return
                }
                self.performWebViewLoad(url, in: tabID)
            }
            return
        }

        if settings.contentBlockerEnabled,
           contentBlockerStatus.isUnavailable,
           !allowUnprotectedWhenUnavailable,
           !isAllowedUnprotected(url: url, identity: existingTab.identity, tabID: tabID)
        {
            holdNavigationForUnavailableBlocker(url: url, in: tabID)
            return
        }

        tabStore.updateTab(id: tabID) { tab in
            tab.isStartPage = false
            tab.url = url
            if wasOnStartPage {
                tab.hasStartPageBackBoundary = true
            }
            tab.hasWebForwardFromStartPage = false
            tab.isPendingLazyLoad = false
            tab.isHibernated = false
            tab.isWebContentTerminated = false
            tab.lastError = nil
            tab.isLoading = true
            tab.estimatedProgress = 0.05
            if tab.title == "Start Page" || tab.title.isEmpty {
                tab.title = urlResolver.displayDomain(for: url)
            }
        }

        performWebViewLoad(url, in: tabID)
    }

    private func performWebViewLoad(_ url: URL, in tabID: UUID) {
        guard let updatedTab = tabStore.tab(withID: tabID) else { return }
        let webView = prepareWebView(for: updatedTab, inheritedConfiguration: nil)
        applyContentRules(for: tabID, targetURL: url)
        webView.load(URLRequest(url: url))
    }

    private func prepareWebView(
        for tab: BrowserTab,
        inheritedConfiguration: WKWebViewConfiguration?
    ) -> WKWebView {
        let webView = registry.webView(for: tab, inheritedConfiguration: inheritedConfiguration)
        tabIDByWebView[ObjectIdentifier(webView)] = tab.id

        if webView.navigationDelegate !== delegateCoordinator {
            webView.navigationDelegate = delegateCoordinator
        }
        if webView.uiDelegate !== delegateCoordinator {
            webView.uiDelegate = delegateCoordinator
        }

        if observationsByTab[tab.id] == nil {
            observeWebView(webView, for: tab.id)
        }

        if let concreteRegistry = registry as? WebViewRegistry {
            registeredCleanupTabIDs.insert(tab.id)
            concreteRegistry.registerCleanupHandler(for: tab.id) { [weak self] in
                self?.cleanupInternalStateOnly(for: tab.id)
            }
        }

        mediaBridgeCoordinator.attach(to: webView, tabID: tab.id)
        applyContentRules(for: tab.id, targetURL: tab.url)
        wakeHibernationSchedulerIfNeeded()
        return webView
    }

    private func observeWebView(_ webView: WKWebView, for tabID: UUID) {
        invalidateObservers(for: tabID)

        let observations: [NSKeyValueObservation] = [
            webView.observe(\.title, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        self.syncObservedState(from: observedView, for: tabID)
                    }
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        self.syncObservedState(from: observedView, for: tabID)
                    }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        self.syncObservedState(from: observedView, for: tabID)
                    }
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        // A127 #8: Ignore estimatedProgress churn from non-active background tabs.
                        guard let self, let observedView, self.activeTabID == tabID else { return }
                        self.syncObservedState(from: observedView, for: tabID)
                    }
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        self.syncObservedState(from: observedView, for: tabID)
                    }
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        self.syncObservedState(from: observedView, for: tabID)
                    }
                }
            },
            webView.observe(\.fullscreenState, options: [.initial, .new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        self.handleWebViewFullscreenStateChanged(observedView.fullscreenState, for: tabID)
                    }
                }
            },
            webView.observe(\.cameraCaptureState, options: [.initial, .new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        let isCapturing = observedView.cameraCaptureState == .active
                        self.tabStore.updateTab(id: tabID) { $0.isCapturingCamera = isCapturing }
                    }
                }
            },
            webView.observe(\.microphoneCaptureState, options: [.initial, .new]) { [weak self] observedView, _ in
                Task { @MainActor [weak self, weak observedView] in
                    autoreleasepool {
                        guard let self, let observedView else { return }
                        let isCapturing = observedView.microphoneCaptureState == .active
                        self.tabStore.updateTab(id: tabID) { $0.isCapturingMicrophone = isCapturing }
                    }
                }
            },
        ]
        observationsByTab[tabID] = observations
    }

    private func invalidateObservers(for tabID: UUID) {
        guard let tokens = observationsByTab.removeValue(forKey: tabID) else { return }
        for token in tokens {
            token.invalidate()
        }
    }

    private func cancelPendingDialogs(for tabID: UUID) {
        guard let pending = pendingDialogCancellations.removeValue(forKey: tabID) else { return }
        for cancel in pending.values {
            cancel()
        }
    }

    private func teardownTabResources(for tabID: UUID) {
        let expectsRegistryCleanup = registeredCleanupTabIDs.contains(tabID)
            && registry.existingWebView(for: tabID) != nil
        registry.removeWebView(for: tabID)
        if !expectsRegistryCleanup || registeredCleanupTabIDs.contains(tabID) {
            cleanupInternalStateOnly(for: tabID)
        }
    }

    private func cleanupInternalStateOnly(for tabID: UUID) {
        registeredCleanupTabIDs.remove(tabID)
        pendingProtectedLoadTasksByTab.removeValue(forKey: tabID)?.cancel()
        pendingBlockedNavigationByTab.removeValue(forKey: tabID)
        unprotectedAllowedHostByTab.removeValue(forKey: tabID)
        appliedRulesStateByTab.removeValue(forKey: tabID)
        suppressedAutoFloatTabIDs.remove(tabID)
        userSelectedMediaOrder.removeValue(forKey: tabID)
        dirtyFormStateByTab.removeValue(forKey: tabID)
        tabsWithActiveFileSelectionOrUpload.remove(tabID)
        lastUploadSignalAtByTab.removeValue(forKey: tabID)
        activeRecoveryTabs.remove(tabID)
        let tabKeyPrefix = "\(tabID.uuidString):"
        videoRecoveryAttemptsByDocKey = videoRecoveryAttemptsByDocKey.filter { !$0.key.hasPrefix(tabKeyPrefix) }
        hibernationProbeBackoffByDocKey = hibernationProbeBackoffByDocKey.filter { !$0.key.hasPrefix(tabKeyPrefix) }
        cancelActiveVideoTransition(ifOwnedBy: tabID)
        cancelInFlightFloatingCommandTasks(for: tabID)
        if activeFullscreenTabID == tabID {
            activeFullscreenTabID = nil
            if videoPresentationMode.ownerTabID == tabID {
                videoPresentationMode = .inline
            }
        }
        if systemPiPTabID == tabID {
            systemPiPTabID = nil
            if videoPresentationMode.ownerTabID == tabID {
                videoPresentationMode = .inline
            }
        }
        if pendingMediaPermissionPrompt?.tabID == tabID {
            cancelPendingMediaPermissionPrompt()
        }
        cancelPendingDialogs(for: tabID)
        invalidateObservers(for: tabID)
        if tabID == activeTabID {
            findGeneration &+= 1
        }
        popupTimestampsByOpener.removeValue(forKey: tabID)
        lastCommittedURLByTab.removeValue(forKey: tabID)
        lastRecordedHistoryURLByTab.removeValue(forKey: tabID)
        lastRecordedHistoryTitleByTab.removeValue(forKey: tabID)
        if pendingSharePinConfirmationTabID == tabID {
            pendingSharePinConfirmationTabID = nil
        }
        if let webView = registry.existingWebView(for: tabID) {
            mediaBridgeCoordinator.detach(from: webView, tabID: tabID)
        } else {
            mediaBridgeCoordinator.clearState(for: tabID)
        }
        clearWebMediaState(for: tabID, advanceGeneration: true, sendBridgeCommands: false)
        // Always purge all `tabIDByWebView` entries for `tabID` regardless of whether `registry.removeWebView`
        // already removed `entries[tabID]` before invoking cleanup.
        tabIDByWebView = tabIDByWebView.filter { $0.value != tabID }
    }

    fileprivate func lookupTabID(for webView: WKWebView) -> UUID? {
        if let cached = tabIDByWebView[ObjectIdentifier(webView)] {
            return cached
        }
        if let concreteRegistry = registry as? WebViewRegistry {
            return concreteRegistry.tabID(for: webView)
        }
        return nil
    }

    private func syncObservedState(from webView: WKWebView, for tabID: UUID) {
        guard let currentTab = tabStore.tab(withID: tabID) else { return }
        // Never overwrite native Start Page state with background KVO emissions from a preserved WKWebView.
        // Blank WebKit popups (`isStartPage == false, url == nil`) DO receive live updates here (A20/A42).
        guard !currentTab.isStartPage else { return }

        let previousURL = currentTab.url
        let previousTitle = currentTab.title
        let liveURL = webView.url
        let trimmedTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isActiveTab = (tabID == activeTabID)
        let rawProgress = webView.estimatedProgress

        tabStore.updateTab(id: tabID) { tab in
            if let liveURL,
               let scheme = liveURL.scheme?.lowercased(),
               scheme == "http" || scheme == "https"
            {
                tab.url = liveURL
            }
            if let trimmedTitle, !trimmedTitle.isEmpty {
                tab.title = trimmedTitle
            } else if let displayURL = tab.url {
                tab.title = urlResolver.displayDomain(for: displayURL)
            }
            tab.isLoading = webView.isLoading
            // A127 #8: Only update progress for the active tab, quantized to >= 2% steps or endpoints.
            if isActiveTab {
                if rawProgress <= 0.001
                    || rawProgress >= 0.999
                    || abs(rawProgress - tab.estimatedProgress) >= 0.02
                {
                    tab.estimatedProgress = rawProgress
                }
            }
            tab.canGoBack = webView.canGoBack
            tab.canGoForward = webView.canGoForward
        }

        guard let updatedTab = tabStore.tab(withID: tabID),
              !updatedTab.isPrivate,
              let currentURL = updatedTab.url
        else {
            return
        }

        // A57: Same-document SPA route changes (`history.pushState`) update URL without firing `didCommit`.
        if let previousURL,
           previousURL.absoluteString != currentURL.absoluteString,
           !webView.isLoading
        {
            lastCommittedURLByTab[tabID] = currentURL
            if lastRecordedHistoryURLByTab[tabID] != currentURL.absoluteString {
                recordNormalHistoryVisit(for: updatedTab, url: currentURL)
            }
            notifyNormalSessionChanged()
        } else if updatedTab.title != previousTitle,
                  lastRecordedHistoryURLByTab[tabID] == currentURL.absoluteString
        {
            // A11: Update settled title without double-incrementing visitCount.
            updateNormalHistoryTitle(for: updatedTab, url: currentURL)
        }
    }

    private func hasEmbeddedCredentials(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return true
        }
        return components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil
    }

    // MARK: - Delegate Event Handlers

    fileprivate func handleDecidePolicy(
        for webView: WKWebView,
        navigationAction: WKNavigationAction,
        completion: OnceCompletion<WKNavigationActionPolicy>
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let policy = navigationPolicy(for: navigationAction.request.url, isMainFrame: isMainFrame)
        guard policy == .allow else {
            completion.complete(with: .cancel)
            return
        }

        if isMainFrame, let tabID = lookupTabID(for: webView), let tab = tabStore.tab(withID: tabID) {
            let targetURL = navigationAction.request.url
            if settings.contentBlockerEnabled && contentBlockerStatus.isCompiling {
                let dialogID = UUID()
                let request = navigationAction.request
                let task = Task { @MainActor [weak self, weak webView] in
                    guard let self else {
                        completion.cancel()
                        return
                    }
                    await self.prepareContentBlockerIfNeeded()
                    autoreleasepool {
                        self.pendingDialogCancellations[tabID]?.removeValue(forKey: dialogID)
                        guard !Task.isCancelled else {
                            completion.cancel()
                            return
                        }
                        if self.settings.contentBlockerEnabled,
                           self.contentBlockerStatus.isUnavailable,
                           let targetURL,
                           !self.isAllowedUnprotected(url: targetURL, identity: tab.identity, tabID: tabID)
                        {
                            self.holdNavigationForUnavailableBlocker(url: targetURL, in: tabID)
                            completion.complete(with: .cancel)
                            return
                        }
                        let rulesChanged = self.applyContentRules(for: tabID, targetURL: targetURL)
                        if rulesChanged,
                           request.url != nil,
                           (request.httpMethod ?? "GET").uppercased() == "GET",
                           let webView
                        {
                            completion.complete(with: .cancel)
                            Task { @MainActor [weak self, weak webView] in
                                autoreleasepool {
                                    guard let self, let webView, self.tabStore.tab(withID: tabID) != nil else { return }
                                    _ = webView.load(request)
                                }
                            }
                            return
                        }
                        completion.complete(with: .allow)
                    }
                }
                pendingDialogCancellations[tabID, default: [:]][dialogID] = {
                    task.cancel()
                    completion.cancel()
                }
                return
            }

            if settings.contentBlockerEnabled,
               contentBlockerStatus.isUnavailable,
               let targetURL,
               !isAllowedUnprotected(url: targetURL, identity: tab.identity, tabID: tabID)
            {
                holdNavigationForUnavailableBlocker(url: targetURL, in: tabID)
                completion.complete(with: .cancel)
                return
            }

            // Re-evaluate content rules on every main-frame navigation & redirect BEFORE allowing traffic.
            // If rules toggled across a host transition (e.g. 302 redirect between protected & paused hosts),
            // cancel the mid-flight GET and issue a clean fresh load so WebKit's WebContent process synchronizes
            // both network blocking rules AND cosmetic stylesheets (`css-display-none`) cleanly.
            let rulesChanged = applyContentRules(for: tabID, targetURL: targetURL)
            if rulesChanged,
               navigationAction.request.url != nil,
               (navigationAction.request.httpMethod ?? "GET").uppercased() == "GET"
            {
                let request = navigationAction.request
                completion.complete(with: .cancel)
                Task { @MainActor [weak self, weak webView] in
                    autoreleasepool {
                        guard let self, let webView, self.tabStore.tab(withID: tabID) != nil else { return }
                        _ = webView.load(request)
                    }
                }
                return
            }
        }

        completion.complete(with: .allow)
    }

    internal func handleDidStartProvisionalNavigation(for webView: WKWebView) {
        autoreleasepool {
            guard let tabID = lookupTabID(for: webView) else { return }
            tabStore.updateTab(id: tabID) { tab in
                guard !tab.isStartPage else { return }
                tab.isLoading = true
                tab.lastError = nil
                tab.isWebContentTerminated = false
            }
            syncObservedState(from: webView, for: tabID)
        }
    }

    fileprivate func handleDidReceiveServerRedirect(for webView: WKWebView) {
        autoreleasepool {
            guard let tabID = lookupTabID(for: webView) else { return }
            // Immediately reflect the redirected host so the address bar never hides redirects.
            syncObservedState(from: webView, for: tabID)
        }
    }

    internal func handleDidCommitNavigation(for webView: WKWebView) {
        autoreleasepool {
            guard let tabID = lookupTabID(for: webView) else { return }
            // A128: Resolve any in-flight dialogs from the previous document on committed navigation.
            cancelPendingDialogs(for: tabID)
            clearWebMediaState(for: tabID, advanceGeneration: true)
            // A122: Clear dirty-form state ONLY when a new document commits (never on provisional start/failure).
            dirtyFormStateByTab.removeValue(forKey: tabID)
            // A121: Clear file-selection/upload & stale recovery/backoff state on committed document change.
            tabsWithActiveFileSelectionOrUpload.remove(tabID)
            lastUploadSignalAtByTab.removeValue(forKey: tabID)
            let tabKeyPrefix = "\(tabID.uuidString):"
            videoRecoveryAttemptsByDocKey = videoRecoveryAttemptsByDocKey.filter { !$0.key.hasPrefix(tabKeyPrefix) }
            hibernationProbeBackoffByDocKey = hibernationProbeBackoffByDocKey.filter { !$0.key.hasPrefix(tabKeyPrefix) }
            tabStore.updateTab(id: tabID) { $0.hasUnsavedChanges = false }
            if pendingMediaPermissionPrompt?.tabID == tabID {
                cancelPendingMediaPermissionPrompt()
            }
            registry.recordCommittedLoad(for: tabID)
            syncObservedState(from: webView, for: tabID)
            wakeHibernationSchedulerIfNeeded()

            if let updatedTab = tabStore.tab(withID: tabID), let url = updatedTab.url {
                lastCommittedURLByTab[tabID] = url
                if !updatedTab.isPrivate {
                    onNavigationCommitted?(updatedTab, url, updatedTab.title)
                    recordNormalHistoryVisit(for: updatedTab, url: url)
                    notifyNormalSessionChanged()
                }
            }
        }
    }

    fileprivate func handleDidFinishNavigation(for webView: WKWebView) {
        autoreleasepool {
            guard let tabID = lookupTabID(for: webView) else { return }
            syncObservedState(from: webView, for: tabID)
            tabStore.updateTab(id: tabID) { tab in
                guard !tab.isStartPage else { return }
                tab.isLoading = false
                tab.estimatedProgress = 1.0
            }
            // A11: Update stored history title once the page's final <title> has settled WITHOUT
            // double-incrementing visitCount (visit was already counted in `handleDidCommitNavigation`).
            if let updatedTab = tabStore.tab(withID: tabID),
               !updatedTab.isPrivate,
               let url = updatedTab.url
            {
                if lastRecordedHistoryURLByTab[tabID] == url.absoluteString {
                    updateNormalHistoryTitle(for: updatedTab, url: url)
                } else {
                    recordNormalHistoryVisit(for: updatedTab, url: url)
                }
            }
        }
    }

    private func recordNormalHistoryVisit(for tab: BrowserTab, url: URL) {
        guard !tab.isPrivate,
              let spaceID = tab.identity.spaceID,
              PrivacyBoundary.isEligibleForPersistence(url: url)
        else {
            return
        }
        let storage = self.storage
        let urlString = url.absoluteString
        let cleanTitle = PrivacyBoundary.sanitizedTitle(tab.title, fallbackURL: url)
        let visitedAt = Date()
        let historyToken = captureWriteToken(category: .history, spaceID: spaceID)
        let refreshGen = metadataRefreshGeneration
        lastRecordedHistoryURLByTab[tab.id] = urlString
        lastRecordedHistoryTitleByTab[tab.id] = cleanTitle

        enqueuePersistenceWrite(
            category: .history,
            spaceID: spaceID,
            failureKey: "history:\(spaceID.uuidString):\(urlString)",
            token: historyToken
        ) { [weak self] in
            try await storage.recordHistoryVisit(
                spaceID: spaceID,
                url: urlString,
                title: cleanTitle,
                visitedAt: visitedAt
            )
            let recent = try await storage.listRecentHistory(spaceID: spaceID, limit: 100)
            await MainActor.run { [weak self] in
                guard let self, self.isWriteTokenCurrent(historyToken) else { return }
                self.historyCacheBySpace[spaceID] = recent
                if self.activeSpaceID == spaceID && self.metadataRefreshGeneration == refreshGen {
                    self.recentHistoryForActiveSpace = recent
                }
            }
        }
    }

    private func updateNormalHistoryTitle(for tab: BrowserTab, url: URL) {
        guard !tab.isPrivate,
              let spaceID = tab.identity.spaceID,
              PrivacyBoundary.isEligibleForPersistence(url: url)
        else {
            return
        }
        let storage = self.storage
        let urlString = url.absoluteString
        let cleanTitle = PrivacyBoundary.sanitizedTitle(tab.title, fallbackURL: url)
        // A127 #9-engine: Skip redundant SQLite history title updates when title is unchanged.
        if lastRecordedHistoryTitleByTab[tab.id] == cleanTitle {
            return
        }
        lastRecordedHistoryTitleByTab[tab.id] = cleanTitle
        let historyToken = captureWriteToken(category: .history, spaceID: spaceID)
        let refreshGen = metadataRefreshGeneration

        enqueuePersistenceWrite(
            category: .history,
            spaceID: spaceID,
            failureKey: "history:\(spaceID.uuidString):\(urlString)",
            token: historyToken
        ) { [weak self] in
            try await storage.updateHistoryTitle(
                spaceID: spaceID,
                url: urlString,
                title: cleanTitle
            )
            let recent = try await storage.listRecentHistory(spaceID: spaceID, limit: 100)
            await MainActor.run { [weak self] in
                guard let self, self.isWriteTokenCurrent(historyToken) else { return }
                self.historyCacheBySpace[spaceID] = recent
                if self.activeSpaceID == spaceID && self.metadataRefreshGeneration == refreshGen {
                    self.recentHistoryForActiveSpace = recent
                }
            }
        }
    }

    fileprivate func handleDecidePolicyForResponse(
        _ navigationResponse: WKNavigationResponse,
        completion: OnceCompletion<WKNavigationResponsePolicy>
    ) {
        if !navigationResponse.canShowMIMEType {
            completion.complete(with: .download)
            return
        }
        if let httpResponse = navigationResponse.response as? HTTPURLResponse {
            let disposition = httpResponse.value(forHTTPHeaderField: "Content-Disposition")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if let disposition, disposition.hasPrefix("attachment") {
                completion.complete(with: .download)
                return
            }
        }
        completion.complete(with: .allow)
    }

    fileprivate func handleDownloadStarted(_ download: WKDownload, from webView: WKWebView) {
        guard let tabID = lookupTabID(for: webView),
              let tab = tabStore.tab(withID: tabID)
        else {
            download.cancel { _ in }
            return
        }
        let sourceOrigin = PrivacyBoundary.sanitizedDownloadOrigin(from: webView.url ?? tab.url)
        downloadManager.attachDownload(download, identity: tab.identity, sourceOrigin: sourceOrigin)
    }

    internal func handleFileUploadRequest(
        for tabID: UUID?,
        allowsMultipleSelection: Bool,
        allowsDirectories: Bool,
        completion: OnceCompletion<[URL]?>
    ) {
        let dialogID = UUID()
        let chooser = self.fileUploadChooser
        let task = Task { @MainActor [weak self] in
            let selected = await chooser.chooseFiles(
                allowsMultipleSelection: allowsMultipleSelection,
                allowsDirectories: allowsDirectories
            )
            if let tabID {
                self?.pendingDialogCancellations[tabID]?.removeValue(forKey: dialogID)
            }
            if Task.isCancelled {
                completion.cancel()
            } else {
                // A121/A143: Conservatively protect tabs with selected upload files until committed navigation,
                // tab close, or a later complete positive probe after cooldown confirms completion.
                if let tabID, let selected, !selected.isEmpty {
                    self?.tabsWithActiveFileSelectionOrUpload.insert(tabID)
                    self?.lastUploadSignalAtByTab[tabID] = Date()
                }
                completion.complete(with: selected)
            }
        }

        if let tabID {
            pendingDialogCancellations[tabID, default: [:]][dialogID] = {
                task.cancel()
                completion.cancel()
            }
        }
    }

    internal func handleNavigationFailure(for webView: WKWebView, error: any Error) {
        guard let tabID = lookupTabID(for: webView) else { return }
        let nsError = error as NSError

        // Ignore benign cancellations (new navigation started, redirect, or download handoff).
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }

        let failingURL = (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
            ?? webView.url

        let certificateCodes: Set<Int> = [
            NSURLErrorSecureConnectionFailed,
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid,
            NSURLErrorClientCertificateRejected,
            NSURLErrorClientCertificateRequired,
        ]
        let isCertError = nsError.domain == NSURLErrorDomain && certificateCodes.contains(nsError.code)

        tabStore.updateTab(id: tabID) { tab in
            guard !tab.isStartPage else { return }
            tab.isLoading = false
            tab.lastError = TabErrorState(
                message: nsError.localizedDescription,
                failingURL: failingURL,
                isCertificateError: isCertError,
                errorCode: nsError.code
            )
        }
    }

    fileprivate func handleWebContentProcessDidTerminate(for webView: WKWebView) {
        guard let tabID = lookupTabID(for: webView) else { return }
        handleWebContentProcessTerminated(for: tabID)
    }

    fileprivate func handleCreatePopupWebView(
        openerWebView: WKWebView,
        configuration: WKWebViewConfiguration,
        navigationAction: WKNavigationAction
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil,
              let openerTabID = lookupTabID(for: openerWebView)
        else {
            return nil
        }

        return createPopupWebView(
            openerTabID: openerTabID,
            configuration: configuration,
            requestedURL: navigationAction.request.url
        )
    }

    internal func createPopupWebView(
        openerTabID: UUID,
        configuration: WKWebViewConfiguration,
        requestedURL: URL?
    ) -> WKWebView? {
        guard let openerTab = tabStore.tab(withID: openerTabID) else {
            return nil
        }

        // A20/A42: Validate destination URL when provided. macOS WebKit passes a non-nil empty URL
        // (`NSURL(string: "")`) or `about:blank` when JS calls `window.open("", ...)` before setting
        // `popup.location.href`; both must be permitted as live blank popups (`initialURL = nil`).
        var initialURL: URL?
        if let requestedURL {
            let trimmedAbs = requestedURL.absoluteString
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if trimmedAbs.isEmpty || trimmedAbs == "about:blank" {
                initialURL = nil
            } else if navigationPolicy(for: requestedURL, isMainFrame: true) == .allow {
                initialURL = requestedURL
            } else if hasEmbeddedCredentials(requestedURL) {
                lastRejectionNotice = .credentialsNotAllowed
                return nil
            } else {
                lastRejectionNotice = .disallowedScheme(requestedURL.scheme?.lowercased() ?? "unknown")
                return nil
            }
        }

        // Suppress unsolicited popup storms via a bounded sliding window per opener tab.
        let now = Date()
        var recentTimestamps = (popupTimestampsByOpener[openerTabID] ?? []).filter {
            now.timeIntervalSince($0) <= Self.popupRateWindowSeconds
        }
        if recentTimestamps.count >= Self.maxPopupsPerWindow {
            popupTimestampsByOpener[openerTabID] = recentTimestamps
            lastPopupBlockedNotice = "Blocked repeated popups from \(urlResolver.displayDomain(for: openerTab.url))."
            return nil
        }
        recentTimestamps.append(now)
        popupTimestampsByOpener[openerTabID] = recentTimestamps

        // A20/A42: Preserve opener's exact `BrowsingIdentity`, `openerTabID`, AND WebKit's exact
        // supplied `configuration`, keeping `isStartPage = false` even for initially blank popups
        // (`window.open("", ...)`) so redirects, scripts, and `postMessage` work normally.
        let previousActive = activeTabID
        resetTransientTabState(dismissFindBar: true)
        let popupTab = tabStore.openNewTab(
            in: openerTab.identity,
            url: initialURL,
            title: initialURL.map { urlResolver.displayDomain(for: $0) } ?? "New Window",
            activate: true,
            isStartPage: false,
            openerTabID: openerTab.id
        )
        let popupWebView = prepareWebView(for: popupTab, inheritedConfiguration: configuration)
        handleActiveTabTransition(from: previousActive, to: activeTabID)

        if !popupTab.isPrivate {
            notifyNormalSessionChanged()
        }
        return popupWebView
    }

    fileprivate func handleWebViewDidClose(_ webView: WKWebView) {
        guard let tabID = lookupTabID(for: webView) else { return }
        closeTab(id: tabID)
    }

    fileprivate func handleJavaScriptAlert(
        webView: WKWebView,
        message: String,
        frame: WKFrameInfo,
        completion: OnceCompletion<Void>
    ) {
        guard !runtime.isRunningTests, let window = webView.window else {
            completion.cancel()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(Self.displayOrigin(for: frame, webView: webView)) says:"
        alert.informativeText = Self.boundedMessage(message)
        alert.addButton(withTitle: "OK")

        presentManagedAlert(alert, in: window, for: lookupTabID(for: webView)) { _ in
            completion.complete(with: ())
        } onCancel: {
            completion.cancel()
        }
    }

    fileprivate func handleJavaScriptConfirm(
        webView: WKWebView,
        message: String,
        frame: WKFrameInfo,
        completion: OnceCompletion<Bool>
    ) {
        guard !runtime.isRunningTests, let window = webView.window else {
            completion.cancel()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(Self.displayOrigin(for: frame, webView: webView)) asks:"
        alert.informativeText = Self.boundedMessage(message)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        presentManagedAlert(alert, in: window, for: lookupTabID(for: webView)) { response in
            completion.complete(with: response == .alertFirstButtonReturn)
        } onCancel: {
            completion.cancel()
        }
    }

    fileprivate func handleJavaScriptTextInput(
        webView: WKWebView,
        prompt: String,
        defaultText: String?,
        frame: WKFrameInfo,
        completion: OnceCompletion<String?>
    ) {
        guard !runtime.isRunningTests, let window = webView.window else {
            completion.cancel()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(Self.displayOrigin(for: frame, webView: webView)) prompts:"
        alert.informativeText = Self.boundedMessage(prompt)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let inputField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        inputField.stringValue = defaultText ?? ""
        alert.accessoryView = inputField
        alert.window.initialFirstResponder = inputField

        presentManagedAlert(alert, in: window, for: lookupTabID(for: webView)) { response in
            if response == .alertFirstButtonReturn {
                completion.complete(with: inputField.stringValue)
            } else {
                completion.complete(with: nil)
            }
        } onCancel: {
            completion.cancel()
        }
    }

    private func presentManagedAlert(
        _ alert: NSAlert,
        in window: NSWindow,
        for tabID: UUID?,
        onResponse: @escaping @MainActor (NSApplication.ModalResponse) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        let dialogID = UUID()
        if let tabID {
            pendingDialogCancellations[tabID, default: [:]][dialogID] = { [weak window, weak alertWindow = alert.window] in
                if let window, let alertWindow {
                    window.endSheet(alertWindow, returnCode: .cancel)
                }
                onCancel()
            }
        }

        alert.beginSheetModal(for: window) { [weak self] response in
            if let tabID {
                self?.pendingDialogCancellations[tabID]?.removeValue(forKey: dialogID)
            }
            onResponse(response)
        }
    }

    private static func displayOrigin(for frame: WKFrameInfo, webView: WKWebView) -> String {
        let originHost = frame.securityOrigin.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !originHost.isEmpty {
            let port = frame.securityOrigin.port
            if port > 0 && port != 80 && port != 443 {
                return "\(originHost):\(port)"
            }
            return originHost
        }
        if let frameHost = frame.request.url?.host, !frameHost.isEmpty {
            return frameHost
        }
        if let viewHost = webView.url?.host, !viewHost.isEmpty {
            return viewHost
        }
        return "This page"
    }

    private static func boundedMessage(_ raw: String) -> String {
        guard raw.count > maxAlertMessageLength else { return raw }
        return String(raw.prefix(maxAlertMessageLength)) + "…"
    }
}

// MARK: - Dedicated Main-Actor WebKit Delegate Coordinator

@MainActor
private final class WebKitDelegateCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    weak var engine: BrowserEngine?

    init(engine: BrowserEngine) {
        self.engine = engine
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<WKNavigationActionPolicy>(fallback: .cancel, handler: decisionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleDecidePolicy(for: webView, navigationAction: navigationAction, completion: completion)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<WKNavigationResponsePolicy>(fallback: .cancel, handler: decisionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleDecidePolicyForResponse(navigationResponse, completion: completion)
        }
    }

    func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        autoreleasepool {
            _ = engine?.handleDownloadStarted(download, from: webView)
        }
    }

    func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        autoreleasepool {
            _ = engine?.handleDownloadStarted(download, from: webView)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        autoreleasepool {
            _ = engine?.handleDidStartProvisionalNavigation(for: webView)
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        autoreleasepool {
            _ = engine?.handleDidReceiveServerRedirect(for: webView)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        autoreleasepool {
            _ = engine?.handleDidCommitNavigation(for: webView)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        autoreleasepool {
            _ = engine?.handleDidFinishNavigation(for: webView)
        }
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        autoreleasepool {
            _ = engine?.handleNavigationFailure(for: webView, error: error)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        autoreleasepool {
            _ = engine?.handleNavigationFailure(for: webView, error: error)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        autoreleasepool {
            _ = engine?.handleWebContentProcessDidTerminate(for: webView)
        }
    }

    // MARK: WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        autoreleasepool {
            engine?.handleCreatePopupWebView(
                openerWebView: webView,
                configuration: configuration,
                navigationAction: navigationAction
            )
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        autoreleasepool {
            _ = engine?.handleWebViewDidClose(webView)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<Void>(fallback: (), handler: completionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleJavaScriptAlert(webView: webView, message: message, frame: frame, completion: completion)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @Sendable (Bool) -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<Bool>(fallback: false, handler: completionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleJavaScriptConfirm(webView: webView, message: message, frame: frame, completion: completion)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<String?>(fallback: nil, handler: completionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleJavaScriptTextInput(
                webView: webView,
                prompt: prompt,
                defaultText: defaultText,
                frame: frame,
                completion: completion
            )
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<WKPermissionDecision>(fallback: .deny, handler: decisionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleMediaCapturePermissionRequest(
                for: webView,
                origin: origin,
                frame: frame,
                type: type,
                completion: completion
            )
        }
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void
    ) {
        autoreleasepool {
            let completion = OnceCompletion<[URL]?>(fallback: nil, handler: completionHandler)
            guard let engine else {
                completion.cancel()
                return
            }
            engine.handleFileUploadRequest(
                for: engine.lookupTabID(for: webView),
                allowsMultipleSelection: parameters.allowsMultipleSelection,
                allowsDirectories: parameters.allowsDirectories,
                completion: completion
            )
        }
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}
