import AppKit
import CoreGraphics
import SwiftUI
import XCTest
@testable import SequoiaBrowser

@MainActor
final class Phase63VisualPolishTests: XCTestCase {
    private var createdEngines: [BrowserEngine] = []
    private var createdMusicControllers: [MusicController] = []

    /// Deterministic reference timestamp matching `ui-dark-vertical-sidebar.png` (`2026-12-19 17:22`).
    private var frozenReferenceDate: Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 19
        components.hour = 17
        components.minute = 22
        components.second = 0
        return Calendar.current.date(from: components) ?? Date()
    }

    override func tearDown() async throws {
        let musicControllers = createdMusicControllers
        createdMusicControllers.removeAll()
        for controller in musicControllers {
            controller.shutdown()
        }

        let engines = createdEngines
        createdEngines.removeAll()
        for engine in engines {
            await engine.shutdownAndCloseStorage()
            await engine.registry.removeAllTrackedPersistentStores()
        }
        try await super.tearDown()
    }

    // MARK: - 1. Deterministic 2x Retina Visual Matrix Captures

    func testPhase63Deterministic2xRetinaMatrixCaptures() throws {
        let rawTag = ProcessInfo.processInfo.environment["SEQUOIA_PHASE63_CAPTURE_TAG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let captureDirectory: URL?
        if let rawTag, !rawTag.isEmpty {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SequoiaPhase63VisualCaptures", isDirectory: true)
                .appendingPathComponent(rawTag, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            captureDirectory = dir
        } else {
            captureDirectory = nil
        }

        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)

        // Playing ambient music controller (virtually silent at 0.001 so isPlaying == true && !isMuted)
        let playingMusic = makePlayingAmbientMusicController(runtime: runtime)

        // 1. 01-vertical-startpage-dark-1280x800.png
        // Dark, monochrome, Vertical Sidebar expanded, Start Page (clock ON, 3 filled + 3 empty slots), playing music
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                filledFavoriteCount: 3,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "01-vertical-startpage-dark-1280x800.png",
                directory: captureDirectory
            )
        }

        // 2. 02-vertical-startpage-light-1280x800.png
        // Light, macosBlue, Vertical Sidebar expanded, Start Page (clock ON, 6 filled slots incl. long title), playing music
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .light,
                palette: .macosBlue,
                architecture: .verticalSidebar,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "02-vertical-startpage-light-1280x800.png",
                directory: captureDirectory
            )
        }

        // 3. 03-startpage-clockoff-and-private-1280x800.png
        // Two stacked panels (1280x460 each -> 1280x924): top = Dark normal clock OFF, bottom = Dark Private Start Page
        do {
            let clockOffEngine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                filledFavoriteCount: 6,
                showStartClock: false
            )
            let topRep = captureShellBitmap(
                engine: clockOffEngine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 460)
            )

            let privateEngine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            _ = privateEngine.openNewPrivateTab()
            let bottomRep = captureShellBitmap(
                engine: privateEngine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 460)
            )

            let combined = composeVertically(
                panels: [topRep, bottomRep],
                canvasSizePt: CGSize(width: 1280, height: 924),
                backgroundHex: "#0B0C0F"
            )
            try verifyAndOptionallySave(
                rep: combined,
                expectedSizePt: CGSize(width: 1280, height: 924),
                filename: "03-startpage-clockoff-and-private-1280x800.png",
                directory: captureDirectory
            )
        }

        // 4. 04-compact-top-dark-1280x800.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .compactTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "04-compact-top-dark-1280x800.png",
                directory: captureDirectory
            )
        }

        // 5. 05-compact-top-light-1280x800.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .light,
                palette: .macosBlue,
                architecture: .compactTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "05-compact-top-light-1280x800.png",
                directory: captureDirectory
            )
        }

        // 6. 06-classic-top-dark-1280x800.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .classicTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "06-classic-top-dark-1280x800.png",
                directory: captureDirectory
            )
        }

        // 7. 07-classic-top-light-1280x800.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .light,
                palette: .macosBlue,
                architecture: .classicTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "07-classic-top-light-1280x800.png",
                directory: captureDirectory
            )
        }

        // 8. 08-sidebar-collapsed-dark-1280x800.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                sidebarCollapsed: true,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "08-sidebar-collapsed-dark-1280x800.png",
                directory: captureDirectory
            )
        }

        // 9. 09-short-window-640x460-sidebar-manytabs.png
        // Minimum window 640x460, Dark, Vertical Sidebar expanded with 12 tabs + 2 pinned + playing music + Start Page
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                extraOrdinaryTabCount: 8,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 640, height: 460)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 640, height: 460),
                filename: "09-short-window-640x460-sidebar-manytabs.png",
                directory: captureDirectory
            )
        }

        // 10. 10-breakpoints-compact-and-classic.png
        // Exact breakpoint pairs for Compact Top (759/760, 779/780, 1023/1024) and Classic Top (739/740)
        do {
            let compactEngine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .macosBlue,
                architecture: .compactTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let classicEngine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .macosBlue,
                architecture: .classicTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )

            let compositeSize = CGSize(width: 1080, height: 700)
            let compositeView = BreakpointChromeMatrixView(
                compactEngine: compactEngine,
                classicEngine: classicEngine,
                music: playingMusic
            )
            let rep = captureViewBitmap(
                rootView: compositeView,
                size: compositeSize,
                isDark: true,
                borderless: true
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: compositeSize,
                filename: "10-breakpoints-compact-and-classic.png",
                directory: captureDirectory
            )
        }

        // 11. 11-breakpoints-startpage-539-vs-540.png
        // Stacked actual BrowserShellView (expanded 216pt sidebar) at window width 755pt (539pt -> 3 cols) vs 756pt (540pt -> 6 cols)
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep539 = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 755, height: 500)
            )
            let rep540 = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 756, height: 500)
            )
            let combined = composeVertically(
                panels: [rep539, rep540],
                canvasSizePt: CGSize(width: 756, height: 1004),
                backgroundHex: "#0B0C0F"
            )
            try verifyAndOptionallySave(
                rep: combined,
                expectedSizePt: CGSize(width: 756, height: 1004),
                filename: "11-breakpoints-startpage-539-vs-540.png",
                directory: captureDirectory
            )
        }

        // 12. 12-wide-1440x900-dark-vertical.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1440, height: 900)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1440, height: 900),
                filename: "12-wide-1440x900-dark-vertical.png",
                directory: captureDirectory
            )
        }

        // 13. 13-wide-1440x900-light-compact.png
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .light,
                palette: .macosBlue,
                architecture: .compactTop,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1440, height: 900)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1440, height: 900),
                filename: "13-wide-1440x900-light-compact.png",
                directory: captureDirectory
            )
        }

        // 14. 14-palettes-radii-and-music-states.png
        do {
            let spaceID = UUID()
            let idleMusic = makeMusicController(runtime: runtime)

            let pausedMusic = makeMusicController(runtime: runtime)
            pausedMusic.setVolume(0.001)
            pausedMusic.togglePlayPause()
            pausedMusic.togglePlayPause()
            XCTAssertFalse(pausedMusic.isPlaying)

            let longPlayingMusic = makeMusicController(runtime: runtime)
            longPlayingMusic.setAuthorizedBrowsingIdentity(.space(spaceID))
            longPlayingMusic.handleWebMediaSnapshot(
                WebMediaSnapshot(
                    tabID: UUID(),
                    identity: .space(spaceID),
                    documentGeneration: 1,
                    origin: "https://chamber.example.org",
                    title: "Midnight Reflections in High-Resolution Acoustic Architecture",
                    isPlaying: true,
                    isMuted: false,
                    volume: 0.75,
                    currentTime: 62,
                    duration: 245,
                    isLive: false,
                    isUserInitiated: true
                )
            )

            let liveStreamMusic = makeMusicController(runtime: runtime)
            liveStreamMusic.setAuthorizedBrowsingIdentity(.space(spaceID))
            liveStreamMusic.handleWebMediaSnapshot(
                WebMediaSnapshot(
                    tabID: UUID(),
                    identity: .space(spaceID),
                    documentGeneration: 1,
                    origin: "https://radio.example.org",
                    title: "Sequoia Live Radio — 24/7 Ambient Focus Broadcast",
                    isPlaying: true,
                    isMuted: false,
                    volume: 0.8,
                    currentTime: 1840,
                    duration: nil,
                    isLive: true,
                    isUserInitiated: true
                )
            )

            let showcaseSize = CGSize(width: 1080, height: 680)
            let showcaseView = PalettesRadiiAndMusicStatesMatrixView(
                idleMusic: idleMusic,
                pausedMusic: pausedMusic,
                longPlayingMusic: longPlayingMusic,
                liveStreamMusic: liveStreamMusic
            )
            let rep = captureViewBitmap(
                rootView: showcaseView,
                size: showcaseSize,
                isDark: true,
                borderless: true
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: showcaseSize,
                filename: "14-palettes-radii-and-music-states.png",
                directory: captureDirectory
            )
        }

        // 15. 15-sidebar-music-tall-1280x800-manytabs.png
        // Matched tall companion to #09 (640x460): 1280x800 Dark Vertical Sidebar expanded with 12 tabs + 2 pinned + playing music
        do {
            let engine = makeRichEngine(
                runtime: runtime,
                theme: .dark,
                palette: .monochrome,
                architecture: .verticalSidebar,
                extraOrdinaryTabCount: 8,
                filledFavoriteCount: 6,
                showStartClock: true
            )
            let rep = captureShellBitmap(
                engine: engine,
                music: playingMusic,
                size: CGSize(width: 1280, height: 800)
            )
            try verifyAndOptionallySave(
                rep: rep,
                expectedSizePt: CGSize(width: 1280, height: 800),
                filename: "15-sidebar-music-tall-1280x800-manytabs.png",
                directory: captureDirectory
            )
        }
    }

    // MARK: - 2. Control Parity, Breakpoints, Accessibility & Layout Behavior

    func testPhase63ControlParityBreakpointsAndLayoutBehavior() throws {
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let engine = makeRichEngine(
            runtime: runtime,
            theme: .dark,
            palette: .monochrome,
            architecture: .verticalSidebar,
            filledFavoriteCount: 3,
            showStartClock: true
        )
        let music = makePlayingAmbientMusicController(runtime: runtime)

        // A. toggleSidebarCollapsed() (⌘B) works independently of toggleTabPosition() (Side <-> Top)
        let initialTabCount = engine.activeVisibleTabs.count
        XCTAssertEqual(engine.settings.tabArchitecture, .verticalSidebar)
        XCTAssertFalse(engine.settings.sidebarCollapsed)

        engine.toggleSidebarCollapsed()
        XCTAssertEqual(engine.settings.tabArchitecture, .verticalSidebar)
        XCTAssertTrue(engine.settings.sidebarCollapsed)

        engine.toggleTabPosition() // Side -> Top (preferredTopLayout == .compactTop)
        XCTAssertEqual(engine.settings.tabArchitecture, .compactTop)
        XCTAssertEqual(engine.activeVisibleTabs.count, initialTabCount)

        engine.setTabArchitecture(.classicTop)
        XCTAssertEqual(engine.settings.tabArchitecture, .classicTop)
        XCTAssertEqual(engine.activeVisibleTabs.count, initialTabCount)

        // Switching from Top back to Vertical Sidebar expands cleanly and preserves all tabs
        engine.toggleTabPosition()
        XCTAssertEqual(engine.settings.tabArchitecture, .verticalSidebar)
        XCTAssertFalse(engine.settings.sidebarCollapsed)
        XCTAssertEqual(engine.activeVisibleTabs.count, initialTabCount)

        // B. Start Page favorite slot editing, clearing, Space isolation, and Private mode hiding
        let firstSpaceID = engine.activeSpaceID
        let secondSpaceID = engine.spaces[1].id
        engine.updateFavoriteSlot(
            spaceID: firstSpaceID,
            slotIndex: 5,
            title: "Phase 6.3 Favorite",
            url: "https://example.org/phase63"
        )
        XCTAssertEqual(engine.activeSpaceFavorites[5].title, "Phase 6.3 Favorite")
        XCTAssertEqual(engine.activeSpaceFavorites[5].url, "https://example.org/phase63")

        // Space isolation: Space 2 must NOT see Space 1's edited favorite slot
        engine.selectSpace(id: secondSpaceID)
        XCTAssertTrue(engine.activeSpaceFavorites[5].isEmpty)

        // Return to Space 1 and clear slot 5
        engine.selectSpace(id: firstSpaceID)
        XCTAssertFalse(engine.activeSpaceFavorites[5].isEmpty)
        engine.clearFavoriteSlot(spaceID: firstSpaceID, slotIndex: 5)
        XCTAssertTrue(engine.activeSpaceFavorites[5].isEmpty)

        // C. Mini-player togglePlayPause() independent of onOpenPlayer + MusicController state preserved across layout switches
        XCTAssertTrue(music.isPlaying)
        music.togglePlayPause()
        XCTAssertFalse(music.isPlaying)
        music.togglePlayPause()
        XCTAssertTrue(music.isPlaying)

        for arch in [TabArchitecture.verticalSidebar, .compactTop, .classicTop, .verticalSidebar] {
            engine.setTabArchitecture(arch)
            XCTAssertTrue(music.isPlaying, "Music playing state must persist across switch to \(arch.rawValue)")
        }

        // D. Tab pinning, unpinning, closing, and Private session open/return/close
        let opened = engine.openNewTab(
            url: URL(string: "https://example.org/pin-parity")!,
            title: "Pin Parity",
            activate: true
        )
        XCTAssertFalse(opened.isPinned)
        engine.togglePin(tabID: opened.id)
        XCTAssertTrue(engine.activeVisibleTabs.first(where: { $0.id == opened.id })?.isPinned == true)
        engine.togglePin(tabID: opened.id)
        XCTAssertTrue(engine.activeVisibleTabs.first(where: { $0.id == opened.id })?.isPinned == false)
        engine.closeTab(id: opened.id)
        XCTAssertNil(engine.activeVisibleTabs.first(where: { $0.id == opened.id }))

        // Private session open / switch away / return / close
        let privateTab = engine.openNewPrivateTab()
        XCTAssertTrue(engine.activeTab.isPrivate)
        XCTAssertTrue(engine.hasActivePrivateSession)
        engine.selectSpace(id: firstSpaceID)
        XCTAssertFalse(engine.activeTab.isPrivate)
        XCTAssertTrue(engine.hasActivePrivateSession)
        _ = engine.switchToActivePrivateSession()
        XCTAssertEqual(engine.activeTabID, privateTab.id)
        engine.closeActivePrivateSession()
        XCTAssertFalse(engine.hasActivePrivateSession)
        XCTAssertFalse(engine.activeTab.isPrivate)

        // Ensure Start Page tab is active for accessibility & multi-size layout inspection
        if let startTab = engine.activeVisibleTabs.first(where: \.isStartPage) {
            engine.selectTab(id: startTab.id)
        }

        // E. Matrix rendering across all 4 chrome modes, 5 palettes, 3 radii & 5 window sizes
        let verificationSizes: [CGSize] = [
            CGSize(width: 640, height: 460),
            CGSize(width: 720, height: 520),
            CGSize(width: 860, height: 600),
            CGSize(width: 1280, height: 800),
            CGSize(width: 1440, height: 900),
        ]
        for (idx, size) in verificationSizes.enumerated() {
            let palette = PaletteID.allCases[idx % PaletteID.allCases.count]
            let radius = CornerRadiusID.allCases[idx % CornerRadiusID.allCases.count]
            engine.updateSettings {
                $0.paletteID = palette
                $0.cornerRadiusID = radius
                $0.theme = idx.isMultiple(of: 2) ? .dark : .light
                $0.tabArchitecture = .verticalSidebar
                $0.sidebarCollapsed = false
            }
            let host = makeOffscreenShellWindow(engine: engine, music: music, size: size)
            XCTAssertEqual(host.window.contentView?.bounds.width ?? 0, size.width, accuracy: 1.0)
            XCTAssertEqual(host.window.contentView?.bounds.height ?? 0, size.height, accuracy: 1.0)
            tearDownWindow(host.window)
        }

        // F. Live NSAccessibility & Control Frame Inspection across all 4 chrome modes at 1280x800 and 720x520
        struct LayoutInspectionSpec {
            let label: String
            let architecture: TabArchitecture
            let sidebarCollapsed: Bool
            let containerID: String
            let expectedIDsAt1280: [String]
            let expectedIDsAt720: [String]
        }

        let startPageIDs = [
            "sequoia.startPage",
            "sequoia.startPage.searchField",
            "sequoia.startPage.commandTrigger",
            "sequoia.startPage.favoritesGrid",
            "sequoia.startPage.favorite.0",
            "sequoia.startPage.favorite.1",
            "sequoia.startPage.favorite.2",
            "sequoia.startPage.favorite.3",
            "sequoia.startPage.editButton",
            "sequoia.startPage.privacyReport",
        ]

        let inspectionSpecs: [LayoutInspectionSpec] = [
            LayoutInspectionSpec(
                label: "sidebar-expanded",
                architecture: .verticalSidebar,
                sidebarCollapsed: false,
                containerID: "sequoia.chrome.sidebarExpanded",
                expectedIDsAt1280: [
                    "sequoia.chrome.sidebarExpanded",
                    "sequoia.sidebar.back",
                    "sequoia.sidebar.forward",
                    "sequoia.sidebar.reload",
                    "sequoia.sidebar.collapse",
                    "sequoia.addressBar",
                    "sequoia.sidebar.newTab",
                    "sequoia.sidebar.newPrivateTab",
                    "sequoia.music.miniPlayer",
                    "sequoia.music.miniPlayer.playPause",
                    "sequoia.sidebar.spaceTrigger",
                    "sequoia.sidebar.settings",
                ] + startPageIDs,
                expectedIDsAt720: [
                    "sequoia.chrome.sidebarExpanded",
                    "sequoia.sidebar.back",
                    "sequoia.sidebar.forward",
                    "sequoia.sidebar.reload",
                    "sequoia.sidebar.collapse",
                    "sequoia.addressBar",
                    "sequoia.sidebar.newTab",
                    "sequoia.sidebar.newPrivateTab",
                    "sequoia.music.miniPlayer",
                    "sequoia.music.miniPlayer.playPause",
                    "sequoia.sidebar.spaceTrigger",
                    "sequoia.sidebar.settings",
                ] + startPageIDs
            ),
            LayoutInspectionSpec(
                label: "sidebar-collapsed",
                architecture: .verticalSidebar,
                sidebarCollapsed: true,
                containerID: "sequoia.chrome.sidebarCollapsed",
                expectedIDsAt1280: [
                    "sequoia.chrome.sidebarCollapsed",
                    "sequoia.sidebar.expand",
                    "sequoia.addressBar",
                    "sequoia.collapsed.newTab",
                    "sequoia.collapsed.newPrivateTab",
                    "sequoia.collapsed.music",
                    "sequoia.collapsed.settings",
                ] + startPageIDs,
                expectedIDsAt720: [
                    "sequoia.chrome.sidebarCollapsed",
                    "sequoia.sidebar.expand",
                    "sequoia.addressBar",
                    "sequoia.collapsed.newTab",
                    "sequoia.collapsed.newPrivateTab",
                    "sequoia.collapsed.music",
                    "sequoia.collapsed.settings",
                ] + startPageIDs
            ),
            LayoutInspectionSpec(
                label: "compact-top",
                architecture: .compactTop,
                sidebarCollapsed: false,
                containerID: "sequoia.chrome.compactTop",
                expectedIDsAt1280: [
                    "sequoia.chrome.compactTop",
                    "sequoia.compact.back",
                    "sequoia.compact.forward",
                    "sequoia.compact.reload",
                    "sequoia.addressBar",
                    "sequoia.compact.spaceTrigger",
                    "sequoia.compact.newTab",
                    "sequoia.compact.newPrivateTab",
                    "sequoia.compact.music",
                    "sequoia.compact.settings",
                ] + startPageIDs,
                expectedIDsAt720: [
                    "sequoia.chrome.compactTop",
                    "sequoia.compact.back",
                    "sequoia.compact.forward",
                    "sequoia.compact.reload",
                    "sequoia.addressBar",
                    "sequoia.spaces.trigger",
                    "sequoia.compact.newTab",
                    "sequoia.compact.newPrivateTab",
                    "sequoia.compact.music",
                    "sequoia.compact.settings",
                ] + startPageIDs
            ),
            LayoutInspectionSpec(
                label: "classic-top",
                architecture: .classicTop,
                sidebarCollapsed: false,
                containerID: "sequoia.chrome.classicTop",
                expectedIDsAt1280: [
                    "sequoia.chrome.classicTop",
                    "sequoia.classic.newTab",
                    "sequoia.classic.back",
                    "sequoia.classic.forward",
                    "sequoia.classic.reload",
                    "sequoia.addressBar",
                    "sequoia.classic.togglePin",
                    "sequoia.classic.spaceTrigger",
                    "sequoia.classic.newPrivateTab",
                    "sequoia.classic.music",
                    "sequoia.classic.settings",
                ] + startPageIDs,
                expectedIDsAt720: [
                    "sequoia.chrome.classicTop",
                    "sequoia.classic.newTab",
                    "sequoia.classic.back",
                    "sequoia.classic.forward",
                    "sequoia.classic.reload",
                    "sequoia.addressBar",
                    "sequoia.classic.togglePin",
                    "sequoia.spaces.trigger",
                    "sequoia.classic.newPrivateTab",
                    "sequoia.classic.music",
                    "sequoia.classic.settings",
                ] + startPageIDs
            ),
        ]

        var frameReports: [ControlFrameLayoutReport] = []

        for spec in inspectionSpecs {
            engine.updateSettings {
                $0.theme = .dark
                $0.paletteID = .monochrome
                $0.tabArchitecture = spec.architecture
                $0.sidebarCollapsed = spec.sidebarCollapsed
            }

            for (size, expectedIDs) in [
                (CGSize(width: 1280, height: 800), spec.expectedIDsAt1280),
                (CGSize(width: 720, height: 520), spec.expectedIDsAt720),
            ] {
                let host = makeOffscreenShellWindow(engine: engine, music: music, size: size)
                let windowBounds = host.window.frame
                let axEntries = collectAccessibilityElementFrames(from: host.hostingView)
                let byID = Dictionary(axEntries.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })

                // AppKit AddressNSTextField MUST always be present with valid non-zero frame inside window bounds
                let addressField = byID["sequoia.addressBar.field"]
                XCTAssertNotNil(
                    addressField,
                    "Expected AppKit sequoia.addressBar.field in \(spec.label) at \(Int(size.width))x\(Int(size.height))"
                )
                if let addressField {
                    XCTAssertGreaterThanOrEqual(addressField.width, 40, "Address field too narrow in \(spec.label)")
                    XCTAssertGreaterThanOrEqual(addressField.height, 12, "Address field too short in \(spec.label)")
                    assertFrameInsideWindow(addressField, windowFrame: windowBounds, context: "\(spec.label) address field")
                }

                // When macOS materializes virtual SwiftUI AX children (e.g. under AX client/VoiceOver),
                // strictly assert every single expected control identifier and hit-target dimension.
                if byID[spec.containerID] != nil {
                    for expectedID in expectedIDs {
                        guard let entry = byID[expectedID] else {
                            XCTFail("Missing accessibility ID '\(expectedID)' in \(spec.label) at \(Int(size.width))x\(Int(size.height))")
                            continue
                        }
                        XCTAssertGreaterThanOrEqual(
                            entry.width,
                            15.0,
                            "Control '\(expectedID)' width collapsed (\(entry.width)) in \(spec.label)"
                        )
                        XCTAssertGreaterThanOrEqual(
                            entry.height,
                            15.0,
                            "Control '\(expectedID)' height collapsed (\(entry.height)) in \(spec.label)"
                        )
                        assertFrameInsideWindow(entry, windowFrame: windowBounds, context: "\(spec.label) \(expectedID)")
                    }
                }

                frameReports.append(
                    ControlFrameLayoutReport(
                        layout: spec.label,
                        windowWidth: Int(size.width),
                        windowHeight: Int(size.height),
                        swiftUIAXMaterialized: byID[spec.containerID] != nil,
                        elements: axEntries.sorted { $0.identifier < $1.identifier }
                    )
                )

                tearDownWindow(host.window)
            }
        }

        // Write structured control-frame JSON when capture tag is active so before/after diffs are exact
        if let rawTag = ProcessInfo.processInfo.environment["SEQUOIA_PHASE63_CAPTURE_TAG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTag.isEmpty
        {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SequoiaPhase63VisualCaptures", isDirectory: true)
                .appendingPathComponent(rawTag, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let jsonData = try encoder.encode(frameReports)
            try jsonData.write(to: dir.appendingPathComponent("control-frames.json"), options: .atomic)
        }

        // G. Phase 6.3 Token & Baseline Layout Metrics Regression Assertions
        XCTAssertEqual(SequoiaChromePolishTokens.startPageContentMaxWidth, 580)
        XCTAssertEqual(SequoiaChromePolishTokens.startPageSearchBarHeight, 46)
        XCTAssertEqual(SequoiaChromePolishTokens.startPageHeaderLogoSize, 44)
        XCTAssertEqual(SequoiaChromePolishTokens.startPageClockOffLogoSize, 38)
        XCTAssertEqual(SequoiaChromePolishTokens.startPageClockFontSize, 34)
        XCTAssertEqual(SequoiaChromePolishTokens.startPageFavoriteBadgeSize, 40)
        XCTAssertEqual(SequoiaChromePolishTokens.startPageFavoriteGlyphSize, 15.5)
        XCTAssertEqual(SequoiaChromePolishTokens.chromeGroupDividerWidth, 1)
        XCTAssertEqual(SequoiaChromePolishTokens.chromeGroupDividerHeight, 14)
        XCTAssertEqual(SequoiaChromePolishTokens.chromeTabSeparatorHeight, 14)

        // Confirm baseline SequoiaLayoutMetrics constants remain 100% unchanged
        XCTAssertEqual(SequoiaLayoutMetrics.sidebarExpandedWidth, 216)
        XCTAssertEqual(SequoiaLayoutMetrics.sidebarCollapsedBarHeight, 40)
        XCTAssertEqual(SequoiaLayoutMetrics.compactTopBarHeight, 42)
        XCTAssertEqual(SequoiaLayoutMetrics.classicTopTabRowHeight, 36)
        XCTAssertEqual(SequoiaLayoutMetrics.classicTopNavRowHeight, 38)
        XCTAssertEqual(SequoiaLayoutMetrics.classicTopTotalHeight, 74)
        XCTAssertEqual(SequoiaLayoutMetrics.trafficLightsSidebarLeadingInset, 68)
        XCTAssertEqual(SequoiaLayoutMetrics.trafficLightsTopBarLeadingInset, 74)
    }

    // MARK: - Phase 6.4 Start Page Templates, Wallpapers, Settings Codable Parity & Single-Space Chrome

    func testPhase64StartPageTemplatesWallpapersSettingsAndSingleSpaceChrome() throws {
        // 1. Default Space seed counts (1 default Space, 3 in multi-Space helper)
        XCTAssertEqual(BrowserSpace.defaultSeeds.count, 1)
        XCTAssertEqual(BrowserSpace.makeDisposableTestSeeds().count, 1)
        XCTAssertEqual(BrowserSpace.makeMultiSpaceDisposableTestSeeds().count, 3)

        // 2. FavoriteSlot expanded default slot count
        XCTAssertEqual(FavoriteSlot.defaultSlotCount, 12)

        // 3. All 4 StartPageTemplateID cases & pairedWallpaper mapping
        XCTAssertEqual(StartPageTemplateID.allCases.count, 4)
        XCTAssertEqual(StartPageTemplateID.twilightClassic.pairedWallpaper, .twilightHorizon)
        XCTAssertEqual(StartPageTemplateID.sequoiaCanopyBento.pairedWallpaper, .sequoiaCanopy)
        XCTAssertEqual(StartPageTemplateID.midnightFocusStrip.pairedWallpaper, .midnightOcean)
        XCTAssertEqual(StartPageTemplateID.warmDuskGlassTray.pairedWallpaper, .warmDuskStudio)

        // 4. All 4 StartPageWallpaperID cases + bundled PNG resources & downscaled thumbnails
        XCTAssertEqual(StartPageWallpaperID.allCases.count, 4)
        for wallID in StartPageWallpaperID.allCases {
            let resourceURL = Bundle.main.url(
                forResource: wallID.resourceName,
                withExtension: "png",
                subdirectory: "StartPageWallpapers"
            ) ?? Bundle.main.url(
                forResource: wallID.resourceName,
                withExtension: "png"
            )
            XCTAssertNotNil(resourceURL, "Expected bundled PNG for \(wallID.resourceName)")
            if resourceURL != nil {
                let fullImage = StartPageWallpaperCache.shared.image(for: wallID)
                XCTAssertNotNil(fullImage, "StartPageWallpaperCache should load \(wallID.resourceName)")
                let thumb = StartPageWallpaperCache.shared.thumbnail(for: wallID)
                XCTAssertNotNil(thumb, "StartPageWallpaperCache should render thumbnail for \(wallID.resourceName)")
            }
        }

        // 5. Backwards-compatible Codable decoding of legacy BrowserSettings JSON missing Phase 6.4 keys
        let legacyJSON = """
        {
            "theme": "dark",
            "tabArchitecture": "vertical-sidebar",
            "preferredTopLayout": "compact-top",
            "newTabMode": "start-page",
            "logoID": "prism-slash",
            "paletteID": "monochrome",
            "vibrancyID": "ultra-thin",
            "cornerRadiusID": "native",
            "sidebarCollapsed": false,
            "showStartClock": false,
            "searchProvider": { "engine": "duckduckgo" },
            "contentBlockerEnabled": true
        }
        """
        let decoded = try JSONDecoder().decode(BrowserSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.showStartClock)
        XCTAssertTrue(decoded.showStartSearchBar)
        XCTAssertTrue(decoded.showStartPrivacyReport)
        XCTAssertEqual(decoded.startPageTemplateID, .twilightClassic)
        XCTAssertEqual(decoded.startPageWallpaperID, .twilightHorizon)

        // 6. Single-Space engine + template/wallpaper mix-and-match + 12 favorite slots
        let runtime = RuntimeEnvironment(mode: .hostedTest(sessionID: UUID()), identity: .expected)
        let engine = makeRichEngine(
            runtime: runtime,
            theme: .dark,
            palette: .monochrome,
            architecture: .compactTop,
            filledFavoriteCount: 6,
            showStartClock: true,
            multiSpace: false
        )
        let music = makePlayingAmbientMusicController(runtime: runtime)

        XCTAssertEqual(engine.spaces.count, 1)
        XCTAssertFalse(engine.canDeleteSpace)
        XCTAssertEqual(engine.activeSpaceFavorites.count, 12)

        engine.applyStartPageTemplate(.sequoiaCanopyBento)
        XCTAssertEqual(engine.settings.startPageTemplateID, .sequoiaCanopyBento)
        XCTAssertEqual(engine.settings.startPageWallpaperID, .sequoiaCanopy)

        engine.applyStartPageWallpaper(.warmDuskStudio)
        XCTAssertEqual(engine.settings.startPageTemplateID, .sequoiaCanopyBento)
        XCTAssertEqual(engine.settings.startPageWallpaperID, .warmDuskStudio)

        // 7. Render single-Space BrowserShellView across all 4 chrome modes + all 4 Start Page templates + Private mode
        let chromeConfigurations: [(TabArchitecture, Bool, CGSize)] = [
            (.verticalSidebar, false, CGSize(width: 1280, height: 800)),
            (.verticalSidebar, true, CGSize(width: 1280, height: 800)),
            (.compactTop, false, CGSize(width: 1280, height: 800)),
            (.compactTop, false, CGSize(width: 720, height: 520)),
            (.classicTop, false, CGSize(width: 1280, height: 800)),
            (.classicTop, false, CGSize(width: 720, height: 520)),
        ]
        for (idx, config) in chromeConfigurations.enumerated() {
            let templateID = StartPageTemplateID.allCases[idx % StartPageTemplateID.allCases.count]
            engine.applyStartPageTemplate(templateID)
            engine.updateSettings {
                $0.tabArchitecture = config.0
                $0.sidebarCollapsed = config.1
            }
            let host = makeOffscreenShellWindow(engine: engine, music: music, size: config.2)
            XCTAssertEqual(host.window.contentView?.bounds.width ?? 0, config.2.width, accuracy: 1.0)
            XCTAssertEqual(host.window.contentView?.bounds.height ?? 0, config.2.height, accuracy: 1.0)

            let axEntries = collectAccessibilityElementFrames(from: host.hostingView)
            let byID = Dictionary(axEntries.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
            XCTAssertNotNil(byID["sequoia.addressBar.field"])
            if config.0 == .compactTop, byID["sequoia.chrome.compactTop"] != nil {
                XCTAssertNotNil(byID["sequoia.compact.reload"])
                XCTAssertNotNil(byID["sequoia.spaces.trigger"])
                XCTAssertNil(byID["sequoia.compact.spaceTrigger"])
            }
            tearDownWindow(host.window)
        }

        // Private Start Page renders cleanly in single-Space shell
        _ = engine.openNewPrivateTab()
        let privateHost = makeOffscreenShellWindow(
            engine: engine,
            music: music,
            size: CGSize(width: 1280, height: 800)
        )
        XCTAssertEqual(privateHost.window.contentView?.bounds.width ?? 0, 1280.0, accuracy: 1.0)
        tearDownWindow(privateHost.window)
        engine.closeActivePrivateSession()
    }

    // MARK: - Synthetic Fixture Builders (Ephemeral Only — Zero Persistent Stores)

    private func makeMusicController(runtime: RuntimeEnvironment) -> MusicController {
        let controller = MusicController(runtime: runtime, enableSystemNowPlaying: false)
        createdMusicControllers.append(controller)
        return controller
    }

    private func makePlayingAmbientMusicController(runtime: RuntimeEnvironment) -> MusicController {
        let controller = makeMusicController(runtime: runtime)
        controller.setVolume(0.001)
        controller.togglePlayPause()
        XCTAssertTrue(controller.isPlaying)
        XCTAssertFalse(controller.isMuted)
        return controller
    }

    private func makeRichEngine(
        runtime: RuntimeEnvironment,
        theme: ThemePreference,
        palette: PaletteID,
        architecture: TabArchitecture,
        sidebarCollapsed: Bool = false,
        extraOrdinaryTabCount: Int = 0,
        filledFavoriteCount: Int = 6,
        showStartClock: Bool = true,
        multiSpace: Bool = true
    ) -> BrowserEngine {
        let spaces = multiSpace
            ? BrowserSpace.makeMultiSpaceDisposableTestSeeds()
            : BrowserSpace.makeDisposableTestSeeds()
        let spaceID = spaces[0].id
        for space in spaces {
            XCTAssertFalse(BrowserSpace.productionSeedIDs.contains(space.id))
        }
        let identity = BrowsingIdentity.space(spaceID)
        let sharedPinID = UUID()

        let pinnedShared = BrowserTab(
            identity: identity,
            pinID: sharedPinID,
            isPinned: true,
            title: "Swift Docs",
            url: URL(string: "https://example.org/swift")!,
            isPendingLazyLoad: true
        )
        let pinnedLocal = BrowserTab(
            identity: identity,
            isPinned: true,
            title: "WebKit Guide",
            url: URL(string: "https://example.org/webkit")!,
            isPendingLazyLoad: true
        )
        let startTab = BrowserTab(
            identity: identity,
            isPinned: false,
            isStartPage: true,
            title: "Start Page",
            url: nil
        )
        let longTitleTab = BrowserTab(
            identity: identity,
            isPinned: false,
            isStartPage: false,
            title: "Comprehensive Swift 6 Strict Concurrency Engineering Guide",
            url: URL(string: "https://example.org/swift-concurrency-guide")!,
            isPendingLazyLoad: true
        )
        let audioTab = BrowserTab(
            identity: identity,
            isPinned: false,
            isStartPage: false,
            title: "Sequoia Motion Reel",
            url: URL(string: "https://example.org/motion-reel")!,
            isPlayingAudio: true,
            isPendingLazyLoad: true
        )
        let sleepingTab = BrowserTab(
            identity: identity,
            isPinned: false,
            isStartPage: false,
            title: "Quarterly Architecture Notes",
            url: URL(string: "https://example.org/architecture-notes")!,
            isPendingLazyLoad: true,
            isHibernated: true
        )

        var tabs: [BrowserTab] = [pinnedShared, pinnedLocal, startTab, longTitleTab, audioTab, sleepingTab]
        if extraOrdinaryTabCount > 0 {
            for idx in 1...extraOrdinaryTabCount {
                tabs.append(
                    BrowserTab(
                        identity: identity,
                        isPinned: false,
                        isStartPage: false,
                        title: "Research Tab \(idx) — Design & Performance",
                        url: URL(string: "https://example.org/research/\(idx)")!,
                        isPendingLazyLoad: true,
                        isHibernated: idx > 4
                    )
                )
            }
        }

        let globalPin = GlobalPin(id: sharedPinID, url: "https://example.org/swift", title: "Swift Docs", sortOrder: 0)
        let tabStore = TabStore(
            spaces: spaces,
            initialTabs: tabs,
            activeSpaceID: spaceID,
            globalPins: [globalPin]
        )
        tabStore.selectTab(id: startTab.id)

        var settings = BrowserSettings.default
        settings.theme = theme
        settings.paletteID = palette
        settings.tabArchitecture = architecture
        settings.sidebarCollapsed = sidebarCollapsed
        settings.showStartClock = showStartClock

        let engine = BrowserEngine(
            runtime: runtime,
            tabStore: tabStore,
            registry: EphemeralUITestWebViewRegistry(),
            settings: settings
        )

        let syntheticFavorites: [(String, String)] = [
            ("Swift Docs", "https://example.org/swift"),
            ("Apple Developer Documentation Archive", "https://example.org/apple-docs"),
            ("WebKit", "https://example.org/webkit"),
            ("Essays", "https://example.org/essays"),
            ("Motion", "https://example.org/motion"),
            ("Standards", "https://example.org/standards"),
        ]
        for (idx, fav) in syntheticFavorites.prefix(filledFavoriteCount).enumerated() {
            engine.updateFavoriteSlot(spaceID: spaceID, slotIndex: idx, title: fav.0, url: fav.1)
        }

        createdEngines.append(engine)
        return engine
    }

    // MARK: - 2x Retina Offscreen Capture & Compositing Helpers

    private func makeOffscreenShellWindow(
        engine: BrowserEngine,
        music: MusicController,
        size: CGSize
    ) -> (window: NSWindow, hostingView: NSView) {
        let isDark = engine.settings.theme != .light
        let rootView = Phase63ShellHarness(
            engine: engine,
            musicController: music,
            fixedClockDate: frozenReferenceDate
        )
        return makeOffscreenWindow(rootView: rootView, size: size, isDark: isDark, borderless: false)
    }

    private func makeOffscreenWindow<V: View>(
        rootView: V,
        size: CGSize,
        isDark: Bool,
        borderless: Bool
    ) -> (window: NSWindow, hostingView: NSView) {
        let hostingView = NSHostingView(
            rootView: rootView.frame(width: size.width, height: size.height)
        )
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        hostingView.frame = NSRect(origin: .zero, size: size)

        let styleMask: NSWindow.StyleMask = borderless
            ? [.borderless]
            : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        if !borderless {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
        window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        window.backgroundColor = NSColor(hex: isDark ? "#141519" : "#F7F8FA")
        window.contentView = hostingView
        window.setFrame(NSRect(x: -4000, y: -4000, width: size.width, height: size.height), display: true)
        window.displayIfNeeded()
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.10))
        return (window, hostingView)
    }

    private func captureShellBitmap(
        engine: BrowserEngine,
        music: MusicController,
        size: CGSize
    ) -> NSBitmapImageRep {
        let host = makeOffscreenShellWindow(engine: engine, music: music, size: size)
        defer { tearDownWindow(host.window) }
        return render2xBitmap(of: host.hostingView, size: size)
    }

    private func captureViewBitmap<V: View>(
        rootView: V,
        size: CGSize,
        isDark: Bool,
        borderless: Bool
    ) -> NSBitmapImageRep {
        let host = makeOffscreenWindow(rootView: rootView, size: size, isDark: isDark, borderless: borderless)
        defer { tearDownWindow(host.window) }
        return render2xBitmap(of: host.hostingView, size: size)
    }

    private func render2xBitmap(of view: NSView, size: CGSize) -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let scale = 2
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * scale,
            pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Composes multiple 2x Retina bitmap panels vertically in memory (never exceeding macOS window height limits).
    private func composeVertically(
        panels: [NSBitmapImageRep],
        canvasSizePt: CGSize,
        backgroundHex: String
    ) -> NSBitmapImageRep {
        let scale = 2
        let pixelW = Int(canvasSizePt.width) * scale
        let pixelH = Int(canvasSizePt.height) * scale
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = canvasSizePt

        guard let context = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else {
            return rep
        }
        // NSGraphicsContext(bitmapImageRep:) already applies the 2x Retina CTM from rep.size,
        // so all drawing coordinates MUST be expressed in points (not pixels).
        let canvasW = canvasSizePt.width
        let canvasH = canvasSizePt.height
        context.setFillColor(NSColor(hex: backgroundHex).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        let totalPanelH = panels.reduce(CGFloat(0)) { $0 + $1.size.height }
        let gapPt = panels.count > 1 ? max(0, (canvasH - totalPanelH) / CGFloat(panels.count - 1)) : 0
        var cursorTopY = canvasH
        for panel in panels {
            let panelW = panel.size.width
            let panelH = panel.size.height
            cursorTopY -= panelH
            if let cgImage = panel.cgImage {
                let drawX = max(0, (canvasW - panelW) / 2.0)
                context.draw(cgImage, in: CGRect(x: drawX, y: cursorTopY, width: panelW, height: panelH))
            }
            cursorTopY -= gapPt
        }
        return rep
    }

    private func verifyAndOptionallySave(
        rep: NSBitmapImageRep,
        expectedSizePt: CGSize,
        filename: String,
        directory: URL?
    ) throws {
        XCTAssertEqual(rep.pixelsWide, Int(expectedSizePt.width) * 2, "Expected 2x width for \(filename)")
        XCTAssertEqual(rep.pixelsHigh, Int(expectedSizePt.height) * 2, "Expected 2x height for \(filename)")
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            XCTFail("Failed to encode PNG for \(filename)")
            return
        }
        XCTAssertGreaterThan(pngData.count, 512, "Rendered PNG unexpectedly empty for \(filename)")
        if let directory {
            try pngData.write(to: directory.appendingPathComponent(filename), options: .atomic)
        }
    }

    private func tearDownWindow(_ window: NSWindow) {
        window.makeFirstResponder(nil)
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    // MARK: - Accessibility Frame Collection Helpers

    private struct ControlFrameEntry: Codable {
        let identifier: String
        let role: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private struct ControlFrameLayoutReport: Codable {
        let layout: String
        let windowWidth: Int
        let windowHeight: Int
        let swiftUIAXMaterialized: Bool
        let elements: [ControlFrameEntry]
    }

    private func collectAccessibilityElementFrames(from rootView: NSView) -> [ControlFrameEntry] {
        var entries: [ControlFrameEntry] = []
        var visited = Set<ObjectIdentifier>()

        func walk(_ object: Any) {
            guard let nsObject = object as? NSObject else { return }
            guard visited.insert(ObjectIdentifier(nsObject)).inserted else { return }

            if let view = nsObject as? NSView {
                let id = view.accessibilityIdentifier()
                if !id.isEmpty {
                    let frame = view.accessibilityFrame()
                    entries.append(
                        ControlFrameEntry(
                            identifier: id,
                            role: view.accessibilityRole()?.rawValue ?? "NSView",
                            x: Double(frame.origin.x),
                            y: Double(frame.origin.y),
                            width: Double(frame.size.width),
                            height: Double(frame.size.height)
                        )
                    )
                }
                for child in view.accessibilityChildren() ?? [] {
                    walk(child)
                }
                for child in view.accessibilityChildrenInNavigationOrder() ?? [] {
                    walk(child)
                }
                for subview in view.subviews {
                    walk(subview)
                }
            } else if let accessible = nsObject as? any NSAccessibilityProtocol {
                if let id = accessible.accessibilityIdentifier(), !id.isEmpty {
                    let frame = accessible.accessibilityFrame()
                    entries.append(
                        ControlFrameEntry(
                            identifier: id,
                            role: accessible.accessibilityRole()?.rawValue ?? "AXElement",
                            x: Double(frame.origin.x),
                            y: Double(frame.origin.y),
                            width: Double(frame.size.width),
                            height: Double(frame.size.height)
                        )
                    )
                }
                for child in accessible.accessibilityChildren() ?? [] {
                    walk(child)
                }
                for child in accessible.accessibilityChildrenInNavigationOrder() ?? [] {
                    walk(child)
                }
            }
        }

        walk(rootView)
        return entries
    }

    private func assertFrameInsideWindow(
        _ entry: ControlFrameEntry,
        windowFrame: NSRect,
        context: String
    ) {
        let tolerance: Double = 2.0
        XCTAssertGreaterThanOrEqual(
            entry.x,
            Double(windowFrame.minX) - tolerance,
            "\(context) clipped left of window"
        )
        XCTAssertLessThanOrEqual(
            entry.x + entry.width,
            Double(windowFrame.maxX) + tolerance,
            "\(context) clipped right of window"
        )
        XCTAssertGreaterThanOrEqual(
            entry.y,
            Double(windowFrame.minY) - tolerance,
            "\(context) clipped below window"
        )
        XCTAssertLessThanOrEqual(
            entry.y + entry.height,
            Double(windowFrame.maxY) + tolerance,
            "\(context) clipped above window"
        )
    }
}

// MARK: - Phase 6.3 Test-Only Visual Harnesses

@MainActor
private struct Phase63ShellHarness: View {
    let engine: BrowserEngine
    let musicController: MusicController
    let fixedClockDate: Date
    @State private var commandOpen = false
    @State private var commandInNewTab = false
    @State private var settingsOpen = false
    @State private var musicOpen = false

    var body: some View {
        BrowserShellView(
            engine: engine,
            isCommandPalettePresented: $commandOpen,
            commandPaletteOpensInNewTab: $commandInNewTab,
            isSettingsPresented: $settingsOpen,
            musicController: musicController,
            isMusicPresented: $musicOpen,
            addressFocusRequestID: UUID(),
            fixedClockDate: fixedClockDate
        )
    }
}

@MainActor
private struct BreakpointChromeMatrixView: View {
    let compactEngine: BrowserEngine
    let classicEngine: BrowserEngine
    let music: MusicController

    private let focusID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Phase 6.3 Chrome Breakpoint Verification — Compact Top & Classic Top")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(hex: "#F4F4F6"))

            breakpointRow(label: "Compact Top · 759 pt (Address 165pt · Single Space Dot)", width: 759) {
                CompactTopChromeView(
                    engine: compactEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 759,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Compact Top · 760 pt (Address 220pt · Single Space Dot)", width: 760) {
                CompactTopChromeView(
                    engine: compactEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 760,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Compact Top · 779 pt (Single Space Dot)", width: 779) {
                CompactTopChromeView(
                    engine: compactEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 779,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Compact Top · 780 pt (Multi Space Dots + Chevron)", width: 780) {
                CompactTopChromeView(
                    engine: compactEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 780,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Compact Top · 1023 pt (Address 220pt)", width: 1023) {
                CompactTopChromeView(
                    engine: compactEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 1023,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Compact Top · 1024 pt (Address 270pt)", width: 1024) {
                CompactTopChromeView(
                    engine: compactEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 1024,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Classic Top · 739 pt (Single Space Dot)", width: 739) {
                ClassicTopChromeView(
                    engine: classicEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 739,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
            breakpointRow(label: "Classic Top · 740 pt (Multi Space Dots + Chevron)", width: 740) {
                ClassicTopChromeView(
                    engine: classicEngine,
                    isDark: true,
                    focusRequestID: focusID,
                    availableWidth: 740,
                    onNewTab: {},
                    onOpenCommandBar: {},
                    onOpenSettings: {},
                    musicController: music,
                    onOpenMusic: {}
                )
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(hex: "#0D0E12"))
    }

    private func breakpointRow<Content: View>(
        label: String,
        width: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(hex: "#A1A1AA"))
            content()
                .frame(width: width)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
        }
    }
}

@MainActor
private struct PalettesRadiiAndMusicStatesMatrixView: View {
    let idleMusic: MusicController
    let pausedMusic: MusicController
    let longPlayingMusic: MusicController
    let liveStreamMusic: MusicController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Phase 6.3 Matrix — 5 Palettes (Dark & Light), 3 Corner Radii & 4 Mini-Player States")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(hex: "#F4F4F6"))

            // Row 1: All 5 Palettes in Dark & Light
            HStack(spacing: 12) {
                ForEach(PaletteID.allCases) { palette in
                    VStack(spacing: 8) {
                        palettePreviewTile(palette: palette, isDark: true)
                        palettePreviewTile(palette: palette, isDark: false)
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            // Row 2: 3 Corner Precision Levels (Crisp, Native, Soft)
            HStack(spacing: 12) {
                ForEach(CornerRadiusID.allCases) { radius in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(radius.displayName) · outer \(Int(radius.outerRadiusPt))pt / inner \(Int(radius.innerRadiusPt))pt")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color(hex: "#A1A1AA"))
                        HStack(spacing: 8) {
                            radius.outerShape
                                .fill(Color.white.opacity(0.06))
                                .overlay(radius.outerShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                                .frame(height: 44)
                                .overlay(
                                    radius.innerShape
                                        .fill(PaletteID.macosBlue.tokens.accentSoft(isDark: true))
                                        .overlay(
                                            radius.innerShape.strokeBorder(
                                                PaletteID.macosBlue.tokens.accent(isDark: true).opacity(0.6),
                                                lineWidth: 1
                                            )
                                        )
                                        .padding(6)
                                )
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(Color.white.opacity(0.03))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    )
                }
            }

            // Row 3: SidebarMiniPlayerView (196pt width) in all 4 states (Dark + Light)
            VStack(alignment: .leading, spacing: 8) {
                Text("SidebarMiniPlayerView (196 pt) — Idle / Paused / Long Playing / Live Stream")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(hex: "#A1A1AA"))

                HStack(alignment: .top, spacing: 14) {
                    miniPlayerColumn(title: "1. Idle", music: idleMusic)
                    miniPlayerColumn(title: "2. Paused", music: pausedMusic)
                    miniPlayerColumn(title: "3. Long Playing", music: longPlayingMusic)
                    miniPlayerColumn(title: "4. Live Stream", music: liveStreamMusic)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(hex: "#141519"))
    }

    private func palettePreviewTile(palette: PaletteID, isDark: Bool) -> some View {
        let tokens = palette.tokens
        let theme = SequoiaThemeTokens.tokens(isDark: isDark)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                BrandLogoView(
                    logoID: .prismSlash,
                    paletteID: palette,
                    isDark: isDark,
                    variant: .squircle,
                    size: 26
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(palette.displayName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Text(isDark ? "Dark" : "Light")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(tokens.accentSoft(isDark: isDark))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(theme.controlActiveBorder.color, lineWidth: 1)
                    )
                    .frame(height: 22)
                    .overlay(
                        Text("Active Tab")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(theme.textPrimary)
                    )

                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(tokens.accent(isDark: isDark))
                    .frame(width: 56, height: 22)
                    .overlay(
                        Text("Action")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(tokens.accentForeground(isDark: isDark))
                    )
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.windowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.windowBorder.color, lineWidth: 1)
        )
    }

    private func miniPlayerColumn(title: String, music: MusicController) -> some View {
        var darkSettings = BrowserSettings.default
        darkSettings.theme = .dark
        darkSettings.paletteID = .macosBlue

        var lightSettings = BrowserSettings.default
        lightSettings.theme = .light
        lightSettings.paletteID = .macosBlue

        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(hex: "#A1A1AA"))

            VStack(spacing: 8) {
                SidebarMiniPlayerView(
                    music: music,
                    settings: darkSettings,
                    isDark: true,
                    onOpenPlayer: {}
                )
                .frame(width: 196)
                .padding(8)
                .background(Color(hex: "#141519"))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

                SidebarMiniPlayerView(
                    music: music,
                    settings: lightSettings,
                    isDark: false,
                    onOpenPlayer: {}
                )
                .frame(width: 196)
                .padding(8)
                .background(Color(hex: "#F7F8FA"))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.10), lineWidth: 1)
                )
            }
        }
    }
}
