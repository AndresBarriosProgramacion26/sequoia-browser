import AppKit
import SwiftUI

/// Atmospheric native Sequoia Start Page with 4 selectable templates, 4 mix-and-match bundled wallpapers,
/// real website favicons, live Sequoia Privacy Report, and a floating bottom-right Customize ("Edit") popover.
@MainActor
public struct StartPageView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(AppPowerState.self) private var appPowerState: AppPowerState?

    public static func shouldPauseClockTimeline(
        fixedClockDate: Date?,
        isEffectivelyHidden: Bool
    ) -> Bool {
        fixedClockDate != nil || isEffectivelyHidden
    }

    public let engine: BrowserEngine
    public let isDark: Bool
    public let availableWidth: CGFloat
    /// Optional fixed date injected by deterministic visual snapshot tests (e.g. `17:22`).
    public let fixedClockDate: Date?
    public let isOverlayPresented: Bool
    public let onOpenCommandBar: () -> Void
    public let musicController: MusicController?

    @State private var inputValue: String = ""
    @FocusState private var isSearchFocused: Bool
    @State private var editingSlot: FavoriteSlot?
    @State private var draftFavTitle: String = ""
    @State private var draftFavURL: String = ""
    @State private var draftFavError: String?
    @State private var isCustomizePopoverPresented: Bool = false
    @State private var showPrivacyDetails: Bool = false
    @State private var showAllCanopyFavorites: Bool = false
    @State private var isAddShortcutHovered: Bool = false
    @State private var isEditButtonHovered: Bool = false

    public init(
        engine: BrowserEngine,
        isDark: Bool,
        availableWidth: CGFloat = 960,
        fixedClockDate: Date? = nil,
        isOverlayPresented: Bool = false,
        onOpenCommandBar: @escaping () -> Void,
        musicController: MusicController? = nil
    ) {
        self.engine = engine
        self.isDark = isDark
        self.availableWidth = availableWidth
        self.fixedClockDate = fixedClockDate
        self.isOverlayPresented = isOverlayPresented
        self.onOpenCommandBar = onOpenCommandBar
        self.musicController = musicController
    }

    private var settings: BrowserSettings { engine.settings }
    private var isPrivate: Bool { engine.activeTab.isPrivate }
    private var isHighContrast: Bool { colorSchemeContrast == .increased }
    private var isLowPower: Bool { appPowerState?.isLowPowerModeEnabled == true }
    private var wallpaper: StartPageWallpaperID { settings.startPageWallpaperID }
    private var template: StartPageTemplateID { settings.startPageTemplateID }

    private var glassStyle: StartPageGlassStyle {
        StartPageGlassStyle(
            accentHex: isPrivate ? "#C084FC" : wallpaper.accentHex,
            reduceTransparency: reduceTransparency || isLowPower,
            isHighContrast: isHighContrast
        )
    }

    private var favoriteColumnCount: Int {
        if availableWidth < 540 {
            return 3
        } else if availableWidth < 720 {
            return 4
        }
        return 6
    }

    private var allSpaceSlots: [FavoriteSlot] {
        Array(engine.activeSpaceFavorites.prefix(FavoriteSlot.defaultSlotCount))
    }

    private var filledFavorites: [FavoriteSlot] {
        allSpaceSlots.filter { !$0.isEmpty }
    }

    private var nextEmptySlot: FavoriteSlot? {
        allSpaceSlots.first { $0.isEmpty }
    }

    public var body: some View {
        ZStack(alignment: .bottomTrailing) {
            StartPageBackdropView(
                wallpaper: wallpaper,
                isPrivate: isPrivate,
                reduceTransparency: reduceTransparency,
                isHighContrast: isHighContrast
            )

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    if isPrivate {
                        privateStartPageContent
                    } else {
                        normalTemplateContent
                    }
                }
                .frame(maxWidth: 864)
                .padding(.horizontal, availableWidth < 600 ? 20 : 32)
                .padding(.top, 28)
                .padding(.bottom, isPrivate ? 40 : 76)
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical, alignment: .top)
            }

            if !isPrivate {
                customizeEditAnchor
            }
        }
        .onAppear {
            scheduleInitialSearchFocusIfEligible()
        }
        .onChange(of: engine.activeTabID) { _, _ in
            // A16: Reset transient Start Page drafts and popovers across tab/identity switches.
            inputValue = ""
            editingSlot = nil
            draftFavError = nil
            isCustomizePopoverPresented = false
            scheduleInitialSearchFocusIfEligible()
        }
        .onChange(of: engine.activeSpaceID) { _, _ in
            inputValue = ""
            editingSlot = nil
            draftFavError = nil
            showAllCanopyFavorites = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isPrivate ? "Private Start Page" : "Start Page")
        .accessibilityIdentifier("sequoia.startPage")
    }

    private func scheduleInitialSearchFocusIfEligible() {
        guard !isOverlayPresented && engine.activeTab.isStartPage && settings.showStartSearchBar else { return }
        DispatchQueue.main.async {
            if !isOverlayPresented && engine.activeTab.isStartPage && settings.showStartSearchBar && !isSearchFocused {
                isSearchFocused = true
            }
        }
    }

    // MARK: - 4 Selectable Atmospheric Templates

    @ViewBuilder
    private var normalTemplateContent: some View {
        switch template {
        case .twilightClassic:
            VStack(spacing: 26) {
                splitHeroHeader(subtitleStyle: .greetingWithSpace)
                favoritesSection(
                    maxFilled: 12,
                    tileSize: 64,
                    useGlassTray: false,
                    canopyCompactMode: false
                )
                if settings.showStartPrivacyReport {
                    privacyReportSection
                }
            }

        case .sequoiaCanopyBento:
            VStack(spacing: 26) {
                centeredHeroHeader(subtitleStyle: .greetingWithBrowser)
                favoritesSection(
                    maxFilled: showAllCanopyFavorites ? 12 : 5,
                    tileSize: 64,
                    useGlassTray: false,
                    canopyCompactMode: true
                )
                if settings.showStartPrivacyReport {
                    StartPageCanopyBentoView(
                        engine: engine,
                        musicController: musicController,
                        style: glassStyle,
                        isStacked: availableWidth < 680
                    )
                }
            }

        case .midnightFocusStrip:
            VStack(spacing: 26) {
                splitHeroHeader(subtitleStyle: .editorialFullDateWithSpace)
                favoritesSection(
                    maxFilled: 12,
                    tileSize: 72,
                    useGlassTray: false,
                    canopyCompactMode: false
                )
                if settings.showStartPrivacyReport {
                    StartPageSlimPrivacyBar(
                        engine: engine,
                        style: glassStyle,
                        isCompact: availableWidth < 680
                    )
                }
            }

        case .warmDuskGlassTray:
            VStack(spacing: 26) {
                centeredHeroHeader(subtitleStyle: .greetingWithSpace)
                favoritesSection(
                    maxFilled: 12,
                    tileSize: 64,
                    useGlassTray: true,
                    canopyCompactMode: false
                )
                if settings.showStartPrivacyReport {
                    privacyReportSection
                }
            }
        }
    }

    // MARK: - Private Browsing Start Page

    private var privateStartPageContent: some View {
        VStack(spacing: 26) {
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(hex: "#C084FC").opacity(0.18))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color(hex: "#C084FC").opacity(0.40), lineWidth: 1)
                            )
                            .frame(width: 44, height: 44)
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color(hex: "#E9D5FF"))
                    }

                    if settings.showStartClock {
                        clockView(subtitleStyle: .privateSession, alignment: .leading)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Private Browsing")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(glassStyle.inkPrimary)
                            Text("Ephemeral session · Separate non-persistent store")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color(hex: "#E9D5FF").opacity(0.84))
                        }
                    }
                }

                if settings.showStartSearchBar {
                    searchInputBar(maxWidth: 580)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 12)

            StartPagePrivateProtectionCard(
                engine: engine,
                style: glassStyle
            )
            .frame(maxWidth: 640)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Hero Header Variants (Split vs Centered)

    private enum ClockSubtitleStyle {
        case greetingWithSpace
        case greetingWithBrowser
        case editorialFullDateWithSpace
        case privateSession
    }

    @ViewBuilder
    private func splitHeroHeader(subtitleStyle: ClockSubtitleStyle) -> some View {
        let showClock = settings.showStartClock
        let showSearch = settings.showStartSearchBar
        if showClock || showSearch {
            if availableWidth < 680 {
                VStack(alignment: .leading, spacing: 14) {
                    if showClock {
                        clockView(subtitleStyle: subtitleStyle, alignment: .leading)
                    }
                    if showSearch {
                        searchInputBar(maxWidth: .infinity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .bottom, spacing: 20) {
                    if showClock {
                        clockView(subtitleStyle: subtitleStyle, alignment: .leading)
                            .layoutPriority(1)
                    }
                    if showSearch {
                        searchInputBar(maxWidth: showClock ? 520 : .infinity)
                            .frame(maxWidth: .infinity, alignment: showClock ? .trailing : .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func centeredHeroHeader(subtitleStyle: ClockSubtitleStyle) -> some View {
        let showClock = settings.showStartClock
        let showSearch = settings.showStartSearchBar
        if showClock || showSearch {
            VStack(spacing: 18) {
                if showClock {
                    clockView(subtitleStyle: subtitleStyle, alignment: .center)
                }
                if showSearch {
                    searchInputBar(maxWidth: 580)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func clockView(
        subtitleStyle: ClockSubtitleStyle,
        alignment: HorizontalAlignment
    ) -> some View {
        if let fixedClockDate {
            clockTextBlock(for: fixedClockDate, subtitleStyle: subtitleStyle, alignment: alignment)
        } else if Self.shouldPauseClockTimeline(
            fixedClockDate: nil,
            isEffectivelyHidden: appPowerState?.isEffectivelyHidden == true
        ) {
            // A127 Hotspot #12: Pause TimelineView while window is occluded or miniaturized.
            clockTextBlock(for: Date(), subtitleStyle: subtitleStyle, alignment: alignment)
        } else {
            TimelineView(.everyMinute) { timeline in
                clockTextBlock(for: timeline.date, subtitleStyle: subtitleStyle, alignment: alignment)
            }
        }
    }

    private func clockTextBlock(
        for date: Date,
        subtitleStyle: ClockSubtitleStyle,
        alignment: HorizontalAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(formatted24HourTime(from: date))
                .font(.system(size: 32, weight: .semibold, design: .default))
                .monospacedDigit()
                .tracking(-0.9)
                .foregroundStyle(glassStyle.inkPrimary)
                .shadow(color: Color.black.opacity(0.35), radius: 10, y: 2)
                .accessibilityIdentifier("sequoia.startPage.clock")

            Text(clockSubtitleText(for: date, style: subtitleStyle))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(
                    subtitleStyle == .privateSession
                        ? Color(hex: "#E9D5FF").opacity(0.86)
                        : glassStyle.inkSecondary
                )
                .shadow(color: Color.black.opacity(0.32), radius: 6, y: 1)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func formatted24HourTime(from date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    private func clockSubtitleText(for date: Date, style: ClockSubtitleStyle) -> String {
        switch style {
        case .privateSession:
            return "Private Session · Ephemeral storage"
        case .greetingWithSpace:
            return "\(greetingWord(for: date)) · \(engine.activeSpace.name) Space"
        case .greetingWithBrowser:
            return "\(greetingWord(for: date)) · Sequoia Browser"
        case .editorialFullDateWithSpace:
            return "\(formattedEditorialDate(from: date)) · \(engine.activeSpace.name) Space"
        }
    }

    private func greetingWord(for date: Date) -> String {
        let hour = Calendar.current.component(.hour, from: date)
        if hour < 12 {
            return "Good morning"
        } else if hour < 18 {
            return "Good afternoon"
        }
        return "Good evening"
    }

    private static let editorialDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateFormat = "EEEE, d MMMM"
        return formatter
    }()

    private func formattedEditorialDate(from date: Date) -> String {
        Self.editorialDateFormatter.string(from: date)
    }

    // MARK: - Frosted Glass Search Bar (48pt Height, Accent Focus Ring)

    private func searchInputBar(maxWidth: CGFloat) -> some View {
        let trimmed = inputValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let borderColor: Color = isSearchFocused ? glassStyle.accent : glassStyle.glassBorder
        let borderWidth: CGFloat = isSearchFocused ? (isHighContrast ? 1.75 : 1.25) : 1
        let outerGlow: Color = isSearchFocused ? glassStyle.accentSoft : Color.clear

        return HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(isSearchFocused ? glassStyle.inkPrimary : glassStyle.inkMuted)
                .accessibilityHidden(true)

            TextField(
                "",
                text: $inputValue,
                prompt: Text("Search or enter website name").foregroundColor(glassStyle.inkMuted)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(glassStyle.inkPrimary)
            .focused($isSearchFocused)
            .onSubmit {
                submitSearch()
            }
            .accessibilityLabel("Start page search or URL input")
            .accessibilityIdentifier("sequoia.startPage.searchField")

            if !trimmed.isEmpty {
                Button(action: submitSearch) {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(Color(hex: "#0F172A"))
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(glassStyle.accent)
                        )
                }
                .buttonStyle(.plain)
                .help("Go to URL or search")
                .accessibilityLabel("Go to URL or search")
                .accessibilityIdentifier("sequoia.startPage.submit")
            } else {
                Button(action: onOpenCommandBar) {
                    Text("⌘K")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(glassStyle.inkSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.10))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Open Command Bar (⌘K)")
                .accessibilityLabel("Open Command Bar")
                .accessibilityIdentifier("sequoia.startPage.commandTrigger")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .frame(maxWidth: maxWidth)
        .background(
            StartPageGlassSurface(
                style: glassStyle,
                cornerRadius: 12,
                strong: isSearchFocused
            )
        )
        .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
        .overlay(
            shape
                .stroke(outerGlow, lineWidth: 3)
                .padding(-1.5)
                .allowsHitTesting(false)
        )
        .shadow(color: Color.black.opacity(isSearchFocused ? 0.36 : 0.28), radius: 18, y: 8)
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isSearchFocused)
    }

    private func submitSearch() {
        let trimmed = inputValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        engine.navigate(input: trimmed)
        inputValue = ""
    }

    // MARK: - Favourites Section (Up to 12 Real Favicon Squircles)

    @ViewBuilder
    private func favoritesSection(
        maxFilled: Int,
        tileSize: CGFloat,
        useGlassTray: Bool,
        canopyCompactMode: Bool
    ) -> some View {
        let filled = filledFavorites
        let visibleFilled: [FavoriteSlot] = {
            if canopyCompactMode && !showAllCanopyFavorites {
                if filled.count == 6 {
                    return Array(filled.prefix(6))
                }
                return Array(filled.prefix(5))
            }
            return Array(filled.prefix(maxFilled))
        }()

        let showDashedAddTile: Bool = {
            guard nextEmptySlot != nil else { return false }
            if canopyCompactMode && !showAllCanopyFavorites && filled.count == 6 {
                return false
            }
            return true
        }()

        let showHeaderExpandToggle = canopyCompactMode && filled.count > 6
        let content = VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                Text("Favourites")
                    .font(.system(size: 20, weight: .bold))
                    .tracking(-0.4)
                    .foregroundStyle(glassStyle.inkPrimary)
                    .shadow(color: Color.black.opacity(0.32), radius: 8, y: 2)

                Spacer(minLength: 8)

                if showHeaderExpandToggle {
                    Button {
                        showAllCanopyFavorites.toggle()
                    } label: {
                        Text(showAllCanopyFavorites ? "Show Fewer" : "Show All (\(filled.count))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(glassStyle.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                if !showDashedAddTile, let addSlot = nextEmptySlot {
                    Button {
                        beginEditing(addSlot, fromHeader: true)
                    } label: {
                        Text("+ Add Shortcut")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isAddShortcutHovered ? glassStyle.inkPrimary : glassStyle.inkSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isAddShortcutHovered ? Color.white.opacity(0.10) : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .onHover { isAddShortcutHovered = $0 }
                    .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isAddShortcutHovered)
                    .help("Add a Favourite shortcut to \(engine.activeSpace.name)")
                    .popover(
                        isPresented: headerAddPopoverBinding(for: addSlot),
                        arrowEdge: .bottom
                    ) {
                        favoriteEditorPopover(for: addSlot)
                    }
                }
            }

            let itemWidth: CGFloat = tileSize + 8
            let columnSpacing: CGFloat = 24
            let horizontalInset: CGFloat = (availableWidth < 600 ? 40 : 64) + (useGlassTray ? 48 : 0)
            let usableWidth = max(220, min(864, availableWidth) - horizontalInset)
            let maxFittingColumns = max(2, Int(floor((usableWidth + columnSpacing) / (itemWidth + columnSpacing))))
            let resolvedColumns = min(favoriteColumnCount, maxFittingColumns)
            let columns = Array(
                repeating: GridItem(.fixed(itemWidth), spacing: columnSpacing, alignment: .top),
                count: resolvedColumns
            )

            LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                ForEach(visibleFilled) { slot in
                    StartPageFavoriteTile(
                        slot: slot,
                        tileSize: tileSize,
                        itemWidth: itemWidth,
                        faviconCache: engine.faviconCache,
                        isPrivate: isPrivate,
                        style: glassStyle,
                        reduceMotion: reduceMotion,
                        isEditingPopoverPresented: tilePopoverBinding(for: slot),
                        onOpen: {
                            if let url = slot.url, !slot.isEmpty {
                                engine.navigate(input: url)
                            }
                        },
                        onEdit: {
                            beginEditing(slot)
                        },
                        onClear: {
                            engine.clearFavoriteSlot(spaceID: slot.spaceID, slotIndex: slot.slotIndex)
                        },
                        popoverContent: {
                            favoriteEditorPopover(for: slot)
                        }
                    )
                }

                if showDashedAddTile, let addSlot = nextEmptySlot {
                    StartPageAddTile(
                        slot: addSlot,
                        tileSize: tileSize,
                        itemWidth: itemWidth,
                        style: glassStyle,
                        reduceMotion: reduceMotion,
                        isEditingPopoverPresented: tilePopoverBinding(for: addSlot),
                        onTap: {
                            beginEditing(addSlot)
                        },
                        popoverContent: {
                            favoriteEditorPopover(for: addSlot)
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Pinned favorites")
            .accessibilityIdentifier("sequoia.startPage.favoritesGrid")
        }

        if useGlassTray {
            content
                .padding(24)
                .background(StartPageGlassSurface(style: glassStyle, cornerRadius: 16, strong: false))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(glassStyle.glassBorder, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.28), radius: 22, y: 10)
        } else {
            content
        }
    }

    private func tilePopoverBinding(for slot: FavoriteSlot) -> Binding<Bool> {
        Binding<Bool>(
            get: { editingSlot?.slotIndex == slot.slotIndex && !isHeaderPopoverTarget },
            set: { presented in
                if !presented {
                    editingSlot = nil
                    draftFavError = nil
                }
            }
        )
    }

    @State private var isHeaderPopoverTarget: Bool = false

    private func headerAddPopoverBinding(for slot: FavoriteSlot) -> Binding<Bool> {
        Binding<Bool>(
            get: { editingSlot?.slotIndex == slot.slotIndex && isHeaderPopoverTarget },
            set: { presented in
                if !presented {
                    editingSlot = nil
                    draftFavError = nil
                    isHeaderPopoverTarget = false
                }
            }
        )
    }

    private func beginEditing(_ slot: FavoriteSlot, fromHeader: Bool = false) {
        draftFavTitle = slot.title
        draftFavURL = slot.url ?? ""
        draftFavError = nil
        isHeaderPopoverTarget = fromHeader
        editingSlot = slot
    }

    // MARK: - Privacy Report Section

    private var privacyReportSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Privacy Report")
                .font(.system(size: 20, weight: .bold))
                .tracking(-0.4)
                .foregroundStyle(glassStyle.inkPrimary)
                .shadow(color: Color.black.opacity(0.32), radius: 8, y: 2)

            StartPagePrivacyReportCard(
                engine: engine,
                style: glassStyle,
                isCompact: availableWidth < 680,
                showDetails: $showPrivacyDetails
            )
        }
    }

    // MARK: - Floating Bottom-Right "Edit" Button & Popover

    private var customizeEditAnchor: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let isActive = isEditButtonHovered || isCustomizePopoverPresented
        let borderOpacity: Double = {
            if isHighContrast {
                return isActive ? 0.48 : 0.36
            }
            return isActive ? 0.32 : 0.20
        }()

        return Button {
            isCustomizePopoverPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(hex: "#F8FAFC").opacity(0.90))
                    .accessibilityHidden(true)

                Text("Edit")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(hex: "#F8FAFC"))
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7.5)
            .background(editButtonBackground(shape: shape, isActive: isActive))
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(borderOpacity),
                    lineWidth: isHighContrast ? 1.25 : 1
                )
            )
            .shadow(color: Color.black.opacity(0.32), radius: 14, y: 6)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isEditButtonHovered = $0 }
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isActive)
        .help("Customize Start Page template, wallpaper, and sections")
        .accessibilityLabel("Customize Start Page")
        .accessibilityIdentifier("sequoia.startPage.editButton")
        .popover(isPresented: $isCustomizePopoverPresented, arrowEdge: .top) {
            StartPageCustomizePopover(
                engine: engine,
                style: glassStyle
            )
        }
        .padding(.trailing, 20)
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private func editButtonBackground(
        shape: RoundedRectangle,
        isActive: Bool
    ) -> some View {
        if isHighContrast {
            shape.fill(Color(hex: "#101219"))
        } else if glassStyle.reduceTransparency {
            shape.fill(Color(hex: "#161822"))
        } else {
            ZStack {
                shape
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                shape
                    .fill(Color(hex: "#14161E").opacity(isActive ? 0.44 : 0.28))
            }
        }
    }

    // MARK: - Add / Edit Favorite Popover (URL Validation via engine.urlResolver)

    private func favoriteEditorPopover(for slot: FavoriteSlot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(slot.isEmpty ? "Add Favorite" : "Edit Favorite")
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 4) {
                Text("Title")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("e.g. Swift Docs", text: $draftFavTitle)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("URL (HTTPS or HTTP)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("https://example.org", text: $draftFavURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        saveEditedFavorite(slot)
                    }
            }

            if let draftFavError {
                Text(draftFavError)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: "#F97316"))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if !slot.isEmpty {
                    Button("Clear", role: .destructive) {
                        engine.clearFavoriteSlot(spaceID: slot.spaceID, slotIndex: slot.slotIndex)
                        editingSlot = nil
                    }
                    .controlSize(.small)
                }

                Spacer()

                Button("Cancel") {
                    editingSlot = nil
                }
                .controlSize(.small)

                Button("Save") {
                    saveEditedFavorite(slot)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 270)
    }

    private func saveEditedFavorite(_ slot: FavoriteSlot) {
        let trimmedURL = draftFavURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedURL.isEmpty {
            engine.clearFavoriteSlot(spaceID: slot.spaceID, slotIndex: slot.slotIndex)
            editingSlot = nil
            return
        }

        let resolution = engine.urlResolver.resolve(trimmedURL, searchConfig: engine.settings.searchProvider)
        switch resolution {
        case .navigate(let validatedURL):
            engine.updateFavoriteSlot(
                spaceID: slot.spaceID,
                slotIndex: slot.slotIndex,
                title: draftFavTitle,
                url: validatedURL.absoluteString
            )
            editingSlot = nil
        case .rejected(let reason):
            draftFavError = reason.userMessage
        case .startPage, .search:
            draftFavError = "Enter a valid website address (for example, example.org or https://example.org)."
        }
    }
}

// MARK: - Atmospheric Glass Style & Shared Surface

private struct StartPageGlassStyle {
    let accentHex: String
    let reduceTransparency: Bool
    let isHighContrast: Bool

    var accent: Color { Color(hex: accentHex) }
    var accentSoft: Color { Color(hex: accentHex).opacity(0.24) }
    var inkPrimary: Color { Color(hex: "#F8FAFC") }
    var inkSecondary: Color { Color(hex: "#F8FAFC").opacity(isHighContrast ? 0.90 : 0.78) }
    var inkMuted: Color { Color(hex: "#F8FAFC").opacity(isHighContrast ? 0.74 : 0.58) }

    var glassBorder: Color {
        Color.white.opacity(isHighContrast ? 0.32 : 0.16)
    }

    var insetBorder: Color {
        Color.white.opacity(isHighContrast ? 0.22 : 0.08)
    }

    var insetFill: Color {
        if reduceTransparency {
            return Color(hex: "#0A0C12").opacity(0.88)
        }
        if isHighContrast {
            return Color.black.opacity(0.78)
        }
        return Color.black.opacity(0.42)
    }

    var shieldGreen: Color { Color(hex: "#34D399") }
}

@MainActor
private struct StartPageGlassSurface: View {
    let style: StartPageGlassStyle
    let cornerRadius: CGFloat
    let strong: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if style.reduceTransparency {
            shape
                .fill(strong ? Color(hex: "#101219") : Color(hex: "#161822"))
        } else {
            let tintOpacity: Double = {
                if style.isHighContrast {
                    return strong ? 0.80 : 0.68
                }
                return strong ? 0.40 : 0.24
            }()
            ZStack {
                shape
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                shape
                    .fill(Color(hex: "#14161E").opacity(tintOpacity))
            }
        }
    }
}

// MARK: - Full-Bleed Wallpaper Canvas & Atmospheric Scrim

@MainActor
private struct StartPageBackdropView: View {
    let wallpaper: StartPageWallpaperID
    let isPrivate: Bool
    let reduceTransparency: Bool
    let isHighContrast: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if isPrivate {
                    LinearGradient(
                        colors: [
                            Color(hex: "#1C1230"),
                            Color(hex: "#110C20"),
                            Color(hex: "#090710"),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else if !reduceTransparency,
                          let image = StartPageWallpaperCache.shared.image(for: wallpaper)
                {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()

                    LinearGradient(
                        stops: [
                            .init(
                                color: Color(hex: "#080A10").opacity(isHighContrast ? 0.56 : 0.34),
                                location: 0.0
                            ),
                            .init(
                                color: Color(hex: "#080A10").opacity(isHighContrast ? 0.46 : 0.22),
                                location: 0.45
                            ),
                            .init(
                                color: Color(hex: "#080A10").opacity(isHighContrast ? 0.64 : 0.48),
                                location: 1.0
                            ),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    LinearGradient(
                        colors: [
                            Color(hex: wallpaper.fallbackTopHex),
                            Color(hex: wallpaper.fallbackBottomHex),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Crisp Two-Tone Sequoia Shield Vector Emblem

@MainActor
private struct SequoiaStartShieldEmblem: View {
    let status: ContentBlockerStatus
    let isEnabled: Bool
    var size: CGFloat = 38

    private var leftColor: Color {
        if !isEnabled { return Color(hex: "#94A3B8") }
        switch status {
        case .active: return Color(hex: "#4ADE80")
        case .compiling: return Color(hex: "#FBBF24")
        case .disabled: return Color(hex: "#94A3B8")
        case .unavailable: return Color(hex: "#F87171")
        }
    }

    private var rightColor: Color {
        if !isEnabled { return Color(hex: "#64748B") }
        switch status {
        case .active: return Color(hex: "#16A34A")
        case .compiling: return Color(hex: "#D97706")
        case .disabled: return Color(hex: "#64748B")
        case .unavailable: return Color(hex: "#DC2626")
        }
    }

    var body: some View {
        let height = size * (42.0 / 38.0)
        Canvas { context, canvasSize in
            let sx = canvasSize.width / 38.0
            let sy = canvasSize.height / 42.0

            var outer = Path()
            outer.move(to: CGPoint(x: 19 * sx, y: 2 * sy))
            outer.addLine(to: CGPoint(x: 4 * sx, y: 8.5 * sy))
            outer.addLine(to: CGPoint(x: 4 * sx, y: 20.5 * sy))
            outer.addCurve(
                to: CGPoint(x: 19 * sx, y: 40.5 * sy),
                control1: CGPoint(x: 4 * sx, y: 30.1 * sy),
                control2: CGPoint(x: 10.4 * sx, y: 38.2 * sy)
            )
            outer.addCurve(
                to: CGPoint(x: 34 * sx, y: 20.5 * sy),
                control1: CGPoint(x: 27.6 * sx, y: 38.2 * sy),
                control2: CGPoint(x: 34 * sx, y: 30.1 * sy)
            )
            outer.addLine(to: CGPoint(x: 34 * sx, y: 8.5 * sy))
            outer.closeSubpath()

            context.fill(outer, with: .color(leftColor.opacity(0.22)))
            context.stroke(outer, with: .color(leftColor), lineWidth: 1.75)

            var leftHalf = Path()
            leftHalf.move(to: CGPoint(x: 19 * sx, y: 4.8 * sy))
            leftHalf.addLine(to: CGPoint(x: 19 * sx, y: 38.0 * sy))
            leftHalf.addCurve(
                to: CGPoint(x: 6.8 * sx, y: 20.5 * sy),
                control1: CGPoint(x: 12.1 * sx, y: 35.8 * sy),
                control2: CGPoint(x: 6.8 * sx, y: 28.6 * sy)
            )
            leftHalf.addLine(to: CGPoint(x: 6.8 * sx, y: 10.2 * sy))
            leftHalf.closeSubpath()
            context.fill(leftHalf, with: .color(leftColor))

            var rightHalf = Path()
            rightHalf.move(to: CGPoint(x: 19 * sx, y: 4.8 * sy))
            rightHalf.addLine(to: CGPoint(x: 19 * sx, y: 38.0 * sy))
            rightHalf.addCurve(
                to: CGPoint(x: 31.2 * sx, y: 20.5 * sy),
                control1: CGPoint(x: 25.9 * sx, y: 35.8 * sy),
                control2: CGPoint(x: 31.2 * sx, y: 28.6 * sy)
            )
            rightHalf.addLine(to: CGPoint(x: 31.2 * sx, y: 10.2 * sy))
            rightHalf.closeSubpath()
            context.fill(rightHalf, with: .color(rightColor))
        }
        .frame(width: size, height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Favourite Squircle Tile (64×64 or 72×72 with Real Favicon)

@MainActor
private struct StartPageFavoriteTile<PopoverContent: View>: View {
    let slot: FavoriteSlot
    let tileSize: CGFloat
    let itemWidth: CGFloat
    let faviconCache: FaviconCacheStore
    let isPrivate: Bool
    let style: StartPageGlassStyle
    let reduceMotion: Bool
    @Binding var isEditingPopoverPresented: Bool
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onClear: () -> Void
    @ViewBuilder let popoverContent: () -> PopoverContent

    @State private var isHovered: Bool = false

    private var iconImage: NSImage? {
        guard !isPrivate else { return nil }
        return faviconCache.cachedImage(forURLString: slot.url, spaceID: slot.spaceID)
    }

    var body: some View {
        let hoverLift: CGFloat = (isHovered && !reduceMotion) ? -3 : 0
        Button(action: onOpen) {
            VStack(spacing: 8) {
                squircleIconPlate
                    .frame(width: tileSize, height: tileSize)
                    .shadow(color: Color.black.opacity(0.32), radius: 12, y: 6)

                Text(slot.title.isEmpty ? "Shortcut" : slot.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(style.inkPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .shadow(color: Color.black.opacity(0.50), radius: 4, y: 1)
                    .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 2)
            .frame(width: itemWidth, alignment: .top)
            .offset(y: hoverLift)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isHovered)
        .onAppear {
            if !isPrivate {
                faviconCache.loadIconIfNeeded(forURLString: slot.url, spaceID: slot.spaceID, isPrivate: isPrivate)
            }
        }
        .onChange(of: slot.url) { _, newURL in
            if !isPrivate {
                faviconCache.loadIconIfNeeded(forURLString: newURL, spaceID: slot.spaceID, isPrivate: isPrivate)
            }
        }
        .onChange(of: slot.spaceID) { _, newSpaceID in
            if !isPrivate {
                faviconCache.loadIconIfNeeded(forURLString: slot.url, spaceID: newSpaceID, isPrivate: isPrivate)
            }
        }
        .contextMenu {
            Button("Edit Favorite…", action: onEdit)
            Divider()
            Button("Clear Slot", role: .destructive, action: onClear)
        }
        .popover(isPresented: $isEditingPopoverPresented, arrowEdge: .bottom) {
            popoverContent()
        }
        .help("\(slot.title) — \(slot.url ?? "")")
        .accessibilityLabel("Open favorite \(slot.title)")
        .accessibilityIdentifier("sequoia.startPage.favorite.\(slot.slotIndex)")
    }

    @ViewBuilder
    private var squircleIconPlate: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if let iconImage {
            ZStack {
                shape.fill(Color.white.opacity(0.95))
                Image(nsImage: iconImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(tileSize >= 72 ? 13 : 11)
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(isHovered ? 0.42 : 0.20),
                    lineWidth: 1
                )
            )
        } else {
            let gradientColors = Self.fallbackGradientColors(for: slot)
            ZStack {
                shape.fill(
                    LinearGradient(
                        colors: gradientColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                monogramGlyph
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(isHovered ? 0.34 : 0.16),
                    lineWidth: 1
                )
            )
        }
    }

    @ViewBuilder
    private var monogramGlyph: some View {
        let trimmed = slot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first {
            Text(String(first).uppercased())
                .font(.system(size: tileSize >= 72 ? 26 : 23, weight: .bold, design: .rounded))
                .foregroundStyle(Color.white)
        } else {
            Image(systemName: "globe")
                .font(.system(size: tileSize >= 72 ? 24 : 21, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
        }
    }

    private static func fallbackGradientColors(for slot: FavoriteSlot) -> [Color] {
        let palettes: [(String, String)] = [
            ("#6366F1", "#4338CA"),
            ("#0EA5E9", "#0369A1"),
            ("#10B981", "#047857"),
            ("#F97316", "#C2410C"),
            ("#EC4899", "#BE185D"),
            ("#8B5CF6", "#6D28D9"),
            ("#14B8A6", "#0F766E"),
            ("#F59E0B", "#B45309"),
            ("#3B82F6", "#1D4ED8"),
            ("#EF4444", "#B91C1C"),
            ("#06B6D4", "#0E7490"),
            ("#64748B", "#334155"),
        ]
        let pair = palettes[slot.slotIndex % palettes.count]
        return [Color(hex: pair.0), Color(hex: pair.1)]
    }
}

@MainActor
private struct StartPageAddTile<PopoverContent: View>: View {
    let slot: FavoriteSlot
    let tileSize: CGFloat
    let itemWidth: CGFloat
    let style: StartPageGlassStyle
    let reduceMotion: Bool
    @Binding var isEditingPopoverPresented: Bool
    let onTap: () -> Void
    @ViewBuilder let popoverContent: () -> PopoverContent

    @State private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let hoverLift: CGFloat = (isHovered && !reduceMotion) ? -3 : 0

        Button(action: onTap) {
            VStack(spacing: 8) {
                ZStack {
                    shape.fill(Color.white.opacity(isHovered ? 0.16 : 0.10))
                    shape.strokeBorder(
                        Color.white.opacity(isHovered ? 0.46 : 0.30),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 4])
                    )
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(isHovered ? style.inkPrimary : style.inkSecondary)
                }
                .frame(width: tileSize, height: tileSize)

                Text("Add")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(style.inkSecondary)
                    .shadow(color: Color.black.opacity(0.45), radius: 4, y: 1)
            }
            .padding(.vertical, 2)
            .frame(width: itemWidth, alignment: .top)
            .offset(y: hoverLift)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(SequoiaMotion.snappy(reduceMotion: reduceMotion), value: isHovered)
        .popover(isPresented: $isEditingPopoverPresented, arrowEdge: .bottom) {
            popoverContent()
        }
        .help("Add favorite shortcut")
        .accessibilityLabel("Empty favorite slot \(slot.slotIndex + 1)")
        .accessibilityIdentifier("sequoia.startPage.favorite.\(slot.slotIndex)")
    }
}

// MARK: - Live Sequoia Privacy Helpers

private struct SequoiaPrivacySnapshot {
    let activeRuleCountDisplay: String
    let isolatedSpacesCount: Int
    let pausedHosts: [String]
    let statusTitle: String
    let statusSummary: String
    let rulesetVersionLabel: String
    let rulesetSourceDetail: String
    let isUnavailable: Bool

    var isolatedSpacesLabel: String {
        isolatedSpacesCount == 1 ? "Isolated Space" : "Isolated Spaces"
    }

    var isolatedSpacesCountLabel: String {
        isolatedSpacesCount == 1 ? "1 Space" : "\(isolatedSpacesCount) Spaces"
    }

    var isolatedSpaceStorageSubtitle: String {
        isolatedSpacesCount == 1 ? "Isolated Space storage" : "Separate WebKit data stores"
    }

    @MainActor
    static func from(engine: BrowserEngine) -> SequoiaPrivacySnapshot {
        let enabled = engine.settings.contentBlockerEnabled
        let status = engine.contentBlockerStatus
        let summary = engine.activeRuleSummary
        let paused = engine.activeSpacePausedShieldHosts
        let spaceName = engine.activeSpace.name

        let ruleDisplay: String
        let title: String
        let detail: String
        var unavailable = false

        if !enabled {
            ruleDisplay = "0"
            title = "Sequoia Shield Paused"
            detail = "Content blocking is disabled globally in Settings."
        } else {
            switch status {
            case .compiling:
                ruleDisplay = "…"
                title = "Preparing Sequoia Shield…"
                detail = "Compiling offline WebKit Content Blocker rules."
            case .active(let count, let version, let usingFallback):
                ruleDisplay = "\(count)"
                title = usingFallback ? "Fallback Shield Active" : "Sequoia Shield Active"
                let exceptionNote = paused.isEmpty
                    ? "All sites protected in \(spaceName) Space"
                    : "\(paused.count) site\(paused.count == 1 ? "" : "s") paused in \(spaceName) Space"
                detail = "Offline ruleset v\(version) · \(exceptionNote)"
            case .disabled:
                ruleDisplay = "0"
                title = "Sequoia Shield Disabled"
                detail = "Enable Content Blocker in Settings or Shield popover."
            case .unavailable(let reason):
                ruleDisplay = "—"
                title = "Protection Unavailable"
                detail = reason
                unavailable = true
            }
        }

        let versionLabel = summary.map { "v\($0.version)" } ?? "Offline"
        let sourceDetail: String
        if let summary {
            if summary.usingFallback {
                sourceDetail = "Bundled fallback"
            } else if summary.compiledFromCache {
                sourceDetail = "Cached compile"
            } else {
                sourceDetail = "Compiled ruleset"
            }
        } else {
            sourceDetail = status.isCompiling ? "Compiling…" : "Not loaded"
        }

        return SequoiaPrivacySnapshot(
            activeRuleCountDisplay: ruleDisplay,
            isolatedSpacesCount: engine.spaces.count,
            pausedHosts: paused,
            statusTitle: title,
            statusSummary: detail,
            rulesetVersionLabel: versionLabel,
            rulesetSourceDetail: sourceDetail,
            isUnavailable: unavailable
        )
    }
}

// MARK: - Full Frosted Privacy Report Card (Templates 1 & 4)

@MainActor
private struct StartPagePrivacyReportCard: View {
    let engine: BrowserEngine
    let style: StartPageGlassStyle
    let isCompact: Bool
    @Binding var showDetails: Bool

    var body: some View {
        let snap = SequoiaPrivacySnapshot.from(engine: engine)
        VStack(alignment: .leading, spacing: 16) {
            if isCompact {
                VStack(alignment: .leading, spacing: 20) {
                    leftColumn(snap: snap)
                    rightMetricsColumn(snap: snap)
                }
            } else {
                HStack(alignment: .top, spacing: 24) {
                    leftColumn(snap: snap)
                        .frame(width: 250, alignment: .leading)
                    rightMetricsColumn(snap: snap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if showDetails {
                Divider()
                    .overlay(Color.white.opacity(0.14))

                let detailColumns = Array(
                    repeating: GridItem(.flexible(), spacing: 12),
                    count: isCompact ? 1 : 3
                )
                LazyVGrid(columns: detailColumns, spacing: 12) {
                    detailChip(
                        title: "Ruleset",
                        value: snap.rulesetVersionLabel,
                        subtitle: snap.rulesetSourceDetail
                    )
                    detailChip(
                        title: "Space Isolation",
                        value: snap.isolatedSpacesCountLabel,
                        subtitle: snap.isolatedSpaceStorageSubtitle
                    )
                    detailChip(
                        title: "Paused in \(engine.activeSpace.name)",
                        value: snap.pausedHosts.isEmpty
                            ? "None"
                            : "\(snap.pausedHosts.count) site\(snap.pausedHosts.count == 1 ? "" : "s")",
                        subtitle: snap.pausedHosts.isEmpty
                            ? "Full Shield protection"
                            : snap.pausedHosts.prefix(2).joined(separator: ", ")
                    )
                }
            }
        }
        .padding(24)
        .background(StartPageGlassSurface(style: style, cornerRadius: 16, strong: false))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(style.glassBorder, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.30), radius: 22, y: 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sequoia.startPage.privacyReport")
    }

    private func leftColumn(snap: SequoiaPrivacySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SequoiaStartShieldEmblem(
                status: engine.contentBlockerStatus,
                isEnabled: engine.settings.contentBlockerEnabled,
                size: 38
            )

            Text(
                snap.isolatedSpacesCount == 1
                    ? "Sequoia Shield prevents trackers from profiling you in your Space."
                    : "Sequoia Shield prevents trackers from profiling you across your Spaces."
            )
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(style.inkPrimary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button {
                    showDetails.toggle()
                } label: {
                    Text(showDetails ? "Hide Details" : "Show More")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(style.accent)
                }
                .buttonStyle(.plain)

                if snap.isUnavailable {
                    Button {
                        engine.retryContentBlockerCompilation()
                    } label: {
                        Text("Retry Protection")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(style.inkPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(style.accentSoft)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func rightMetricsColumn(snap: SequoiaPrivacySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Offline WebKit Content Blocker")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(style.inkSecondary)

            HStack(spacing: 12) {
                insetMetricTile(
                    label: "Active Shield rules",
                    value: snap.activeRuleCountDisplay
                )
                insetMetricTile(
                    label: snap.isolatedSpacesLabel,
                    value: "\(snap.isolatedSpacesCount)"
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Protection status")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(style.inkSecondary)
                Text(snap.statusSummary)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(style.inkPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(style.insetFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style.insetBorder, lineWidth: 1)
            )
        }
    }

    private func insetMetricTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(style.inkSecondary)
                .lineLimit(2)
            Text(value)
                .font(.system(size: 24, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(style.inkPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(style.insetFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(style.insetBorder, lineWidth: 1)
        )
    }

    private func detailChip(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(style.inkSecondary)
                Spacer(minLength: 4)
                Text(value)
                    .font(.system(size: 12, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(style.inkPrimary)
            }
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(style.inkMuted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(style.insetFill.opacity(0.85))
        )
    }
}

// MARK: - Dual Bento Strip (Template 2: Sequoia Canopy Bento)

@MainActor
private struct StartPageCanopyBentoView: View {
    let engine: BrowserEngine
    let musicController: MusicController?
    let style: StartPageGlassStyle
    let isStacked: Bool

    var body: some View {
        let snap = SequoiaPrivacySnapshot.from(engine: engine)
        Group {
            if isStacked {
                VStack(spacing: 16) {
                    shieldBentoCard(snap: snap)
                    spaceAndFocusCard
                }
            } else {
                HStack(alignment: .top, spacing: 16) {
                    shieldBentoCard(snap: snap)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    spaceAndFocusCard
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sequoia.startPage.privacyReport")
    }

    private func shieldBentoCard(snap: SequoiaPrivacySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sequoia Shield")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(style.inkPrimary)
                    Text("Offline WebKit Content Blocker")
                        .font(.system(size: 12))
                        .foregroundStyle(style.inkSecondary)
                }
                Spacer(minLength: 8)
                SequoiaStartShieldEmblem(
                    status: engine.contentBlockerStatus,
                    isEnabled: engine.settings.contentBlockerEnabled,
                    size: 32
                )
            }

            Spacer(minLength: 0)

            HStack(spacing: 12) {
                bentoMetric(label: "Active Rules", value: snap.activeRuleCountDisplay)
                bentoMetric(label: "Paused Sites", value: "\(snap.pausedHosts.count)")
            }

            if snap.isUnavailable {
                Button {
                    engine.retryContentBlockerCompilation()
                } label: {
                    Text("Retry Protection")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(style.inkPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(style.accentSoft)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(StartPageGlassSurface(style: style, cornerRadius: 16, strong: false))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(style.glassBorder, lineWidth: 1)
        )
    }

    private var spaceAndFocusCard: some View {
        let openTabs = engine.activeSpaceOpenTabCount
        let isPlaying = musicController?.isPlaying == true
        let trackTitle = musicController?.displayTitle ?? "Sequoia Rain"

        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(engine.activeSpace.name) Space & Focus")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(style.inkPrimary)
                Text("Isolated cookies · \(openTabs) active tab\(openTabs == 1 ? "" : "s")")
                    .font(.system(size: 12))
                    .foregroundStyle(style.inkSecondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(trackTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(style.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(isPlaying ? "Playing softly in background" : "Ready for focus session")
                        .font(.system(size: 11.5))
                        .foregroundStyle(style.inkSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button {
                    musicController?.togglePlayPause()
                } label: {
                    Text(isPlaying ? "Pause" : "Play")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(style.inkPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(style.accentSoft)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(style.glassBorder, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(musicController == nil)
                .opacity(musicController == nil ? 0.55 : 1.0)
                .accessibilityLabel(isPlaying ? "Pause ambient focus audio" : "Play ambient focus audio")
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(style.insetFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style.insetBorder, lineWidth: 1)
            )
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(StartPageGlassSurface(style: style, cornerRadius: 16, strong: false))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(style.glassBorder, lineWidth: 1)
        )
    }

    private func bentoMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(style.inkSecondary)
            Text(value)
                .font(.system(size: 22, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(style.inkPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(style.insetFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(style.insetBorder, lineWidth: 1)
        )
    }
}

// MARK: - Single-Row Slim Privacy & Energy Bar (Template 3: Midnight Focus Strip)

@MainActor
private struct StartPageSlimPrivacyBar: View {
    let engine: BrowserEngine
    let style: StartPageGlassStyle
    let isCompact: Bool

    var body: some View {
        let snap = SequoiaPrivacySnapshot.from(engine: engine)
        let hibernated = engine.hibernatedNormalTabCount

        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 14) {
                    statusHeader(snap: snap)
                    statsRow(snap: snap, hibernated: hibernated)
                }
            } else {
                HStack(spacing: 20) {
                    statusHeader(snap: snap)
                    Spacer(minLength: 12)
                    statsRow(snap: snap, hibernated: hibernated)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(StartPageGlassSurface(style: style, cornerRadius: 16, strong: false))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(style.glassBorder, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.26), radius: 18, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sequoia.startPage.privacyReport")
    }

    private func statusHeader(snap: SequoiaPrivacySnapshot) -> some View {
        HStack(spacing: 12) {
            SequoiaStartShieldEmblem(
                status: engine.contentBlockerStatus,
                isEnabled: engine.settings.contentBlockerEnabled,
                size: 32
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(snap.statusTitle)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(style.inkPrimary)
                Text("Zero telemetry · Isolated Space storage")
                    .font(.system(size: 12))
                    .foregroundStyle(style.inkSecondary)
            }
        }
    }

    private func statsRow(snap: SequoiaPrivacySnapshot, hibernated: Int) -> some View {
        HStack(spacing: 22) {
            slimStat(value: snap.activeRuleCountDisplay, label: "Active rules")
            slimStat(value: "\(snap.isolatedSpacesCount)", label: snap.isolatedSpacesLabel)
            slimStat(
                value: "\(hibernated) tab\(hibernated == 1 ? "" : "s")",
                label: "Hibernated"
            )
        }
    }

    private func slimStat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 15, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(style.inkPrimary)
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(style.inkSecondary)
        }
    }
}

// MARK: - Private Browsing Protection Card

@MainActor
private struct StartPagePrivateProtectionCard: View {
    let engine: BrowserEngine
    let style: StartPageGlassStyle

    var body: some View {
        let snap = SequoiaPrivacySnapshot.from(engine: engine)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                SequoiaStartShieldEmblem(
                    status: engine.contentBlockerStatus,
                    isEnabled: engine.settings.contentBlockerEnabled,
                    size: 32
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Private Session Protection")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(style.inkPrimary)
                    Text(snap.statusTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(hex: "#E9D5FF").opacity(0.85))
                }
                Spacer(minLength: 8)
                Text("\(snap.activeRuleCountDisplay) rules")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(style.inkPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(style.insetFill)
                    )
            }

            Text("Pages opened in Private Browsing use an ephemeral non-persistent WebKit store. History, cookies, site exceptions, and cache are discarded when you close this Private session.")
                .font(.system(size: 13))
                .foregroundStyle(style.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(22)
        .background(StartPageGlassSurface(style: style, cornerRadius: 16, strong: false))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(hex: "#C084FC").opacity(0.32), lineWidth: 1)
        )
    }
}

// MARK: - Floating Customize Start Page Popover

@MainActor
private struct StartPageCustomizePopover: View {
    @Environment(\.colorScheme) private var colorScheme
    let engine: BrowserEngine
    let style: StartPageGlassStyle

    private var settings: BrowserSettings { engine.settings }

    private var toggleLabelColor: Color {
        if colorScheme == .dark {
            return Color(hex: "#F8FAFC").opacity(style.isHighContrast ? 0.96 : 0.88)
        }
        return Color.primary.opacity(style.isHighContrast ? 1.0 : 0.88)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Customize Start Page")
                .font(.system(size: 13.5, weight: .bold))

            // 1. Template Picker (4 templates with color dot, title, subtitle, checkmark)
            VStack(alignment: .leading, spacing: 6) {
                Text("Template")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                VStack(spacing: 6) {
                    ForEach(StartPageTemplateID.allCases) { templateID in
                        templateOptionRow(templateID)
                    }
                }
            }

            Divider()

            // 2. Mix-and-Match Wallpaper Swatches (4-column real thumbnail grid)
            VStack(alignment: .leading, spacing: 8) {
                Text("Background Atmosphere")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(StartPageWallpaperID.allCases) { wallID in
                        wallpaperSwatchButton(wallID)
                    }
                }
            }

            Divider()

            // 3. Section Visibility Toggles
            VStack(alignment: .leading, spacing: 8) {
                Text("Sections")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                sectionToggleRow(
                    title: "Show Clock & Greeting",
                    isOn: showClockBinding,
                    accessibilityID: "sequoia.startPage.customize.showClock"
                )

                sectionToggleRow(
                    title: "Show Search Bar",
                    isOn: showSearchBinding,
                    accessibilityID: "sequoia.startPage.customize.showSearch"
                )

                sectionToggleRow(
                    title: "Show Privacy Report",
                    isOn: showPrivacyBinding,
                    accessibilityID: "sequoia.startPage.customize.showPrivacy"
                )
            }
        }
        .padding(16)
        .frame(width: 304)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sequoia.startPage.editPopover")
    }

    private func sectionToggleRow(
        title: String,
        isOn: Binding<Bool>,
        accessibilityID: String
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(toggleLabelColor)
            Spacer(minLength: 8)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel(title)
                .accessibilityIdentifier(accessibilityID)
        }
    }

    private func templateOptionRow(_ templateID: StartPageTemplateID) -> some View {
        let isSelected = settings.startPageTemplateID == templateID
        return Button {
            engine.applyStartPageTemplate(templateID)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(Color(hex: templateID.dotColorHex))
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 1) {
                    Text(templateID.displayName)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                    Text(templateID.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(hex: templateID.dotColorHex))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.09) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color(hex: templateID.dotColorHex).opacity(0.55) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func wallpaperSwatchButton(_ wallID: StartPageWallpaperID) -> some View {
        let isSelected = settings.startPageWallpaperID == wallID
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        return Button {
            engine.applyStartPageWallpaper(wallID)
        } label: {
            ZStack {
                if let thumb = StartPageWallpaperCache.shared.thumbnail(for: wallID) {
                    Image(nsImage: thumb)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(height: 44)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color(hex: wallID.fallbackTopHex), Color(hex: wallID.fallbackBottomHex)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 44)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    isSelected ? Color.white : Color.primary.opacity(0.14),
                    lineWidth: isSelected ? 2 : 1
                )
            )
            .overlay(
                shape
                    .stroke(isSelected ? Color(hex: wallID.accentHex) : Color.clear, lineWidth: 2)
                    .padding(-2)
            )
        }
        .buttonStyle(.plain)
        .help(wallID.displayName)
        .accessibilityLabel(wallID.displayName)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var showClockBinding: Binding<Bool> {
        Binding(
            get: { engine.settings.showStartClock },
            set: { newValue in engine.updateSettings { $0.showStartClock = newValue } }
        )
    }

    private var showSearchBinding: Binding<Bool> {
        Binding(
            get: { engine.settings.showStartSearchBar },
            set: { newValue in engine.updateSettings { $0.showStartSearchBar = newValue } }
        )
    }

    private var showPrivacyBinding: Binding<Bool> {
        Binding(
            get: { engine.settings.showStartPrivacyReport },
            set: { newValue in engine.updateSettings { $0.showStartPrivacyReport = newValue } }
        )
    }
}
