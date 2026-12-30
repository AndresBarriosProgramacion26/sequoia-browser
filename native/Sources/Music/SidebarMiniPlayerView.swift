import AppKit
import SwiftUI

// MARK: - Bounded Local Artwork Cache (Hotspot #2)

/// Bounded `NSCache` avoiding repeated JPEG decodes of local audio cover art on SwiftUI body updates.
@MainActor
public final class SequoiaLocalArtworkCache {
    public static let shared = SequoiaLocalArtworkCache()
    public static let defaultCountLimit: Int = 32

    private let cache: NSCache<NSUUID, NSImage>

    public init(countLimit: Int = SequoiaLocalArtworkCache.defaultCountLimit) {
        let storage = NSCache<NSUUID, NSImage>()
        storage.countLimit = countLimit
        self.cache = storage
    }

    public var countLimit: Int { cache.countLimit }

    public func cachedImage(for trackID: UUID) -> NSImage? {
        cache.object(forKey: trackID as NSUUID)
    }

    public func image(for trackID: UUID, jpegData: Data?) -> NSImage? {
        let key = trackID as NSUUID
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard let jpegData, !jpegData.isEmpty, let decoded = NSImage(data: jpegData) else {
            return nil
        }
        cache.setObject(decoded, forKey: key)
        return decoded
    }

    public func removeImage(for trackID: UUID) {
        cache.removeObject(forKey: trackID as NSUUID)
    }

    public func removeAll() {
        cache.removeAllObjects()
    }
}

// MARK: - Native Sequoia Music Artwork (Zero External / AI Cover Assets)

public enum SequoiaMusicArtworkContent: Equatable {
    case ambient(AmbientPreset)
    case local(LocalAudioTrack)
    case webMedia(WebMediaSnapshot)

    /// Compares artwork identity cheaply (never byte-comparing raw embedded JPEG `Data`).
    public static func == (lhs: SequoiaMusicArtworkContent, rhs: SequoiaMusicArtworkContent) -> Bool {
        switch (lhs, rhs) {
        case (.ambient(let a), .ambient(let b)):
            return a.id == b.id
        case (.local(let a), .local(let b)):
            return a.id == b.id && (a.artworkJPEGData != nil) == (b.artworkJPEGData != nil)
        case (.webMedia(let a), .webMedia(let b)):
            return a.tabID == b.tabID && a.isPrivate == b.isPrivate && a.hasVideo == b.hasVideo
        default:
            return false
        }
    }
}

/// Renders native Sequoia optical-glass gradient artwork for ambient synth presets and web media,
/// or user-provided embedded local-file cover art via `NSImage(data:)`.
/// Strictly adheres to `ARTWORK.md` and `PRIVACY.md` (zero remote artwork requests, zero AI cover assets).
@MainActor
public struct SequoiaMusicArtworkView: View {
    public let content: SequoiaMusicArtworkContent
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public let isDark: Bool

    public init(
        content: SequoiaMusicArtworkContent,
        size: CGFloat,
        cornerRadius: CGFloat,
        isDark: Bool
    ) {
        self.content = content
        self.size = size
        self.cornerRadius = cornerRadius
        self.isDark = isDark
    }

    public init(
        controller: MusicController,
        size: CGFloat,
        cornerRadius: CGFloat,
        isDark: Bool
    ) {
        let resolved: SequoiaMusicArtworkContent
        switch controller.activeSource {
        case .ambient:
            resolved = .ambient(controller.activeAmbientPreset)
        case .localFile:
            if let track = controller.activeLocalTrack {
                resolved = .local(track)
            } else {
                resolved = .ambient(controller.activeAmbientPreset)
            }
        case .webMedia:
            if let web = controller.activeWebMedia,
               web.identity == controller.activeBrowsingIdentity
            {
                resolved = .webMedia(web)
            } else {
                resolved = .ambient(controller.activeAmbientPreset)
            }
        }
        self.content = resolved
        self.size = size
        self.cornerRadius = cornerRadius
        self.isDark = isDark
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    public var body: some View {
        ZStack {
            artworkLayer
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08),
                lineWidth: 1
            )
        )
        .shadow(color: Color.black.opacity(isDark ? 0.28 : 0.10), radius: size >= 64 ? 8 : 2, y: 1)
    }

    @ViewBuilder
    private var artworkLayer: some View {
        switch content {
        case .ambient(let preset):
            ambientGradientArt(
                topHex: preset.gradientTopHex,
                bottomHex: preset.gradientBottomHex,
                symbolName: "opticaldisc"
            )

        case .local(let track):
            if let image = SequoiaLocalArtworkCache.shared.image(for: track.id, jpegData: track.artworkJPEGData) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
            } else {
                ambientGradientArt(
                    topHex: "#25293A",
                    bottomHex: "#11141E",
                    symbolName: "opticaldisc"
                )
            }

        case .webMedia(let media):
            if media.isPrivate {
                ambientGradientArt(
                    topHex: "#31204A",
                    bottomHex: "#141020",
                    symbolName: "eye.slash"
                )
            } else {
                ambientGradientArt(
                    topHex: "#1B2838",
                    bottomHex: "#0D131D",
                    symbolName: media.hasVideo ? "play.rectangle.fill" : "waveform"
                )
            }
        }
    }

    private func ambientGradientArt(
        topHex: String,
        bottomHex: String,
        symbolName: String
    ) -> some View {
        let topLum = SequoiaContrast.relativeLuminance(hex: topHex)
        let isLightSurface = topLum > 0.45
        let glyphColor = isLightSurface
            ? Color(hex: "#1B1E26", opacity: 0.72)
            : Color.white.opacity(0.76)

        return ZStack {
            LinearGradient(
                colors: [Color(hex: topHex), Color(hex: bottomHex)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Subtle diagonal optical glass prism sheen
            LinearGradient(
                colors: [
                    Color.white.opacity(isLightSurface ? 0.34 : 0.16),
                    Color.white.opacity(0.02),
                    Color.clear,
                    Color.white.opacity(isLightSurface ? 0.14 : 0.06),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Soft radial optical highlight in upper-left quadrant
            RadialGradient(
                colors: [
                    Color.white.opacity(isLightSurface ? 0.28 : 0.15),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.25, y: 0.22),
                startRadius: 1,
                endRadius: size * 0.78
            )

            Image(systemName: symbolName)
                .font(.system(size: max(11, round(size * 0.42)), weight: .light))
                .foregroundStyle(glyphColor)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Live Animated 3-Bar Equalizer (Hotspot #6)

/// Subtle 3-bar accent equalizer displayed in the Now Playing header when actively playing & unmuted.
/// Uses GPU-composited `scaleEffect(y:anchor:.bottom)` instead of layout-thrashing height animation,
/// and pauses immediately under Reduce Motion, Low Power Mode, thermal pressure, or window occlusion.
@MainActor
public struct MusicEqualizerBarsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppPowerState.self) private var appPowerState: AppPowerState?

    public let accentColor: Color
    public let isAnimating: Bool

    @State private var phaseToggle: Bool = false

    public init(accentColor: Color, isAnimating: Bool) {
        self.accentColor = accentColor
        self.isAnimating = isAnimating
    }

    public static func shouldAnimate(
        isAnimating: Bool,
        reduceMotion: Bool,
        powerState: AppPowerState?
    ) -> Bool {
        guard isAnimating, !reduceMotion else { return false }
        if let powerState, powerState.shouldReduceDecorativeWork {
            return false
        }
        return true
    }

    private var effectiveShouldAnimate: Bool {
        Self.shouldAnimate(
            isAnimating: isAnimating,
            reduceMotion: reduceMotion,
            powerState: appPowerState
        )
    }

    public var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            bar(scale: barScale(index: 0))
            bar(scale: barScale(index: 1))
            bar(scale: barScale(index: 2))
        }
        .frame(height: 10, alignment: .bottom)
        .onAppear {
            syncAnimationState(active: effectiveShouldAnimate)
        }
        .onChange(of: effectiveShouldAnimate) { _, active in
            syncAnimationState(active: active)
        }
        .onDisappear {
            resetAnimationWithoutTransition()
        }
        .accessibilityHidden(true)
    }

    private func syncAnimationState(active: Bool) {
        if active {
            withAnimation(.easeInOut(duration: 0.48).repeatForever(autoreverses: true)) {
                phaseToggle = true
            }
        } else {
            resetAnimationWithoutTransition()
        }
    }

    private func resetAnimationWithoutTransition() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            phaseToggle = false
        }
    }

    private func bar(scale: CGFloat) -> some View {
        Capsule(style: .continuous)
            .fill(accentColor)
            .frame(width: 2, height: 10)
            .scaleEffect(x: 1.0, y: scale, anchor: .bottom)
    }

    private func barScale(index: Int) -> CGFloat {
        guard isAnimating else { return 0.3 }
        if !effectiveShouldAnimate {
            switch index {
            case 0: return 0.6
            case 1: return 1.0
            default: return 0.7
            }
        }
        switch index {
        case 0: return phaseToggle ? 0.95 : 0.40
        case 1: return phaseToggle ? 0.45 : 1.00
        default: return phaseToggle ? 0.80 : 0.35
        }
    }
}

// MARK: - Sidebar Mini Music Player Card

/// Compact frosted music card pinned right above the vertical sidebar footer.
/// Exact parity with `SidebarMiniPlayer` in `src/components/MusicPlayerPopover.tsx` & `ui-dark-vertical-sidebar.png`.
@MainActor
public struct SidebarMiniPlayerView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public let controller: MusicController
    public let settings: BrowserSettings
    public let isDark: Bool
    public let onOpenPlayer: () -> Void

    @State private var isCardHovered: Bool = false
    @State private var isPlayButtonHovered: Bool = false

    public init(
        controller: MusicController,
        settings: BrowserSettings,
        isDark: Bool,
        onOpenPlayer: @escaping () -> Void
    ) {
        self.controller = controller
        self.settings = settings
        self.isDark = isDark
        self.onOpenPlayer = onOpenPlayer
    }

    public init(
        music: MusicController,
        settings: BrowserSettings,
        isDark: Bool,
        onOpenPlayer: @escaping () -> Void
    ) {
        self.init(
            controller: music,
            settings: settings,
            isDark: isDark,
            onOpenPlayer: onOpenPlayer
        )
    }

    private var radius: CornerRadiusID { settings.cornerRadiusID }
    private var palette: SequoiaPaletteTokens { settings.paletteID.tokens }
    private var theme: SequoiaThemeTokens { SequoiaThemeTokens.tokens(isDark: isDark) }
    private var accentColor: Color { palette.accent(isDark: isDark) }
    private var accentSoft: Color { palette.accentSoft(isDark: isDark) }
    private var isHighContrast: Bool { colorSchemeContrast == .increased }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: radius.innerCGFloat + 2, style: .continuous)
    }

    private var cardFill: Color {
        isCardHovered ? theme.cardHoverFill.color : theme.cardFill.color
    }

    private var cardBorder: Color {
        if controller.isPlaying {
            return accentColor.opacity(isHighContrast ? (isDark ? 0.55 : 0.48) : (isDark ? 0.28 : 0.24))
        }
        if isHighContrast {
            return theme.controlFocusedBorder.color
        }
        return isCardHovered ? theme.cardHoverBorder.color : theme.cardBorder.color
    }

    private var playButtonBorder: Color {
        if controller.isPlaying {
            return accentColor.opacity(isHighContrast ? (isDark ? 0.55 : 0.48) : (isDark ? 0.35 : 0.30))
        }
        return isHighContrast ? theme.controlActiveBorder.color : theme.controlBorder.color
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: SequoiaSpacing.sm) {
                Button(action: onOpenPlayer) {
                    HStack(spacing: SequoiaSpacing.sm) {
                        SequoiaMusicArtworkView(
                            controller: controller,
                            size: 32,
                            cornerRadius: max(radius.innerCGFloat - 1, 5),
                            isDark: isDark
                        )
                        .fixedSize()

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(controller.displayTitle)
                                .font(.system(size: SequoiaTypography.footnote, weight: .semibold))
                                .foregroundStyle(theme.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Text(controller.displayArtist)
                                .font(.system(size: SequoiaTypography.caption, weight: .regular))
                                .foregroundStyle(theme.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Music Player — \(controller.displayTitle) by \(controller.displayArtist)")
                .accessibilityIdentifier("sequoia.music.miniPlayer")

                Button {
                    if controller.activeSource == .webMedia {
                        Task { await controller.togglePlayPauseAsync() }
                    } else {
                        controller.togglePlayPause()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                controller.isPlaying
                                    ? accentSoft
                                    : (isPlayButtonHovered ? theme.controlHoverFill.color : theme.controlFill.color)
                            )

                        if controller.isPlaying && isPlayButtonHovered {
                            Circle()
                                .fill(theme.controlHoverFill.color)
                        }

                        Circle()
                            .strokeBorder(playButtonBorder, lineWidth: 0.75)

                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .offset(x: controller.isPlaying ? 0 : 0.75)
                    }
                    .frame(
                        width: SequoiaOverlayMetrics.hudCompactButtonSize,
                        height: SequoiaOverlayMetrics.hudCompactButtonSize
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .onHover { hovering in
                    isPlayButtonHovered = hovering
                }
                .help(controller.isPlaying ? "Pause music" : "Play music")
                .accessibilityLabel(controller.isPlaying ? "Pause music" : "Play music")
                .accessibilityIdentifier("sequoia.music.miniPlayer.playPause")
            }
            .padding(.horizontal, SequoiaSpacing.sm)
            .padding(.top, SequoiaSpacing.sm)
            .padding(.bottom, SequoiaSpacing.xs)

            // Fine 2.5pt progress capsule inset cleanly inside the card (leaf view — Hotspot #2)
            SidebarMiniPlayerProgressHairline(
                controller: controller,
                accentColor: accentColor,
                trackColor: theme.subtleDivider.color
            )
            .padding(.horizontal, SequoiaSpacing.sm)
            .padding(.bottom, SequoiaSpacing.xs)
        }
        .background(
            ZStack {
                if reduceTransparency {
                    cardShape.fill(theme.windowBackground)
                }
                cardShape.fill(cardFill)
            }
        )
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(cardBorder, lineWidth: 1)
        )
        .onHover { hovering in
            isCardHovered = hovering
        }
        .onAppear {
            controller.registerProgressUIConsumer()
        }
        .onDisappear {
            controller.unregisterProgressUIConsumer()
        }
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isCardHovered)
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isPlayButtonHovered)
    }
}

/// Isolated leaf subview so 1 Hz playback progress updates only invalidate the inset 2.5pt capsule.
@MainActor
private struct SidebarMiniPlayerProgressHairline: View {
    let controller: MusicController
    let accentColor: Color
    let trackColor: Color

    var body: some View {
        GeometryReader { proxy in
            let fillFraction: CGFloat = {
                if controller.isIndefiniteStream {
                    return controller.isPlaying ? 1.0 : 0.0
                }
                return min(1.0, max(0.0, CGFloat(controller.activeProgressFraction)))
            }()
            let fillWidth = min(proxy.size.width, max(0.0, proxy.size.width * fillFraction))

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(trackColor)

                if fillWidth > 0 {
                    Capsule(style: .continuous)
                        .fill(accentColor.opacity(controller.isIndefiniteStream ? 0.65 : 0.92))
                        .frame(width: fillWidth)
                }
            }
        }
        .frame(height: 2.5)
        .accessibilityHidden(true)
    }
}
