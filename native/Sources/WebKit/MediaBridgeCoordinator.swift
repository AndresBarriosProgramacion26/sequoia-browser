import CoreFoundation
import Foundation
import WebKit

/// Main-actor receiver protocol used by `WeakMediaScriptMessageHandler` so `WKUserContentController`
/// never retains `MediaBridgeCoordinator`, `BrowserEngine`, or `WKWebView`.
@MainActor
public protocol MediaBridgeMessageReceiving: AnyObject {
    func handleMediaScriptMessage(_ message: WKScriptMessage)
}

/// Weak `WKScriptMessageHandler` proxy preventing retain cycles between `WKUserContentController`
/// and native coordinators.
@MainActor
public final class WeakMediaScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var receiver: (any MediaBridgeMessageReceiving)?

    public init(receiver: any MediaBridgeMessageReceiving) {
        self.receiver = receiver
        super.init()
    }

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        receiver?.handleMediaScriptMessage(message)
    }
}

public enum MediaBridgeEvent: Sendable, Equatable {
    case snapshot(WebMediaSnapshot)
    case cleared(tabID: UUID, documentGeneration: Int)
    case dirtyForm(tabID: UUID, state: TabDirtyFormState)
}

public enum MediaBridgeValidationResult: Sendable, Equatable {
    case accepted(MediaBridgeEvent)
    case rateLimited
    case rejected(String)
}

/// Coordinates isolated `WKContentWorld` media-bridge script injection, weak message handling,
/// strict payload validation, rate limiting, and typed JS control dispatch.
@MainActor
public final class MediaBridgeCoordinator: MediaBridgeMessageReceiving {
    public struct TabContext: Sendable {
        public let tabID: UUID
        public let identity: BrowsingIdentity
        public let expectedURL: URL?

        public init(tabID: UUID, identity: BrowsingIdentity, expectedURL: URL?) {
            self.tabID = tabID
            self.identity = identity
            self.expectedURL = expectedURL
        }
    }

    private struct WeakHandlerBox {
        weak var handler: WeakMediaScriptMessageHandler?
    }

    public static var contentWorld: WKContentWorld {
        WKContentWorld.world(name: MediaBridgeConfiguration.contentWorldName)
    }

    /// A131: Fixture hooks are strictly opt-in for hosted tests (`runtime.isRunningTests == true`),
    /// NEVER enabled in `.standard`, `.isolatedProfile`, or `.isolatedPersistentProfile`.
    public let allowFixtureHooks: Bool

    public var resolveTabContext: (@MainActor (WKWebView) -> (context: TabContext, expectedWebView: WKWebView)?)?
    public var onSnapshot: (@MainActor (WebMediaSnapshot) -> Void)?
    public var onCleared: (@MainActor (UUID) -> Void)?
    public var onDirtyFormState: (@MainActor (UUID, TabDirtyFormState) -> Void)?

    private var attachedWebViewIDs: Set<ObjectIdentifier> = []
    private var weakHandlersByTab: [UUID: WeakHandlerBox] = [:]
    private var navigationEpochByTab: [UUID: Int] = [:]
    private var documentGenerationByTab: [UUID: Int] = [:]
    private var lastSnapshotByTab: [UUID: WebMediaSnapshot] = [:]
    private var lastProgressTimestampByTab: [UUID: Date] = [:]
    /// Tracks tabs that have reported active video/audio/PiP/fullscreen media so teardown only sends
    /// `pauseAllMediaPlayback` / `closeAllMediaPresentations` IPC when media was actually active (A134).
    private var tabsWithMediaActivity: Set<UUID> = []
    private var cachedScriptSource: String?
    private var hasAttemptedScriptLoad = false

    public init(allowFixtureHooks: Bool = false) {
        self.allowFixtureHooks = allowFixtureHooks
    }

    /// Prepares the isolated-world `media-bridge.js` source, prepending the test fixture gate ONLY
    /// when `allowFixtureHooks == true` (A131).
    public static func preparedBridgeScriptSource(rawSource: String, allowFixtureHooks: Bool) -> String {
        guard allowFixtureHooks else {
            return rawSource
        }
        return "globalThis.__sequoiaAllowFixtureHooks = true;\n" + rawSource
    }

    /// Loads `media-bridge.js` from `Bundle.main` (checking `Scripts/` first, then bundle root).
    public static func loadBridgeScriptSource(bundle: Bundle = .main) -> String? {
        if let scriptsURL = bundle.url(
            forResource: "media-bridge",
            withExtension: "js",
            subdirectory: "Scripts"
        ), let source = try? String(contentsOf: scriptsURL, encoding: .utf8), !source.isEmpty {
            return source
        }
        if let rootURL = bundle.url(forResource: "media-bridge", withExtension: "js"),
           let source = try? String(contentsOf: rootURL, encoding: .utf8), !source.isEmpty
        {
            return source
        }
        return nil
    }

    /// Exposes the weakly referenced script message handler installed for `tabID` (useful for lifecycle/leak tests).
    public func installedWeakHandler(for tabID: UUID) -> WeakMediaScriptMessageHandler? {
        weakHandlersByTab[tabID]?.handler
    }

    /// Installs the isolated-world `media-bridge.js` user script and weak message handler on `webView` once.
    public func attach(
        to webView: WKWebView,
        tabID: UUID,
        bundle: Bundle = .main,
        scriptSourceOverride: String? = nil,
        allowFixtureHooksOverride: Bool? = nil
    ) {
        let objectID = ObjectIdentifier(webView)
        guard !attachedWebViewIDs.contains(objectID) else {
            return
        }

        let controller = webView.configuration.userContentController
        let world = Self.contentWorld

        // Replace any inherited handler in this exact isolated world to avoid duplicate registration.
        controller.removeScriptMessageHandler(
            forName: MediaBridgeConfiguration.messageHandlerName,
            contentWorld: world
        )
        let weakHandler = WeakMediaScriptMessageHandler(receiver: self)
        controller.add(weakHandler, contentWorld: world, name: MediaBridgeConfiguration.messageHandlerName)
        weakHandlersByTab[tabID] = WeakHandlerBox(handler: weakHandler)

        let rawSource: String?
        if let scriptSourceOverride {
            rawSource = scriptSourceOverride
        } else {
            if !hasAttemptedScriptLoad {
                hasAttemptedScriptLoad = true
                cachedScriptSource = Self.loadBridgeScriptSource(bundle: bundle)
            }
            rawSource = cachedScriptSource
        }

        let effectiveAllowFixtureHooks = allowFixtureHooksOverride ?? allowFixtureHooks
        if let rawSource, !rawSource.isEmpty {
            let finalSource = Self.preparedBridgeScriptSource(
                rawSource: rawSource,
                allowFixtureHooks: effectiveAllowFixtureHooks
            )
            let alreadyInstalled = controller.userScripts.contains { existing in
                existing.source == finalSource && existing.isForMainFrameOnly
            }
            if !alreadyInstalled {
                let userScript = WKUserScript(
                    source: finalSource,
                    injectionTime: .atDocumentEnd,
                    forMainFrameOnly: true,
                    in: world
                )
                controller.addUserScript(userScript)
            }
        }

        attachedWebViewIDs.insert(objectID)
    }

    /// Detaches the isolated-world script message handler and cleans up per-tab tracking state.
    public func detach(from webView: WKWebView, tabID: UUID) {
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: MediaBridgeConfiguration.messageHandlerName,
            contentWorld: Self.contentWorld
        )
        attachedWebViewIDs.remove(ObjectIdentifier(webView))
        clearState(for: tabID)
    }

    /// Removes all cached per-tab state without requiring a live `WKWebView` reference.
    public func clearState(for tabID: UUID) {
        weakHandlersByTab.removeValue(forKey: tabID)
        navigationEpochByTab.removeValue(forKey: tabID)
        documentGenerationByTab.removeValue(forKey: tabID)
        lastSnapshotByTab.removeValue(forKey: tabID)
        lastProgressTimestampByTab.removeValue(forKey: tabID)
        tabsWithMediaActivity.remove(tabID)
    }

    /// Returns `true` if `tabID` has reported any active video/audio/PiP/fullscreen media in its current lifetime.
    public func hadMediaActivity(for tabID: UUID) -> Bool {
        tabsWithMediaActivity.contains(tabID)
    }

    /// Marks `tabID` as having active media/presentation state so teardown closes media presentations cleanly.
    public func markMediaActivity(for tabID: UUID) {
        tabsWithMediaActivity.insert(tabID)
    }

    /// Advances the monotonic document generation for `tabID` (invalidating stale messages with lower `documentGeneration`).
    @discardableResult
    public func advanceDocumentGeneration(for tabID: UUID) -> Int {
        let next = (documentGenerationByTab[tabID] ?? 0) + 1
        documentGenerationByTab[tabID] = next
        lastSnapshotByTab.removeValue(forKey: tabID)
        lastProgressTimestampByTab.removeValue(forKey: tabID)
        return next
    }

    /// Advances the native navigation epoch for a brand-new committed document / crash recovery / clear
    /// while resetting the per-document JS payload floor to `1` so a freshly injected `media-bridge.js`
    /// starting at `documentGeneration = 1` on the new document is accepted cleanly.
    @discardableResult
    public func resetForNewDocument(for tabID: UUID, preservePayloadGenerationFloor: Bool = false) -> Int {
        let nextEpoch = (navigationEpochByTab[tabID] ?? 0) + 1
        navigationEpochByTab[tabID] = nextEpoch
        if !preservePayloadGenerationFloor {
            documentGenerationByTab[tabID] = 1
        }
        lastSnapshotByTab.removeValue(forKey: tabID)
        lastProgressTimestampByTab.removeValue(forKey: tabID)
        return currentDocumentGeneration(for: tabID)
    }

    public func currentDocumentGeneration(for tabID: UUID) -> Int {
        (navigationEpochByTab[tabID] ?? 0) + (documentGenerationByTab[tabID] ?? 0)
    }

    /// Synchronizes the generation floor when a pre-validated snapshot is injected directly
    /// (e.g. unit tests) while still rejecting stale snapshots from an older document generation.
    internal func syncAcceptedSnapshotGeneration(_ snapshotGeneration: Int, for tabID: UUID) -> Bool {
        let current = currentDocumentGeneration(for: tabID)
        guard snapshotGeneration >= current else {
            return false
        }
        if snapshotGeneration > current {
            let epoch = navigationEpochByTab[tabID] ?? 0
            documentGenerationByTab[tabID] = max(documentGenerationByTab[tabID] ?? 0, snapshotGeneration - epoch)
        }
        return true
    }

    // MARK: - WKScriptMessage Reception

    public func handleMediaScriptMessage(_ message: WKScriptMessage) {
        autoreleasepool {
            guard message.name == MediaBridgeConfiguration.messageHandlerName,
                  let webView = message.webView,
                  let resolved = resolveTabContext?(webView)
            else {
                return
            }

            let frameOrigin = Self.normalizedOrigin(from: message.frameInfo.securityOrigin)
            let result = validateAndParse(
                payload: message.body,
                tabID: resolved.context.tabID,
                identity: resolved.context.identity,
                webViewMatches: (webView === resolved.expectedWebView),
                isMainFrame: message.frameInfo.isMainFrame,
                expectedWebViewURL: webView.url ?? resolved.context.expectedURL,
                frameOrigin: frameOrigin
            )

            guard case .accepted(let event) = result else {
                return
            }

            switch event {
            case .snapshot(let snapshot):
                if snapshot.hasVideo || snapshot.isPlaying || snapshot.isSystemPiP || snapshot.isElementFullscreen {
                    tabsWithMediaActivity.insert(snapshot.tabID)
                }
                onSnapshot?(snapshot)
            case .cleared(let tabID, _):
                onCleared?(tabID)
            case .dirtyForm(let tabID, let state):
                onDirtyFormState?(tabID, state)
            }
        }
    }

    // MARK: - Strict Payload Validation & Rate Limiting

    public func validateAndParse(
        payload: Any,
        tabID: UUID,
        identity: BrowsingIdentity,
        webViewMatches: Bool,
        isMainFrame: Bool,
        expectedWebViewURL: URL?,
        frameOrigin: String? = nil,
        now: Date = Date()
    ) -> MediaBridgeValidationResult {
        guard webViewMatches else {
            return .rejected("Message webView does not match expected tab WKWebView.")
        }
        guard isMainFrame else {
            return .rejected("Only main-frame media bridge messages are accepted.")
        }
        guard let dict = payload as? [String: Any] else {
            return .rejected("Media bridge payload must be a dictionary.")
        }

        guard let expectedOrigin = Self.normalizedOrigin(from: expectedWebViewURL) else {
            return .rejected("Tab does not have a valid http/https security origin.")
        }

        var originVerified = false
        if let frameOrigin {
            guard frameOrigin == expectedOrigin else {
                return .rejected("Frame security origin does not match tab origin.")
            }
            originVerified = true
        }

        if let rawOriginValue = dict["origin"], !(rawOriginValue is NSNull) {
            guard let rawOrigin = rawOriginValue as? String,
                  rawOrigin.count <= MediaBridgeConfiguration.maxOriginLength,
                  let payloadOrigin = Self.normalizedOrigin(fromString: rawOrigin),
                  payloadOrigin == expectedOrigin
            else {
                return .rejected("Payload origin is malformed or mismatched.")
            }
            originVerified = true
        }

        guard originVerified else {
            return .rejected("Missing verified frame or payload security origin.")
        }

        // Monotonic documentGeneration validation.
        let currentGen = documentGenerationByTab[tabID] ?? 0
        let effectiveGen: Int
        if let rawGen = dict["documentGeneration"] {
            guard let parsedGen = Self.strictNonNegativeInt(from: rawGen) else {
                return .rejected("documentGeneration must be a non-negative integer.")
            }
            if parsedGen < currentGen {
                return .rejected("Stale documentGeneration (\(parsedGen) < \(currentGen)).")
            }
            effectiveGen = parsedGen
            if parsedGen > currentGen {
                documentGenerationByTab[tabID] = parsedGen
                lastSnapshotByTab.removeValue(forKey: tabID)
                lastProgressTimestampByTab.removeValue(forKey: tabID)
            }
        } else {
            effectiveGen = currentGen
        }

        let snapshotGeneration = (navigationEpochByTab[tabID] ?? 0) + effectiveGen

        // Handle explicit cleared and dirtyForm signals immediately (never rate-limited).
        if let rawType = dict["type"] {
            guard let eventType = rawType as? String, eventType.count <= 32 else {
                return .rejected("Invalid event type field.")
            }
            let normalizedType = eventType.lowercased()
            if normalizedType == "cleared" || normalizedType == "clear" {
                lastSnapshotByTab.removeValue(forKey: tabID)
                lastProgressTimestampByTab.removeValue(forKey: tabID)
                return .accepted(.cleared(tabID: tabID, documentGeneration: snapshotGeneration))
            }
            if normalizedType == "dirtyform" || normalizedType == "dirty_form" {
                guard let hasUnsavedChanges = Self.strictBool(from: dict["hasUnsavedChanges"]),
                      let hasBeforeUnloadHandler = Self.strictBool(from: dict["hasBeforeUnloadHandler"])
                else {
                    return .rejected("dirtyForm payload requires strict boolean 'hasUnsavedChanges' and 'hasBeforeUnloadHandler'.")
                }
                let dirtyState = TabDirtyFormState(
                    hasUnsavedChanges: hasUnsavedChanges,
                    hasBeforeUnloadHandler: hasBeforeUnloadHandler,
                    updatedAt: now
                )
                return .accepted(.dirtyForm(tabID: tabID, state: dirtyState))
            }
            guard normalizedType == "state" || normalizedType == "update" || normalizedType == "snapshot" else {
                return .rejected("Unsupported media bridge event type '\(normalizedType)'.")
            }
        }

        // Strict required booleans (rejecting missing or numeric non-booleans).
        guard let isPlaying = Self.strictBool(from: dict["isPlaying"]) else {
            return .rejected("Missing or invalid boolean 'isPlaying'.")
        }
        guard let isMuted = Self.strictBool(from: dict["isMuted"]) else {
            return .rejected("Missing or invalid boolean 'isMuted'.")
        }

        // Strict required finite numeric fields.
        guard let currentTime = Self.strictFiniteDouble(from: dict["currentTime"]),
              currentTime >= 0
        else {
            return .rejected("Missing, negative, or non-finite 'currentTime'.")
        }
        guard let volume = Self.strictFiniteDouble(from: dict["volume"]),
              volume >= 0.0, volume <= 1.0
        else {
            return .rejected("Missing or out-of-range 'volume' (must be in 0...1).")
        }

        // Optional duration: convert non-finite / NaN / <= 0 to `nil` (honest indefinite/live).
        let duration: Double?
        if let rawDuration = dict["duration"], !(rawDuration is NSNull) {
            guard let numericDuration = Self.strictRawDouble(from: rawDuration) else {
                return .rejected("Invalid non-numeric 'duration' field.")
            }
            if numericDuration.isFinite && !numericDuration.isNaN && numericDuration > 0 {
                duration = numericDuration
            } else {
                duration = nil
            }
        } else {
            duration = nil
        }

        // Optional booleans with strict type checking when provided.
        let isLive: Bool
        if let rawIsLive = dict["isLive"], !(rawIsLive is NSNull) {
            guard let parsed = Self.strictBool(from: rawIsLive) else {
                return .rejected("Invalid boolean 'isLive'.")
            }
            isLive = parsed
        } else {
            isLive = false
        }

        let hasVideo: Bool
        if let rawHasVideo = dict["hasVideo"], !(rawHasVideo is NSNull) {
            guard let parsed = Self.strictBool(from: rawHasVideo) else {
                return .rejected("Invalid boolean 'hasVideo'.")
            }
            hasVideo = parsed
        } else {
            hasVideo = false
        }

        let videoWidth: Int
        if let rawWidth = dict["videoWidth"], !(rawWidth is NSNull) {
            guard let parsed = Self.strictNonNegativeInt(from: rawWidth) else {
                return .rejected("Invalid 'videoWidth'.")
            }
            videoWidth = min(parsed, 16_384)
        } else {
            videoWidth = 0
        }

        let videoHeight: Int
        if let rawHeight = dict["videoHeight"], !(rawHeight is NSNull) {
            guard let parsed = Self.strictNonNegativeInt(from: rawHeight) else {
                return .rejected("Invalid 'videoHeight'.")
            }
            videoHeight = min(parsed, 16_384)
        } else {
            videoHeight = 0
        }

        let isPrimaryCandidate: Bool
        if let rawPrimary = dict["isPrimaryCandidate"], !(rawPrimary is NSNull) {
            guard let parsed = Self.strictBool(from: rawPrimary) else {
                return .rejected("Invalid boolean 'isPrimaryCandidate'.")
            }
            isPrimaryCandidate = parsed
        } else {
            isPrimaryCandidate = hasVideo && videoWidth > 0 && videoHeight > 0
        }

        let isSystemPiP: Bool
        if let rawPiP = dict["isSystemPiP"], !(rawPiP is NSNull) {
            guard let parsed = Self.strictBool(from: rawPiP) else {
                return .rejected("Invalid boolean 'isSystemPiP'.")
            }
            isSystemPiP = parsed
        } else {
            isSystemPiP = false
        }

        let isUserInitiated: Bool
        if let rawUserInitiated = dict["isUserInitiated"], !(rawUserInitiated is NSNull) {
            guard let parsed = Self.strictBool(from: rawUserInitiated) else {
                return .rejected("Invalid boolean 'isUserInitiated'.")
            }
            isUserInitiated = parsed
        } else {
            isUserInitiated = false
        }

        let canControl: Bool
        if let rawCanControl = dict["canControl"], !(rawCanControl is NSNull) {
            guard let parsed = Self.strictBool(from: rawCanControl) else {
                return .rejected("Invalid boolean 'canControl'.")
            }
            canControl = parsed
        } else {
            canControl = true
        }

        // Bounded & control-stripped title.
        let rawTitleString: String
        if let rawTitle = dict["title"], !(rawTitle is NSNull) {
            guard let str = rawTitle as? String else {
                return .rejected("Invalid non-string 'title'.")
            }
            rawTitleString = str
        } else {
            rawTitleString = ""
        }
        let cleanedTitle = Self.sanitizeBoundedText(
            rawTitleString,
            maxLength: MediaBridgeConfiguration.maxTitleLength
        )
        let safeTitle = PrivacyBoundary.sanitizedTitle(cleanedTitle, fallbackURL: expectedWebViewURL)

        let unavailableReason: String?
        if let rawReason = dict["unavailableReason"], !(rawReason is NSNull) {
            guard let str = rawReason as? String else {
                return .rejected("Invalid non-string 'unavailableReason'.")
            }
            let cleaned = Self.sanitizeBoundedText(str, maxLength: MediaBridgeConfiguration.maxTitleLength)
            unavailableReason = cleaned.isEmpty ? nil : cleaned
        } else {
            unavailableReason = nil
        }

        // Phase 6.1 diagnostic & eligibility fields (strictly typed when present, safe defaults when omitted).
        let isElementFullscreen: Bool
        if let rawFS = dict["isElementFullscreen"], !(rawFS is NSNull) {
            guard let parsed = Self.strictBool(from: rawFS) else {
                return .rejected("Invalid boolean 'isElementFullscreen'.")
            }
            isElementFullscreen = parsed
        } else {
            isElementFullscreen = false
        }

        let hasTrustedMediaIntent: Bool?
        if let rawTrusted = dict["hasTrustedMediaIntent"], !(rawTrusted is NSNull) {
            guard let parsed = Self.strictBool(from: rawTrusted) else {
                return .rejected("Invalid boolean 'hasTrustedMediaIntent'.")
            }
            hasTrustedMediaIntent = parsed
        } else {
            hasTrustedMediaIntent = nil
        }

        let readyState: Int
        if let rawReady = dict["readyState"], !(rawReady is NSNull) {
            guard let parsed = Self.strictNonNegativeInt(from: rawReady) else {
                return .rejected("Invalid integer 'readyState'.")
            }
            readyState = min(parsed, 4)
        } else {
            readyState = 0
        }

        let networkState: Int
        if let rawNet = dict["networkState"], !(rawNet is NSNull) {
            guard let parsed = Self.strictNonNegativeInt(from: rawNet) else {
                return .rejected("Invalid integer 'networkState'.")
            }
            networkState = min(parsed, 4)
        } else {
            networkState = 0
        }

        let totalVideoFrames: Int
        if let rawTotalFrames = dict["totalVideoFrames"], !(rawTotalFrames is NSNull) {
            guard let parsed = Self.strictNonNegativeInt(from: rawTotalFrames) else {
                return .rejected("Invalid integer 'totalVideoFrames'.")
            }
            totalVideoFrames = parsed
        } else {
            totalVideoFrames = 0
        }

        let droppedVideoFrames: Int
        if let rawDroppedFrames = dict["droppedVideoFrames"], !(rawDroppedFrames is NSNull) {
            guard let parsed = Self.strictNonNegativeInt(from: rawDroppedFrames) else {
                return .rejected("Invalid integer 'droppedVideoFrames'.")
            }
            droppedVideoFrames = parsed
        } else {
            droppedVideoFrames = 0
        }

        let videoRectValid: Bool
        if let rawRectValid = dict["videoRectValid"], !(rawRectValid is NSNull) {
            guard let parsed = Self.strictBool(from: rawRectValid) else {
                return .rejected("Invalid boolean 'videoRectValid'.")
            }
            videoRectValid = parsed
        } else {
            videoRectValid = true
        }

        let playbackRate: Double
        if let rawRate = dict["playbackRate"], !(rawRate is NSNull) {
            guard let parsed = Self.strictFiniteDouble(from: rawRate), parsed >= 0, parsed <= 16.0 else {
                return .rejected("Invalid 'playbackRate' (must be finite in 0...16).")
            }
            playbackRate = parsed
        } else {
            playbackRate = 1.0
        }

        let hasActiveCaptionTrack: Bool
        if let rawCaptions = dict["hasActiveCaptionTrack"], !(rawCaptions is NSNull) {
            guard let parsed = Self.strictBool(from: rawCaptions) else {
                return .rejected("Invalid boolean 'hasActiveCaptionTrack'.")
            }
            hasActiveCaptionTrack = parsed
        } else {
            hasActiveCaptionTrack = false
        }

        let isLooping: Bool
        if let rawLooping = dict["isLooping"], !(rawLooping is NSNull) {
            guard let parsed = Self.strictBool(from: rawLooping) else {
                return .rejected("Invalid boolean 'isLooping'.")
            }
            isLooping = parsed
        } else {
            isLooping = false
        }

        let snapshot = WebMediaSnapshot(
            tabID: tabID,
            identity: identity,
            documentGeneration: snapshotGeneration,
            origin: expectedOrigin,
            title: safeTitle,
            isPlaying: isPlaying,
            isMuted: isMuted,
            volume: volume,
            currentTime: currentTime,
            duration: duration,
            isLive: isLive,
            hasVideo: hasVideo,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            isPrimaryCandidate: isPrimaryCandidate,
            isSystemPiP: isSystemPiP,
            isUserInitiated: isUserInitiated,
            canControl: canControl,
            unavailableReason: unavailableReason,
            isElementFullscreen: isElementFullscreen,
            hasTrustedMediaIntent: hasTrustedMediaIntent,
            readyState: readyState,
            networkState: networkState,
            totalVideoFrames: totalVideoFrames,
            droppedVideoFrames: droppedVideoFrames,
            videoRectValid: videoRectValid,
            playbackRate: playbackRate,
            hasActiveCaptionTrack: hasActiveCaptionTrack,
            isLooping: isLooping,
            updatedAt: now
        )

        // Rate-limit progress-only updates while passing state transitions immediately.
        if let previous = lastSnapshotByTab[tabID],
           !Self.isStateTransition(from: previous, to: snapshot),
           let lastTimestamp = lastProgressTimestampByTab[tabID],
           now.timeIntervalSince(lastTimestamp) < MediaBridgeConfiguration.minimumProgressIntervalSeconds
        {
            return .rateLimited
        }

        lastSnapshotByTab[tabID] = snapshot
        lastProgressTimestampByTab[tabID] = now
        return .accepted(.snapshot(snapshot))
    }

    // MARK: - Typed Command Dispatch (Zero String Interpolation)

    /// Dispatches a typed `MediaBridgeCommand` into the isolated `WKContentWorld` using
    /// `callAsyncJavaScript` structured arguments (fire-and-forget convenience).
    @discardableResult
    public func dispatch(_ command: MediaBridgeCommand, to webView: WKWebView) -> Bool {
        autoreleasepool {
            guard let encoded = Self.encodeCommandArguments(command) else {
                return false
            }

            webView.callAsyncJavaScript(
                "return window.__sequoiaMediaBridgeControl ? window.__sequoiaMediaBridgeControl.execute(action, value) : { status: 'unavailableMedia', detail: 'Media bridge unavailable.' };",
                arguments: [
                    "action": encoded.action,
                    "value": encoded.value,
                ],
                in: nil,
                in: Self.contentWorld,
                completionHandler: nil
            )
            return true
        }
    }

    /// Typed async command dispatch (A96): awaits the isolated-world bridge Promise with bounded
    /// timeout, checks optional document generation before/after dispatch, and never swallows rejections.
    public func dispatchAsync(
        _ command: MediaBridgeCommand,
        to webView: WKWebView,
        expectedTabID: UUID? = nil,
        expectedDocumentGeneration: Int? = nil,
        timeoutSeconds: TimeInterval = 3.0
    ) async -> MediaBridgeCommandResult {
        guard let encoded = Self.encodeCommandArguments(command) else {
            return MediaBridgeCommandResult(status: .invalidState, detail: "Invalid command arguments.")
        }

        if let expectedTabID,
           let expectedDocumentGeneration,
           currentDocumentGeneration(for: expectedTabID) != expectedDocumentGeneration
        {
            return MediaBridgeCommandResult(
                status: .expiredDocument,
                detail: "Document generation changed before dispatch."
            )
        }

        let boundedTimeout = max(0.05, timeoutSeconds)
        final class ContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<MediaBridgeCommandResult, Never>?
            private var timerTask: Task<Void, Never>?
            private var isResolved = false

            func install(
                continuation: CheckedContinuation<MediaBridgeCommandResult, Never>,
                timerTask: Task<Void, Never>
            ) {
                lock.lock()
                if isResolved {
                    lock.unlock()
                    timerTask.cancel()
                    continuation.resume(
                        returning: MediaBridgeCommandResult(
                            status: .expiredDocument,
                            detail: "Command cancelled before dispatch."
                        )
                    )
                    return
                }
                self.continuation = continuation
                self.timerTask = timerTask
                lock.unlock()
            }

            func resolve(with result: MediaBridgeCommandResult) {
                lock.lock()
                guard !isResolved else {
                    lock.unlock()
                    return
                }
                isResolved = true
                let cont = continuation
                let timer = timerTask
                continuation = nil
                timerTask = nil
                lock.unlock()
                timer?.cancel()
                cont?.resume(returning: result)
            }
        }

        let actionName = encoded.action
        let box = ContinuationBox()
        let rawResult: MediaBridgeCommandResult = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timerTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(boundedTimeout))
                    box.resolve(
                        with: MediaBridgeCommandResult(
                            status: .timeout,
                            detail: "Timed out waiting for media bridge command '\(actionName)'."
                        )
                    )
                }
                box.install(continuation: continuation, timerTask: timerTask)

                autoreleasepool {
                    webView.callAsyncJavaScript(
                        "return window.__sequoiaMediaBridgeControl ? window.__sequoiaMediaBridgeControl.execute(action, value) : { status: 'unavailableMedia', detail: 'Media bridge unavailable.' };",
                        arguments: [
                            "action": encoded.action,
                            "value": encoded.value,
                        ],
                        in: nil,
                        in: Self.contentWorld
                    ) { result in
                        autoreleasepool {
                            box.resolve(with: Self.decodeCommandResult(result))
                        }
                    }
                }
            }
        } onCancel: {
            box.resolve(
                with: MediaBridgeCommandResult(
                    status: .expiredDocument,
                    detail: "Media bridge command '\(actionName)' cancelled."
                )
            )
        }

        if let expectedTabID,
           let expectedDocumentGeneration,
           currentDocumentGeneration(for: expectedTabID) != expectedDocumentGeneration
        {
            return MediaBridgeCommandResult(
                status: .expiredDocument,
                detail: "Document navigated while command was in flight."
            )
        }
        return rawResult
    }

    /// Pure decoder translating `WKWebView.callAsyncJavaScript` results into a typed `MediaBridgeCommandResult`.
    public static func decodeCommandResult(_ result: Result<Any, any Error>) -> MediaBridgeCommandResult {
        switch result {
        case .failure(let error):
            let nsError = error as NSError
            let detail = nsError.localizedDescription
            let lowered = detail.lowercased()
            if nsError.domain == WKErrorDomain && (nsError.code == WKError.webViewInvalidated.rawValue || nsError.code == WKError.webContentProcessTerminated.rawValue) {
                return MediaBridgeCommandResult(status: .expiredDocument, detail: detail)
            }
            if lowered.contains("notallowederror") || lowered.contains("user gesture") || lowered.contains("user activation") {
                return MediaBridgeCommandResult(status: .userActivationRequired, detail: detail)
            }
            if lowered.contains("not supported") || lowered.contains("notsupportederror") {
                return MediaBridgeCommandResult(status: .unsupported, detail: detail)
            }
            return MediaBridgeCommandResult(status: .rejectedPromise, detail: detail)

        case .success(let value):
            if let dict = value as? [String: Any] {
                let status: MediaBridgeCommandStatus
                if let rawStatus = dict["status"] as? String,
                   let parsedStatus = MediaBridgeCommandStatus(rawValue: rawStatus)
                {
                    status = parsedStatus
                } else if let ok = strictBool(from: dict["ok"]) {
                    if ok {
                        status = .success
                    } else {
                        let reason = ((dict["detail"] as? String) ?? (dict["reason"] as? String) ?? "").lowercased()
                        if reason.contains("gesture") || reason.contains("activation") {
                            status = .userActivationRequired
                        } else if reason.contains("unavailable") || reason.contains("not supported") {
                            status = .unsupported
                        } else if reason.contains("no controllable") || reason.contains("no active") {
                            status = .unavailableMedia
                        } else {
                            status = .invalidState
                        }
                    }
                } else {
                    status = .invalidState
                }

                let rawDetail = (dict["detail"] as? String) ?? (dict["reason"] as? String)
                let detail = rawDetail.map { sanitizeBoundedText($0, maxLength: MediaBridgeConfiguration.maxTitleLength) }
                let presentationMode = (dict["presentationMode"] as? String).map { sanitizeBoundedText($0, maxLength: 64) }
                let isPlaying = strictBool(from: dict["isPlaying"])
                let isMuted = strictBool(from: dict["isMuted"])
                let currentTime = strictFiniteDouble(from: dict["currentTime"])
                let totalVideoFrames = strictNonNegativeInt(from: dict["totalVideoFrames"])
                let videoRectValid = strictBool(from: dict["videoRectValid"])
                let hasUnsavedChanges = strictBool(from: dict["hasUnsavedChanges"])
                let hasBeforeUnloadHandler = strictBool(from: dict["hasBeforeUnloadHandler"])
                let isPaused = strictBool(from: dict["isPaused"])
                let isSeeking = strictBool(from: dict["isSeeking"])
                let isEnded = strictBool(from: dict["isEnded"])
                let isLooping = strictBool(from: dict["isLooping"])
                let readyState = strictNonNegativeInt(from: dict["readyState"])
                let networkState = strictNonNegativeInt(from: dict["networkState"])
                let hasActiveUploadOrFileSelection = strictBool(from: dict["hasActiveUploadOrFileSelection"])
                let hasActiveRealtimeCaptureOrRTC = strictBool(from: dict["hasActiveRealtimeCaptureOrRTC"])
                let isActivityProbeComplete = strictBool(from: dict["isActivityProbeComplete"])
                let hasUncertainActivity = strictBool(from: dict["hasUncertainActivity"])

                return MediaBridgeCommandResult(
                    status: status,
                    detail: detail?.isEmpty == true ? nil : detail,
                    presentationMode: presentationMode?.isEmpty == true ? nil : presentationMode,
                    isPlaying: isPlaying,
                    isMuted: isMuted,
                    currentTime: currentTime,
                    totalVideoFrames: totalVideoFrames,
                    videoRectValid: videoRectValid,
                    hasUnsavedChanges: hasUnsavedChanges,
                    hasBeforeUnloadHandler: hasBeforeUnloadHandler,
                    isPaused: isPaused,
                    isSeeking: isSeeking,
                    isEnded: isEnded,
                    isLooping: isLooping,
                    readyState: readyState,
                    networkState: networkState,
                    hasActiveUploadOrFileSelection: hasActiveUploadOrFileSelection,
                    hasActiveRealtimeCaptureOrRTC: hasActiveRealtimeCaptureOrRTC,
                    isActivityProbeComplete: isActivityProbeComplete,
                    hasUncertainActivity: hasUncertainActivity
                )
            }
            if let ok = strictBool(from: value) {
                return ok
                    ? MediaBridgeCommandResult(status: .success)
                    : MediaBridgeCommandResult(status: .unavailableMedia, detail: "Media bridge control unavailable.")
            }
            return MediaBridgeCommandResult(status: .invalidState, detail: "Unexpected media bridge response payload.")
        }
    }

    /// Pure command argument encoder exposed for unit testing finite bounds & command mapping.
    public static func encodeCommandArguments(_ command: MediaBridgeCommand) -> (action: String, value: Any)? {
        switch command {
        case .play:
            return ("play", NSNull())
        case .pause:
            return ("pause", NSNull())
        case .togglePlayPause:
            return ("togglePlayPause", NSNull())
        case .setMuted(let muted):
            return ("setMuted", muted)
        case .setVolume(let volume):
            guard volume.isFinite, !volume.isNaN else { return nil }
            let clamped = min(1.0, max(0.0, volume))
            return ("setVolume", clamped)
        case .seekTo(let seconds):
            guard seconds.isFinite, !seconds.isNaN else { return nil }
            return ("seekTo", max(0.0, seconds))
        case .seekBy(let delta):
            guard delta.isFinite, !delta.isNaN else { return nil }
            return ("seekBy", delta)
        case .enterFloatingPresentation:
            return ("enterFloatingPresentation", NSNull())
        case .exitFloatingPresentation:
            return ("exitFloatingPresentation", NSNull())
        case .requestFullscreen:
            return ("requestFullscreen", NSNull())
        case .exitFullscreen:
            return ("exitFullscreen", NSNull())
        case .requestSystemPiP:
            return ("requestSystemPiP", NSNull())
        case .exitSystemPiP:
            return ("exitSystemPiP", NSNull())
        case .reconcilePresentation:
            return ("reconcilePresentation", NSNull())
        case .probeVideoFrames:
            return ("probeVideoFrames", NSNull())
        case .probeDirtyFormState:
            return ("probeDirtyFormState", NSNull())
        }
    }

    // MARK: - Normalization & Strict Schema Helpers

    public static func normalizedOrigin(from url: URL?) -> String? {
        guard let origin = PrivacyBoundary.sanitizedDownloadOrigin(from: url) else {
            return nil
        }
        return origin.lowercased()
    }

    public static func normalizedOrigin(fromString raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= MediaBridgeConfiguration.maxOriginLength,
              let url = URL(string: trimmed)
        else {
            return nil
        }
        return normalizedOrigin(from: url)
    }

    public static func normalizedOrigin(from securityOrigin: WKSecurityOrigin) -> String? {
        let scheme = securityOrigin.protocol.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard scheme == "http" || scheme == "https" else {
            return nil
        }
        let host = securityOrigin.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else {
            return nil
        }
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let port = securityOrigin.port
        if port > 0 {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(scheme)://\(formattedHost):\(port)"
            }
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func isStateTransition(from previous: WebMediaSnapshot, to next: WebMediaSnapshot) -> Bool {
        if previous.documentGeneration != next.documentGeneration { return true }
        if previous.origin != next.origin { return true }
        if previous.title != next.title { return true }
        if previous.isPlaying != next.isPlaying { return true }
        if previous.isMuted != next.isMuted { return true }
        if abs(previous.volume - next.volume) > 0.0001 { return true }
        if previous.duration != next.duration { return true }
        if previous.isLive != next.isLive { return true }
        if previous.hasVideo != next.hasVideo { return true }
        if previous.videoWidth != next.videoWidth || previous.videoHeight != next.videoHeight { return true }
        if previous.isPrimaryCandidate != next.isPrimaryCandidate { return true }
        if previous.isSystemPiP != next.isSystemPiP { return true }
        if previous.isElementFullscreen != next.isElementFullscreen { return true }
        if previous.hasTrustedMediaIntent != next.hasTrustedMediaIntent { return true }
        if previous.videoRectValid != next.videoRectValid { return true }
        if previous.hasActiveCaptionTrack != next.hasActiveCaptionTrack { return true }
        if previous.isLooping != next.isLooping { return true }
        if abs(previous.playbackRate - next.playbackRate) > 0.01 { return true }
        if previous.canControl != next.canControl { return true }
        if previous.unavailableReason != next.unavailableReason { return true }
        return false
    }

    private static func strictBool(from value: Any?) -> Bool? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return nil
            }
            return number.boolValue
        }
        return value as? Bool
    }

    private static func strictRawDouble(from value: Any?) -> Double? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else {
                return nil
            }
            return number.doubleValue
        }
        if let d = value as? Double { return d }
        if let f = value as? Float { return Double(f) }
        if let i = value as? Int { return Double(i) }
        return nil
    }

    private static func strictFiniteDouble(from value: Any?) -> Double? {
        guard let raw = strictRawDouble(from: value), raw.isFinite, !raw.isNaN else {
            return nil
        }
        return raw
    }

    private static func strictNonNegativeInt(from value: Any?) -> Int? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else {
                return nil
            }
            let d = number.doubleValue
            guard d.isFinite, !d.isNaN, d >= 0, d <= Double(Int.max), d.rounded(.towardZero) == d else {
                return nil
            }
            return Int(d)
        }
        if let i = value as? Int, i >= 0 {
            return i
        }
        return nil
    }

    private static func sanitizeBoundedText(_ raw: String, maxLength: Int) -> String {
        guard !raw.isEmpty, maxLength > 0 else { return "" }
        let cleanedScalars = raw.unicodeScalars.filter { scalar in
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
            if CharacterSet.controlCharacters.contains(scalar) {
                return false
            }
            switch scalar.value {
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x061C:
                return false
            default:
                return true
            }
        }
        let trimmed = String(String.UnicodeScalarView(cleanedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else {
            return trimmed
        }
        return String(trimmed.prefix(maxLength))
    }
}
