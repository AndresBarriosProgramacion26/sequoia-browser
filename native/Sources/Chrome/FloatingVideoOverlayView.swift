import AppKit
import SwiftUI
import WebKit

// MARK: - Canonical Floating Video Accessibility Identifiers

public enum FloatingVideoAccessibilityID {
    public static let container = "sequoia.floatingVideo.container"
    public static let returnToTab = "sequoia.floatingVideo.returnToTab"
    public static let systemPiP = "sequoia.floatingVideo.systemPiP"
    public static let fullscreen = "sequoia.floatingVideo.fullscreen"
    public static let close = "sequoia.floatingVideo.close"
    public static let seekBack = "sequoia.floatingVideo.seekBack"
    public static let playPause = "sequoia.floatingVideo.playPause"
    public static let seekForward = "sequoia.floatingVideo.seekForward"
    public static let mute = "sequoia.floatingVideo.mute"
    public static let volume = "sequoia.floatingVideo.volume"
    public static let scrubber = "sequoia.floatingVideo.scrubber"
    public static let liveBadge = "sequoia.floatingVideo.liveBadge"
    public static let resizeHandle = "sequoia.floatingVideo.resizeHandle"
    public static let interactMode = "sequoia.floatingVideo.interactMode"
}

// MARK: - Pure Testable Floating Video Control Descriptor

public struct FloatingVideoControlDescriptor: Sendable, Equatable {
    public let title: String
    public let isPlaying: Bool
    public let isMuted: Bool
    public let isLive: Bool
    public let canSeek: Bool
    public let showsLiveBadge: Bool
    public let showsScrubber: Bool
    public let elapsedLabel: String
    public let remainingLabel: String
    public let progressFraction: Double
    public let playPauseSymbol: String
    public let muteSymbol: String

    public static func resolve(session: FloatingVideoSession) -> FloatingVideoControlDescriptor {
        resolve(
            title: session.title,
            isPlaying: session.isPlaying,
            isMuted: session.isMuted,
            volume: session.volume,
            currentTime: session.currentTime,
            duration: session.duration,
            isLive: session.isLive,
            canControl: session.canControl
        )
    }

    @MainActor
    public static func resolve(playbackState: FloatingVideoPlaybackState) -> FloatingVideoControlDescriptor {
        resolve(
            title: playbackState.title,
            isPlaying: playbackState.isPlaying,
            isMuted: playbackState.isMuted,
            volume: playbackState.volume,
            currentTime: playbackState.currentTime,
            duration: playbackState.duration,
            isLive: playbackState.isLive,
            canControl: playbackState.canControl
        )
    }

    private static func resolve(
        title rawTitle: String,
        isPlaying: Bool,
        isMuted: Bool,
        volume: Double,
        currentTime: Double,
        duration: Double?,
        isLive: Bool,
        canControl: Bool
    ) -> FloatingVideoControlDescriptor {
        let trimmedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty ? "Playing Video" : trimmedTitle
        let canSeek: Bool = {
            guard canControl, !isLive, let duration else { return false }
            return duration.isFinite && duration > 0
        }()
        let resolvedDuration = duration ?? 0
        let fraction: Double
        if canSeek, resolvedDuration > 0 {
            let clamped = MusicTimeFormatter.clampProgress(currentTime, duration: resolvedDuration)
            fraction = max(0, min(1, clamped / resolvedDuration))
        } else {
            fraction = 0
        }

        let effectiveMuted = isMuted || volume <= 0.001

        return FloatingVideoControlDescriptor(
            title: title,
            isPlaying: isPlaying,
            isMuted: effectiveMuted,
            isLive: isLive,
            canSeek: canSeek,
            showsLiveBadge: isLive,
            showsScrubber: canSeek,
            elapsedLabel: MusicTimeFormatter.formatDuration(currentTime),
            remainingLabel: MusicTimeFormatter.formatRemaining(
                current: currentTime,
                duration: duration,
                isLive: isLive
            ),
            progressFraction: fraction,
            playPauseSymbol: isPlaying ? "pause.fill" : "play.fill",
            muteSymbol: effectiveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        )
    }
}

// MARK: - Native Sequoia Floating Video Player Overlay

/// Native Arc-inspired floating video player docked inside the active browser content viewport.
/// Preserves the live `WKWebView` with zero focus theft (`preserveFocusOnAttach: false`),
/// supports smooth drag + 4-corner snapping, aspect-preserving corner resizing, and auto-hiding
/// frosted Sequoia controls.
@MainActor
public struct FloatingVideoOverlayView: View {
    public struct FloatingControlClearance: Equatable, Sendable {
        public let topLeading: CGFloat
        public let topTrailing: CGFloat
        public let bottomLeading: CGFloat
        public let bottomTrailing: CGFloat

        public init(
            topLeading: CGFloat,
            topTrailing: CGFloat,
            bottomLeading: CGFloat,
            bottomTrailing: CGFloat
        ) {
            self.topLeading = topLeading
            self.topTrailing = topTrailing
            self.bottomLeading = bottomLeading
            self.bottomTrailing = bottomTrailing
        }
    }

    @MainActor
    private final class WeakOverlayWebViewBox {
        weak var value: WKWebView?
        init(_ value: WKWebView?) {
            self.value = value
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public let engine: BrowserEngine
    public let session: FloatingVideoSession
    private let webViewBox: WeakOverlayWebViewBox
    public var webView: WKWebView? { webViewBox.value }
    public let isDark: Bool
    public let onFrameChange: ((CGRect?) -> Void)?

    @State private var localCorner: FloatingVideoCorner
    @State private var localWidthPt: Double
    @State private var dragStartOrigin: CGPoint?
    @State private var dragTranslation: CGSize = .zero
    @State private var resizeStartWidth: Double?
    @State private var resizePreviewWidth: Double?

    @State private var isHovered = false
    @State private var isInteractingWithControls = false
    @State private var controlsVisible: Bool
    @State private var autoHideTask: Task<Void, Never>?

    @FocusState private var isControlsFocused: Bool

    public init(
        engine: BrowserEngine,
        session: FloatingVideoSession,
        webView: WKWebView? = nil,
        isDark: Bool,
        initialControlsVisible: Bool = false,
        onFrameChange: ((CGRect?) -> Void)? = nil
    ) {
        self.engine = engine
        self.session = session
        self.webViewBox = WeakOverlayWebViewBox(webView)
        self.isDark = isDark
        self.onFrameChange = onFrameChange
        let videoSettings = engine.settings.floatingVideo
        let initialCorner = videoSettings.rememberSizeAndPosition
            ? videoSettings.preferredCorner
            : .bottomRight
        let initialWidth = videoSettings.rememberSizeAndPosition
            ? videoSettings.preferredWidthPt
            : FloatingVideoSettings.defaultWidthPt
        self._localCorner = State(initialValue: initialCorner)
        self._localWidthPt = State(initialValue: initialWidth)
        self._controlsVisible = State(initialValue: initialControlsVisible)
    }

    private var isPageInteractionMode: Bool {
        engine.floatingInteractionMode == .pageControls
    }

    private var isHighContrast: Bool {
        colorSchemeContrast == .increased
    }

    private var settings: BrowserSettings { engine.settings }
    private var videoSettings: FloatingVideoSettings { settings.floatingVideo }
    private var radius: CornerRadiusID { settings.cornerRadiusID }
    private var palette: SequoiaPaletteTokens { settings.paletteID.tokens }
    private var theme: SequoiaThemeTokens { SequoiaThemeTokens.tokens(isDark: isDark) }
    private var accentColor: Color { palette.accent(isDark: isDark) }

    private var staticAccessibilityTitle: String {
        let trimmed = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Playing Video" : trimmed
    }

    private var playerCornerRadius: CGFloat {
        radius.floatingOverlayCornerRadius
    }

    private var isDragging: Bool {
        dragStartOrigin != nil
    }

    private var isResizing: Bool {
        resizeStartWidth != nil
    }

    private var shouldShowControls: Bool {
        controlsVisible || isInteractingWithControls || isControlsFocused || isDragging || isResizing
    }

    /// Places the subtle resize grip on the inner corner pointing toward the viewport center.
    public static func resizeHandleAlignment(for corner: FloatingVideoCorner) -> Alignment {
        switch corner {
        case .bottomRight: return .topLeading
        case .bottomLeft: return .topTrailing
        case .topRight: return .bottomLeading
        case .topLeft: return .bottomTrailing
        }
    }

    /// Reserves `SequoiaOverlayMetrics.floatingResizeGripClearance` (26pt) on the exact corner occupied by the inner
    /// resize grip so it never overlaps the title pill, Close button, Seek Back button, or Volume/Mute controls (A91).
    public static func controlBarClearance(for corner: FloatingVideoCorner) -> FloatingControlClearance {
        let inset = SequoiaOverlayMetrics.floatingResizeGripClearance
        switch corner {
        case .bottomRight:
            return FloatingControlClearance(topLeading: inset, topTrailing: 0, bottomLeading: 0, bottomTrailing: 0)
        case .bottomLeft:
            return FloatingControlClearance(topLeading: 0, topTrailing: inset, bottomLeading: 0, bottomTrailing: 0)
        case .topRight:
            return FloatingControlClearance(topLeading: 0, topTrailing: 0, bottomLeading: inset, bottomTrailing: 0)
        case .topLeft:
            return FloatingControlClearance(topLeading: 0, topTrailing: 0, bottomLeading: 0, bottomTrailing: inset)
        }
    }

    public var body: some View {
        GeometryReader { proxy in
            let viewportSize = proxy.size
            let effectiveWidth = resizePreviewWidth ?? localWidthPt
            let playerSize = FloatingVideoGeometry.resolvedSize(
                preferredWidth: effectiveWidth,
                aspectRatio: session.aspectRatio,
                viewportSize: viewportSize
            )
            let dockedOrigin = FloatingVideoGeometry.origin(
                for: localCorner,
                playerSize: playerSize,
                viewportSize: viewportSize
            )
            let currentOrigin: CGPoint = {
                if let start = dragStartOrigin {
                    let proposed = CGPoint(
                        x: start.x + dragTranslation.width,
                        y: start.y + dragTranslation.height
                    )
                    return FloatingVideoGeometry.clampedOrigin(
                        proposed,
                        playerSize: playerSize,
                        viewportSize: viewportSize
                    )
                }
                return FloatingVideoGeometry.clampedOrigin(
                    dockedOrigin,
                    playerSize: playerSize,
                    viewportSize: viewportSize
                )
            }()

            ZStack(alignment: .topLeading) {
                Color.clear
                    .allowsHitTesting(false)

                if isPageInteractionMode {
                    pageInteractionChrome(
                        playerSize: playerSize,
                        origin: currentOrigin
                    )
                } else {
                    playerContainer(
                        playerSize: playerSize,
                        viewportSize: viewportSize,
                        dockedOrigin: dockedOrigin
                    )
                    .frame(width: playerSize.width, height: playerSize.height)
                    .offset(x: currentOrigin.x, y: currentOrigin.y)
                    .animation(
                        (isDragging || isResizing) ? nil : SequoiaMotion.snappy(reduceMotion: reduceMotion),
                        value: localCorner
                    )
                    .animation(
                        isResizing ? nil : SequoiaMotion.snappy(reduceMotion: reduceMotion),
                        value: playerSize
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onChange(of: videoSettings.preferredCorner) { _, newCorner in
            if localCorner != newCorner {
                localCorner = newCorner
            }
        }
        .onChange(of: videoSettings.preferredWidthPt) { _, newWidth in
            if abs(localWidthPt - newWidth) > 0.5 {
                localWidthPt = newWidth
            }
        }
        .onDisappear {
            autoHideTask?.cancel()
            autoHideTask = nil
            onFrameChange?(nil)
        }
    }

    // MARK: - Direct Page Interaction Mode Chrome (A97)

    private func pageInteractionChrome(
        playerSize: CGSize,
        origin: CGPoint
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: playerCornerRadius, style: .continuous)
        let placePillAbove = origin.y >= 38
        let pillY: CGFloat = placePillAbove ? (origin.y - 32) : (origin.y + playerSize.height + 6)

        return ZStack(alignment: .topLeading) {
            // Non-blocking accent frame around the live interactive WebView in WebViewStageView
            shape
                .strokeBorder(
                    accentColor.opacity(isHighContrast ? 0.95 : 0.78),
                    lineWidth: isHighContrast ? 2.0 : 1.5
                )
                .frame(width: playerSize.width, height: playerSize.height)
                .offset(x: origin.x, y: origin.y)
                .allowsHitTesting(false)

            // Slim non-blocking Done + Return to Tab pill positioned cleanly outside the video surface
            HStack(spacing: 6) {
                Button {
                    engine.toggleFloatingInteractionMode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                        Text("Done")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(palette.accentForeground(isDark: isDark))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(accentColor))
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Exit Video Interaction Mode")
                .accessibilityLabel("Done interacting with video")
                .accessibilityIdentifier(FloatingVideoAccessibilityID.interactMode)

                Button {
                    engine.returnToFloatingVideoSourceTab()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("Return to Tab")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.white.opacity(0.95))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(controlPillBackground)
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Return to Tab")
                .accessibilityLabel("Return to source tab")
                .accessibilityIdentifier(FloatingVideoAccessibilityID.returnToTab)
            }
            .padding(3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.black.opacity((reduceTransparency || isHighContrast) ? 0.88 : 0.62))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(
                                Color.white.opacity(isHighContrast ? 0.55 : 0.16),
                                lineWidth: 1
                            )
                    )
            )
            .shadow(color: Color.black.opacity(0.32), radius: 10, y: 4)
            .frame(width: playerSize.width, alignment: .trailing)
            .offset(x: origin.x, y: max(6, pillY))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Floating Video Direct Interaction Mode, \(staticAccessibilityTitle)")
        .accessibilityIdentifier(FloatingVideoAccessibilityID.container)
    }

    // MARK: - Player Container (Pure Chrome Overlay — Live WebView Lives in WebViewStageView)

    private func playerContainer(
        playerSize: CGSize,
        viewportSize: CGSize,
        dockedOrigin: CGPoint
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: playerCornerRadius, style: .continuous)
        let resizeAlignment = Self.resizeHandleAlignment(for: localCorner)

        return ZStack {
            // Transparent interactive drag & double-click surface directly over the live WKWebView in WebViewStageView
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    dragGesture(
                        dockedOrigin: dockedOrigin,
                        playerSize: playerSize,
                        viewportSize: viewportSize
                    )
                )
                .highPriorityGesture(
                    TapGesture(count: 2)
                        .onEnded {
                            engine.returnToFloatingVideoSourceTab()
                        }
                )
                .onTapGesture {
                    revealControlsTemporarily()
                }

            // A127 Hotspot #3: Mount volatile controls HUD ONLY when visible so hidden watching incurs zero 1 Hz re-evals.
            if shouldShowControls {
                FloatingVideoControlsHUDView(
                    engine: engine,
                    fallbackSession: session,
                    playerSize: playerSize,
                    localCorner: localCorner,
                    isDark: isDark,
                    isInteractingWithControls: $isInteractingWithControls,
                    onUserActivity: {
                        revealControlsTemporarily()
                    }
                )
            }

            // Subtle aspect-preserving inner-corner resize grip
            if shouldShowControls {
                resizeGripView(
                    corner: localCorner,
                    playerSize: playerSize,
                    viewportSize: viewportSize
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: resizeAlignment)
            }
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                isControlsFocused
                    ? accentColor.opacity(isHighContrast ? 0.95 : 0.78)
                    : (isHighContrast
                        ? (isDark ? Color.white.opacity(0.62) : Color.black.opacity(0.55))
                        : (isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.20))),
                lineWidth: (isHighContrast || isControlsFocused) ? 1.5 : 1
            )
            .allowsHitTesting(false)
        )
        .shadow(
            color: Color.black.opacity(isDark ? 0.48 : 0.24),
            radius: 18,
            y: 8
        )
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                revealControlsTemporarily()
            } else {
                autoHideTask?.cancel()
                if !isInteractingWithControls && !isDragging && !isResizing && !isControlsFocused {
                    controlsVisible = false
                }
            }
        }
        .focusable()
        .focused($isControlsFocused)
        .onKeyPress(.space) {
            guard isControlsFocused else { return .ignored }
            revealControlsTemporarily()
            engine.toggleFloatingVideoPlayPause()
            return .handled
        }
        .onKeyPress(.escape) {
            guard isControlsFocused else { return .ignored }
            autoHideTask?.cancel()
            isControlsFocused = false
            controlsVisible = false
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Floating Video Player, \(staticAccessibilityTitle)")
        .accessibilityIdentifier(FloatingVideoAccessibilityID.container)
    }

    // MARK: - Subtle Aspect-Preserving Resize Handle

    private func resizeGripView(
        corner: FloatingVideoCorner,
        playerSize: CGSize,
        viewportSize: CGSize
    ) -> some View {
        // Horizontal sign: pulling toward viewport center increases width.
        let horizontalSign: Double = (corner == .bottomRight || corner == .topRight) ? -1.0 : 1.0
        let verticalSign: Double = (corner == .bottomRight || corner == .bottomLeft) ? -1.0 : 1.0
        let maxViewportWidth = min(
            FloatingVideoSettings.maxWidthPt,
            max(FloatingVideoSettings.minWidthPt, Double(viewportSize.width) * FloatingVideoSettings.maxViewportWidthFraction)
        )

        return Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(Color.white.opacity(isHighContrast ? 0.98 : 0.8))
            .frame(width: 20, height: 20)
            .background(
                Circle()
                    .fill(Color.black.opacity((reduceTransparency || isHighContrast) ? 0.84 : 0.45))
            )
            .overlay(
                Circle()
                    .strokeBorder(
                        Color.white.opacity(isHighContrast ? 0.55 : 0.14),
                        lineWidth: isHighContrast ? 1.0 : 0.75
                    )
            )
            .padding(4)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if resizeStartWidth == nil {
                            resizeStartWidth = Double(playerSize.width)
                        }
                        revealControlsTemporarily()
                        let startW = resizeStartWidth ?? Double(playerSize.width)
                        let dx = Double(value.translation.width) * horizontalSign
                        let dyProjected = Double(value.translation.height) * verticalSign * session.aspectRatio
                        let delta = abs(dx) >= abs(dyProjected) ? dx : dyProjected
                        let clamped = max(
                            FloatingVideoSettings.minWidthPt,
                            min(maxViewportWidth, startW + delta)
                        )
                        resizePreviewWidth = clamped
                        let previewSize = FloatingVideoGeometry.resolvedSize(
                            preferredWidth: clamped,
                            aspectRatio: session.aspectRatio,
                            viewportSize: viewportSize
                        )
                        let previewOrigin = FloatingVideoGeometry.origin(
                            for: corner,
                            playerSize: previewSize,
                            viewportSize: viewportSize
                        )
                        onFrameChange?(CGRect(origin: previewOrigin, size: previewSize))
                    }
                    .onEnded { _ in
                        let finalWidth = FloatingVideoSettings.clampedPreferredWidth(
                            resizePreviewWidth ?? localWidthPt
                        )
                        localWidthPt = finalWidth
                        resizeStartWidth = nil
                        resizePreviewWidth = nil
                        if videoSettings.rememberSizeAndPosition {
                            engine.updateFloatingVideoSettings { $0.preferredWidthPt = finalWidth }
                            onFrameChange?(nil)
                        } else {
                            let finalSize = FloatingVideoGeometry.resolvedSize(
                                preferredWidth: finalWidth,
                                aspectRatio: session.aspectRatio,
                                viewportSize: viewportSize
                            )
                            let finalOrigin = FloatingVideoGeometry.origin(
                                for: corner,
                                playerSize: finalSize,
                                viewportSize: viewportSize
                            )
                            onFrameChange?(CGRect(origin: finalOrigin, size: finalSize))
                        }
                        revealControlsTemporarily()
                    }
            )
            .help("Drag to resize floating video")
            .accessibilityLabel("Resize floating video player")
            .accessibilityIdentifier(FloatingVideoAccessibilityID.resizeHandle)
    }

    // MARK: - Drag & 4-Corner Snap Gesture

    private func dragGesture(
        dockedOrigin: CGPoint,
        playerSize: CGSize,
        viewportSize: CGSize
    ) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                if dragStartOrigin == nil {
                    dragStartOrigin = dockedOrigin
                }
                dragTranslation = value.translation
                let start = dragStartOrigin ?? dockedOrigin
                let liveOrigin = FloatingVideoGeometry.clampedOrigin(
                    CGPoint(
                        x: start.x + value.translation.width,
                        y: start.y + value.translation.height
                    ),
                    playerSize: playerSize,
                    viewportSize: viewportSize
                )
                onFrameChange?(CGRect(origin: liveOrigin, size: playerSize))
                revealControlsTemporarily()
            }
            .onEnded { value in
                let start = dragStartOrigin ?? dockedOrigin
                let finalOrigin = FloatingVideoGeometry.clampedOrigin(
                    CGPoint(
                        x: start.x + value.translation.width,
                        y: start.y + value.translation.height
                    ),
                    playerSize: playerSize,
                    viewportSize: viewportSize
                )
                let snappedCorner = FloatingVideoGeometry.nearestCorner(
                    for: finalOrigin,
                    playerSize: playerSize,
                    viewportSize: viewportSize
                )
                dragStartOrigin = nil
                dragTranslation = .zero
                localCorner = snappedCorner
                if videoSettings.rememberSizeAndPosition {
                    engine.updateFloatingVideoSettings { $0.preferredCorner = snappedCorner }
                    onFrameChange?(nil)
                } else {
                    let snappedOrigin = FloatingVideoGeometry.origin(
                        for: snappedCorner,
                        playerSize: playerSize,
                        viewportSize: viewportSize
                    )
                    onFrameChange?(CGRect(origin: snappedOrigin, size: playerSize))
                }
                revealControlsTemporarily()
            }
    }

    // MARK: - Helpers & Button Styling

    private var controlPillBackground: some View {
        Capsule(style: .continuous)
            .fill(
                (reduceTransparency || isHighContrast)
                    ? Color.black.opacity(0.88)
                    : Color.black.opacity(0.46)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(isHighContrast ? 0.55 : 0.14),
                        lineWidth: isHighContrast ? 1.25 : 0.75
                    )
            )
    }

    private func revealControlsTemporarily() {
        controlsVisible = true
        autoHideTask?.cancel()
        autoHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            if !isInteractingWithControls && !isDragging && !isResizing && !isControlsFocused {
                controlsVisible = false
            }
        }
    }
}

// MARK: - Isolated Volatile Playback Controls HUD (A127 Hotspot #3)

/// Dedicated child view observing `engine.floatingVideoPlaybackState` ONLY while floating controls are visible.
/// Falls back cleanly to static `fallbackSession` fields when rendered in standalone preview/test contexts where
/// `engine.floatingVideoPresentation?.sourceTabID != fallbackSession.sourceTabID`.
@MainActor
private struct FloatingVideoControlsHUDView: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let engine: BrowserEngine
    let fallbackSession: FloatingVideoSession
    let playerSize: CGSize
    let localCorner: FloatingVideoCorner
    let isDark: Bool
    @Binding var isInteractingWithControls: Bool
    let onUserActivity: () -> Void

    @State private var scrubPreviewFraction: Double?
    @State private var volumeDraft: Double?

    private var palette: SequoiaPaletteTokens { engine.settings.paletteID.tokens }
    private var accentColor: Color { palette.accent(isDark: isDark) }
    private var isHighContrast: Bool { colorSchemeContrast == .increased }

    private var usesLivePlaybackState: Bool {
        engine.floatingVideoPresentation?.sourceTabID == fallbackSession.sourceTabID
    }

    private var descriptor: FloatingVideoControlDescriptor {
        if usesLivePlaybackState {
            return FloatingVideoControlDescriptor.resolve(playbackState: engine.floatingVideoPlaybackState)
        }
        return FloatingVideoControlDescriptor.resolve(session: fallbackSession)
    }

    private var activeDuration: Double? {
        usesLivePlaybackState ? engine.floatingVideoPlaybackState.duration : fallbackSession.duration
    }

    private var activeIsLive: Bool {
        usesLivePlaybackState ? engine.floatingVideoPlaybackState.isLive : fallbackSession.isLive
    }

    private var activeVolume: Double {
        usesLivePlaybackState ? engine.floatingVideoPlaybackState.volume : fallbackSession.volume
    }

    var body: some View {
        let isCompactWidth = playerSize.width < SequoiaOverlayMetrics.floatingCompactWidthThreshold
        let clearance = FloatingVideoOverlayView.controlBarClearance(for: localCorner)
        let currentDescriptor = descriptor

        VStack(spacing: 0) {
            // Top bar: optional title pill + Interact / Return / PiP / Fullscreen / Close
            HStack(spacing: SequoiaSpacing.xxs) {
                if !isCompactWidth {
                    Text(currentDescriptor.title)
                        .font(.system(size: SequoiaTypography.caption, weight: .medium))
                        .foregroundStyle(Color.white.opacity(isHighContrast ? 1.0 : 0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, SequoiaSpacing.sm)
                        .padding(.vertical, SequoiaSpacing.xxs)
                        .background(controlPillBackground)
                }

                Spacer(minLength: SequoiaSpacing.xxs)

                HStack(spacing: SequoiaSpacing.xxs) {
                    floatingControlButton(
                        systemName: "cursorarrow.click.2",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        helpText: "Interact with Video",
                        accessibilityLabel: "Interact directly with video controls",
                        accessibilityID: FloatingVideoAccessibilityID.interactMode
                    ) {
                        engine.toggleFloatingInteractionMode()
                    }

                    floatingControlButton(
                        systemName: "arrow.up.left.and.arrow.down.right",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        helpText: "Return to Tab",
                        accessibilityLabel: "Return to source tab",
                        accessibilityID: FloatingVideoAccessibilityID.returnToTab
                    ) {
                        engine.returnToFloatingVideoSourceTab()
                    }

                    floatingControlButton(
                        systemName: "pip.enter",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        helpText: "System Picture in Picture",
                        accessibilityLabel: "Enter System Picture in Picture",
                        accessibilityID: FloatingVideoAccessibilityID.systemPiP
                    ) {
                        engine.requestFloatingVideoSystemPiP()
                    }

                    floatingControlButton(
                        systemName: "arrow.down.left.and.arrow.up.right",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        helpText: "Fullscreen",
                        accessibilityLabel: "Enter Fullscreen",
                        accessibilityID: FloatingVideoAccessibilityID.fullscreen
                    ) {
                        engine.requestFloatingVideoFullscreen()
                    }

                    floatingControlButton(
                        systemName: "xmark",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        helpText: "Close Floating Video",
                        accessibilityLabel: "Close Floating Video",
                        accessibilityID: FloatingVideoAccessibilityID.close
                    ) {
                        engine.closeFloatingVideoPlayer()
                    }
                }
            }
            .padding(.leading, SequoiaSpacing.sm + clearance.topLeading)
            .padding(.trailing, SequoiaSpacing.sm + clearance.topTrailing)
            .padding(.top, SequoiaSpacing.sm)
            .padding(.bottom, SequoiaSpacing.md)
            .background(
                LinearGradient(
                    colors: [
                        Color.black.opacity((reduceTransparency || isHighContrast) ? 0.86 : 0.62),
                        Color.black.opacity(0.0),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            Spacer(minLength: 0)

            // Bottom bar: Live pill or Scrubber + Transport & Volume
            VStack(spacing: SequoiaSpacing.xs) {
                if currentDescriptor.showsLiveBadge {
                    HStack {
                        HStack(spacing: SequoiaSpacing.xs) {
                            Circle()
                                .fill(Color(hex: "#EF4444"))
                                .frame(width: SequoiaSpacing.xs, height: SequoiaSpacing.xs)
                            Text("LIVE")
                                .font(.system(size: SequoiaTypography.micro, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color.white)
                        }
                        .padding(.horizontal, SequoiaSpacing.sm)
                        .padding(.vertical, SequoiaSpacing.xxs)
                        .background(controlPillBackground)
                        .accessibilityLabel("Live broadcast")
                        .accessibilityIdentifier(FloatingVideoAccessibilityID.liveBadge)

                        Spacer(minLength: 0)
                    }
                } else if currentDescriptor.showsScrubber {
                    VStack(spacing: SequoiaSpacing.xxs) {
                        scrubberBar(for: currentDescriptor)

                        HStack {
                            Text(currentDescriptor.elapsedLabel)
                            Spacer(minLength: 0)
                            Text(currentDescriptor.remainingLabel)
                        }
                        .font(.system(size: SequoiaTypography.micro, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.82))
                    }
                }

                // Transport + Volume Row
                HStack(spacing: SequoiaSpacing.xxs) {
                    floatingControlButton(
                        systemName: "gobackward.10",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        isDisabled: !currentDescriptor.canSeek,
                        helpText: "Seek Back 10 Seconds",
                        accessibilityLabel: "Seek back 10 seconds",
                        accessibilityID: FloatingVideoAccessibilityID.seekBack
                    ) {
                        engine.seekFloatingVideo(by: -10)
                    }

                    floatingControlButton(
                        systemName: currentDescriptor.playPauseSymbol,
                        size: SequoiaOverlayMetrics.hudButtonSize,
                        iconSize: SequoiaTypography.footnote,
                        isProminent: true,
                        helpText: currentDescriptor.isPlaying ? "Pause" : "Play",
                        accessibilityLabel: currentDescriptor.isPlaying ? "Pause video" : "Play video",
                        accessibilityID: FloatingVideoAccessibilityID.playPause
                    ) {
                        engine.toggleFloatingVideoPlayPause()
                    }

                    floatingControlButton(
                        systemName: "goforward.10",
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        isDisabled: !currentDescriptor.canSeek,
                        helpText: "Seek Forward 10 Seconds",
                        accessibilityLabel: "Seek forward 10 seconds",
                        accessibilityID: FloatingVideoAccessibilityID.seekForward
                    ) {
                        engine.seekFloatingVideo(by: 10)
                    }

                    Spacer(minLength: SequoiaSpacing.xxs)

                    floatingControlButton(
                        systemName: currentDescriptor.muteSymbol,
                        size: SequoiaOverlayMetrics.hudCompactButtonSize,
                        iconSize: SequoiaTypography.caption,
                        helpText: currentDescriptor.isMuted ? "Unmute" : "Mute",
                        accessibilityLabel: currentDescriptor.isMuted ? "Unmute video" : "Mute video",
                        accessibilityID: FloatingVideoAccessibilityID.mute
                    ) {
                        engine.toggleFloatingVideoMute()
                    }

                    if !isCompactWidth {
                        compactVolumeSlider(for: currentDescriptor)
                    }
                }
                .padding(.leading, clearance.bottomLeading)
                .padding(.trailing, clearance.bottomTrailing)
            }
            .padding(.horizontal, SequoiaSpacing.sm)
            .padding(.top, SequoiaSpacing.md)
            .padding(.bottom, SequoiaSpacing.sm)
            .background(
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.0),
                        Color.black.opacity((reduceTransparency || isHighContrast) ? 0.90 : 0.72),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    private func scrubberBar(for currentDescriptor: FloatingVideoControlDescriptor) -> some View {
        let fraction = scrubPreviewFraction ?? currentDescriptor.progressFraction
        let durationSnapshot = activeDuration
        let isLiveSnapshot = activeIsLive

        return GeometryReader { geo in
            let trackWidth = max(1, geo.size.width)
            let filledWidth = trackWidth * max(0, min(1, fraction))

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.26))
                    .frame(height: 3.5)

                Capsule(style: .continuous)
                    .fill(accentColor)
                    .frame(width: filledWidth, height: 3.5)

                Circle()
                    .fill(Color.white)
                    .frame(width: 9, height: 9)
                    .shadow(color: Color.black.opacity(0.45), radius: 2, y: 1)
                    .offset(x: max(0, min(trackWidth - 9, filledWidth - 4.5)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isInteractingWithControls = true
                        onUserActivity()
                        let nextFraction = max(0, min(1, Double(value.location.x / trackWidth)))
                        scrubPreviewFraction = nextFraction
                    }
                    .onEnded { value in
                        let finalFraction = max(0, min(1, Double(value.location.x / trackWidth)))
                        scrubPreviewFraction = nil
                        isInteractingWithControls = false
                        if let duration = durationSnapshot, duration.isFinite, duration > 0 {
                            engine.seekFloatingVideo(to: duration * finalFraction)
                        }
                        onUserActivity()
                    }
            )
        }
        .frame(height: 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(currentDescriptor.elapsedLabel) of \(MusicTimeFormatter.formatOptionalDuration(durationSnapshot, isLive: isLiveSnapshot))")
        .accessibilityIdentifier(FloatingVideoAccessibilityID.scrubber)
    }

    private func compactVolumeSlider(for currentDescriptor: FloatingVideoControlDescriptor) -> some View {
        let currentVolume = volumeDraft ?? (currentDescriptor.isMuted ? 0 : activeVolume)

        return GeometryReader { geo in
            let trackWidth = max(1, geo.size.width)
            let clamped = max(0, min(1, currentVolume))
            let filledWidth = trackWidth * clamped

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.24))
                    .frame(height: 3)

                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.92))
                    .frame(width: filledWidth, height: 3)

                Circle()
                    .fill(Color.white)
                    .frame(width: 8, height: 8)
                    .offset(x: max(0, min(trackWidth - 8, filledWidth - 4)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isInteractingWithControls = true
                        onUserActivity()
                        let next = max(0, min(1, Double(value.location.x / trackWidth)))
                        volumeDraft = next
                        engine.setFloatingVideoVolume(next)
                    }
                    .onEnded { value in
                        let next = max(0, min(1, Double(value.location.x / trackWidth)))
                        volumeDraft = nil
                        isInteractingWithControls = false
                        engine.setFloatingVideoVolume(next)
                        onUserActivity()
                    }
            )
        }
        .frame(width: SequoiaOverlayMetrics.hudVolumeSliderWidth, height: 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Video volume")
        .accessibilityValue("\(Int(round(max(0, min(1, currentVolume)) * 100))) percent")
        .accessibilityIdentifier(FloatingVideoAccessibilityID.volume)
    }

    private var controlPillBackground: some View {
        Capsule(style: .continuous)
            .fill(
                (reduceTransparency || isHighContrast)
                    ? Color.black.opacity(0.88)
                    : Color.black.opacity(0.46)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(isHighContrast ? 0.55 : 0.14),
                        lineWidth: isHighContrast ? 1.25 : 0.75
                    )
            )
    }

    private func floatingControlButton(
        systemName: String,
        size: CGFloat,
        iconSize: CGFloat,
        isDisabled: Bool = false,
        isProminent: Bool = false,
        helpText: String,
        accessibilityLabel: String,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            onUserActivity()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(
                    isProminent
                        ? palette.accentForeground(isDark: isDark)
                        : Color.white.opacity(isDisabled ? 0.35 : (isHighContrast ? 1.0 : 0.94))
                )
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(
                            isProminent
                                ? accentColor
                                : Color.black.opacity((reduceTransparency || isHighContrast) ? 0.86 : 0.44)
                        )
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            isProminent
                                ? (isHighContrast ? Color.white.opacity(0.7) : Color.clear)
                                : Color.white.opacity(isHighContrast ? 0.55 : 0.14),
                            lineWidth: isHighContrast ? 1.25 : 0.75
                        )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityID)
    }
}
