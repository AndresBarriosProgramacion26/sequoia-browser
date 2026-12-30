import SwiftUI

/// Root native Sequoia Browser shell coordinating all 3 tab architectures
/// (Vertical Sidebar, Compact Top Bar, Classic Top Tabs), Start Page, Command Bar, and Settings Sheet.
///
/// **Zero-Reload Structural Invariant (Contract A):**
/// `WebViewHostView` lives inside ONE single unmoved viewport child of the root `ZStack`—never
/// inside a conditional branch on `tabArchitecture` or `sidebarCollapsed`. Switching between
/// Side Bar, Collapsed Bar, Compact Top, and Classic Top only updates the viewport's leading/top
/// padding insets, keeping the live `WKWebView` attached with zero reloads and intact DOM/scroll/form state.
///
/// **Compositing Invariant (§2.1):**
/// Vibrancy (`NSVisualEffectView`) is applied ONLY to browser chrome and the Start Page.
/// When a live web page is displayed, the viewport uses an opaque surface (`#111216` Dark / `#FFFFFF` Light)
/// behind `WKWebView` with zero stacked blur.
@MainActor
public struct BrowserShellView<ExtraOverlay: View>: View {
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let engine: BrowserEngine
    @Binding public var isCommandPalettePresented: Bool
    @Binding public var commandPaletteOpensInNewTab: Bool
    @Binding public var isSettingsPresented: Bool
    @Binding public var isDownloadsPresented: Bool
    @Binding public var isBookmarksPresented: Bool
    public let musicController: MusicController?
    @Binding public var isMusicPresented: Bool
    public let onToggleMusic: (() -> Void)?
    public let addressFocusRequestID: UUID
    /// Optional frozen date used by deterministic visual snapshot tests.
    public let fixedClockDate: Date?
    public let onBookmarkCurrentTab: (() -> Void)?
    private let extraOverlay: () -> ExtraOverlay

    @State private var dismissedRecoveryBackupURL: URL?
    @State private var dismissedPersistenceError: String?
    @State private var isRetryingStorage = false
    @State private var liveFloatingFrameOverride: CGRect?

    public init(
        engine: BrowserEngine,
        isCommandPalettePresented: Binding<Bool>,
        commandPaletteOpensInNewTab: Binding<Bool>,
        isSettingsPresented: Binding<Bool>,
        isDownloadsPresented: Binding<Bool> = .constant(false),
        isBookmarksPresented: Binding<Bool> = .constant(false),
        musicController: MusicController? = nil,
        isMusicPresented: Binding<Bool> = .constant(false),
        onToggleMusic: (() -> Void)? = nil,
        addressFocusRequestID: UUID,
        fixedClockDate: Date? = nil,
        onBookmarkCurrentTab: (() -> Void)? = nil,
        @ViewBuilder extraOverlay: @escaping () -> ExtraOverlay
    ) {
        self.engine = engine
        self._isCommandPalettePresented = isCommandPalettePresented
        self._commandPaletteOpensInNewTab = commandPaletteOpensInNewTab
        self._isSettingsPresented = isSettingsPresented
        self._isDownloadsPresented = isDownloadsPresented
        self._isBookmarksPresented = isBookmarksPresented
        self.musicController = musicController
        self._isMusicPresented = isMusicPresented
        self.onToggleMusic = onToggleMusic
        self.addressFocusRequestID = addressFocusRequestID
        self.fixedClockDate = fixedClockDate
        self.onBookmarkCurrentTab = onBookmarkCurrentTab
        self.extraOverlay = extraOverlay
    }

    private var settings: BrowserSettings { engine.settings }

    private var isDark: Bool {
        settings.theme.resolvedIsDark(systemColorScheme: systemColorScheme)
    }

    private var theme: SequoiaThemeTokens {
        SequoiaThemeTokens.tokens(isDark: isDark)
    }

    private var viewportLeadingInset: CGFloat {
        switch settings.tabArchitecture {
        case .verticalSidebar:
            return settings.sidebarCollapsed ? 0 : SequoiaLayoutMetrics.sidebarExpandedWidth
        case .compactTop, .classicTop:
            return 0
        }
    }

    private var viewportTopInset: CGFloat {
        switch settings.tabArchitecture {
        case .verticalSidebar:
            return settings.sidebarCollapsed ? SequoiaLayoutMetrics.sidebarCollapsedBarHeight : 0
        case .compactTop:
            return SequoiaLayoutMetrics.compactTopBarHeight
        case .classicTop:
            return SequoiaLayoutMetrics.classicTopTotalHeight
        }
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                // 1. SINGLE UNMOVED VIEWPORT SLOT (NEVER branched on tabArchitecture)
                viewportContainer(
                    viewportSize: CGSize(
                        width: max(0, proxy.size.width - viewportLeadingInset),
                        height: max(0, proxy.size.height - viewportTopInset)
                    )
                )
                .padding(.leading, viewportLeadingInset)
                .padding(.top, viewportTopInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // 2. ACTIVE CHROME BAR / SIDEBAR OVERLAY
                activeChromeOverlay(availableWidth: proxy.size.width)

                // 3. OPTIONAL EXTENSIBLE OVERLAY SLOT (Phase 3 Find bar / Downloads popover)
                extraOverlay()
                    .padding(.leading, viewportLeadingInset)
                    .padding(.top, viewportTopInset)

                // 3.5. DOWNLOADS & BOOKMARKS FROSTED POPOVERS (Phase 3)
                if isDownloadsPresented {
                    DownloadsPopoverView(
                        engine: engine,
                        isDark: isDark,
                        onDismiss: {
                            isDownloadsPresented = false
                        }
                    )
                    .transition(.opacity)
                    .zIndex(35)
                }

                if isBookmarksPresented {
                    BookmarksPopoverView(
                        engine: engine,
                        isDark: isDark,
                        onDismiss: {
                            isBookmarksPresented = false
                        }
                    )
                    .transition(.opacity)
                    .zIndex(36)
                }

                // 4. SPOTLIGHT COMMAND BAR (⌘K)
                if isCommandPalettePresented {
                    CommandPaletteView(
                        engine: engine,
                        isDark: isDark,
                        openInNewTab: commandPaletteOpensInNewTab,
                        onDismiss: {
                            isCommandPalettePresented = false
                            commandPaletteOpensInNewTab = false
                        },
                        onOpenSettings: {
                            isCommandPalettePresented = false
                            isSettingsPresented = true
                        },
                        onNewTab: {
                            engine.openNewTab()
                        },
                        onBookmarkCurrentTab: onBookmarkCurrentTab ?? {
                            engine.toggleBookmarkForCurrentTab()
                        },
                        onToggleMusic: commandOpenMusicAction
                    )
                    .transition(.opacity)
                    .zIndex(40)
                }

                // 4.5. FROSTED MUSIC PLAYER POPOVER (⇧⌘M)
                if isMusicPresented, let musicController {
                    MusicPlayerPopoverView(
                        music: musicController,
                        settings: settings,
                        isDark: isDark,
                        onDismiss: {
                            isMusicPresented = false
                        }
                    )
                    .transition(.opacity)
                    .zIndex(45)
                }

                // 4.8. CAMERA & MICROPHONE PERMISSION PROMPT (A94)
                if let mediaPrompt = engine.pendingMediaPermissionPrompt {
                    MediaPermissionPromptSheetView(
                        prompt: mediaPrompt,
                        activeSpaceName: engine.activeSpace.name,
                        settings: settings,
                        isDark: isDark,
                        onDecision: { decision in
                            engine.resolveMediaPermissionPrompt(decision: decision)
                        }
                    )
                    .transition(.opacity)
                    .zIndex(48)
                }

                // 5. SETTINGS SHEET (⌘,)
                if isSettingsPresented {
                    BrowserSettingsSheetView(
                        engine: engine,
                        isDark: isDark,
                        onDismiss: {
                            isSettingsPresented = false
                        }
                    )
                    .transition(.opacity)
                    .zIndex(50)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(
            WindowChromeConfigurator(
                themePreference: settings.theme,
                isElementFullscreenActive: engine.isAnyWebViewInElementFullscreen
            )
        )
        .preferredColorScheme(settings.theme.preferredColorScheme)
        .frame(
            minWidth: SequoiaLayoutMetrics.minWindowWidth,
            minHeight: SequoiaLayoutMetrics.minWindowHeight
        )
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: settings.tabArchitecture)
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: settings.sidebarCollapsed)
        .animation(SequoiaMotion.commandPresent(reduceMotion: reduceMotion), value: isCommandPalettePresented)
        .animation(SequoiaMotion.commandPresent(reduceMotion: reduceMotion), value: isSettingsPresented)
        .animation(SequoiaMotion.commandPresent(reduceMotion: reduceMotion), value: isDownloadsPresented)
        .animation(SequoiaMotion.commandPresent(reduceMotion: reduceMotion), value: isBookmarksPresented)
        .animation(SequoiaMotion.commandPresent(reduceMotion: reduceMotion), value: isMusicPresented)
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: engine.findState.isPresented)
        .onChange(of: engine.floatingVideoPresentation?.sourceTabID) { _, _ in
            liveFloatingFrameOverride = nil
        }
        .alert(
            engine.pendingUnsavedWorkPrompt?.title ?? "Leave this page?",
            isPresented: Binding(
                get: { engine.pendingUnsavedWorkPrompt != nil },
                set: { presented in
                    if !presented {
                        engine.cancelPendingUnsavedWorkAction()
                    }
                }
            )
        ) {
            Button("Stay on Page", role: .cancel) {
                engine.cancelPendingUnsavedWorkAction()
            }
            Button("Leave Page", role: .destructive) {
                engine.confirmPendingUnsavedWorkAction()
            }
        } message: {
            Text(engine.pendingUnsavedWorkPrompt?.message ?? "Changes you made may not be saved.")
        }
        .alert(
            "Share Pin Across Spaces?",
            isPresented: Binding(
                get: { engine.pendingSharePinConfirmationTabID != nil },
                set: { presented in
                    if !presented {
                        engine.cancelPendingSharePinAcrossSpaces()
                    }
                }
            )
        ) {
            Button("Cancel", role: .cancel) {
                engine.cancelPendingSharePinAcrossSpaces()
            }
            Button("Share Across Spaces") {
                engine.confirmPendingSharePinAcrossSpaces()
            }
        } message: {
            let spaceNames = engine.spaces.map(\.name).joined(separator: ", ")
            Text("Sharing this pin adds an independent shortcut across \(spaceNames.isEmpty ? "all normal Spaces" : "\(spaceNames) Spaces"). Each Space keeps its own isolated cookies and sessions.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sequoia.browserShell")
    }

    // MARK: - Single Unmoved Viewport Container

    internal static func shouldShowUnloadedTabCard(
        for tab: BrowserTab,
        hasActiveWebView: Bool
    ) -> Bool {
        !tab.isStartPage && tab.isPendingLazyLoad && !hasActiveWebView
    }

    internal static func shouldShowProtectionDecisionCard(
        for shieldState: ActiveTabShieldState
    ) -> Bool {
        shieldState.isAwaitingInitialProtectionDecision
    }

    private func viewportContainer(viewportSize: CGSize) -> some View {
        let shieldState = engine.activeTabShieldState()
        let showProtectionDecisionCard = Self.shouldShowProtectionDecisionCard(for: shieldState)
        let showUnloadedCard = !showProtectionDecisionCard && Self.shouldShowUnloadedTabCard(
            for: engine.activeTab,
            hasActiveWebView: engine.activeWebView != nil
        )
        let isActiveWebViewVisible = !engine.activeTab.isStartPage && !showUnloadedCard && !showProtectionDecisionCard
        let floatingCornerRadius = settings.cornerRadiusID.floatingOverlayCornerRadius
        let resolvedFloatingFrame: CGRect? = {
            // A127 Hotspot #3: Observe structural `floatingVideoPresentation` only — never 1 Hz playback progress!
            guard let floatingSession = engine.floatingVideoPresentation,
                  engine.floatingVideoWebView != nil,
                  viewportSize.width > 0,
                  viewportSize.height > 0
            else {
                return nil
            }
            if let override = liveFloatingFrameOverride {
                let clampedSize = FloatingVideoGeometry.resolvedSize(
                    preferredWidth: override.width,
                    aspectRatio: floatingSession.aspectRatio,
                    viewportSize: viewportSize
                )
                let clampedOrigin = FloatingVideoGeometry.clampedOrigin(
                    override.origin,
                    playerSize: clampedSize,
                    viewportSize: viewportSize
                )
                return CGRect(origin: clampedOrigin, size: clampedSize)
            }
            let videoSettings = settings.floatingVideo
            let corner = videoSettings.rememberSizeAndPosition ? videoSettings.preferredCorner : .bottomRight
            let preferredWidth = videoSettings.rememberSizeAndPosition
                ? videoSettings.preferredWidthPt
                : FloatingVideoSettings.defaultWidthPt
            let playerSize = FloatingVideoGeometry.resolvedSize(
                preferredWidth: preferredWidth,
                aspectRatio: floatingSession.aspectRatio,
                viewportSize: viewportSize
            )
            let origin = FloatingVideoGeometry.origin(
                for: corner,
                playerSize: playerSize,
                viewportSize: viewportSize
            )
            return CGRect(origin: origin, size: playerSize)
        }()

        return ZStack(alignment: .top) {
            // 1. BOTTOM LAYER: opaque web surface, Start Page, or Unloaded Tab card
            if !engine.activeTab.isStartPage {
                theme.viewportSurface
                    .ignoresSafeArea()
            }

            if engine.activeTab.isStartPage {
                StartPageView(
                    engine: engine,
                    isDark: isDark,
                    availableWidth: viewportSize.width,
                    fixedClockDate: fixedClockDate,
                    isOverlayPresented: isCommandPalettePresented
                        || isSettingsPresented
                        || isDownloadsPresented
                        || isBookmarksPresented
                        || isMusicPresented
                        || engine.findState.isPresented
                        || engine.pendingMediaPermissionPrompt != nil
                        || showProtectionDecisionCard,
                    onOpenCommandBar: {
                        commandPaletteOpensInNewTab = false
                        isCommandPalettePresented = true
                    },
                    musicController: musicController
                )
            } else if showUnloadedCard {
                unloadedTabCardView
            }

            // 2. MIDDLE LAYER: ONE SINGLE authoritative WebViewStageView (A107/A108/A109/A110)
            // A138/A149: Isolate native WKWebView stage from SwiftUI layout animation transactions.
            WebViewStageView(
                activeWebView: engine.activeWebView,
                isActiveWebViewVisible: isActiveWebViewVisible,
                floatingWebView: engine.floatingVideoWebView,
                floatingFrame: resolvedFloatingFrame,
                floatingCornerRadius: floatingCornerRadius,
                floatingAllowsHitTesting: engine.floatingInteractionMode == .pageControls,
                backgroundPiPWebView: engine.backgroundSystemPiPWebView
            )
            .transaction { $0.animation = nil }
            .accessibilityIdentifier("sequoia.viewport.webViewHost")

            // 3. TOP LAYER: Protection Decision Card, Status Banners, Find Bar, Floating Video Chrome
            if showProtectionDecisionCard {
                protectionDecisionCardView(state: shieldState)
                    .zIndex(15)
            }

            // Status / Recovery Banners (Database recovery, URL rejection, popup blocked, floating notice, process termination, navigation error)
            statusBannersOverlay
                .zIndex(18)

            // Floating Find-in-Page bar positioned at top-right of viewport (never overlaps chrome)
            if engine.findState.isPresented {
                HStack {
                    Spacer(minLength: 0)
                    FindBarView(engine: engine, isDark: isDark)
                }
                .padding(.top, 10)
                .padding(.trailing, 14)
                .transition(.opacity)
                .zIndex(20)
            }

            // Automatic Floating Video Chrome Overlay (NO WebViewHostView, NO .transition(.opacity) steal race — A108)
            // Reads structural `floatingVideoPresentation` only so 1 Hz playback ticks never invalidate BrowserShellView.
            if let floatingSession = engine.floatingVideoPresentation,
               engine.floatingVideoWebView != nil
            {
                FloatingVideoOverlayView(
                    engine: engine,
                    session: floatingSession,
                    isDark: isDark,
                    onFrameChange: { updatedFrame in
                        liveFloatingFrameOverride = updatedFrame
                    }
                )
                .zIndex(25)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Non-intrusive Sequoia protection notice card shown when content blocker compilation failed
    /// before initial navigation so the user explicitly chooses to retry or continue unprotected.
    private func protectionDecisionCardView(state: ActiveTabShieldState) -> some View {
        let radius = settings.cornerRadiusID
        let palette = settings.paletteID.tokens
        let warningColor = Color(hex: isDark ? "#F87171" : "#DC2626")

        return ZStack {
            theme.viewportSurface.opacity(0.92)
                .ignoresSafeArea()

            VStack {
                Spacer(minLength: 24)

                VStack(spacing: 14) {
                    ZStack {
                        radius.innerShape
                            .fill(warningColor.opacity(isDark ? 0.16 : 0.10))
                            .frame(width: 42, height: 42)

                        Image(systemName: "exclamationmark.shield")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(warningColor)
                            .accessibilityHidden(true)
                    }

                    VStack(spacing: 5) {
                        Text("Content Protection Unavailable")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .multilineTextAlignment(.center)

                        if let host = state.host {
                            Text(host)
                                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(theme.textMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Text("\(state.blockerStatus.summaryLabel). Sequoia paused this navigation instead of silently loading without protection.")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 10) {
                        Button {
                            engine.retryPendingProtectedNavigation()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("Retry Protection")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(palette.accentForeground(isDark: isDark))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(radius.innerShape.fill(palette.accent(isDark: isDark)))
                            .contentShape(radius.innerShape)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Retry Protection")
                        .accessibilityIdentifier("sequoia.viewport.protectionDecision.retry")

                        Button {
                            engine.proceedUnprotectedForPendingBlockedNavigation()
                        } label: {
                            Text("Continue Without Protection")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(theme.textPrimary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(radius.innerShape.fill(theme.controlFill.color))
                                .overlay(radius.innerShape.strokeBorder(theme.controlBorder.color, lineWidth: 1))
                                .contentShape(radius.innerShape)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Continue Without Protection")
                        .accessibilityIdentifier("sequoia.viewport.protectionDecision.continue")
                    }
                    .padding(.top, 2)
                }
                .padding(24)
                .frame(maxWidth: 420)
                .background(radius.outerShape.fill(theme.dialogSurface.color))
                .overlay(radius.outerShape.strokeBorder(theme.dialogBorder.color, lineWidth: 1))
                .shadow(color: Color.black.opacity(isDark ? 0.38 : 0.14), radius: 18, y: 8)
                .padding(.horizontal, 24)

                Spacer(minLength: 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Content protection decision required")
        .accessibilityIdentifier("sequoia.viewport.protectionDecision")
    }

    /// Minimalist Sequoia card shown when a tab is preserved after site-data clearing without auto-reconnecting (A81).
    private var unloadedTabCardView: some View {
        let radius = settings.cornerRadiusID
        let palette = settings.paletteID.tokens
        let domain = engine.activeDisplayDomain

        return VStack {
            Spacer(minLength: 24)

            VStack(spacing: 14) {
                ZStack {
                    radius.innerShape
                        .fill(palette.accentSoft(isDark: isDark))
                        .frame(width: 40, height: 40)

                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(palette.accent(isDark: isDark))
                        .accessibilityHidden(true)
                }

                VStack(spacing: 4) {
                    Text(engine.activeTab.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)

                    if !domain.isEmpty {
                        Text(domain)
                            .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(theme.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Text("This tab was unloaded to keep your site data cleared without automatically reconnecting.")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        engine.reload()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Reload Page")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(palette.accentForeground(isDark: isDark))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(radius.innerShape.fill(palette.accent(isDark: isDark)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reload Page")
                    .accessibilityIdentifier("sequoia.viewport.unloadedTab.reload")

                    Button {
                        engine.navigate(input: "")
                    } label: {
                        Text("Start Page")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(radius.innerShape.fill(theme.controlFill.color))
                            .overlay(radius.innerShape.strokeBorder(theme.controlBorder.color, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Start Page")
                    .accessibilityIdentifier("sequoia.viewport.unloadedTab.startPage")
                }
                .padding(.top, 2)
            }
            .padding(24)
            .frame(maxWidth: 380)
            .background(radius.outerShape.fill(theme.cardFill.color))
            .overlay(radius.outerShape.strokeBorder(theme.cardBorder.color, lineWidth: 1))
            .padding(.horizontal, 24)

            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Unloaded tab")
        .accessibilityIdentifier("sequoia.viewport.unloadedTab")
    }

    // MARK: - Active Chrome Switcher

    private var chromeOpenMusicAction: (() -> Void)? {
        guard musicController != nil else { return nil }
        return { toggleMusicPlayer() }
    }

    private var commandOpenMusicAction: (() -> Void)? {
        if musicController != nil {
            return { toggleMusicPlayer() }
        }
        return onToggleMusic
    }

    @ViewBuilder
    private func activeChromeOverlay(availableWidth: CGFloat) -> some View {
        switch settings.tabArchitecture {
        case .verticalSidebar:
            VerticalSidebarChromeView(
                engine: engine,
                isDark: isDark,
                focusRequestID: addressFocusRequestID,
                onNewTab: handleNewTabAction,
                onOpenCommandBar: openCommandPaletteInPlace,
                onOpenSettings: openSettingsSheet,
                onOpenDownloads: openDownloadsPopover,
                musicController: musicController,
                onOpenMusic: chromeOpenMusicAction
            )

        case .compactTop:
            CompactTopChromeView(
                engine: engine,
                isDark: isDark,
                focusRequestID: addressFocusRequestID,
                availableWidth: availableWidth,
                onNewTab: handleNewTabAction,
                onOpenCommandBar: openCommandPaletteInPlace,
                onOpenSettings: openSettingsSheet,
                onOpenDownloads: openDownloadsPopover,
                musicController: musicController,
                onOpenMusic: chromeOpenMusicAction
            )

        case .classicTop:
            ClassicTopChromeView(
                engine: engine,
                isDark: isDark,
                focusRequestID: addressFocusRequestID,
                availableWidth: availableWidth,
                onNewTab: handleNewTabAction,
                onOpenCommandBar: openCommandPaletteInPlace,
                onOpenSettings: openSettingsSheet,
                onOpenDownloads: openDownloadsPopover,
                musicController: musicController,
                onOpenMusic: chromeOpenMusicAction
            )
        }
    }

    // MARK: - Status & Recovery Banners

    @ViewBuilder
    private var statusBannersOverlay: some View {
        VStack(spacing: 6) {
            switch engine.storageAvailabilityState {
            case .degradedTemporary(let kind, let reason, let canRetry):
                let restoreProtectionNote: String = {
                    if case .failed = engine.sessionRestoreStatus {
                        return " Your previously saved session on disk is protected and will not be overwritten."
                    }
                    return ""
                }()
                statusBanner(
                    icon: "externaldrive.badge.exclamationmark",
                    iconColor: Color(hex: isDark ? "#F87171" : "#DC2626"),
                    message: "Temporary Session Mode (\(storageFailureLabel(kind))): bookmarks, history, favorites, and open tabs are not being saved to disk.\(restoreProtectionNote) \(reason)",
                    actionTitle: canRetry ? (isRetryingStorage ? "Retrying…" : "Retry Storage") : "OK",
                    isProminent: canRetry
                ) {
                    guard canRetry, !isRetryingStorage else { return }
                    isRetryingStorage = true
                    Task { @MainActor in
                        await engine.retryStorageInitialization()
                        isRetryingStorage = false
                    }
                }
                .accessibilityIdentifier("sequoia.banner.storageDegraded")

            case .recovered(let recovery):
                if dismissedRecoveryBackupURL != recovery.corruptBackupURL {
                    statusBanner(
                        icon: "externaldrive.badge.exclamationmark",
                        iconColor: Color(hex: isDark ? "#FB923C" : "#EA580C"),
                        message: "Database recovery active: previous file preserved at \(recovery.corruptBackupURL.lastPathComponent).",
                        actionTitle: "Dismiss",
                        isProminent: false
                    ) {
                        dismissedRecoveryBackupURL = recovery.corruptBackupURL
                    }
                    .accessibilityIdentifier("sequoia.banner.databaseRecovery")
                }

            case .initializing, .ready:
                if let recovery = engine.databaseRecoveryNotice,
                   dismissedRecoveryBackupURL != recovery.corruptBackupURL
                {
                    statusBanner(
                        icon: "externaldrive.badge.exclamationmark",
                        iconColor: Color(hex: isDark ? "#FB923C" : "#EA580C"),
                        message: "Database recovery active: previous file preserved at \(recovery.corruptBackupURL.lastPathComponent).",
                        actionTitle: "Dismiss",
                        isProminent: false
                    ) {
                        dismissedRecoveryBackupURL = recovery.corruptBackupURL
                    }
                    .accessibilityIdentifier("sequoia.banner.databaseRecovery")
                }
            }

            // A69/A70: Surface session restore failure whenever not already covered by degradedTemporary.
            if case .failed = engine.sessionRestoreStatus,
               case .degradedTemporary = engine.storageAvailabilityState
            {
                // Already communicated cleanly in the degraded storage banner above.
            } else if case .failed(_, let restoreReason) = engine.sessionRestoreStatus {
                statusBanner(
                    icon: "exclamationmark.arrow.trianglehead.counterclockwise",
                    iconColor: Color(hex: isDark ? "#F87171" : "#DC2626"),
                    message: "Previous session restore failed (\(restoreReason)). Your saved session on disk is protected from being overwritten.",
                    actionTitle: isRetryingStorage ? "Retrying…" : "Retry Restore",
                    isProminent: true
                ) {
                    guard !isRetryingStorage else { return }
                    isRetryingStorage = true
                    Task { @MainActor in
                        await engine.retryStorageInitialization()
                        isRetryingStorage = false
                    }
                }
                .accessibilityIdentifier("sequoia.banner.sessionRestoreFailed")
            }

            if let persistenceError = engine.lastPersistenceError,
               dismissedPersistenceError != persistenceError
            {
                statusBanner(
                    icon: "exclamationmark.triangle.fill",
                    iconColor: Color(hex: isDark ? "#FB923C" : "#EA580C"),
                    message: "Local save issue: \(persistenceError)",
                    actionTitle: "Dismiss",
                    isProminent: false
                ) {
                    dismissedPersistenceError = persistenceError
                }
                .accessibilityIdentifier("sequoia.banner.persistenceError")
            }

            if let rejection = engine.lastRejectionNotice {
                statusBanner(
                    icon: "hand.raised.fill",
                    iconColor: Color(hex: isDark ? "#FB923C" : "#EA580C"),
                    message: rejection.userMessage,
                    actionTitle: "Dismiss",
                    isProminent: false
                ) {
                    engine.lastRejectionNotice = nil
                }
                .accessibilityIdentifier("sequoia.banner.rejection")
            }

            if let popupNotice = engine.lastPopupBlockedNotice {
                statusBanner(
                    icon: "rectangle.badge.xmark",
                    iconColor: Color(hex: isDark ? "#FB923C" : "#EA580C"),
                    message: popupNotice,
                    actionTitle: "Dismiss",
                    isProminent: false
                ) {
                    engine.lastPopupBlockedNotice = nil
                }
                .accessibilityIdentifier("sequoia.banner.popupBlocked")
            }

            if let recoveryBanner = Self.videoRecoveryBannerInfo(
                statusNotice: engine.floatingVideoStatusNotice,
                presentationMode: engine.videoPresentationMode,
                lastOutcome: engine.lastVideoRecoveryOutcome,
                floatingOwnerTabID: engine.floatingVideoPresentation?.sourceTabID
            ) {
                videoRecoveryBannerView(recoveryBanner)
            }

            if engine.activeTab.isWebContentTerminated {
                statusBanner(
                    icon: "exclamationmark.triangle.fill",
                    iconColor: Color(hex: isDark ? "#F87171" : "#DC2626"),
                    message: "Web content process terminated. Reload manually to recover (forms are not resubmitted automatically).",
                    actionTitle: "Reload Page",
                    isProminent: true
                ) {
                    engine.reload()
                }
                .accessibilityIdentifier("sequoia.banner.terminated")
            } else if let error = engine.activeTab.lastError {
                statusBanner(
                    icon: error.isCertificateError ? "lock.slash.fill" : "wifi.exclamationmark",
                    iconColor: Color(hex: isDark ? "#F87171" : "#DC2626"),
                    message: error.message,
                    actionTitle: "Retry",
                    isProminent: false
                ) {
                    engine.retryFailedNavigation()
                }
                .accessibilityIdentifier("sequoia.banner.navigationError")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    // MARK: - A120 Truthful Video Recovery Banner

    public struct VideoRecoveryBannerDescriptor: Sendable, Equatable {
        public let message: String
        public let targetTabID: UUID?
        public let isUnavailable: Bool

        public init(message: String, targetTabID: UUID?, isUnavailable: Bool) {
            self.message = message
            self.targetTabID = targetTabID
            self.isUnavailable = isUnavailable
        }
    }

    internal static func videoRecoveryBannerInfo(
        statusNotice: String?,
        presentationMode: VideoPresentationMode,
        lastOutcome: VideoRecoveryOutcome?,
        floatingOwnerTabID: UUID?
    ) -> VideoRecoveryBannerDescriptor? {
        if case .unavailable(let tabID, let reason) = presentationMode {
            let trimmedNotice = statusNotice?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackDetail: String
            if let outcome = lastOutcome, !outcome.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fallbackDetail = outcome.detail
            } else {
                fallbackDetail = "Video playback could not be restored (\(reason))."
            }
            let message = trimmedNotice.isEmpty ? fallbackDetail : trimmedNotice
            return VideoRecoveryBannerDescriptor(
                message: message,
                targetTabID: tabID,
                isUnavailable: true
            )
        }
        if let notice = statusNotice, !notice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return VideoRecoveryBannerDescriptor(
                message: notice,
                targetTabID: floatingOwnerTabID ?? presentationMode.ownerTabID,
                isUnavailable: false
            )
        }
        return nil
    }

    private func videoRecoveryBannerView(_ descriptor: VideoRecoveryBannerDescriptor) -> some View {
        let radius = settings.cornerRadiusID
        let palette = settings.paletteID.tokens
        let iconColor = descriptor.isUnavailable
            ? Color(hex: isDark ? "#FB923C" : "#EA580C")
            : palette.accent(isDark: isDark)

        return HStack(spacing: SequoiaSpacing.sm) {
            Image(systemName: descriptor.isUnavailable ? "exclamationmark.triangle.fill" : "pip.enter")
                .font(.system(size: SequoiaTypography.footnote, weight: .semibold))
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text(descriptor.message)
                .font(.system(size: SequoiaTypography.footnote, weight: .medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: SequoiaSpacing.sm)

            HStack(spacing: SequoiaSpacing.xs) {
                Button("Return to Tab") {
                    if engine.floatingVideoPresentation != nil {
                        engine.returnToFloatingVideoSourceTab()
                    } else if let targetTabID = descriptor.targetTabID {
                        engine.selectTab(id: targetTabID)
                    }
                    engine.dismissFloatingVideoStatusNotice()
                }
                .buttonStyle(.plain)
                .font(.system(size: SequoiaTypography.caption, weight: .medium))
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, SequoiaSpacing.sm)
                .padding(.vertical, SequoiaSpacing.xs)
                .background(radius.innerShape.fill(theme.controlHoverFill.color))
                .overlay(radius.innerShape.strokeBorder(theme.controlBorder.color, lineWidth: 1))
                .help("Return to the video's source tab")
                .accessibilityLabel("Return to Video Tab")
                .accessibilityIdentifier("sequoia.banner.videoRecovery.returnToTab")

                Button("Reload Tab") {
                    if let targetTabID = descriptor.targetTabID, engine.activeTabID != targetTabID {
                        engine.selectTab(id: targetTabID)
                    }
                    engine.requestReload(hard: false)
                    engine.dismissFloatingVideoStatusNotice()
                }
                .buttonStyle(.plain)
                .font(.system(size: SequoiaTypography.caption, weight: .semibold))
                .foregroundStyle(palette.accentForeground(isDark: isDark))
                .padding(.horizontal, SequoiaSpacing.md)
                .padding(.vertical, SequoiaSpacing.xs)
                .background(radius.innerShape.fill(palette.accent(isDark: isDark)))
                .help("Reload the video tab to restore playback")
                .accessibilityLabel("Reload Video Tab")
                .accessibilityIdentifier("sequoia.banner.videoRecovery.reloadTab")

                Button {
                    engine.dismissFloatingVideoStatusNotice()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: SequoiaTypography.micro, weight: .semibold))
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: SequoiaOverlayMetrics.hudCompactButtonSize, height: SequoiaOverlayMetrics.hudCompactButtonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss video recovery notice")
                .accessibilityLabel("Dismiss video recovery notice")
                .accessibilityIdentifier("sequoia.banner.videoRecovery.dismiss")
            }
        }
        .padding(.horizontal, SequoiaSpacing.md)
        .padding(.vertical, SequoiaSpacing.sm)
        .frame(maxWidth: SequoiaOverlayMetrics.bannerMaxWidth)
        .background(radius.outerShape.fill(theme.dialogSurface.color))
        .overlay(radius.outerShape.strokeBorder(theme.dialogBorder.color, lineWidth: 1))
        .shadow(color: Color.black.opacity(isDark ? 0.35 : 0.12), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sequoia.banner.floatingVideoNotice")
    }

    private func statusBanner(
        icon: String,
        iconColor: Color,
        message: String,
        actionTitle: String,
        isProminent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let radius = settings.cornerRadiusID
        let palette = settings.paletteID.tokens

        return HStack(spacing: SequoiaSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: SequoiaTypography.footnote, weight: .semibold))
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: SequoiaTypography.footnote, weight: .medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(2)

            Spacer(minLength: SequoiaSpacing.sm)

            Button(actionTitle, action: action)
                .buttonStyle(.plain)
                .font(.system(size: SequoiaTypography.caption, weight: .semibold))
                .foregroundStyle(
                    isProminent ? palette.accentForeground(isDark: isDark) : theme.textPrimary
                )
                .padding(.horizontal, SequoiaSpacing.md)
                .padding(.vertical, SequoiaSpacing.xs)
                .background(
                    radius.innerShape.fill(
                        isProminent ? palette.accent(isDark: isDark) : theme.controlHoverFill.color
                    )
                )
                .overlay(
                    radius.innerShape.strokeBorder(
                        isProminent ? Color.clear : theme.controlBorder.color,
                        lineWidth: 1
                    )
                )
                .help(actionTitle)
                .accessibilityLabel(actionTitle)
        }
        .padding(.horizontal, SequoiaSpacing.md)
        .padding(.vertical, SequoiaSpacing.sm)
        .frame(maxWidth: SequoiaOverlayMetrics.bannerMaxWidth)
        .background(
            radius.outerShape.fill(theme.dialogSurface.color)
        )
        .overlay(
            radius.outerShape.strokeBorder(theme.dialogBorder.color, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(isDark ? 0.35 : 0.12), radius: 10, y: 4)
    }

    private func storageFailureLabel(_ kind: DatabaseFailureKind) -> String {
        switch kind {
        case .confirmedCorruption: return "Database Corrupted"
        case .busyOrLocked: return "Database Locked"
        case .permissionOrReadOnly: return "Read-Only Storage"
        case .diskFullOrIO: return "Disk / I/O Error"
        case .migrationOrSchemaFailure: return "Schema Error"
        case .backupFailed: return "Backup Failed"
        case .unknown: return "Storage Unavailable"
        }
    }

    // MARK: - Actions

    private func handleNewTabAction() {
        switch settings.newTabMode {
        case .startPage:
            engine.openNewTab()
        case .commandBar:
            commandPaletteOpensInNewTab = true
            isSettingsPresented = false
            isDownloadsPresented = false
            isBookmarksPresented = false
            isMusicPresented = false
            isCommandPalettePresented = true
        }
    }

    private func openCommandPaletteInPlace() {
        commandPaletteOpensInNewTab = false
        isSettingsPresented = false
        isDownloadsPresented = false
        isBookmarksPresented = false
        isMusicPresented = false
        isCommandPalettePresented = true
    }

    private func openSettingsSheet() {
        isCommandPalettePresented = false
        isDownloadsPresented = false
        isBookmarksPresented = false
        isMusicPresented = false
        isSettingsPresented = true
    }

    private func openDownloadsPopover() {
        isCommandPalettePresented = false
        isSettingsPresented = false
        isBookmarksPresented = false
        isMusicPresented = false
        isDownloadsPresented.toggle()
    }

    private func toggleMusicPlayer() {
        isCommandPalettePresented = false
        isSettingsPresented = false
        isDownloadsPresented = false
        isBookmarksPresented = false
        if let onToggleMusic {
            onToggleMusic()
        } else {
            isMusicPresented.toggle()
        }
    }
}

public extension BrowserShellView where ExtraOverlay == EmptyView {
    init(
        engine: BrowserEngine,
        isCommandPalettePresented: Binding<Bool>,
        commandPaletteOpensInNewTab: Binding<Bool>,
        isSettingsPresented: Binding<Bool>,
        isDownloadsPresented: Binding<Bool> = .constant(false),
        isBookmarksPresented: Binding<Bool> = .constant(false),
        musicController: MusicController? = nil,
        isMusicPresented: Binding<Bool> = .constant(false),
        onToggleMusic: (() -> Void)? = nil,
        addressFocusRequestID: UUID,
        fixedClockDate: Date? = nil,
        onBookmarkCurrentTab: (() -> Void)? = nil
    ) {
        self.init(
            engine: engine,
            isCommandPalettePresented: isCommandPalettePresented,
            commandPaletteOpensInNewTab: commandPaletteOpensInNewTab,
            isSettingsPresented: isSettingsPresented,
            isDownloadsPresented: isDownloadsPresented,
            isBookmarksPresented: isBookmarksPresented,
            musicController: musicController,
            isMusicPresented: isMusicPresented,
            onToggleMusic: onToggleMusic,
            addressFocusRequestID: addressFocusRequestID,
            fixedClockDate: fixedClockDate,
            onBookmarkCurrentTab: onBookmarkCurrentTab,
            extraOverlay: { EmptyView() }
        )
    }
}

// MARK: - Phase 6.1 Camera & Microphone Permission Prompt Overlay (A94)

public enum MediaPermissionAccessibilityID {
    public static let prompt = "sequoia.mediaPermission.prompt"
    public static let deny = "sequoia.mediaPermission.deny"
    public static let allowOnce = "sequoia.mediaPermission.allowOnce"
    public static let allowSite = "sequoia.mediaPermission.allowSite"
}

@MainActor
public struct MediaPermissionPromptSheetView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public let prompt: PendingMediaPermissionPrompt
    public let activeSpaceName: String
    public let settings: BrowserSettings
    public let isDark: Bool
    public let onDecision: (SitePermissionDecision) -> Void

    public init(
        prompt: PendingMediaPermissionPrompt,
        activeSpaceName: String,
        settings: BrowserSettings,
        isDark: Bool,
        onDecision: @escaping (SitePermissionDecision) -> Void
    ) {
        self.prompt = prompt
        self.activeSpaceName = activeSpaceName
        self.settings = settings
        self.isDark = isDark
        self.onDecision = onDecision
    }

    private var radius: CornerRadiusID { settings.cornerRadiusID }
    private var palette: SequoiaPaletteTokens { settings.paletteID.tokens }
    private var theme: SequoiaThemeTokens { SequoiaThemeTokens.tokens(isDark: isDark) }
    private var accentColor: Color { palette.accent(isDark: isDark) }
    private var accentForeground: Color { palette.accentForeground(isDark: isDark) }
    private var isHighContrast: Bool { colorSchemeContrast == .increased }

    public var body: some View {
        let dialogShape = RoundedRectangle(cornerRadius: radius.dialogCornerRadius, style: .continuous)
        let privatePurple = Color(hex: isDark ? "#C084FC" : "#7E22CE")

        ZStack {
            theme.dialogBackdrop.color
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    onDecision(.deny)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: SequoiaSpacing.md) {
                HStack(alignment: .top, spacing: SequoiaSpacing.md) {
                    ZStack {
                        radius.innerShape
                            .fill(palette.accentSoft(isDark: isDark))
                            .frame(width: 38, height: 38)

                        resourceIcon
                            .foregroundStyle(accentColor)
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: SequoiaSpacing.xxs) {
                        Text("Allow \(prompt.origin) to use your \(prompt.resource.displayName)?")
                            .font(.system(size: SequoiaTypography.subheadline, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(prompt.origin)
                            .font(.system(size: SequoiaTypography.caption, weight: .regular, design: .monospaced))
                            .foregroundStyle(theme.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                HStack(spacing: SequoiaSpacing.xs) {
                    Image(systemName: prompt.isPrivate ? "eye.slash.fill" : "circle.fill")
                        .font(.system(size: prompt.isPrivate ? SequoiaTypography.micro : 7, weight: .semibold))
                        .foregroundStyle(prompt.isPrivate ? privatePurple : theme.textSecondary)
                        .accessibilityHidden(true)

                    Text(
                        prompt.isPrivate
                            ? "Private session — temporary only"
                            : "\(activeSpaceName) Space"
                    )
                    .font(.system(size: SequoiaTypography.caption, weight: .medium))
                    .foregroundStyle(prompt.isPrivate ? privatePurple : theme.textSecondary)
                }
                .padding(.horizontal, SequoiaSpacing.sm)
                .padding(.vertical, SequoiaSpacing.xxs)
                .background(
                    Capsule(style: .continuous)
                        .fill(
                            prompt.isPrivate
                                ? privatePurple.opacity(isDark ? 0.16 : 0.10)
                                : theme.controlFill.color
                        )
                )

                Text(
                    prompt.canPersistSiteChoice
                        ? "You can revoke site permissions anytime in Settings or stop active capture from the address bar."
                        : "Permissions granted in Private Browsing are never saved and expire when this session closes."
                )
                .font(.system(size: SequoiaTypography.caption))
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

                Rectangle()
                    .fill(theme.subtleDivider.color)
                    .frame(height: 1)

                HStack(spacing: SequoiaSpacing.sm) {
                    Button {
                        onDecision(.deny)
                    } label: {
                        Text("Don't Allow")
                            .font(.system(size: SequoiaTypography.footnote, weight: .medium))
                            .foregroundStyle(theme.textPrimary)
                            .padding(.horizontal, SequoiaSpacing.md)
                            .padding(.vertical, SequoiaSpacing.xs)
                            .background(radius.innerShape.fill(theme.controlFill.color))
                            .overlay(radius.innerShape.strokeBorder(theme.controlBorder.color, lineWidth: 1))
                            .contentShape(radius.innerShape)
                    }
                    .buttonStyle(.plain)
                    .help("Deny \(prompt.resource.displayName) access")
                    .accessibilityLabel("Don't Allow \(prompt.resource.displayName)")
                    .accessibilityIdentifier(MediaPermissionAccessibilityID.deny)

                    Spacer(minLength: SequoiaSpacing.xxs)

                    Button {
                        onDecision(.allowOnce)
                    } label: {
                        Text("Allow Once")
                            .font(.system(size: SequoiaTypography.footnote, weight: .semibold))
                            .foregroundStyle(
                                prompt.canPersistSiteChoice ? theme.textPrimary : accentForeground
                            )
                            .padding(.horizontal, SequoiaSpacing.md)
                            .padding(.vertical, SequoiaSpacing.xs)
                            .background(
                                radius.innerShape.fill(
                                    prompt.canPersistSiteChoice ? theme.controlHoverFill.color : accentColor
                                )
                            )
                            .overlay(
                                radius.innerShape.strokeBorder(
                                    prompt.canPersistSiteChoice ? theme.controlBorder.color : Color.clear,
                                    lineWidth: 1
                                )
                            )
                            .contentShape(radius.innerShape)
                    }
                    .buttonStyle(.plain)
                    .help("Allow \(prompt.resource.displayName) for this visit only")
                    .accessibilityLabel("Allow \(prompt.resource.displayName) Once")
                    .accessibilityIdentifier(MediaPermissionAccessibilityID.allowOnce)

                    if prompt.canPersistSiteChoice {
                        Button {
                            onDecision(.allow)
                        } label: {
                            Text("Allow for This Site")
                                .font(.system(size: SequoiaTypography.footnote, weight: .semibold))
                                .foregroundStyle(accentForeground)
                                .padding(.horizontal, SequoiaSpacing.md)
                                .padding(.vertical, SequoiaSpacing.xs)
                                .background(radius.innerShape.fill(accentColor))
                                .contentShape(radius.innerShape)
                        }
                        .buttonStyle(.plain)
                        .help("Remember \(prompt.resource.displayName) permission for this site in \(activeSpaceName)")
                        .accessibilityLabel("Allow \(prompt.resource.displayName) for This Site")
                        .accessibilityIdentifier(MediaPermissionAccessibilityID.allowSite)
                    }
                }
            }
            .padding(SequoiaSpacing.xl)
            .frame(maxWidth: SequoiaOverlayMetrics.modalCardMaxWidth)
            .background(
                ZStack {
                    if reduceTransparency {
                        dialogShape.fill(theme.windowBackground)
                    } else {
                        dialogShape.fill(.ultraThinMaterial)
                        dialogShape.fill(theme.dialogSurface.color)
                    }
                }
            )
            .clipShape(dialogShape)
            .overlay(
                dialogShape.strokeBorder(
                    theme.dialogBorder.color,
                    lineWidth: isHighContrast ? 1.5 : 1
                )
            )
            .shadow(
                color: Color.black.opacity(isDark ? 0.62 : 0.26),
                radius: 32,
                y: 16
            )
            .padding(.horizontal, SequoiaSpacing.lg)
        }
        .onKeyPress(.escape) {
            onDecision(.deny)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Camera and Microphone Permission Request")
        .accessibilityIdentifier(MediaPermissionAccessibilityID.prompt)
    }

    @ViewBuilder
    private var resourceIcon: some View {
        switch prompt.resource {
        case .camera:
            Image(systemName: "video.fill")
                .font(.system(size: 15, weight: .semibold))
        case .microphone:
            Image(systemName: "mic.fill")
                .font(.system(size: 15, weight: .semibold))
        case .cameraAndMicrophone:
            HStack(spacing: 2.5) {
                Image(systemName: "video.fill")
                    .font(.system(size: 12, weight: .semibold))
                Image(systemName: "mic.fill")
                    .font(.system(size: 11.5, weight: .semibold))
            }
        }
    }
}
