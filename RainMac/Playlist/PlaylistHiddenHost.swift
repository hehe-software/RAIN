// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// Offscreen web view that revisits a Playlist item's page.
///
/// The view is a history-disabled `BrowserRuntime`. Rules are attached before the
/// first navigation, and a missing baseline does not load. `customUserAgent` stays
/// unset: recovery should see the same client a visible tab would. Playback probing
/// uses `PlaylistProbe.playbackUserAgent`, which is also Macintosh.
@MainActor
final class PlaylistHiddenHost {
    private(set) var isHosting = false
    /// `customUserAgent` captured for the last view. Nil means the system agent.
    private(set) var lastCustomUserAgent: String?
    /// Persistence of the store the last attach was given.
    private(set) var lastStoreIsPersistent = false
    private var window: NSWindow?
    private var webView: WKWebView?
    private var runtime: BrowserRuntime?

    /// Builds the view and installs handlers. Navigation waits for `load(_:)`.
    /// `profileID` is the recovered item's origin profile; its Shields decide protection.
    func begin(
        dataStore: WKWebsiteDataStore,
        profileID: UUID,
        onDetectedMedia: @escaping (DetectedMedia) -> Void,
        rulesLoader: @escaping BrowserRuntime.RulesLoader
    ) -> WKWebView {
        detach(webView)
        let runtime = BrowserRuntime(
            hidden: dataStore,
            profileID: profileID,
            rulesLoader: rulesLoader,
            webViewFactory: { configuration in
                WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            }
        )
        runtime.setDetectedMediaHandler(onDetectedMedia)
        let webView = runtime.webView
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 600),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.contentView = webView
        WindowOrdering.orderFrontRegardless(window)

        self.window = window
        self.webView = webView
        self.runtime = runtime
        self.lastCustomUserAgent = webView.customUserAgent
        self.lastStoreIsPersistent = dataStore.isPersistent
        self.isHosting = true
        return webView
    }

    /// False when the protection baseline is missing. The view is torn down.
    func load(_ pageURL: URL) async -> Bool {
        guard let runtime, let webView else { return false }
        let loaded = await runtime.loadWhenProtected(pageURL)
        guard loaded, !runtime.isClosed else {
            detach(webView)
            return false
        }
        return true
    }

    func detach(_ view: WKWebView?) {
        guard let view, view === webView else { return }
        view.stopLoading()
        view.evaluateJavaScript(
            "document.querySelectorAll('video,audio').forEach(function(el){try{el.pause()}catch(e){}})"
        ) { _, _ in }
        runtime?.close()
        view.removeFromSuperview()
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
        window = nil
        webView = nil
        runtime = nil
        isHosting = false
    }
}
