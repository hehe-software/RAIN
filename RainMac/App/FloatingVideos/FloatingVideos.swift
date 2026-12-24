// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// What a tab's page card knows about its floating video: the media element it follows.
struct FloatingVideo: Equatable {
    let key: String
}

/// Every floating video, in the order they floated (mac-floating-videos, V1 decisions).
///
/// A float moves the tab's live web view into a `FloatingVideoPanel` and shows only the
/// chosen video (`sidebarMedia.js` `float`). Nothing reloads: the page, its login and the
/// player's state stay as they were. The registry owns each panel; `BrowserSession`'s
/// `floatingVideo` mirrors the entry so the tab's card shows a placeholder meanwhile.
///
/// A video in a frame of its own (an embedded player, often from another site) floats in its
/// frame, and every document above shows only the frame element that leads to it: the
/// "host". The video's frame reports its place in the tab, and Rain asks the top document
/// and each subframe on the way to host the next step (`sidebarMedia.js`); a page can't.
@MainActor
final class FloatingVideos {
    static let shared = FloatingVideos()

    enum Refusal: Error, Equatable {
        /// The tab plays no video Rain follows.
        case noVideo
        /// The tab is closed, unloaded, an agent's, or replaced its page meanwhile.
        case unavailable
        /// The page is in element full screen.
        case fullScreen
        /// A float for this tab is already starting.
        case busy
        /// The page refused the presentation (the element left, or the script isn't running).
        case presentation
    }

    @MainActor
    final class Entry {
        weak var session: BrowserSession?
        weak var webView: WKWebView?
        let key: String
        let frame: WKFrameInfo
        /// The nonce of a framed video's hosts, which the top document ends on return.
        var host: String?
        /// The subframes that host too, for a video below another subframe.
        var hostFrames: [WKFrameInfo] = []
        let panel: FloatingVideoPanel
        /// Selects the tab in its window (Return Video to Tab).
        let reveal: @MainActor () -> Void
        var fullScreen: NSKeyValueObservation?
        /// The browser window that showed the tab when it floated, for a tab no window claims.
        weak var owner: NSWindow?

        init(session: BrowserSession, webView: WKWebView, key: String, frame: WKFrameInfo,
             panel: FloatingVideoPanel, reveal: @escaping @MainActor () -> Void) {
            self.session = session
            self.webView = webView
            self.key = key
            self.frame = frame
            self.panel = panel
            self.reveal = reveal
        }
    }

    private(set) var entries: [Entry] = []
    private var starting: Set<ObjectIdentifier> = []
    /// The element each starting float follows.
    private var startingKeys: [ObjectIdentifier: String] = [:]
    /// Bumped when a tab's lifecycle ends a float that is still starting (navigation, Reader,
    /// unload): the start sees the change after its next suspension and gives up.
    private var cancellations: [ObjectIdentifier: Int] = [:]
    /// The browser window of each float still starting, so closing it cancels the start.
    private var startOwners: [ObjectIdentifier: WeakWindow] = [:]
    private struct WeakWindow { weak var session: BrowserSession?; weak var window: NSWindow? }
    /// Ends floats whose browser window closes, which keeps a pinned tab's session alive.
    private var windowClosing: NSObjectProtocol?

    /// Panel width when a video floats (design D2).
    static let defaultWidth: CGFloat = 360

    func entry(for session: BrowserSession) -> Entry? {
        entries.first { $0.session === session }
    }

    /// The tab's video Float acts on: the media the tab follows (`SidebarMediaState.tabItem`),
    /// when it is a `<video>`, in any frame.
    static func floatableItem(in session: BrowserSession) -> SidebarMediaState.Item? {
        guard let item = session.sidebarMedia.tabItem, item.isVideo else { return nil }
        return item
    }

    /// Float Video is offered: the tab floats now (Return), or it has a video that can.
    func offersFloat(for session: BrowserSession) -> Bool {
        if session.floatingVideo != nil { return true }
        return Self.mayFloat(session) && Self.floatableItem(in: session) != nil
    }

    /// Not closed, not an agent's, not in Reader, not loading a new page, not in element
    /// full screen, and shown by its tab's card or by nothing: a page in a Float Pane or a
    /// link preview lives in that window and stays there.
    private static func mayFloat(_ session: BrowserSession) -> Bool {
        guard !session.closed, !session.followsAgentRules, !session.reader.isPreparing, session.reader.article == nil,
              session.runtime?.isMainFrameProvisional != true, let webView = session.webView else { return false }
        guard webView.superview == nil || webView.superview is WebHostContainer else { return false }
        return webView.fullscreenState == .notInFullscreen
    }

    /// The tab ended whatever float it had, or one that was starting.
    private func cancelStart(_ session: BrowserSession) {
        let id = ObjectIdentifier(session)
        if starting.contains(id) { cancellations[id, default: 0] += 1 }
    }

    /// Float or return, for the menu, the sidebar card and the shortcut.
    func toggle(_ session: BrowserSession, reveal: @escaping @MainActor () -> Void) {
        if session.floatingVideo != nil {
            returnVideo(session, revealing: true)
        } else {
            Task { @MainActor in try? await self.float(session, reveal: reveal) }
        }
    }

    func float(_ session: BrowserSession, reveal: @escaping @MainActor () -> Void) async throws {
        guard session.floatingVideo == nil else { return }
        guard let item = Self.floatableItem(in: session) else { throw Refusal.noVideo }
        try await float(session, key: item.key, frame: item.frame, reveal: reveal)
    }

    /// Orders the panel and lets the window server report it visible before the page moves
    /// in: moving into a window whose visibility isn't known yet shows the page as hidden for
    /// 10–22 ms, and WebKit pauses and resumes silent video (V0 spike 0.1). Then the page
    /// switches to the video alone, and the view moves with the state in one turn, so the
    /// tab's card never shows the video-only page for longer than the script's round trip.
    func float(_ session: BrowserSession, key: String, frame: WKFrameInfo,
               reveal: @escaping @MainActor () -> Void) async throws {
        guard session.floatingVideo == nil else { return }
        guard let webView = session.webView, Self.mayFloat(session) else {
            throw session.webView?.fullscreenState == .notInFullscreen || session.webView == nil
                ? Refusal.unavailable : Refusal.fullScreen
        }
        let id = ObjectIdentifier(session)
        guard starting.insert(id).inserted else { throw Refusal.busy }
        startingKeys[id] = key
        cancellations[id] = 0
        startOwners[id] = WeakWindow(session: session, window: session.pageDialogWindow ?? session.pageCardHost?.view.window)
        // The element leaving while the float starts (a player replacing its video) cancels it;
        // once it floats, `wire` takes this over.
        session.sidebarMedia.onMediaGone = { [weak self, weak session] gone in
            guard gone == key, let self, let session else { return }
            self.cancelStart(session)
        }
        defer {
            starting.remove(id)
            startingKeys[id] = nil
            cancellations[id] = nil
            startOwners[id] = nil
            if session.floatingVideo == nil { session.sidebarMedia.onMediaGone = nil }
        }
        observeWindowClosing()
        // Ask before a panel shows, so a refusal never flashes an empty one.
        let floatable = try? await webView.callAsyncJavaScript(
            "return await window.__rainSidebarMedia(key, 'floatable');",
            arguments: ["key": key], in: frame, contentWorld: BrowserScripts.sidebarMediaWorld)
        guard floatable as? Bool == true else { throw Refusal.presentation }
        guard cancellations[id] == 0, session.webView === webView, Self.mayFloat(session) else { throw Refusal.unavailable }

        let panel = FloatingVideoPanel(title: session.title, isPrivate: session.isPrivate)
        panel.setFrame(placement(size: Self.size(for: CGSize(width: 16, height: 9)), near: webView.window), display: false)
        panel.orderFrontRegardless()
        for _ in 0..<50 where !panel.occlusionState.contains(.visible) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        panel.display()
        try? await Task.sleep(for: .milliseconds(50))

        func stillValid() -> Bool {
            cancellations[id] == 0 && session.webView === webView && session.floatingVideo == nil && Self.mayFloat(session)
        }
        guard stillValid() else { panel.close(); throw Refusal.unavailable }
        let answer = try? await webView.callAsyncJavaScript(
            "return await window.__rainSidebarMedia(key, 'float');",
            arguments: ["key": key], in: frame, contentWorld: BrowserScripts.sidebarMediaWorld)
        guard let size = answer as? [String: Any] else { panel.close(); throw Refusal.presentation }
        // A framed video's place in the tab: the frame index at each level from the top. The
        // top, then each frame on the way, shows only the frame element of the next step.
        let path = (size["path"] as? [NSNumber])?.map(\.intValue) ?? []
        let host = path.isEmpty ? nil : Self.nonce()
        var hostFrames: [WKFrameInfo] = []
        func undo() {
            Self.run("unfloat", key: key, frame: frame, in: webView)
            if let host { Self.unhost(host, in: webView, frames: hostFrames) }
            panel.close()
        }
        guard frame.isMainFrame == path.isEmpty else { undo(); throw Refusal.presentation }
        if let host {
            let hosted = try? await webView.callAsyncJavaScript(
                "return await window.__rainSidebarMediaHost('host', nonce, path);",
                arguments: ["nonce": host, "path": path], in: nil, contentWorld: BrowserScripts.sidebarMediaWorld)
            guard hosted as? Bool == true else { undo(); throw Refusal.presentation }
            if path.count > 1 {
                hostFrames = await Self.hostNested(host, path: path, in: webView, frames: session.sidebarMedia.frames)
                // Every frame on the way hosts, or the panel would show a whole page around the video.
                guard hostFrames.count == path.count - 1 else { undo(); throw Refusal.presentation }
            }
            // A page that added or removed a frame meanwhile could have moved the path.
            let now = try? await webView.callAsyncJavaScript(
                "return await window.__rainSidebarMedia(key, 'path');",
                arguments: ["key": key], in: frame, contentWorld: BrowserScripts.sidebarMediaWorld)
            guard (now as? [NSNumber])?.map(\.intValue) == path else { undo(); throw Refusal.presentation }
        }
        guard stillValid() else { undo(); throw Refusal.unavailable }

        let video = CGSize(width: (size["width"] as? NSNumber)?.doubleValue ?? 0,
                           height: (size["height"] as? NSNumber)?.doubleValue ?? 0)
        if video.width > 0, video.height > 0 {
            panel.setFrame(placement(size: Self.size(for: video), near: webView.window), display: false)
        }
        panel.lockAspectRatio(to: video)
        let entry = Entry(session: session, webView: webView, key: key, frame: frame, panel: panel, reveal: reveal)
        entry.host = host
        entry.hostFrames = hostFrames
        entry.owner = session.pageDialogWindow ?? session.pageCardHost?.view.window
        // A page's alert or sign-in sheet falls back to the web view's own window when its tab
        // has none recorded: that would now be the borderless panel. Keep it on the browser
        // window, where it waits until the tab shows.
        if session.pageDialogWindow == nil { session.pageDialogWindow = entry.owner }
        wire(entry)
        entries.append(entry)
        session.sidebarMedia.floatingKey = key
        (webView as? RainWebView)?.isFloating = true
        panel.host(webView)
        session.floatingVideo = FloatingVideo(key: key)
        // The Now Playing card and the menus read the state through the media refresh.
        session.sidebarMedia.onChange?()
        // A page that asked for Picture in Picture hears that its video entered it.
        Self.run("entered", key: key, frame: frame, in: webView)
    }

    /// The page's own Picture in Picture: its player's button or menu item, after the isolated
    /// world saw the user's click or key press (`enter`), or the page leaving it. A refusal
    /// answers the page at once, so its promise rejects as WebKit's would.
    func pageRequest(_ session: BrowserSession, key: String, frame: WKFrameInfo, enter: Bool) {
        guard enter else {
            if session.floatingVideo?.key == key { returnVideo(session) }
            return
        }
        guard let webView = session.webView else { return }
        // A second click while the float starts (a double-click on the player's button): the
        // start answers the page when it lands. A request for another video is refused.
        if starting.contains(ObjectIdentifier(session)) {
            if startingKeys[ObjectIdentifier(session)] != key { Self.run("refuse", key: key, frame: frame, in: webView) }
            return
        }
        guard session.floatingVideo == nil else {
            Self.run(session.floatingVideo?.key == key ? "entered" : "refuse", key: key, frame: frame, in: webView)
            return
        }
        let reveal = Self.revealer(for: session)
        Task { @MainActor in
            do {
                try await self.float(session, key: key, frame: frame, reveal: reveal)
            } catch {
                if let webView = session.webView { Self.run("refuse", key: key, frame: frame, in: webView) }
            }
        }
    }

    /// WebKit's own Enter Picture in Picture item, on a right-click on a video, becomes Float
    /// Video for the video the page just reported, when the tab may float and doesn't yet (a
    /// floating page's menu is the panel's own). Taking the report uses it up.
    func menuVideo(for session: BrowserSession, reportedSince since: TimeInterval) -> SidebarMediaState.MenuVideo? {
        guard session.floatingVideo == nil, !starting.contains(ObjectIdentifier(session)), Self.mayFloat(session) else { return nil }
        return session.sidebarMedia.takeMenuVideo(reportedSince: since)
    }

    /// Float Video on a video's right-click menu. A refusal (the video left meanwhile) beeps.
    func menuRequest(_ session: BrowserSession, video: SidebarMediaState.MenuVideo) {
        guard session.floatingVideo == nil else { return }
        let reveal = Self.revealer(for: session)
        Task { @MainActor in
            do { try await self.float(session, key: video.key, frame: video.frame, reveal: reveal) } catch { NSSound.beep() }
        }
    }

    /// Return Video to Tab for a float the page started: selects the tab in the browser window
    /// that shows it now, as the Now Playing card's Go to Tab does.
    private static func revealer(for session: BrowserSession) -> @MainActor () -> Void {
        let id = session.id
        let control = BrowserImportPrivacy.owningController(
            from: session.pageDialogWindow ?? session.pageCardHost?.view.window)?.sidebarMediaControl
        return { [weak control] in control?.onGoToTab?(id) }
    }

    /// Return Video to Tab (`revealing`), or a return the tab itself caused: navigation,
    /// Reader, a crash, the element leaving. The page gets its layout back.
    func returnVideo(_ session: BrowserSession, revealing: Bool = false) {
        cancelStart(session)
        guard let entry = entry(for: session) else { return }
        if revealing {
            entry.reveal()
            (session.pageCardHost?.view.window ?? NSApp.mainWindow)?.makeKeyAndOrderFront(nil)
            AppActivation.activate()
        }
        finish(entry, lifting: true)
    }

    /// Close Video: the video pauses and goes back to its tab, which stays where it is.
    func closeVideo(_ session: BrowserSession) {
        guard let entry = entry(for: session), let webView = entry.webView else { return }
        Self.run("pause", key: entry.key, frame: entry.frame, in: webView)
        finish(entry, lifting: true)
    }

    /// The tab closes or unloads: the panel goes now, with no page script, before the
    /// runtime releases the web view.
    func end(_ session: BrowserSession) {
        cancelStart(session)
        guard let entry = entry(for: session) else { return }
        finish(entry, lifting: false)
    }

    /// Play or pause the floating video from its panel.
    func togglePlayback(_ entry: Entry) {
        guard let webView = entry.webView else { return }
        let key = entry.key, frame = entry.frame
        Task { @MainActor in
            let state = try? await webView.callAsyncJavaScript(
                "return await window.__rainSidebarMedia(key, 'floatState');",
                arguments: ["key": key], in: frame, contentWorld: BrowserScripts.sidebarMediaWorld) as? [String: Any]
            // The float may have ended meanwhile (Close Video pauses it): leave it alone then.
            guard self.entries.contains(where: { $0 === entry }), entry.webView === webView,
                  state?["floating"] as? Bool == true else { return }
            let stopped = state?["paused"] as? Bool == true || state?["ended"] as? Bool == true
            Self.run(stopped ? "play" : "pause", key: key, frame: frame, in: webView)
        }
    }

    func toggleMute(_ entry: Entry) {
        guard let webView = entry.webView else { return }
        Self.run("mute", key: entry.key, frame: entry.frame, in: webView)
    }

    /// A pinned tab outlives its window, so closing the window doesn't close the tab: its
    /// float returns instead (spec: closing the tab's window closes the floating panel).
    private func observeWindowClosing() {
        guard windowClosing == nil else { return }
        windowClosing = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self, let window, !(window is FloatingVideoPanel) else { return }
                for (id, start) in self.startOwners where (start.session?.pageDialogWindow ?? start.window) === window {
                    self.cancellations[id, default: 0] += 1
                }
                for entry in self.entries {
                    guard let session = entry.session, (session.pageDialogWindow ?? entry.owner) === window else { continue }
                    self.returnVideo(session)
                }
            }
        }
    }

    private func wire(_ entry: Entry) {
        entry.panel.mediaState = { [weak entry] in
            guard let entry, let item = entry.session?.sidebarMedia.item(forKey: entry.key) else { return nil }
            return (item.playing, item.muted)
        }
        entry.panel.onTogglePlayback = { [weak self, weak entry] in if let entry { self?.togglePlayback(entry) } }
        entry.panel.onToggleMute = { [weak self, weak entry] in if let entry { self?.toggleMute(entry) } }
        entry.panel.onReturn = { [weak self, weak entry] in
            if let session = entry?.session { self?.returnVideo(session, revealing: true) }
        }
        entry.panel.onClose = { [weak self, weak entry] in
            if let session = entry?.session { self?.closeVideo(session) }
        }
        entry.session?.sidebarMedia.onMediaGone = { [weak self, weak entry] key in
            guard let entry, entry.key == key, let session = entry.session else { return }
            self?.returnVideo(session)
        }
        // A page that enters element full screen takes the view into WebKit's own window and
        // gives it back when it leaves. If it lands anywhere but the panel, take it back.
        entry.fullScreen = entry.webView?.observe(\.fullscreenState, options: [.new]) { [weak entry] webView, _ in
            Task { @MainActor in
                guard let entry, entry.webView === webView, webView.fullscreenState == .notInFullscreen,
                      webView.superview !== entry.panel.container else { return }
                entry.panel.host(webView)
            }
        }
    }

    private func finish(_ entry: Entry, lifting: Bool) {
        entries.removeAll { $0 === entry }
        entry.fullScreen?.invalidate()
        entry.fullScreen = nil
        entry.panel.onTogglePlayback = nil
        entry.panel.onToggleMute = nil
        entry.panel.mediaState = nil
        entry.panel.onReturn = nil
        entry.panel.onClose = nil
        let session = entry.session
        session?.sidebarMedia.onMediaGone = nil
        session?.sidebarMedia.floatingKey = nil
        let webView = entry.webView
        (webView as? RainWebView)?.isFloating = false
        if lifting, let webView, session?.closed == false {
            Self.run("unfloat", key: entry.key, frame: entry.frame, in: webView)
            // The top document gives its page back even when the video's frame is gone.
            if let host = entry.host {
                Self.unhost(host, in: webView, frames: entry.hostFrames)
            }
        }
        // The card that shows the tab kept its web view host mounted, empty, under the
        // placeholder: it takes the view back now, at its own size. A tab no card shows
        // becomes an ordinary background tab.
        if let webView, webView.superview === entry.panel.container {
            let host = lifting ? session?.pageCardHost.flatMap { Self.host(of: webView, in: $0.view) } : nil
            if let host { host.reclaimFromFloat() } else { webView.removeFromSuperview() }
        }
        session?.floatingVideo = nil
        session?.sidebarMedia.onChange?()
        entry.panel.orderOut(nil)
        entry.panel.close()
    }

    private static func host(of webView: WKWebView, in view: NSView) -> WebHostContainer? {
        if let host = view as? WebHostContainer, host.webView === webView { return host }
        for subview in view.subviews {
            if let host = host(of: webView, in: subview) { return host }
        }
        return nil
    }

    /// Asks the subframes on the way to `path`'s video to host their step, and returns those
    /// that did. Each call into a frame gives it user activation, so Rain first asks only the
    /// frames that started at a place on the path (newest first), and the rest only if a page
    /// has moved its frames since. Each frame checks its live place before it hosts.
    private static func hostNested(_ nonce: String, path: [Int], in webView: WKWebView,
                                   frames: [SidebarMediaState.KnownFrame]) async -> [WKFrameInfo] {
        let needed = path.count - 1
        func onPath(_ known: SidebarMediaState.KnownFrame) -> Bool {
            !known.path.isEmpty && known.path.count < path.count && Array(path.prefix(known.path.count)) == known.path
        }
        var hosted: [WKFrameInfo] = []
        for batch in [frames.reversed().filter(onPath), frames.reversed().filter { !onPath($0) }] where hosted.count < needed {
            for known in batch where hosted.count < needed {
                let answer = try? await webView.callAsyncJavaScript(
                    "return await window.__rainSidebarMediaHost('host', nonce, path);",
                    arguments: ["nonce": nonce, "path": path], in: known.info, contentWorld: BrowserScripts.sidebarMediaWorld)
                if answer as? Bool == true { hosted.append(known.info) }
            }
        }
        return hosted
    }

    /// The top document and the subframes that hosted give their page back.
    private static func unhost(_ nonce: String, in webView: WKWebView, frames: [WKFrameInfo]) {
        let script = "return await window.__rainSidebarMediaHost('unhost', nonce);"
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript(
                script, arguments: ["nonce": nonce], in: nil, contentWorld: BrowserScripts.sidebarMediaWorld)
        }
        for frame in frames {
            Task { @MainActor in
                _ = try? await webView.callAsyncJavaScript(
                    script, arguments: ["nonce": nonce], in: frame, contentWorld: BrowserScripts.sidebarMediaWorld)
            }
        }
    }

    /// 128 random bits as 32 hex digits, which `sidebarMedia.js` accepts as a host nonce.
    private static func nonce() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    private static func run(_ action: String, key: String, frame: WKFrameInfo, in webView: WKWebView) {
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript(
                "return await window.__rainSidebarMedia(key, action);",
                arguments: ["key": key, "action": action], in: frame, contentWorld: BrowserScripts.sidebarMediaWorld)
        }
    }

    /// The panel's size for a video: 360 pt wide at its aspect ratio, kept between 1:3 and 3:1
    /// because the page reports the size.
    static func size(for video: CGSize) -> CGSize {
        let ratio = min(3, max(1.0 / 3, video.width / max(video.height, 1)))
        return CGSize(width: defaultWidth, height: (defaultWidth / ratio).rounded())
    }

    /// Bottom-right of the screen that shows the tab's window, 24 pt up and left for every
    /// other float, so each panel shows (design D2).
    private func placement(size: CGSize, near window: NSWindow?) -> NSRect {
        let screen = (window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let offset = CGFloat(entries.count) * 24
        return NSRect(x: screen.maxX - size.width - 24 - offset, y: screen.minY + 24 + offset,
                      width: size.width, height: size.height)
    }
}
