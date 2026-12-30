import AppKit
import Foundation
import WebKit
@testable import SequoiaBrowser

/// Ephemeral test-only `WebViewRegistryManaging` implementation for `native/Tests/UI/`.
///
/// UI tests verify SwiftUI views, chrome layouts, tokens, overlays, and accessibility without testing
/// on-disk `WKWebsiteDataStore(forIdentifier:)` persistence. Backing every `.space(UUID)` and
/// `.privateSession(UUID)` with an isolated `WKWebsiteDataStore.nonPersistent()` preserves full
/// per-Space and per-private-session isolation while consuming zero persistent sandbox extensions
/// and never invoking `WKWebsiteDataStore.remove(forIdentifier:)`.
@MainActor
final class EphemeralUITestWebViewRegistry: WebViewRegistryManaging {
    private struct Entry {
        let webView: WKWebView
        let identity: BrowsingIdentity
        var loadCount: Int
    }

    private var entries: [UUID: Entry] = [:]
    private var spaceStores: [UUID: WKWebsiteDataStore] = [:]
    private var privateStores: [UUID: WKWebsiteDataStore] = [:]

    var liveWebViewCount: Int {
        entries.count
    }

    var trackedPersistentStoreIdentifiers: Set<UUID> {
        []
    }

    func dataStore(for identity: BrowsingIdentity) -> WKWebsiteDataStore {
        switch identity {
        case .space(let spaceID):
            if let existing = spaceStores[spaceID] {
                return existing
            }
            let store = WKWebsiteDataStore.nonPersistent()
            spaceStores[spaceID] = store
            return store

        case .privateSession(let sessionID):
            if let existing = privateStores[sessionID] {
                return existing
            }
            let store = WKWebsiteDataStore.nonPersistent()
            privateStores[sessionID] = store
            return store
        }
    }

    func existingWebView(for tabID: UUID) -> WKWebView? {
        entries[tabID]?.webView
    }

    func webView(
        for tab: BrowserTab,
        inheritedConfiguration: WKWebViewConfiguration? = nil
    ) -> WKWebView {
        if let existing = entries[tab.id] {
            precondition(
                existing.identity == tab.identity,
                "A live WKWebView must never move between browsing identities."
            )
            return existing.webView
        }

        let configuration: WKWebViewConfiguration
        if let inheritedConfiguration {
            configuration = inheritedConfiguration
        } else {
            let fresh = WKWebViewConfiguration()
            fresh.websiteDataStore = dataStore(for: tab.identity)
            fresh.preferences.javaScriptCanOpenWindowsAutomatically = false
            fresh.preferences.isElementFullscreenEnabled = true
            configuration = fresh
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.pageZoom = tab.pageZoom
        entries[tab.id] = Entry(webView: webView, identity: tab.identity, loadCount: 0)
        return webView
    }

    func removeWebView(for tabID: UUID) {
        guard let entry = entries.removeValue(forKey: tabID) else {
            return
        }
        let webView = entry.webView
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.configuration.userContentController.removeAllUserScripts()
        webView.configuration.userContentController.removeAllContentRuleLists()

        let superview = webView.superview
        if let container = superview as? WebViewContainerView {
            container.detachIfCurrentlyHosting(webView)
        } else if let stage = superview as? WebViewStageNSView {
            stage.detachDestroyedWebView(webView)
        } else {
            webView.removeFromSuperview()
        }
    }

    func destroyPrivateSession(_ sessionID: UUID) async {
        let matchingTabIDs = entries.compactMap { tabID, entry in
            entry.identity == .privateSession(sessionID) ? tabID : nil
        }
        for tabID in matchingTabIDs {
            removeWebView(for: tabID)
        }
        privateStores.removeValue(forKey: sessionID)
    }

    func clearWebsiteData(for identity: BrowsingIdentity) async {
        switch identity {
        case .space(let spaceID):
            spaceStores.removeValue(forKey: spaceID)
        case .privateSession(let sessionID):
            privateStores.removeValue(forKey: sessionID)
        }
    }

    func removePersistentStore(forSpace spaceID: UUID) async {
        let matchingTabIDs = entries.compactMap { tabID, entry in
            entry.identity == .space(spaceID) ? tabID : nil
        }
        for tabID in matchingTabIDs {
            removeWebView(for: tabID)
        }
        spaceStores.removeValue(forKey: spaceID)
    }

    func removeAllTrackedPersistentStores() async {
        for tabID in Array(entries.keys) {
            removeWebView(for: tabID)
        }
        spaceStores.removeAll()
        privateStores.removeAll()
    }

    func applyContentRuleList(_ ruleList: WKContentRuleList?, to tabID: UUID) {
        guard let webView = entries[tabID]?.webView else { return }
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if let ruleList {
            controller.add(ruleList)
        }
    }

    func loadCount(for tabID: UUID) -> Int {
        entries[tabID]?.loadCount ?? 0
    }

    func recordCommittedLoad(for tabID: UUID) {
        guard var entry = entries[tabID] else { return }
        entry.loadCount += 1
        entries[tabID] = entry
    }
}
