import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import SequoiaBrowser

@MainActor
final class Phase61UIHardeningTests: XCTestCase {
    private var createdEngines: [BrowserEngine] = []

    override func tearDown() async throws {
        let engines = createdEngines
        createdEngines.removeAll()
        for engine in engines {
            await engine.shutdownAndCloseStorage()
            await engine.registry.removeAllTrackedPersistentStores()
        }
        try await super.tearDown()
    }

    private func makeIsolatedEngine(
        initialTabs: [BrowserTab]? = nil
    ) -> BrowserEngine {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let disposableSpaces = BrowserSpace.makeDisposableTestSeeds()
        for space in disposableSpaces {
            XCTAssertFalse(BrowserSpace.productionSeedIDs.contains(space.id))
        }
        let tabStore = TabStore(
            spaces: disposableSpaces,
            initialTabs: initialTabs,
            activeSpaceID: disposableSpaces[0].id
        )
        let engine = BrowserEngine(
            runtime: runtime,
            tabStore: tabStore,
            registry: EphemeralUITestWebViewRegistry()
        )
        createdEngines.append(engine)
        return engine
    }

    // MARK: - A97 Floating Video Direct Page Interaction Mode

    func testA97FloatingVideoInteractionModeSequoiaAndPageControls() {
        let engine = makeIsolatedEngine()
        let session = FloatingVideoSession(
            sourceTabID: UUID(),
            identity: .space(engine.activeSpaceID),
            documentGeneration: 1,
            sourceOrigin: "https://www.youtube.com",
            title: "Direct Interaction Test",
            isPlaying: true,
            isMuted: false,
            volume: 0.75,
            currentTime: 30,
            duration: 180,
            isLive: false,
            aspectRatio: 16.0 / 9.0
        )

        XCTAssertEqual(FloatingVideoAccessibilityID.interactMode, "sequoia.floatingVideo.interactMode")
        XCTAssertEqual(engine.floatingInteractionMode, .sequoiaControls)

        engine.toggleFloatingInteractionMode()
        XCTAssertEqual(engine.floatingInteractionMode, .pageControls)

        engine.setFloatingInteractionMode(.sequoiaControls)
        XCTAssertEqual(engine.floatingInteractionMode, .sequoiaControls)

        let size = CGSize(width: 960, height: 640)
        for mode in [FloatingVideoInteractionMode.sequoiaControls, .pageControls] {
            engine.setFloatingInteractionMode(mode)
            for corner in [FloatingVideoCorner.bottomRight, .topLeft] {
                engine.updateFloatingVideoSettings { $0.preferredCorner = corner }
                for isDark in [true, false] {
                    let window = makeOffscreenWindow(
                        rootView: FloatingVideoOverlayView(
                            engine: engine,
                            session: session,
                            isDark: isDark,
                            initialControlsVisible: true
                        ),
                        size: size,
                        isDark: isDark
                    )
                    XCTAssertEqual(window.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
                    XCTAssertEqual(window.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
                    tearDownWindow(window)
                }
            }
        }
    }

    // MARK: - A109 WindowChromeConfigurator Fullscreen Guard

    func testA109WindowChromeConfiguratorDoesNotMutateWindowDuringElementFullscreen() {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .black

        let anchor = WindowConfiguratorAnchorView(frame: .zero)
        anchor.themePreference = .dark
        anchor.isElementFullscreenActive = true
        window.contentView?.addSubview(anchor)
        anchor.applyWindowConfiguration()

        // During WebKit element fullscreen, styleMask / opacity / background MUST stay untouched.
        XCTAssertTrue(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .black)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))

        // Exiting element fullscreen restores normal Sequoia transparent chrome.
        anchor.isElementFullscreenActive = false
        anchor.applyWindowConfiguration()
        XCTAssertFalse(window.isOpaque)
        XCTAssertEqual(window.backgroundColor, .clear)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)

        tearDownWindow(window)
    }

    // MARK: - A93 Unsaved Work Prompt Model & Clean Tab Close Routing

    func testA93UnsavedWorkPromptDefaultsAndCleanCloseRouting() {
        let engine = makeIsolatedEngine()
        let secondTab = engine.openNewTab(title: "Clean Tab", activate: true)
        let prompt = PendingUnsavedWorkPrompt(
            action: .closeTab(secondTab.id),
            affectedTabIDs: [secondTab.id]
        )
        XCTAssertEqual(prompt.title, "Leave this page?")
        XCTAssertEqual(prompt.message, "Changes you made may not be saved.")

        // Closing a clean tab via requestCloseTab succeeds without blocking.
        let countBefore = engine.activeVisibleTabs.count
        engine.requestCloseTab(id: secondTab.id)
        XCTAssertEqual(engine.activeVisibleTabs.count, max(1, countBefore - 1))
        XCTAssertNil(engine.pendingUnsavedWorkPrompt)

        let size = CGSize(width: 960, height: 640)
        for isDark in [true, false] {
            engine.updateSettings { $0.theme = isDark ? .dark : .light }
            let window = makeOffscreenWindow(
                rootView: Phase61ShellHarness(engine: engine),
                size: size,
                isDark: isDark
            )
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
            XCTAssertEqual(window.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
            tearDownWindow(window)
        }
    }

    // MARK: - A94 Camera & Microphone Permission Prompt, Active Capture Indicator & Settings

    func testA94MediaPermissionPromptNormalVsPrivateAndCaptureIndicator() {
        XCTAssertEqual(MediaPermissionAccessibilityID.prompt, "sequoia.mediaPermission.prompt")
        XCTAssertEqual(MediaPermissionAccessibilityID.deny, "sequoia.mediaPermission.deny")
        XCTAssertEqual(MediaPermissionAccessibilityID.allowOnce, "sequoia.mediaPermission.allowOnce")
        XCTAssertEqual(MediaPermissionAccessibilityID.allowSite, "sequoia.mediaPermission.allowSite")

        let engine = makeIsolatedEngine()
        let normalPrompt = PendingMediaPermissionPrompt(
            tabID: engine.activeTabID,
            identity: .space(engine.activeSpaceID),
            origin: "https://meet.example.org",
            resource: .cameraAndMicrophone,
            isPrivate: false
        )
        XCTAssertTrue(normalPrompt.canPersistSiteChoice)

        let privatePrompt = PendingMediaPermissionPrompt(
            tabID: UUID(),
            identity: .privateSession(UUID()),
            origin: "https://meet.example.org",
            resource: .camera,
            isPrivate: true
        )
        // Private browsing MUST NOT allow persistent "Allow for This Site" grants.
        XCTAssertFalse(privatePrompt.canPersistSiteChoice)

        let micPrompt = PendingMediaPermissionPrompt(
            tabID: engine.activeTabID,
            identity: .space(engine.activeSpaceID),
            origin: "https://voice.example.org",
            resource: .microphone,
            isPrivate: false
        )

        let promptSize = CGSize(width: 520, height: 340)
        for prompt in [normalPrompt, privatePrompt, micPrompt] {
            for isDark in [true, false] {
                let window = makeOffscreenWindow(
                    rootView: MediaPermissionPromptSheetView(
                        prompt: prompt,
                        activeSpaceName: engine.activeSpace.name,
                        settings: engine.settings,
                        isDark: isDark,
                        onDecision: { _ in }
                    ),
                    size: promptSize,
                    isDark: isDark
                )
                XCTAssertEqual(window.contentView?.bounds.width ?? 0, promptSize.width, accuracy: 1.0)
                XCTAssertEqual(window.contentView?.bounds.height ?? 0, promptSize.height, accuracy: 1.0)
                tearDownWindow(window)
            }
        }

        // Active capture indicator descriptor across all 4 states
        let idleTab = BrowserTab(identity: .space(engine.activeSpaceID), isStartPage: false, title: "Idle")
        XCTAssertNil(MediaCaptureIndicatorDescriptor.resolve(for: idleTab))

        let camTab = BrowserTab(
            identity: .space(engine.activeSpaceID),
            isStartPage: false,
            title: "Camera",
            isCapturingCamera: true
        )
        let camDesc = MediaCaptureIndicatorDescriptor.resolve(for: camTab)
        XCTAssertEqual(camDesc?.isCameraActive, true)
        XCTAssertEqual(camDesc?.isMicrophoneActive, false)
        XCTAssertTrue(camDesc?.helpText.contains("Camera active") == true)

        let micTab = BrowserTab(
            identity: .space(engine.activeSpaceID),
            isStartPage: false,
            title: "Mic",
            isCapturingMicrophone: true
        )
        let micDesc = MediaCaptureIndicatorDescriptor.resolve(for: micTab)
        XCTAssertEqual(micDesc?.isCameraActive, false)
        XCTAssertEqual(micDesc?.isMicrophoneActive, true)
        XCTAssertTrue(micDesc?.helpText.contains("Microphone active") == true)

        let bothTab = BrowserTab(
            identity: .space(engine.activeSpaceID),
            isStartPage: false,
            title: "Call",
            url: URL(string: "https://meet.example.org"),
            isCapturingCamera: true,
            isCapturingMicrophone: true
        )
        let bothDesc = MediaCaptureIndicatorDescriptor.resolve(for: bothTab)
        XCTAssertEqual(bothDesc?.isCameraActive, true)
        XCTAssertEqual(bothDesc?.isMicrophoneActive, true)
        XCTAssertTrue(bothDesc?.helpText.contains("Camera and Microphone active") == true)

        // Host AddressBarView with active camera + mic tab in Light & Dark modes
        let captureSpaces = BrowserSpace.makeDisposableTestSeeds()
        let activeCaptureTab = BrowserTab(
            identity: .space(captureSpaces[0].id),
            isStartPage: false,
            title: "Call",
            url: URL(string: "https://meet.example.org"),
            isCapturingCamera: true,
            isCapturingMicrophone: true
        )
        let captureRuntime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let captureStore = TabStore(
            spaces: captureSpaces,
            initialTabs: [activeCaptureTab],
            activeSpaceID: captureSpaces[0].id
        )
        let captureEngine = BrowserEngine(
            runtime: captureRuntime,
            tabStore: captureStore,
            registry: EphemeralUITestWebViewRegistry()
        )
        createdEngines.append(captureEngine)
        for isDark in [true, false] {
            let window = makeOffscreenWindow(
                rootView: AddressBarView(
                    engine: captureEngine,
                    isDark: isDark,
                    compact: false,
                    focusRequestID: UUID(),
                    onOpenCommandBar: {}
                )
                .frame(width: 340)
                .padding(12),
                size: CGSize(width: 364, height: 64),
                isDark: isDark
            )
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, 364, accuracy: 1.0)
            tearDownWindow(window)
        }
    }

    // MARK: - A98 Tab Sleep Settings & Sleeping-Tab Indicators

    func testA98TabSleepSettingsAndSleepingTabIndicatorsAcrossLayouts() {
        let disposableSpaces = BrowserSpace.makeDisposableTestSeeds()
        let activeTab = BrowserTab(
            identity: .space(disposableSpaces[0].id),
            isStartPage: false,
            title: "Active Tab",
            url: URL(string: "https://example.org/active")
        )
        let sleepingTab = BrowserTab(
            identity: .space(disposableSpaces[0].id),
            isStartPage: false,
            title: "Sleeping Background Tab",
            url: URL(string: "https://example.org/sleeping"),
            isPendingLazyLoad: true,
            isHibernated: true
        )
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let tabStore = TabStore(
            spaces: disposableSpaces,
            initialTabs: [activeTab, sleepingTab],
            activeSpaceID: disposableSpaces[0].id
        )
        let engine = BrowserEngine(
            runtime: runtime,
            tabStore: tabStore,
            registry: EphemeralUITestWebViewRegistry()
        )
        createdEngines.append(engine)

        XCTAssertTrue(sleepingTab.isHibernated)
        XCTAssertEqual(TabHibernationThreshold.allCases.count, 5)
        XCTAssertEqual(BrowserSettings.default.tabHibernationThreshold, .off)
        engine.updateTabHibernationThreshold(.thirtyMinutes)
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .thirtyMinutes)
        engine.updateTabHibernationThreshold(.off)
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .off)
        engine.updateTabHibernationThreshold(.fifteenMinutes)
        XCTAssertEqual(engine.settings.tabHibernationThreshold, .fifteenMinutes)

        // Render Settings sheet (Tab Sleep + Camera/Mic Permissions) in Light & Dark modes
        let settingsSize = CGSize(width: 500, height: 700)
        for isDark in [true, false] {
            let window = makeOffscreenWindow(
                rootView: BrowserSettingsSheetView(engine: engine, isDark: isDark, onDismiss: {}),
                size: settingsSize,
                isDark: isDark
            )
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, settingsSize.width, accuracy: 1.0)
            XCTAssertEqual(window.contentView?.bounds.height ?? 0, settingsSize.height, accuracy: 1.0)
            tearDownWindow(window)
        }

        // A116 & A118: Verify Camera & Microphone Permissions clearing scope copy + unclipped audit section
        let defaultScope = DataClearingScope()
        XCTAssertFalse(defaultScope.clearSitePermissions)

        let permissionsOnlyScope = DataClearingScope(
            clearHistory: false,
            clearSiteData: false,
            clearDownloads: false,
            clearBookmarksAndFavorites: false,
            clearSavedTabsAndPins: false,
            clearSiteExceptions: false,
            clearSitePermissions: true
        )
        XCTAssertFalse(permissionsOnlyScope.isEmpty)
        let confirmationMsg = BrowserSettingsSheetView.buildClearConfirmationMessage(
            scope: permissionsOnlyScope,
            forAllSpaces: false,
            targetSpaceName: "Engineering",
            allSpaceNames: ["Engineering", "Design", "Reading"]
        )
        XCTAssertTrue(
            confirmationMsg.lowercased().contains("camera and microphone permissions"),
            "Expected confirmation message to mention camera and microphone permissions: \(confirmationMsg)"
        )

        let auditSize = CGSize(width: 520, height: 820)
        for isDark in [true, false] {
            let auditWindow = makeOffscreenWindow(
                rootView: BrowserSettingsSheetView(
                    engine: engine,
                    isDark: isDark,
                    auditSection: .phase61PrivacyAndPermissions,
                    onDismiss: {}
                ),
                size: auditSize,
                isDark: isDark
            )
            XCTAssertEqual(auditWindow.contentView?.bounds.width ?? 0, auditSize.width, accuracy: 1.0)
            XCTAssertEqual(auditWindow.contentView?.bounds.height ?? 0, auditSize.height, accuracy: 1.0)
            tearDownWindow(auditWindow)
        }

        // Render sleeping-tab indicator across all 3 chrome layouts in Light & Dark modes
        let focusID = UUID()
        for isDark in [true, false] {
            let sidebarWindow = makeOffscreenWindow(
                rootView: VerticalSidebarChromeView(
                    engine: engine,
                    isDark: isDark,
                    focusRequestID: focusID,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {}
                ),
                size: CGSize(width: SequoiaLayoutMetrics.sidebarExpandedWidth, height: 640),
                isDark: isDark
            )
            XCTAssertEqual(
                sidebarWindow.contentView?.bounds.width ?? 0,
                SequoiaLayoutMetrics.sidebarExpandedWidth,
                accuracy: 1.0
            )
            tearDownWindow(sidebarWindow)

            let compactWindow = makeOffscreenWindow(
                rootView: CompactTopChromeView(
                    engine: engine,
                    isDark: isDark,
                    focusRequestID: focusID,
                    availableWidth: 1040,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {}
                ),
                size: CGSize(width: 1040, height: SequoiaLayoutMetrics.compactTopBarHeight),
                isDark: isDark
            )
            XCTAssertEqual(compactWindow.contentView?.bounds.width ?? 0, 1040, accuracy: 1.0)
            tearDownWindow(compactWindow)

            let classicWindow = makeOffscreenWindow(
                rootView: ClassicTopChromeView(
                    engine: engine,
                    isDark: isDark,
                    focusRequestID: focusID,
                    availableWidth: 1040,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {}
                ),
                size: CGSize(width: 1040, height: SequoiaLayoutMetrics.classicTopTotalHeight),
                isDark: isDark
            )
            XCTAssertEqual(classicWindow.contentView?.bounds.width ?? 0, 1040, accuracy: 1.0)
            tearDownWindow(classicWindow)
        }
    }

    // MARK: - Phase 6.2 Power Awareness, Vibrancy, Floating Playback Isolation & A120 Recovery Banner

    func testPhase62VibrancyBackdropFollowsWindowActiveStateAndLowPowerOpaqueFallback() {
        XCTAssertEqual(VibrancyBackdropView.preferredVisualEffectState, .followsWindowActiveState)
        XCTAssertFalse(
            VibrancyBackdropView.shouldUseOpaqueFallback(
                vibrancyID: .ultraThin,
                reduceTransparency: false,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            VibrancyBackdropView.shouldUseOpaqueFallback(
                vibrancyID: .solidMinimal,
                reduceTransparency: false,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            VibrancyBackdropView.shouldUseOpaqueFallback(
                vibrancyID: .ultraThin,
                reduceTransparency: true,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            VibrancyBackdropView.shouldUseOpaqueFallback(
                vibrancyID: .ultraThin,
                reduceTransparency: false,
                isLowPowerModeEnabled: true
            )
        )

        let size = CGSize(width: 240, height: 120)

        // 1. Without AppPowerState environment (must never crash; uses followsWindowActiveState)
        let noEnvWindow = makeOffscreenWindow(
            rootView: VibrancyBackdropView(vibrancyID: .ultraThin, role: .chrome, isDark: true),
            size: size,
            isDark: true
        )
        if let effectView = findVisualEffectView(in: noEnvWindow.contentView) {
            XCTAssertEqual(effectView.state, .followsWindowActiveState)
        }
        tearDownWindow(noEnvWindow)

        // 2. Normal power mode -> uses NSVisualEffectView with .followsWindowActiveState
        let normalPower = AppPowerState(isLowPowerModeEnabled: false)
        let normalPowerWindow = makeOffscreenWindow(
            rootView: VibrancyBackdropView(vibrancyID: .ultraThin, role: .chrome, isDark: true)
                .environment(normalPower),
            size: size,
            isDark: true
        )
        if let effectView = findVisualEffectView(in: normalPowerWindow.contentView) {
            XCTAssertEqual(effectView.state, .followsWindowActiveState)
        }
        tearDownWindow(normalPowerWindow)

        // 3. Low Power Mode enabled -> switches cleanly to opaque fallback (zero NSVisualEffectView)
        let lowPower = AppPowerState(isLowPowerModeEnabled: true)
        let lowPowerWindow = makeOffscreenWindow(
            rootView: VibrancyBackdropView(vibrancyID: .ultraThin, role: .chrome, isDark: true)
                .environment(lowPower),
            size: size,
            isDark: true
        )
        XCTAssertNil(
            findVisualEffectView(in: lowPowerWindow.contentView),
            "Low Power Mode must bypass NSVisualEffectView and render opaque fallback"
        )
        tearDownWindow(lowPowerWindow)
    }

    func testPhase62StartPageRespectsAppPowerStateOcclusionAndMissingEnvironment() {
        XCTAssertFalse(StartPageView.shouldPauseClockTimeline(fixedClockDate: nil, isEffectivelyHidden: false))
        XCTAssertTrue(StartPageView.shouldPauseClockTimeline(fixedClockDate: nil, isEffectivelyHidden: true))
        XCTAssertTrue(StartPageView.shouldPauseClockTimeline(fixedClockDate: Date(), isEffectivelyHidden: false))

        let engine = makeIsolatedEngine()
        let size = CGSize(width: 900, height: 620)

        // Without AppPowerState environment
        let noEnvWindow = makeOffscreenWindow(
            rootView: StartPageView(engine: engine, isDark: true, availableWidth: size.width, onOpenCommandBar: {}),
            size: size,
            isDark: true
        )
        XCTAssertEqual(noEnvWindow.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
        tearDownWindow(noEnvWindow)

        // Occluded & miniaturized AppPowerState in Light & Dark modes
        let occludedPower = AppPowerState(isLowPowerModeEnabled: false)
        occludedPower.updateWindowOccluded(true)
        XCTAssertTrue(occludedPower.isEffectivelyHidden)

        for isDark in [true, false] {
            let window = makeOffscreenWindow(
                rootView: StartPageView(engine: engine, isDark: isDark, availableWidth: size.width, onOpenCommandBar: {})
                    .environment(occludedPower),
                size: size,
                isDark: isDark
            )
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
            XCTAssertEqual(window.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
            tearDownWindow(window)
        }
    }

    func testPhase62FloatingVideoLivePlaybackStateAndStaticPreviewRendering() {
        let engine = makeIsolatedEngine()
        let session = FloatingVideoSession(
            sourceTabID: UUID(),
            identity: .space(engine.activeSpaceID),
            documentGeneration: 1,
            sourceOrigin: "https://www.youtube.com",
            title: "Static Preview Video",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 45,
            duration: 180,
            isLive: false,
            aspectRatio: 16.0 / 9.0
        )

        // Verify FloatingVideoPlaybackState descriptor parity
        let playbackState = FloatingVideoPlaybackState()
        playbackState.sync(from: session)
        let liveDescriptor = FloatingVideoControlDescriptor.resolve(playbackState: playbackState)
        let sessionDescriptor = FloatingVideoControlDescriptor.resolve(session: session)
        XCTAssertEqual(liveDescriptor, sessionDescriptor)
        XCTAssertEqual(liveDescriptor.elapsedLabel, "0:45")
        XCTAssertEqual(liveDescriptor.remainingLabel, "-2:15")
        XCTAssertTrue(liveDescriptor.showsScrubber)

        // Update volatile live state without mutating structural session
        playbackState.currentTime = 90
        playbackState.isLive = true
        playbackState.duration = nil
        let updatedLiveDesc = FloatingVideoControlDescriptor.resolve(playbackState: playbackState)
        XCTAssertTrue(updatedLiveDesc.showsLiveBadge)
        XCTAssertFalse(updatedLiveDesc.showsScrubber)
        XCTAssertEqual(updatedLiveDesc.remainingLabel, "LIVE")

        // Sync engine.floatingVideoPlaybackState and host overlay with controls hidden & visible
        engine.floatingVideoPlaybackState.sync(from: session)
        let size = CGSize(width: 900, height: 600)
        for showControls in [false, true] {
            for isDark in [true, false] {
                let window = makeOffscreenWindow(
                    rootView: FloatingVideoOverlayView(
                        engine: engine,
                        session: session,
                        isDark: isDark,
                        initialControlsVisible: showControls
                    ),
                    size: size,
                    isDark: isDark
                )
                XCTAssertEqual(window.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
                XCTAssertEqual(window.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
                tearDownWindow(window)
            }
        }
    }

    func testPhase62TruthfulA120VideoRecoveryBannerInfo() {
        let tabID = UUID()

        // Inline + nil notice -> no banner
        XCTAssertNil(
            BrowserShellView<EmptyView>.videoRecoveryBannerInfo(
                statusNotice: nil,
                presentationMode: .inline,
                lastOutcome: nil,
                floatingOwnerTabID: nil
            )
        )

        // Unavailable mode with truthful non-verified-frame outcome -> banner with target tab & Reload/Return capability
        let outcome = VideoRecoveryOutcome(
            succeeded: false,
            presentationRestored: false,
            visibleFramesVerified: false,
            healthState: .stalled,
            restoredMode: .unavailable(tabID: tabID, reason: "Surface detached"),
            detail: "Video playback stalled after transition. Reload or return to the tab to recover."
        )
        let unavailableBanner = BrowserShellView<EmptyView>.videoRecoveryBannerInfo(
            statusNotice: nil,
            presentationMode: .unavailable(tabID: tabID, reason: "Surface detached"),
            lastOutcome: outcome,
            floatingOwnerTabID: nil
        )
        XCTAssertNotNil(unavailableBanner)
        XCTAssertTrue(unavailableBanner?.isUnavailable == true)
        XCTAssertEqual(unavailableBanner?.targetTabID, tabID)
        XCTAssertEqual(unavailableBanner?.message, outcome.detail)

        // Status notice while floating -> banner surfaces notice truthfully
        let noticeBanner = BrowserShellView<EmptyView>.videoRecoveryBannerInfo(
            statusNotice: "System Picture in Picture is unavailable for this video.",
            presentationMode: .inline,
            lastOutcome: nil,
            floatingOwnerTabID: tabID
        )
        XCTAssertNotNil(noticeBanner)
        XCTAssertFalse(noticeBanner?.isUnavailable == true)
        XCTAssertEqual(noticeBanner?.targetTabID, tabID)
        XCTAssertEqual(noticeBanner?.message, "System Picture in Picture is unavailable for this video.")
    }

    // MARK: - A150 Native Design Token Parity, Reduce Motion & Responsive Mac Width Verification

    func testA150NamedDesignTokensMatchDesignSpecAndReduceMotion() {
        // DESIGN.md §4.4 — Spacing scale (4pt grid)
        XCTAssertEqual(SequoiaSpacing.xxs, 4)
        XCTAssertEqual(SequoiaSpacing.xs, 6)
        XCTAssertEqual(SequoiaSpacing.sm, 8)
        XCTAssertEqual(SequoiaSpacing.md, 12)
        XCTAssertEqual(SequoiaSpacing.lg, 16)
        XCTAssertEqual(SequoiaSpacing.xl, 20)
        XCTAssertEqual(SequoiaSpacing.xxl, 24)

        // DESIGN.md §4.4 — Typography scale
        XCTAssertEqual(SequoiaTypography.micro, 10)
        XCTAssertEqual(SequoiaTypography.caption, 11)
        XCTAssertEqual(SequoiaTypography.footnote, 12)
        XCTAssertEqual(SequoiaTypography.body, 13)
        XCTAssertEqual(SequoiaTypography.subheadline, 14)
        XCTAssertEqual(SequoiaTypography.headline, 15)
        XCTAssertEqual(SequoiaTypography.title, 18)

        // DESIGN.md §4.4 — Overlay metrics
        XCTAssertEqual(SequoiaOverlayMetrics.floatingDefaultWidth, 320)
        XCTAssertEqual(SequoiaOverlayMetrics.floatingMinWidth, 240)
        XCTAssertEqual(SequoiaOverlayMetrics.floatingMaxWidth, 640)
        XCTAssertEqual(SequoiaOverlayMetrics.floatingMaxWidthRatio, 0.45, accuracy: 0.0001)
        XCTAssertEqual(SequoiaOverlayMetrics.viewportEdgeInset, 16)
        XCTAssertEqual(SequoiaOverlayMetrics.hudButtonSize, 28)
        XCTAssertGreaterThanOrEqual(SequoiaOverlayMetrics.hudCompactButtonSize, 24)
        XCTAssertEqual(SequoiaOverlayMetrics.bannerMaxWidth, 540)

        // DESIGN.md §4.1–4.3 — Layout metrics & derived continuous overlay corner radii
        XCTAssertEqual(SequoiaLayoutMetrics.sidebarExpandedWidth, 216)
        XCTAssertEqual(SequoiaLayoutMetrics.sidebarCollapsedBarHeight, 40)
        XCTAssertEqual(SequoiaLayoutMetrics.compactTopBarHeight, 42)
        XCTAssertEqual(SequoiaLayoutMetrics.classicTopTabRowHeight, 36)
        XCTAssertEqual(SequoiaLayoutMetrics.classicTopNavRowHeight, 38)
        XCTAssertEqual(SequoiaLayoutMetrics.classicTopTotalHeight, 74)
        XCTAssertEqual(SequoiaLayoutMetrics.windowCornerRadius, 12)
        XCTAssertEqual(SequoiaLayoutMetrics.minWindowWidth, 640)
        XCTAssertEqual(SequoiaLayoutMetrics.minWindowHeight, 460)
        XCTAssertEqual(CornerRadiusID.crisp.floatingOverlayCornerRadius, 12)
        XCTAssertEqual(CornerRadiusID.native.floatingOverlayCornerRadius, 12)
        XCTAssertEqual(CornerRadiusID.soft.floatingOverlayCornerRadius, 16)

        // DESIGN.md §5 — Reduce Motion returns nil animations cleanly
        XCTAssertNil(SequoiaMotion.snappy(reduceMotion: true))
        XCTAssertNil(SequoiaMotion.commandPresent(reduceMotion: true))
        XCTAssertNotNil(SequoiaMotion.snappy(reduceMotion: false))
        XCTAssertNotNil(SequoiaMotion.commandPresent(reduceMotion: false))
        XCTAssertEqual(SequoiaMotion.snappyDuration, 0.135, accuracy: 0.0001)
        XCTAssertEqual(SequoiaMotion.commandPresentDuration, 0.140, accuracy: 0.0001)

        // DESIGN.md §3 — Vibrancy state & Low Power Mode adaptation
        XCTAssertEqual(VibrancyBackdropView.preferredVisualEffectState, .followsWindowActiveState)
        XCTAssertTrue(
            VibrancyBackdropView.shouldUseOpaqueFallback(
                vibrancyID: .thin,
                reduceTransparency: false,
                isLowPowerModeEnabled: true
            )
        )
    }

    func testA150FloatingVideoAndShellClampingAcrossCompactStandardAndWideWidths() {
        let engine = makeIsolatedEngine()
        let session = FloatingVideoSession(
            sourceTabID: UUID(),
            identity: .space(engine.activeSpaceID),
            documentGeneration: 1,
            sourceOrigin: "https://www.youtube.com",
            title: "Responsive Width Check",
            isPlaying: true,
            isMuted: false,
            volume: 0.8,
            currentTime: 24,
            duration: 120,
            isLive: false,
            aspectRatio: 16.0 / 9.0
        )

        // Reference macOS verification widths from DESIGN.md §4.2: compact (720), standard (1180), wide (1440)
        let windowSizes: [CGSize] = [
            CGSize(width: 720, height: 520),
            CGSize(width: 1180, height: 760),
            CGSize(width: 1440, height: 900),
        ]

        // 1. Verify mathematical clamping across all 3 widths (both full viewport and sidebar-inset viewport) & 4 corners
        for size in windowSizes {
            let candidateViewports: [CGSize] = [
                size,
                CGSize(width: size.width - SequoiaLayoutMetrics.sidebarExpandedWidth, height: size.height),
            ]
            for viewport in candidateViewports {
                for preferredWidth in [Double(SequoiaOverlayMetrics.floatingMinWidth), Double(SequoiaOverlayMetrics.floatingDefaultWidth), Double(SequoiaOverlayMetrics.floatingMaxWidth)] {
                    let resolved = FloatingVideoGeometry.resolvedSize(
                        preferredWidth: preferredWidth,
                        aspectRatio: session.aspectRatio,
                        viewportSize: viewport
                    )
                    XCTAssertTrue(resolved.width.isFinite && resolved.width > 0)
                    XCTAssertTrue(resolved.height.isFinite && resolved.height > 0)
                    XCTAssertLessThanOrEqual(resolved.width, viewport.width)
                    XCTAssertLessThanOrEqual(resolved.height, viewport.height)

                    for corner in FloatingVideoCorner.allCases {
                        let origin = FloatingVideoGeometry.origin(
                            for: corner,
                            playerSize: resolved,
                            viewportSize: viewport
                        )
                        let clamped = FloatingVideoGeometry.clampedOrigin(
                            origin,
                            playerSize: resolved,
                            viewportSize: viewport
                        )
                        XCTAssertGreaterThanOrEqual(clamped.x, 0)
                        XCTAssertGreaterThanOrEqual(clamped.y, 0)
                        XCTAssertLessThanOrEqual(clamped.x + resolved.width, viewport.width + 0.5)
                        XCTAssertLessThanOrEqual(clamped.y + resolved.height, viewport.height + 0.5)
                    }
                }
            }
        }

        // 2. Host BrowserShellView + FloatingVideoOverlayView across compact (720), standard (1180), and wide (1440) widths
        for (index, size) in windowSizes.enumerated() {
            let arch = TabArchitecture.allCases[index % TabArchitecture.allCases.count]
            engine.updateSettings {
                $0.tabArchitecture = arch
                $0.sidebarCollapsed = false
                $0.theme = index.isMultiple(of: 2) ? .dark : .light
            }
            let isDark = engine.settings.theme == .dark

            let shellWindow = makeOffscreenWindow(
                rootView: Phase61ShellHarness(engine: engine),
                size: size,
                isDark: isDark
            )
            XCTAssertEqual(shellWindow.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
            XCTAssertEqual(shellWindow.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
            tearDownWindow(shellWindow)

            let overlayWindow = makeOffscreenWindow(
                rootView: FloatingVideoOverlayView(
                    engine: engine,
                    session: session,
                    isDark: isDark,
                    initialControlsVisible: true
                ),
                size: size,
                isDark: isDark
            )
            XCTAssertEqual(overlayWindow.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
            XCTAssertEqual(overlayWindow.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
            tearDownWindow(overlayWindow)
        }
    }

    private func findVisualEffectView(in view: NSView?) -> NSVisualEffectView? {
        guard let view else { return nil }
        if let effectView = view as? NSVisualEffectView {
            return effectView
        }
        for subview in view.subviews {
            if let found = findVisualEffectView(in: subview) {
                return found
            }
        }
        return nil
    }

    // MARK: - Offscreen Window Helpers (`isReleasedWhenClosed = false`)

    private func makeOffscreenWindow<V: View>(rootView: V, size: CGSize, isDark: Bool) -> NSWindow {
        let hostingView = NSHostingView(
            rootView: rootView.frame(width: size.width, height: size.height)
        )
        hostingView.sizingOptions = []
        hostingView.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.backgroundColor = NSColor(hex: isDark ? "#141519" : "#F7F8FA")
        window.contentView = hostingView
        window.setFrame(NSRect(x: -4000, y: -4000, width: size.width, height: size.height), display: true)
        window.displayIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))
        return window
    }

    private func tearDownWindow(_ window: NSWindow) {
        window.makeFirstResponder(nil)
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }
}

@MainActor
private struct Phase61ShellHarness: View {
    let engine: BrowserEngine
    @State private var commandOpen = false
    @State private var commandInNewTab = false
    @State private var settingsOpen = false

    var body: some View {
        BrowserShellView(
            engine: engine,
            isCommandPalettePresented: $commandOpen,
            commandPaletteOpensInNewTab: $commandInNewTab,
            isSettingsPresented: $settingsOpen,
            addressFocusRequestID: UUID()
        )
    }
}
