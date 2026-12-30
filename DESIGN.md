# Sequoia Browser — Native macOS Design Specification & Token Map

> **Authoritative Sources:**
> 1. Native token definitions in [SequoiaDesignTokens.swift](native/Sources/DesignSystem/SequoiaDesignTokens.swift), [VibrancyBackdropView.swift](native/Sources/DesignSystem/VibrancyBackdropView.swift), and [BrandLogoView.swift](native/Sources/DesignSystem/BrandLogoView.swift).
> 2. Read-only visual reference prototype in [designSpec.ts](src/lib/designSpec.ts) and `design-assets/`.
> 3. Apple macOS Human Interface Guidelines (macOS 15 Sequoia: native window geometry, `.fullSizeContentView` traffic-light clearance, `NSVisualEffectView` materials, SF Symbols, VoiceOver accessibility, Reduce Motion, and Low Power Mode adaptation).

This document defines the locked native macOS design system for Sequoia Browser (A150). UI implementation and review must preserve the original prototype's visual identity and geometry without redesigning layouts or inventing mobile screens.

---

## 1. Brand Identity & Iconography

- **Application Name:** `Sequoia Browser` (`local.sequoia.browser`)
- **Primary Mark:** **Prism Slash** (diagonal optical glass planes), with three selectable geometric variants (`Kinetic Arc`, `Velo Monolith`, `Pure Aperture`) defined in `BrandLogoGeometry` / `BrandLogoView`.
- **Finder App Icon:** Compiled `native/Resources/AppIcon.icns` (preserved read-only; provenance recorded in [ARTWORK.md](ARTWORK.md)).
- **UI Iconography:** Native Apple SF Symbols only (paired with accessible labels and tooltips).

---

## 2. Color Palettes & Surface Tokens

### 2.1 Five Selectable Accent Palettes (`SequoiaPaletteTokens`)

| Palette ID | Display Name | Dark Accent | Light Accent | Dark Soft Tint | Light Soft Tint |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `monochrome` (default) | Pure Monochrome | `#E4E4E7` | `#18181B` | `rgba(255,255,255,0.12)` | `rgba(24,24,27,0.08)` |
| `macos-blue` | macOS Blue | `#0A84FF` | `#007AFF` | `rgba(10,132,255,0.18)` | `rgba(0,122,255,0.12)` |
| `obsidian-cyan` | Obsidian Cyan | `#22D3EE` | `#0891B2` | `rgba(34,211,238,0.16)` | `rgba(8,145,178,0.12)` |
| `warm-titanium` | Warm Titanium | `#D6C7B8` | `#736254` | `rgba(214,199,184,0.16)` | `rgba(115,98,84,0.12)` |
| `emerald` | Forest Emerald | `#34D399` | `#059669` | `rgba(52,211,153,0.16)` | `rgba(5,150,105,0.12)` |

### 2.2 Light & Dark Theme Tokens (`SequoiaThemeTokens`)

- **Viewport Surface (Opaque behind live `WKWebView` — zero stacked blur):** `#111216` (Dark) / `#FFFFFF` (Light).
- **Semantic Status Colors:** Use named tokens (`SequoiaThemeTokens` + WCAG-checked status fills/strokes verified by `SequoiaContrast.contrastRatio` >= 4.5:1 for body text and >= 3:1 for large text/controls).
- **Private Browsing Accent:** Distinct subdued private-mode indicator across chrome and badges without altering user-selected palette settings.

---

## 3. Vibrancy, Materials & Energy Adaptation (`SequoiaVibrancyTokens`, `VibrancyBackdropView`)

| Vibrancy ID | Display Name | `NSVisualEffectView.Material` | Default State |
| :--- | :--- | :--- | :--- |
| `ultra-thin` (default) | Ultra Thin | `.hudWindow` | `.followsWindowActiveState` |
| `thin` | Thin | `.sidebar` | `.followsWindowActiveState` |
| `solid-minimal` | Solid Minimal | `.windowBackground` | `.followsWindowActiveState` |

- **Compositing Invariant:** Vibrancy applies **only** to browser chrome, popovers, and the Start Page. Live web viewports render over an opaque backing surface (`viewportSurface`) with zero stacked blur.
- **Low Power Mode Adaptation:** When `AppPowerState.isLowPowerModeEnabled` is active, `VibrancyBackdropView` falls back to its matched opaque surface tint to eliminate WindowServer Gaussian blur GPU cost while maintaining legibility and border contrast.

---

## 4. Layout Geometry, Spacing, Radii & Window Widths (`SequoiaLayoutMetrics`)

### 4.1 Three Native Tab Architectures

| Layout ID | Chrome Height / Width | Traffic-Light Clearance |
| :--- | :--- | :--- |
| `vertical-sidebar` (default) | Expanded sidebar: `216 pt` (`sidebarExpandedWidth`); Collapsed top strip: `40 pt` (`sidebarCollapsedBarHeight`) | `68 pt` (`trafficLightsSidebarLeadingInset`) |
| `compact-top` | Single unified bar: `42 pt` (`compactTopBarHeight`) | `74 pt` (`trafficLightsTopBarLeadingInset`) |
| `classic-top` | Tab strip `36 pt` (`classicTopTabRowHeight`) + Nav bar `38 pt` (`classicTopNavRowHeight`) = `74 pt` (`classicTopTotalHeight`) | `74 pt` (`trafficLightsTopBarLeadingInset`) |

### 4.2 Window Bounds & Responsive Width Thresholds

- **Minimum Window Size:** `640 × 460 pt` (`BrowserShellView.frame(minWidth: 640, minHeight: 460)`).
- **Reference Verification Widths:** Compact supported width (`720–860 pt`, testing layout compression on both sides of narrow/wide thresholds), Standard desktop width (`1180–1280 × 760–800 pt`), and Wide desktop width (`1440+ pt`).
- **Window Corner Radius:** `12 pt` (`windowCornerRadius`).

### 4.3 Corner Radius Scale (`CornerRadiusID`)

| Radius ID | Outer Radius | Inner Radius | Shape |
| :--- | :--- | :--- | :--- |
| `crisp` | `6 pt` | `4 pt` | `RoundedRectangle(cornerRadius: ..., style: .continuous)` |
| `native` (default) | `10 pt` | `7 pt` | `RoundedRectangle(cornerRadius: ..., style: .continuous)` |
| `soft` | `14 pt` | `10 pt` | `RoundedRectangle(cornerRadius: ..., style: .continuous)` |

### 4.4 Named Spacing, Typography & Overlay Tokens (`SequoiaSpacing`, `SequoiaTypography`, `SequoiaOverlayMetrics`)

All touched chrome, status/recovery banners, floating video HUDs, permission prompts, and popovers must reference named design tokens in `SequoiaDesignTokens.swift` rather than ad-hoc raw literals:
- **Spacing Scale (`4 pt` grid):** `xxs = 4`, `xs = 6`, `sm = 8`, `md = 12`, `lg = 16`, `xl = 20`, `xxl = 24`.
- **Typography Scale (macOS SF Pro / SF Mono):** `micro = 10`, `caption = 11`, `footnote = 12`, `body = 13`, `subheadline = 14`, `headline = 15`, `title = 18` (with `.monospacedDigit()` for timers, progress, and counters).
- **Floating Video Overlay (`FloatingVideoOverlayView`):** Default width `320 pt`, min width `240 pt`, max width `640 pt` (clamped to `45%` of available viewport width), viewport edge margin `16 pt`, HUD control button hit targets `>= 24 × 24 pt` (preferred `28 × 28 pt`), corner radius derived from `CornerRadiusID`.
- **Status & Recovery Banners (`BrowserShellView`):** Consistent max width, token padding (`sm`/`md`), continuous `CornerRadiusID` shapes, and accessible close/recovery buttons.

### 4.5 Scoped Chrome & Start Page Polish Tokens (`SequoiaChromePolishTokens`)

Phase 6.3 adds scoped visual polish constants to `SequoiaDesignTokens.swift` while keeping every existing global token, palette, radius, vibrancy material, and layout metric unchanged:
- **Start Page Composition:** `startPageContentMaxWidth = 580 pt`, `startPageSearchBarHeight = 46 pt`, `startPageHeaderLogoSize = 44 pt`, `startPageClockOffLogoSize = 38 pt`, `startPageClockFontSize = 34 pt`, `startPageFavoriteBadgeSize = 40 pt`, `startPageFavoriteGlyphSize = 15.5 pt`, `startPageAmbientGlowOpacity(isDark:)` (`0.05` dark / `0.035` light, disabled under Reduce Transparency or Increase Contrast).
- **Chrome Surface Hierarchy & Grouping:** `chromeGroupDividerWidth = 1 pt`, `chromeGroupDividerHeight = 14 pt`, `chromeTabSeparatorHeight = 14 pt`, `chromeActiveTabFill(isDark:)` (`white@11.5%` dark / `white@92%` light), `chromeActiveTabBorder(isDark:increasedContrast:)` (`white@15%/30%` dark / `black@10%/24%` light), and `chromeHoverTabFill(isDark:)` (`white@5.5%` dark / `black@4.5%` light).
- **Expanded Vertical Sidebar Dock:** Top navigation and address bar lead directly into Pinned Tabs and Scrollable Open Tabs; below a single hairline, the Spaces & Settings strip sits immediately beneath the tabs it switches, with the `SidebarMiniPlayerView` (`32 × 32 pt` artwork, `26 × 26 pt` play/pause control, inset `2.5 pt` continuous capsule progress track) anchored flush at the base of the `216 pt` sidebar.

---

## 5. Motion, Accessibility & Keyboard Focus

- **Motion Curves (`SequoiaMotion`):** `snappyDuration = 0.135s`, `commandPresentDuration = 0.140s`, curve `cubic-bezier(0.16, 1, 0.3, 1)`.
- **Reduce Motion:** When `@Environment(\.accessibilityReduceMotion)` is `true`, `SequoiaMotion.snappy` and `SequoiaMotion.commandPresent` return `nil` (instant transitions), and decorative animations stop.
- **Stage Isolation:** `WebViewStageNSView` disables implicit AppKit/CoreAnimation actions (`NSAnimationContext.allowsImplicitAnimation = false` + `CATransaction.setDisableActions(true)`) so chrome animations never corrupt or retain live `WKWebView` layers.
- **Keyboard & VoiceOver:** Full keyboard navigation preserved (`⌘L`, `⌘K`, `⌘T`, `⌘W`, `⇧⌘T`, `⌘R`, `⌘[`, `⌘]`, `⌘M` Minimize, `⇧⌘M` Music, `⌘,` Settings, `⌘F` Find, `Escape` dismisses popovers/fullscreen), visible focus rings, and explicit accessibility labels/identifiers on all interactive controls.
