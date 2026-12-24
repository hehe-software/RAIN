// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import WebKit

/// Mounts a web view the session runtime already owns.
/// Dismantling this view removes it from the hierarchy and does not close the tab.
/// The id is the web view, so replacing it (reset, or unload then reload) mounts the new one.
struct WebHost: View {
    let webView: WKWebView
    var isConcealed = false

    var body: some View {
        WebHostRepresentable(webView: webView, isConcealed: isConcealed)
            .id(ObjectIdentifier(webView))
    }
}

/// SwiftUI lays out the container, never the web view itself. A hosted view loses its
/// autoresizing (SwiftUI turns `translatesAutoresizingMaskIntoConstraints` off), and WebKit's
/// page full screen moves the web view into its own window and sizes it by autoresizing: a
/// SwiftUI-hosted web view kept its card size in that window's corner, the rest black. Inside this container the web view keeps autoresizing, as in a plain window.
final class WebHostContainer: NSView {
    let webView: WKWebView

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: .zero)
        adopt()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    /// Takes the web view in unless WebKit's full screen (or another host) holds it right now:
    /// mounting takes it from wherever it is, as SwiftUI did with the bare web view; later
    /// updates only take back a web view nothing holds.
    func adopt(force: Bool = true) {
        guard webView.superview !== self, force || webView.superview == nil else { return }
        // A floating video's panel holds the view until Rain returns it (`reclaimFromFloat`):
        // a card re-created meanwhile (tab switch, fold, split) must not pull it back.
        guard !(webView.superview is FloatingVideoContainer) else { return }
        place()
    }

    /// The floating video returns to its tab: take the view back from the panel in this turn,
    /// whether or not the window has drawn since (mac-floating-videos, V1 decisions).
    func reclaimFromFloat() {
        guard webView.superview is FloatingVideoContainer else { return }
        place()
    }

    private func place() {
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        // A container is created at zero size. Sizing the page to that made a page coming
        // back from a floating panel report a 0×0 resize (V0 spike 0.1); layout sizes it.
        if !bounds.isEmpty { webView.frame = bounds }
        addSubview(webView)
    }

    override func layout() {
        super.layout()
        if webView.superview === self { webView.frame = bounds }
    }
}

private struct WebHostRepresentable: NSViewRepresentable {
    let webView: WKWebView
    var isConcealed: Bool

    func makeNSView(context: Context) -> WebHostContainer {
        WebHostContainer(webView: webView)
    }

    func updateNSView(_ nsView: WebHostContainer, context: Context) {
        nsView.adopt(force: false)
        webView.isHidden = isConcealed
    }

    static func dismantleNSView(_ nsView: WebHostContainer, coordinator: ()) {
        if nsView.webView.superview === nsView { nsView.webView.removeFromSuperview() }
    }
}
