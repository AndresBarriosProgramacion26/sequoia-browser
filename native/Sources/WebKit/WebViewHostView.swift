import AppKit
import SwiftUI
import WebKit

/// Stable AppKit container view hosting a single active `WKWebView`.
///
/// Enforces Contract A & A109:
/// - NEVER calls `WKWebView.load(_:)` during layout updates or view reattachment.
/// - Reattaches the exact same `WKWebView` instance across layout architecture transitions
///   (Side <-> Compact <-> Classic), replacing Auto Layout constraints cleanly once and
///   preserving first responder when focus was inside the hosted view.
/// - Safely checks `current.superview === self` before detaching so a dismantling old host
///   never detaches a `WKWebView` that has already moved into a new host.
/// - Hard Fullscreen Guard (A109): NEVER removes, re-adds, or modifies constraints on a
///   `WKWebView` whose `fullscreenState != .notInFullscreen`.
@MainActor
public final class WebViewContainerView: NSView {
    public private(set) weak var hostedWebView: WKWebView?
    private var managedConstraints: [NSLayoutConstraint] = []

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func attach(_ webView: WKWebView?, preserveFocus: Bool = true) {
        // Hard Fullscreen Guard (A109): never steal or reparent a WKWebView owned by WebKit fullscreen.
        if let webView, webView.fullscreenState != .notInFullscreen {
            hostedWebView = webView
            return
        }

        // Fast path: already hosting this exact view with active constraints.
        if let webView, hostedWebView === webView, webView.superview === self, !managedConstraints.isEmpty {
            return
        }

        let shouldRestoreFirstResponder = preserveFocus && (webView.map { isFirstResponderInside($0) } ?? false)

        // Detach any previous view ONLY if it is still attached to this container and not in fullscreen.
        if let previous = hostedWebView, previous !== webView {
            if previous.fullscreenState == .notInFullscreen {
                NSLayoutConstraint.deactivate(managedConstraints)
                managedConstraints.removeAll()
                if previous.superview === self {
                    previous.removeFromSuperview()
                }
            }
        } else {
            NSLayoutConstraint.deactivate(managedConstraints)
            managedConstraints.removeAll()
        }

        hostedWebView = webView
        guard let webView else {
            return
        }

        if webView.superview !== self {
            if let priorContainer = webView.superview as? WebViewContainerView {
                priorContainer.detachIfCurrentlyHosting(webView)
            } else {
                webView.removeFromSuperview()
            }
            webView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(webView)
        }

        let constraints = [
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        NSLayoutConstraint.activate(constraints)
        managedConstraints = constraints

        if shouldRestoreFirstResponder, let targetWindow = window {
            targetWindow.makeFirstResponder(webView)
        }
    }

    /// Detaches the hosted web view ONLY if it is still owned by this container (`superview === self`)
    /// and is NOT currently in WebKit element fullscreen.
    public func detachIfCurrentlyHosting(_ target: WKWebView? = nil) {
        guard let current = hostedWebView else {
            NSLayoutConstraint.deactivate(managedConstraints)
            managedConstraints.removeAll()
            return
        }
        if let target, current !== target {
            return
        }
        if current.fullscreenState != .notInFullscreen {
            return
        }

        NSLayoutConstraint.deactivate(managedConstraints)
        managedConstraints.removeAll()

        if current.superview === self {
            current.removeFromSuperview()
        }
        hostedWebView = nil
    }

    private func isFirstResponderInside(_ webView: WKWebView) -> Bool {
        guard let responder = webView.window?.firstResponder as? NSView else {
            return false
        }
        return responder === webView || responder.isDescendant(of: webView)
    }
}

/// Weak box used by SwiftUI `NSViewRepresentable` bridges (`WebViewHostView`, `WebViewStageView`)
/// so SwiftUI's `AttributeGraph` cache never extends a closed `WKWebView`'s lifetime beyond
/// `WebViewRegistry.removeWebView(for:)` (A133).
@MainActor
private final class WeakWebViewReference {
    weak var value: WKWebView?

    init(_ value: WKWebView?) {
        self.value = value
    }
}

/// SwiftUI bridge hosting the active `WKWebView` without triggering navigations on layout updates.
@MainActor
public struct WebViewHostView: NSViewRepresentable {
    private let webViewRef: WeakWebViewReference
    public let preserveFocusOnAttach: Bool

    public var webView: WKWebView? { webViewRef.value }

    public init(webView: WKWebView?, preserveFocusOnAttach: Bool = true) {
        self.webViewRef = WeakWebViewReference(webView)
        self.preserveFocusOnAttach = preserveFocusOnAttach
    }

    public func makeNSView(context: Context) -> WebViewContainerView {
        autoreleasepool {
            let container = WebViewContainerView(frame: .zero)
            container.attach(webView, preserveFocus: preserveFocusOnAttach)
            return container
        }
    }

    public func updateNSView(_ nsView: WebViewContainerView, context: Context) {
        autoreleasepool {
            nsView.attach(webView, preserveFocus: preserveFocusOnAttach)
        }
    }

    public static func dismantleNSView(_ nsView: WebViewContainerView, coordinator: ()) {
        autoreleasepool {
            nsView.detachIfCurrentlyHosting()
        }
    }
}

// MARK: - Phase 6.1 Single Persistent WebView Stage (A107, A108, A109, A110)

/// Single persistent AppKit stage owning all simultaneously visible or window-parked `WKWebView`
/// roles (`activeWebView`, `floatingWebView`, `backgroundPiPWebView`) with ZERO reparenting
/// across inline <-> floating <-> backgroundPiP <-> element fullscreen transitions.
@MainActor
public final class WebViewStageNSView: NSView {
    private struct WeakWebViewBox {
        weak var webView: WKWebView?
    }

    public private(set) weak var activeWebView: WKWebView?
    public private(set) var isActiveWebViewVisible: Bool = true
    public private(set) weak var floatingWebView: WKWebView?
    public private(set) var floatingFrame: CGRect?
    public private(set) var floatingCornerRadius: CGFloat = 12
    public private(set) var floatingAllowsHitTesting: Bool = false
    public private(set) weak var backgroundPiPWebView: WKWebView?

    private var managedWebViews: [ObjectIdentifier: WeakWebViewBox] = [:]

    /// Diagnostic counter tracking `removeFromSuperview()` calls on managed views (verified zero during transitions).
    internal private(set) var removeFromSuperviewCount: Int = 0

    /// Optional unit-test hook to simulate `WKWebView.FullscreenState` deterministically without macOS fullscreen animation.
    internal var fullscreenStateOverride: (@MainActor (WKWebView) -> WKWebView.FullscreenState)?

    public override var isFlipped: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func syncStage(
        activeWebView: WKWebView?,
        isActiveWebViewVisible: Bool,
        floatingWebView: WKWebView?,
        floatingFrame: CGRect?,
        floatingCornerRadius: CGFloat,
        floatingAllowsHitTesting: Bool,
        backgroundPiPWebView: WKWebView?
    ) {
        autoreleasepool {
            let activeFocusBefore = activeWebView.map { isFirstResponderInside($0) } ?? false

            self.activeWebView = activeWebView
            self.isActiveWebViewVisible = isActiveWebViewVisible
            self.floatingWebView = floatingWebView
            self.floatingFrame = floatingFrame
            self.floatingCornerRadius = floatingCornerRadius
            self.floatingAllowsHitTesting = floatingAllowsHitTesting
            self.backgroundPiPWebView = backgroundPiPWebView

            // A138: Disable both AppKit NSAnimationContext and CoreAnimation implicit actions during
            // stage attach/detach/layout so rapid `tabArchitecture` animations never pin detached views.
            performWithoutImplicitAnimations {
                var desiredIDs = Set<ObjectIdentifier>()
                if let activeWebView { desiredIDs.insert(ObjectIdentifier(activeWebView)) }
                if let floatingWebView { desiredIDs.insert(ObjectIdentifier(floatingWebView)) }
                if let backgroundPiPWebView { desiredIDs.insert(ObjectIdentifier(backgroundPiPWebView)) }

                // Prune any deallocated weak boxes up front.
                managedWebViews = managedWebViews.filter { $0.value.webView != nil }

                // Detach ONLY views that are no longer in any stage role AND are NOT in WebKit element fullscreen.
                for (id, box) in managedWebViews {
                    guard let oldView = box.webView else {
                        managedWebViews.removeValue(forKey: id)
                        continue
                    }
                    if !desiredIDs.contains(id) {
                        guard effectiveFullscreenState(of: oldView) == .notInFullscreen else {
                            continue
                        }
                        releaseWindowReferences(for: oldView)
                        oldView.layer?.removeAllAnimations()
                        if oldView.superview === self {
                            oldView.removeFromSuperview()
                            removeFromSuperviewCount += 1
                        }
                        oldView.isHidden = false
                        oldView.alphaValue = 1.0
                        oldView.layer?.cornerRadius = 0
                        oldView.layer?.masksToBounds = false
                        managedWebViews.removeValue(forKey: id)
                    }
                }

                // Defensive pass: also detach any orphaned non-fullscreen WKWebView subview not in `desiredIDs`.
                for case let orphan as WKWebView in subviews where !desiredIDs.contains(ObjectIdentifier(orphan)) {
                    guard effectiveFullscreenState(of: orphan) == .notInFullscreen else {
                        continue
                    }
                    releaseWindowReferences(for: orphan)
                    orphan.layer?.removeAllAnimations()
                    orphan.removeFromSuperview()
                    removeFromSuperviewCount += 1
                }

                // Attach desired views without touching any view currently owned by WebKit fullscreen.
                attachIfNeeded(backgroundPiPWebView)
                attachIfNeeded(activeWebView)
                attachIfNeeded(floatingWebView)

                positionManagedWebViews()

                // Final defensive prune of any weak boxes that nil'd during detach.
                managedWebViews = managedWebViews.filter { $0.value.webView != nil }
            }

            // Preserve first responder ONLY for activeWebView when it already held focus.
            if activeFocusBefore,
               isActiveWebViewVisible,
               let activeWebView,
               activeWebView.superview === self,
               effectiveFullscreenState(of: activeWebView) == .notInFullscreen,
               let targetWindow = window
            {
                targetWindow.makeFirstResponder(activeWebView)
            }
        }
    }

    public override func layout() {
        autoreleasepool {
            super.layout()
            positionManagedWebViews()
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        autoreleasepool {
            let localPoint = convert(point, from: superview)
            guard bounds.contains(localPoint) else {
                return nil
            }

            // 1. Floating video region: pass through to SwiftUI overlay when Sequoia owns controls,
            // or route directly into the live floating WKWebView when Page Controls mode is active (A97).
            if let floating = floatingWebView,
               floating !== activeWebView,
               let frame = floatingFrame,
               !frame.isEmpty,
               frame.contains(localPoint)
            {
                if floatingAllowsHitTesting,
                   floating.superview === self,
                   !floating.isHidden,
                   effectiveFullscreenState(of: floating) == .notInFullscreen
                {
                    return floating.hitTest(localPoint)
                }
                return nil
            }

            // 2. Never hit-test backgroundPiPWebView (parked at alpha 0.001 strictly for macOS PiP survival).

            // 3. Active web view when visible; otherwise return nil so Start Page / lazy card stays interactive.
            if isActiveWebViewVisible,
               let active = activeWebView,
               active.superview === self,
               !active.isHidden,
               effectiveFullscreenState(of: active) == .notInFullscreen
            {
                return active.hitTest(localPoint)
            }

            return nil
        }
    }

    /// Cleanly forgets and detaches a destroyed `WKWebView` when its tab is permanently closed.
    public func detachDestroyedWebView(_ webView: WKWebView) {
        autoreleasepool {
            performWithoutImplicitAnimations {
                let id = ObjectIdentifier(webView)
                managedWebViews.removeValue(forKey: id)
                if activeWebView === webView { activeWebView = nil }
                if floatingWebView === webView { floatingWebView = nil }
                if backgroundPiPWebView === webView { backgroundPiPWebView = nil }
                releaseWindowReferences(for: webView)
                webView.layer?.removeAllAnimations()
                if webView.superview === self {
                    webView.removeFromSuperview()
                    removeFromSuperviewCount += 1
                }
            }
        }
    }

    private func releaseWindowReferences(for webView: WKWebView) {
        if let targetWindow = webView.window ?? window {
            if let responder = targetWindow.firstResponder as? NSView,
               responder === webView || responder.isDescendant(of: webView)
            {
                targetWindow.makeFirstResponder(nil)
            }
            if let initial = targetWindow.initialFirstResponder,
               initial === webView || initial.isDescendant(of: webView)
            {
                targetWindow.initialFirstResponder = nil
            }
        }
        if let previous = webView.previousKeyView, previous.nextKeyView === webView {
            previous.nextKeyView = webView.nextKeyView
        }
        webView.nextKeyView = nil
    }

    /// Detaches all non-fullscreen managed views during final stage teardown.
    public func dismantleAllNonFullscreenViews() {
        autoreleasepool {
            performWithoutImplicitAnimations {
                for (id, box) in managedWebViews {
                    guard let view = box.webView else {
                        managedWebViews.removeValue(forKey: id)
                        continue
                    }
                    guard effectiveFullscreenState(of: view) == .notInFullscreen else {
                        continue
                    }
                    releaseWindowReferences(for: view)
                    view.layer?.removeAllAnimations()
                    if view.superview === self {
                        view.removeFromSuperview()
                        removeFromSuperviewCount += 1
                    }
                    managedWebViews.removeValue(forKey: id)
                }
                activeWebView = nil
                floatingWebView = nil
                backgroundPiPWebView = nil
            }
        }
    }

    // MARK: - Private Stage Helpers

    private func performWithoutImplicitAnimations(_ work: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            work()
        }
    }

    private func effectiveFullscreenState(of webView: WKWebView) -> WKWebView.FullscreenState {
        fullscreenStateOverride?(webView) ?? webView.fullscreenState
    }

    private func attachIfNeeded(_ webView: WKWebView?) {
        guard let webView else { return }
        let id = ObjectIdentifier(webView)
        managedWebViews[id] = WeakWebViewBox(webView: webView)

        // Hard Fullscreen Guard (A109): never reparent a WKWebView in fullscreen!
        guard effectiveFullscreenState(of: webView) == .notInFullscreen else {
            return
        }

        if webView.superview !== self {
            if let priorContainer = webView.superview as? WebViewContainerView {
                priorContainer.detachIfCurrentlyHosting(webView)
            } else if let priorStage = webView.superview as? WebViewStageNSView, priorStage !== self {
                priorStage.detachDestroyedWebView(webView)
            } else {
                webView.removeFromSuperview()
            }
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = []
            addSubview(webView)
        }
    }

    private func positionManagedWebViews() {
        autoreleasepool {
            performWithoutImplicitAnimations {
                // 1. Background System PiP parking (A127 Hotspot #4): compact 160x90 window-attached parking
                // keeps ActivityState::IsInWindow & IsVisible true without full-viewport backing store cost.
                if let bgPiP = backgroundPiPWebView,
                   bgPiP !== activeWebView,
                   bgPiP !== floatingWebView,
                   bgPiP.superview === self,
                   effectiveFullscreenState(of: bgPiP) == .notInFullscreen
                {
                    bgPiP.translatesAutoresizingMaskIntoConstraints = true
                    let parkingWidth: CGFloat = bounds.width > 1 ? min(160, bounds.width) : 160
                    let parkingHeight: CGFloat = bounds.height > 1 ? min(90, bounds.height) : 90
                    let parkingFrame = CGRect(x: 0, y: 0, width: parkingWidth, height: parkingHeight)
                    if bgPiP.frame != parkingFrame {
                        bgPiP.frame = parkingFrame
                    }
                    bgPiP.isHidden = false
                    bgPiP.alphaValue = 0.001
                    bgPiP.wantsLayer = true
                    bgPiP.layer?.cornerRadius = 0
                    bgPiP.layer?.masksToBounds = false
                }

                // 2. Active inline WebView.
                if let active = activeWebView,
                   active.superview === self,
                   effectiveFullscreenState(of: active) == .notInFullscreen
                {
                    active.translatesAutoresizingMaskIntoConstraints = true
                    if active.frame != bounds {
                        active.frame = bounds
                    }
                    active.alphaValue = 1.0
                    active.isHidden = !isActiveWebViewVisible
                    active.wantsLayer = true
                    active.layer?.cornerRadius = 0
                    active.layer?.masksToBounds = false
                }

                // 3. Floating video WebView (distinct from active, with valid floatingFrame).
                if let floating = floatingWebView,
                   floating !== activeWebView,
                   floating.superview === self,
                   effectiveFullscreenState(of: floating) == .notInFullscreen
                {
                    floating.translatesAutoresizingMaskIntoConstraints = true
                    if let targetFrame = floatingFrame, !targetFrame.isEmpty {
                        if floating.frame != targetFrame {
                            floating.frame = targetFrame
                        }
                        floating.alphaValue = 1.0
                        floating.isHidden = false
                        floating.wantsLayer = true
                        floating.layer?.cornerRadius = floatingCornerRadius
                        floating.layer?.masksToBounds = true
                    } else {
                        floating.isHidden = true
                    }
                }

                // Maintain deterministic z-order (backgroundPiP < active < floating) in-place with zero removeFromSuperview().
                enforceZOrderIfNeeded()
            }
        }
    }

    private func enforceZOrderIfNeeded() {
        let expectedOrder = subviews.sorted { lhs, rhs in
            zPriority(for: lhs) < zPriority(for: rhs)
        }
        guard !zip(subviews, expectedOrder).allSatisfy({ $0 === $1 }) else {
            return
        }
        sortSubviews({ lhs, rhs, context in
            guard let context else { return .orderedSame }
            return MainActor.assumeIsolated {
                let stage = Unmanaged<WebViewStageNSView>.fromOpaque(context).takeUnretainedValue()
                let pL = stage.zPriority(for: lhs)
                let pR = stage.zPriority(for: rhs)
                if pL < pR { return .orderedAscending }
                if pL > pR { return .orderedDescending }
                return .orderedSame
            }
        }, context: Unmanaged.passUnretained(self).toOpaque())
    }

    private func zPriority(for view: NSView) -> Int {
        if let bgPiP = backgroundPiPWebView, view === bgPiP, bgPiP !== activeWebView, bgPiP !== floatingWebView {
            return 0
        }
        if let active = activeWebView, view === active {
            return 1
        }
        if let floating = floatingWebView, view === floating, floating !== activeWebView {
            return 2
        }
        return 1
    }

    private func isFirstResponderInside(_ webView: WKWebView) -> Bool {
        guard let responder = webView.window?.firstResponder as? NSView else {
            return false
        }
        return responder === webView || responder.isDescendant(of: webView)
    }
}

/// SwiftUI bridge for the single persistent `WebViewStageNSView` (A107–A110, A133).
@MainActor
public struct WebViewStageView: NSViewRepresentable {
    private let activeWebViewRef: WeakWebViewReference
    public let isActiveWebViewVisible: Bool
    private let floatingWebViewRef: WeakWebViewReference
    public let floatingFrame: CGRect?
    public let floatingCornerRadius: CGFloat
    public let floatingAllowsHitTesting: Bool
    private let backgroundPiPWebViewRef: WeakWebViewReference

    public var activeWebView: WKWebView? { activeWebViewRef.value }
    public var floatingWebView: WKWebView? { floatingWebViewRef.value }
    public var backgroundPiPWebView: WKWebView? { backgroundPiPWebViewRef.value }

    public init(
        activeWebView: WKWebView?,
        isActiveWebViewVisible: Bool,
        floatingWebView: WKWebView? = nil,
        floatingFrame: CGRect? = nil,
        floatingCornerRadius: CGFloat = 12,
        floatingAllowsHitTesting: Bool = false,
        backgroundPiPWebView: WKWebView? = nil
    ) {
        self.activeWebViewRef = WeakWebViewReference(activeWebView)
        self.isActiveWebViewVisible = isActiveWebViewVisible
        self.floatingWebViewRef = WeakWebViewReference(floatingWebView)
        self.floatingFrame = floatingFrame
        self.floatingCornerRadius = floatingCornerRadius
        self.floatingAllowsHitTesting = floatingAllowsHitTesting
        self.backgroundPiPWebViewRef = WeakWebViewReference(backgroundPiPWebView)
    }

    public func makeNSView(context: Context) -> WebViewStageNSView {
        autoreleasepool {
            let stage = WebViewStageNSView(frame: .zero)
            stage.syncStage(
                activeWebView: activeWebView,
                isActiveWebViewVisible: isActiveWebViewVisible,
                floatingWebView: floatingWebView,
                floatingFrame: floatingFrame,
                floatingCornerRadius: floatingCornerRadius,
                floatingAllowsHitTesting: floatingAllowsHitTesting,
                backgroundPiPWebView: backgroundPiPWebView
            )
            return stage
        }
    }

    public func updateNSView(_ nsView: WebViewStageNSView, context: Context) {
        autoreleasepool {
            nsView.syncStage(
                activeWebView: activeWebView,
                isActiveWebViewVisible: isActiveWebViewVisible,
                floatingWebView: floatingWebView,
                floatingFrame: floatingFrame,
                floatingCornerRadius: floatingCornerRadius,
                floatingAllowsHitTesting: floatingAllowsHitTesting,
                backgroundPiPWebView: backgroundPiPWebView
            )
        }
    }

    public static func dismantleNSView(_ nsView: WebViewStageNSView, coordinator: ()) {
        autoreleasepool {
            nsView.dismantleAllNonFullscreenViews()
        }
    }
}
