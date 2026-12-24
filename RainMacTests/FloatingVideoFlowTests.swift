// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFoundation
import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Floating Videos V1 slice A (mac-floating-videos, design Decision 14 and V1 decisions).
///
/// The test host conceals every window it orders front, so WebKit sees the panel as hidden
/// and pauses silent media there. The fixture clip carries a silent audio track and plays
/// unmuted: WebKit keeps audible media playing while hidden, so the float's playback can be
/// asserted without a window on the owner's screen. The visibility settle before the move
/// (V0 spike 0.1) therefore times out here and stays spike evidence.
@MainActor
final class FloatingVideoFlowTests: XCTestCase {
    private var workspaces: [BrowserWorkspace] = []

    override func tearDown() async throws {
        for entry in FloatingVideos.shared.entries {
            if let session = entry.session { FloatingVideos.shared.end(session) }
        }
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing)
        try await super.tearDown()
    }

    func testFloatReturnAndCloseKeepPlaybackInNormalAndPrivateWindows() async throws {
        let clip = try await SoundClip.mp4()
        let media = try RangeMediaServer(body: Data(contentsOf: clip))
        let pages = try PlaylistFixtureServer()
        defer { pages.stop(); media.stop() }
        let source = "http://127.0.0.1:\(media.port)/clip.mp4"
        pages.setRoutes(["/watch": """
            <!doctype html><title>Float Clip</title>
            <header style="position: sticky; top: 0; height: 40px">Header</header>
            <div id="frame" style="transform: translateX(10px); overflow: hidden; width: 400px">
              <video id="clip" loop playsinline controls style="width: 320px; margin-left: 20px" src="\(source)"></video>
            </div>
            <video id="other" loop muted playsinline src="\(source)"></video>
            <script>window.marker = String(Math.random());</script>
            """, "/next": "<!doctype html><title>Next Page</title><p>Next</p>"])
        let watch = try XCTUnwrap(URL(string: "http://127.0.0.1:\(pages.port)/watch"))
        let floats = FloatingVideos.shared

        for mode in [BrowsingMode.normal, .privateBrowsing] {
            let workspace = BrowserWorkspace(mode: mode, sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: mode),
                    rulesLoader: { _ in [] }, webViewFactory: { config in
                        config.websiteDataStore = .nonPersistent()
                        config.mediaTypesRequiringUserActionForPlayback = []
                        config.preferences.inactiveSchedulingPolicy = .none
                        // The product's web view, so a floating page refusing focus is the real path.
                        return RainWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), configuration: config)
                    })
            })
            workspaces.append(workspace)
            let controller = try workspace.newWindow()
            let session = controller.session
            let webView = try await play(watch, in: session, mode: mode)
            let marker = try await page("window.marker", in: webView) as? String
            XCTAssertNotNil(marker)

            // Float from the Now Playing card's button, which used to be a dead Picture in Picture.
            let root = try XCTUnwrap(controller.window?.contentView)
            let tile = try XCTUnwrap(find("sidebar.media", in: root))
            tile.superview?.layoutSubtreeIfNeeded()
            let floatButton = try XCTUnwrap(button("Float Video", in: tile), "No Float Video on the Now Playing card (\(mode))")
            XCTAssertFalse(floatButton.isHidden)
            floatButton.performClick(nil)
            try await wait("The video floats (\(mode))") { session.floatingVideo != nil }
            let panel = try XCTUnwrap(webView.window as? FloatingVideoPanel, "The web view is not in a floating panel")
            XCTAssertTrue(webView.superview is FloatingVideoContainer)
            // The test host lowers every window it orders front, so the level isn't asserted.
            XCTAssertTrue(panel.isFloatingPanel)
            XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
            XCTAssertTrue(session.webView === webView, "Floating replaced the web view")
            XCTAssertEqual(panel.accessibilityTitle(), mode == .normal ? "Floating video: Float Clip" : "Private floating video: Float Clip")

            // The page goes on: same document, the clip advances, and only the clip shows.
            try await assertAdvances(webView, "while floating (\(mode))")
            let shownValue = try await page("""
                (() => {
                  const clip = document.getElementById('clip'), rect = clip.getBoundingClientRect();
                  return {marker: window.marker, position: getComputedStyle(clip).position,
                          fills: Math.abs(rect.width - innerWidth) < 1.5 && Math.abs(rect.height - innerHeight) < 1.5 && Math.abs(rect.left) < 1.5,
                          controls: clip.hasAttribute('controls'),
                          other: getComputedStyle(document.getElementById('other')).visibility,
                          header: getComputedStyle(document.querySelector('header')).visibility};
                })()
                """, in: webView)
            let shown = try XCTUnwrap(shownValue as? [String: Any])
            XCTAssertEqual(shown["marker"] as? String, marker, "The page reloaded")
            XCTAssertEqual(shown["position"] as? String, "fixed")
            XCTAssertEqual(shown["fills"] as? Bool, true, "The clip does not fill the panel: \(shown)")
            XCTAssertEqual(shown["controls"] as? Bool, false, "The page's own controls show under the float")
            XCTAssertEqual(shown["other"] as? String, "hidden")
            XCTAssertEqual(shown["header"] as? String, "hidden")

            // A floating tab counts as on screen while another tab is selected, so it never
            // sleeps; the card never takes the view back on a tab switch; the page refuses
            // the panel's keys.
            _ = try workspace.newTab(from: controller)
            XCTAssertTrue(workspace.tabsOnScreen.contains(session.id), "A floating background tab counts as off screen")
            XCTAssertEqual(workspace.sleepTabs([session.id], cause: .byHand), [], "A floating tab went to sleep")
            try workspace.selectTab(session.id)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(webView.window === panel, "A tab switch pulled the view out of the panel")
            // The test host's hidden window may never redraw the card, so assert the rule itself:
            // a host created meanwhile (a re-created card, the fold, split) leaves the panel's view.
            let recreated = WebHostContainer(webView: webView)
            recreated.adopt(force: true)
            XCTAssertTrue(webView.superview is FloatingVideoContainer, "A new page host took the view from the panel")
            session.focusPage()
            _ = panel.makeFirstResponder(webView)
            XCTAssertTrue(panel.firstResponder is FloatingVideoCatcher, "The page took the panel's keys: \(String(describing: panel.firstResponder))")
            XCTAssertEqual(button("Return Video to Tab", in: tile)?.isHidden, false)

            // A second tab floats beside the first.
            let second = try workspace.newTab(from: controller).session
            let secondView = try await play(watch, in: second, mode: mode)
            try await floats.float(second) {}
            XCTAssertEqual(floats.entries.count, 2)
            let secondPanel = try XCTUnwrap(secondView.window as? FloatingVideoPanel)
            XCTAssertNotEqual(secondPanel.frame.origin, panel.frame.origin, "The second panel covers the first")
            try workspace.closeTab(second.id)
            XCTAssertEqual(floats.entries.count, 1, "Closing a tab left its panel")
            XCTAssertFalse(secondPanel.isVisible)

            // Escape on the panel returns the video: the card takes the view back at its own
            // size and the page's layout comes back as it was, with the clip still playing.
            try workspace.selectTab(session.id)
            panel.cancelOperation(nil)
            XCTAssertNil(session.floatingVideo)
            try await wait("The card takes the view back (\(mode))") {
                webView.superview is WebHostContainer && !panel.isVisible
            }
            XCTAssertGreaterThan(webView.frame.width, 100, "The page came back at \(webView.frame.size)")
            try await wait("The page's own layout returns (\(mode))") {
                try await self.page("getComputedStyle(document.getElementById('clip')).position", in: webView) as? String == "static"
            }
            let restoredValue = try await page("""
                ({marker: window.marker, width: document.getElementById('clip').style.width,
                  marginLeft: document.getElementById('clip').style.marginLeft,
                  controls: document.getElementById('clip').hasAttribute('controls'),
                  other: getComputedStyle(document.getElementById('other')).visibility})
                """, in: webView)
            let restored = try XCTUnwrap(restoredValue as? [String: Any])
            XCTAssertEqual(restored["marker"] as? String, marker, "The page reloaded on return")
            XCTAssertEqual(restored["width"] as? String, "320px", "The page's own inline style was lost")
            // A longhand under one of Rain's shorthands (`margin`) comes back too.
            XCTAssertEqual(restored["marginLeft"] as? String, "20px", "The page's own margin was lost")
            XCTAssertEqual(restored["controls"] as? Bool, true)
            XCTAssertEqual(restored["other"] as? String, "visible")
            try await assertAdvances(webView, "after return (\(mode))")

            // ⌘W on the panel is Close Video: the video pauses and goes back to its tab.
            try await floats.float(session) {}
            let closingByKey = try XCTUnwrap(webView.window as? FloatingVideoPanel)
            let commandW = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: closingByKey.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w",
                isARepeat: false, keyCode: 13))
            XCTAssertTrue(closingByKey.performKeyEquivalent(with: commandW))
            XCTAssertNil(session.floatingVideo)
            try await wait("Close Video gives the card its view back (\(mode))", diagnostics: {
                "superview=\(String(describing: webView.superview)) window=\(String(describing: webView.window)) " +
                "card=\(String(describing: session.pageCardHost)) cardWindow=\(String(describing: session.pageCardHost?.view.window)) " +
                "selected=\(controller.session === session) floating=\(String(describing: session.floatingVideo))"
            }) {
                webView.superview is WebHostContainer
            }
            try await wait("Close Video pauses the clip (\(mode))") {
                try await self.page("document.getElementById('clip').paused", in: webView) as? Bool == true
            }
            _ = try await page("document.getElementById('clip').play(); true", in: webView)
            try await wait("The clip plays again (\(mode))") { FloatingVideos.floatableItem(in: session)?.playing == true }

            // On a video site's player: WebKit's own Enter Picture in
            // Picture item, on a right-click on the video, was always disabled. It floats the video
            // right-clicked, here the paused one the tab doesn't follow.
            if mode == .normal {
                let rain = try XCTUnwrap(webView as? RainWebView)
                let centerValue = try await page("""
                    (() => { const other = document.getElementById('other'); other.scrollIntoView({block: 'center'});
                      const r = other.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()
                    """, in: webView)
                let center = try XCTUnwrap(centerValue as? [Double])
                var captured: NSMenu?
                var trackingEnded: XCTNSNotificationExpectation?
                rain.contextMenuObserver = { menu in
                    captured = menu
                    trackingEnded = XCTNSNotificationExpectation(name: NSMenu.didEndTrackingNotification, object: menu)
                    DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
                }
                let window = try XCTUnwrap(webView.window)
                let location = webView.convert(NSPoint(x: center[0], y: webView.isFlipped ? center[1] : webView.bounds.height - center[1]), to: nil)
                let rightClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                // WKWebView is a container; the pointer goes to WebKit's content view.
                let inView = webView.convert(rightClick.locationInWindow, from: nil)
                try XCTUnwrap(webView.hitTest(webView.convert(inView, to: webView.superview))).rightMouseDown(with: rightClick)
                try await wait("WebKit's menu opens on the paused video") { captured != nil }
                rain.contextMenuObserver = nil
                await fulfillment(of: [try XCTUnwrap(trackingEnded)], timeout: 5)
                let menu = try XCTUnwrap(captured)
                let identifiers = menu.items.compactMap { $0.identifier?.rawValue }
                XCTAssertFalse(identifiers.contains("WKMenuItemIdentifierToggleEnhancedFullScreen"), "WebKit's disabled item stayed: \(identifiers)")
                let floatVideo = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "rain.media.floatVideo" },
                                               "No Float Video item: \(identifiers)")
                XCTAssertTrue(floatVideo.isEnabled)
                let followed = try XCTUnwrap(FloatingVideos.floatableItem(in: session)?.key)
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(floatVideo.action), to: floatVideo.target, from: floatVideo))
                try await wait("The right-clicked video floats") { session.floatingVideo != nil }
                XCTAssertNotEqual(session.floatingVideo?.key, followed, "The tab's own video floated, not the one right-clicked")
                let shows = try await page("""
                    [getComputedStyle(document.getElementById('other')).position, getComputedStyle(document.getElementById('clip')).visibility]
                    """, in: webView) as? [String]
                XCTAssertEqual(shows, ["fixed", "hidden"], "The panel doesn't show the right-clicked video alone")
                try XCTUnwrap(webView.window as? FloatingVideoPanel).cancelOperation(nil)
                try await wait("The right-clicked video returns") { session.floatingVideo == nil && webView.superview is WebHostContainer }
            }

            // The page navigating itself returns the video as the next page starts loading.
            try await floats.float(session) {}
            let navigating = try XCTUnwrap(webView.window as? FloatingVideoPanel)
            _ = try await page("location.assign('/next'); true", in: webView)
            try await wait("Navigation returns the video (\(mode))") {
                session.floatingVideo == nil && session.title == "Next Page"
            }
            XCTAssertFalse(navigating.isVisible)
            XCTAssertFalse(webView.window is FloatingVideoPanel)

            // Closing a floating tab closes its panel and releases its web view.
            _ = try await play(watch, in: session, mode: mode)
            try await floats.float(session) {}
            let closingPanel = try XCTUnwrap(session.webView?.window as? FloatingVideoPanel)
            try workspace.closeTab(session.id)
            XCTAssertTrue(floats.entries.isEmpty)
            XCTAssertFalse(closingPanel.isVisible)
            XCTAssertNil(closingPanel.contentView?.subviews.first { $0 is WKWebView }, "The closed tab's page stayed in its panel")
            XCTAssertNil(session.webView)
        }
    }

    /// On a streaming site's own player, in a frame from another
    /// site, neither its Picture in Picture button nor the same item in its own right-click menu
    /// did anything. WebKit refuses Picture in Picture in a macOS web view (`NotSupportedError`,
    /// measured on a real page), and Rain floated main-frame video only. A real click on
    /// either now floats the video: every frame on the way fills the one above, the video fills
    /// its frame, the page hears it entered and left, and the frame loading another page, or
    /// the page removing it, while it floats gives both pages back. The player here sits two frames deep, after a sibling
    /// frame at each level, so each host picks its frame by place, not by order.
    /// A request with no click is refused even though Rain's own script call into the frame
    /// gives it user activation.
    func testPlayersOwnPictureInPictureInACrossOriginFrameFloatsTheVideo() async throws {
        let clip = try await SoundClip.mp4()
        let media = try RangeMediaServer(body: Data(contentsOf: clip))
        let pages = try PlaylistFixtureServer()
        defer { pages.stop(); media.stop() }
        // `localhost` against `127.0.0.1`: another origin and another site, as an embedded player is.
        let player = "http://localhost:\(pages.port)/player"
        let side = "<!doctype html><title>Side</title><p>Side</p>"
        pages.setRoutes(["/host": """
            <!doctype html><title>Host Page</title>
            <style>body { margin: 0 } iframe { border: 0; display: block }</style>
            <header style="height: 40px">Header</header>
            <iframe id="banner" src="/side" style="width: 200px; height: 30px"></iframe>
            <div style="transform: translateX(10px)">
              <iframe id="shell" src="/shell" allow="autoplay; fullscreen; picture-in-picture"
                      style="width: 520px; height: 330px; margin-left: 30px"></iframe>
            </div>
            <p id="after">After</p>
            """, "/shell": """
            <!doctype html><title>Shell</title>
            <style>body { margin: 0 } iframe { border: 0; display: block }</style>
            <iframe id="ad" src="/side" style="width: 200px; height: 40px"></iframe>
            <iframe id="player" src="\(player)" allow="autoplay; fullscreen; picture-in-picture"
                    style="width: 480px; height: 270px; margin-left: 20px"></iframe>
            """, "/side": side, "/player": """
            <!doctype html><title>Player</title>
            <style>body { margin: 0 } #wrap { position: relative; width: 480px; height: 270px }
              video { width: 100%; height: 100% } #pip { position: absolute; right: 8px; bottom: 8px; width: 40px; height: 30px }
              #menu { display: none; position: absolute; left: 20px; top: 20px } #menu.open { display: block }
              #menu button { width: 160px; height: 28px }</style>
            <div id="wrap">
              <video id="clip" autoplay loop muted playsinline src="http://127.0.0.1:\(media.port)/clip.mp4"></video>
              <div id="pip" role="button">PiP</div>
              <div id="menu"><button id="menu-pip">Picture in Picture</button></div>
            </div>
            <script>
              window.log = [];
              const clip = document.getElementById('clip');
              for (const e of ['enterpictureinpicture', 'leavepictureinpicture']) clip.addEventListener(e, () => log.push(e));
              document.getElementById('pip').addEventListener('click', () => {
                if (document.pictureInPictureElement) document.exitPictureInPicture();
                else clip.requestPictureInPicture().then(() => log.push('button:resolved'), e => log.push('button:' + e.name));
              });
              document.getElementById('wrap').addEventListener('contextmenu', e => {
                e.preventDefault(); document.getElementById('menu').classList.add('open');
              });
              document.getElementById('menu-pip').addEventListener('click', () => {
                document.getElementById('menu').classList.remove('open');
                clip.webkitSetPresentationMode('picture-in-picture');
              });
            </script>
            """, "/next": "<!doctype html><title>Next</title><p>Next</p>"])
        let workspace = BrowserWorkspace(mode: .normal, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] }, webViewFactory: { config in
                    config.websiteDataStore = .nonPersistent()
                    config.mediaTypesRequiringUserActionForPlayback = []
                    config.preferences.inactiveSchedulingPolicy = .none
                    return RainWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 600), configuration: config)
                })
        })
        workspaces.append(workspace)
        let controller = try workspace.newWindow()
        let session = controller.session
        session.enqueueLoad(try XCTUnwrap(URL(string: "http://127.0.0.1:\(pages.port)/host")))
        try await wait("The player's clip plays in its frame") {
            session.title == "Host Page" && session.sidebarMedia.tabItem.map { $0.isVideo && $0.playing && !$0.frame.isMainFrame } == true
        }
        let webView = try XCTUnwrap(session.webView)
        let frame = try XCTUnwrap(session.sidebarMedia.tabItem?.frame)
        let shell = try XCTUnwrap(session.sidebarMedia.frames.last { $0.info.request.url?.path == "/shell" }?.info,
                                  "Rain doesn't know the middle frame")
        func inPlayer(_ script: String) async throws -> Any? {
            try await webView.callAsyncJavaScript(script, arguments: [:], in: frame, contentWorld: .page)
        }
        func inShell(_ script: String) async throws -> Any? {
            try await webView.callAsyncJavaScript(script, arguments: [:], in: shell, contentWorld: .page)
        }
        func inTop(_ script: String) async throws -> Any? {
            try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        }
        func log() async throws -> [String] { try await inPlayer("return window.log") as? [String] ?? [] }
        // The page asking with no click is refused at once. This script call gives the frame
        // user activation, as any of Rain's calls into a frame does; only a real click counts.
        let noClick = try await inPlayer("""
            try { await document.getElementById('clip').requestPictureInPicture(); return 'resolved'; }
            catch (e) { return e.name + ': ' + e.message; }
            """)
        XCTAssertEqual(noClick as? String,
                       "NotAllowedError: Rain could not float this video. Picture in Picture needs a click or a key press.",
                       "A request with no click wasn't refused at once")
        XCTAssertNil(session.floatingVideo, "A request with no click floated the video")

        // Real clicks, through WebKit's own event path, at a point of the player's frame.
        let window = try XCTUnwrap(webView.window)
        func click(_ selector: String, right: Bool = false) async throws {
            let shellRect = try await inTop("const r = document.getElementById('shell').getBoundingClientRect(); return [r.left, r.top];") as? [Double]
            let playerRect = try await inShell("const r = document.getElementById('player').getBoundingClientRect(); return [r.left, r.top];") as? [Double]
            let inner = try await inPlayer(
                "const r = document.querySelector('\(selector)').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2];"
            ) as? [Double]
            let outer = try XCTUnwrap(shellRect), middle = try XCTUnwrap(playerRect), point = try XCTUnwrap(inner)
            let css = NSPoint(x: outer[0] + middle[0] + point[0], y: outer[1] + middle[1] + point[1])
            let location = webView.convert(NSPoint(x: css.x, y: webView.isFlipped ? css.y : webView.bounds.height - css.y), to: nil)
            let kinds: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            for kind in kinds {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown || kind == .rightMouseDown ? 1 : 0))
                switch kind {
                case .leftMouseDown: webView.mouseDown(with: event)
                case .leftMouseUp: webView.mouseUp(with: event)
                case .rightMouseDown: webView.rightMouseDown(with: event)
                default: webView.rightMouseUp(with: event)
                }
            }
        }
        // `id` fills the viewport of the document it's in, and `sibling` there is hidden.
        let fillsScript = """
            const target = document.getElementById(id), r = target.getBoundingClientRect();
            return {fills: Math.abs(r.left) < 1.5 && Math.abs(r.top) < 1.5 && Math.abs(r.width - innerWidth) < 1.5 && Math.abs(r.height - innerHeight) < 1.5,
                    sibling: getComputedStyle(document.getElementById(sibling)).visibility, width: innerWidth};
            """
        func fills(_ id: String, beside sibling: String, in frame: WKFrameInfo?) async throws -> [String: Any] {
            let value = try await webView.callAsyncJavaScript(fillsScript, arguments: ["id": id, "sibling": sibling],
                                                              in: frame, contentWorld: .page)
            return try XCTUnwrap(value as? [String: Any])
        }
        func assertShowsOnlyTheVideo(_ label: String) async throws {
            let top = try await fills("shell", beside: "banner", in: nil)
            let middle = try await fills("player", beside: "ad", in: shell)
            let inner = try await fills("clip", beside: "pip", in: frame)
            let element = try await inPlayer("return document.pictureInPictureElement === document.getElementById('clip')")
            XCTAssertEqual(top["fills"] as? Bool, true, "The middle frame does not fill the panel \(label): \(top)")
            XCTAssertEqual(top["sibling"] as? String, "hidden", "The host page's other frame shows \(label)")
            XCTAssertEqual(middle["fills"] as? Bool, true, "The player's frame does not fill the middle frame \(label): \(middle)")
            XCTAssertEqual(middle["sibling"] as? String, "hidden", "The middle frame's other frame shows \(label)")
            XCTAssertEqual(inner["fills"] as? Bool, true, "The video does not fill its frame \(label): \(inner)")
            XCTAssertEqual(inner["sibling"] as? String, "hidden", "The player's controls show in the float \(label)")
            XCTAssertEqual((inner["width"] as? NSNumber)?.doubleValue ?? 0, (top["width"] as? NSNumber)?.doubleValue ?? -1, accuracy: 1.5)
            XCTAssertEqual(element as? Bool, true, "The page doesn't see its video in Picture in Picture \(label)")
        }
        func assertGivesThePageBack(_ label: String) async throws {
            try await wait("The host page comes back \(label)") {
                let top = try await inTop("return getComputedStyle(document.getElementById('shell')).position + getComputedStyle(document.getElementById('banner')).visibility")
                let middle = try await inShell("return getComputedStyle(document.getElementById('player')).position + getComputedStyle(document.getElementById('ad')).visibility")
                return top as? String == "staticvisible" && middle as? String == "staticvisible"
            }
        }

        // The player's own button.
        try await click("#pip")
        try await wait("The player's button floats its video") { session.floatingVideo != nil }
        let panel = try XCTUnwrap(webView.window as? FloatingVideoPanel, "The page is not in a floating panel")
        try await wait("The page hears its video entered Picture in Picture") {
            let entries = try await log()
            return entries.contains("button:resolved") && entries.contains("enterpictureinpicture")
        }
        try await assertShowsOnlyTheVideo("(button)")
        let time = "return document.getElementById('clip').currentTime"
        let startValue = try await inPlayer(time)
        let start = try XCTUnwrap(startValue as? Double)
        try await wait("The clip plays on while floating", timeout: 8) {
            let now = try await inPlayer(time) as? Double ?? start
            return now > start + 0.8 || now < start - 0.5
        }
        // Return: every page gets its layout back, and the player hears its video left.
        panel.cancelOperation(nil)
        XCTAssertNil(session.floatingVideo)
        try await assertGivesThePageBack("after return")
        try await wait("The page hears its video left Picture in Picture") {
            let left = try await log().contains("leavepictureinpicture")
            let restored = try await inPlayer(
                "return document.pictureInPictureElement === null && getComputedStyle(document.getElementById('clip')).position === 'static'")
            return left && restored as? Bool == true
        }

        // The player's own right-click menu, with the Safari-style call. WebKit's menu never opens.
        var nativeMenu: NSMenu?
        let tracking = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                nativeMenu = menu
                DispatchQueue.main.async { menu.cancelTrackingWithoutAnimation() }
            }
        }
        defer { NotificationCenter.default.removeObserver(tracking) }
        try await click("#clip", right: true)
        try await wait("The player opens its own menu") {
            try await inPlayer("return document.getElementById('menu').classList.contains('open')") as? Bool == true
        }
        XCTAssertNil(nativeMenu, "WebKit's own menu opened over the player's")
        try await click("#menu-pip")
        try await wait("The player's menu item floats its video") { session.floatingVideo != nil }
        try await wait("The page reads the Safari-style mode") {
            try await inPlayer("return document.getElementById('clip').webkitPresentationMode") as? String == "picture-in-picture"
        }
        try await assertShowsOnlyTheVideo("(menu)")

        // The player's frame loading another page while it floats returns the video, and both
        // pages above show again.
        _ = try await inPlayer("location.assign('/next'); return true")
        try await wait("The frame's navigation returns the video") { session.floatingVideo == nil }
        try await assertGivesThePageBack("after the frame navigated")
        XCTAssertFalse(webView.window is FloatingVideoPanel)

        // The page replacing its player while it floats (another episode or server): the frame
        // element leaves, the video returns and both pages above show again. This float starts
        // from Rain's own Float Video, which floats a framed video too.
        _ = try await webView.callAsyncJavaScript("document.getElementById('player').src = url; return true",
                                                  arguments: ["url": player], in: shell, contentWorld: .page)
        try await wait("The player plays again") {
            session.sidebarMedia.tabItem.map { $0.isVideo && $0.playing && !$0.frame.isMainFrame } == true
        }
        let styles = "return getComputedStyle(document.getElementById('ad')).visibility + document.querySelectorAll('style').length"
        let middleBefore = try await inShell(styles) as? String
        try await FloatingVideos.shared.float(session) {}
        XCTAssertNotNil(session.floatingVideo, "Float Video didn't float the framed video")
        let adWhileFloating = try await inShell("return getComputedStyle(document.getElementById('ad')).visibility") as? String
        XCTAssertEqual(adWhileFloating, "hidden", "The middle frame didn't host")
        _ = try await inShell("document.getElementById('player').remove(); return true")
        try await wait("Removing the player's frame returns the video") {
            session.floatingVideo == nil && !(webView.window is FloatingVideoPanel)
        }
        // Both pages show again, and the middle page has no style element of Rain's left.
        var shown: [String] = []
        let expected = ["staticvisible", middleBefore ?? "?"]
        for _ in 0..<40 {
            let top = try await inTop("return getComputedStyle(document.getElementById('shell')).position + getComputedStyle(document.getElementById('banner')).visibility")
            shown = [top as? String ?? "?", try await inShell(styles) as? String ?? "?"]
            if shown == expected { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(shown, expected, "The pages above didn't come back after the player left")
    }

    // MARK: - Helpers

    /// Loads the fixture and starts the clip with its (silent) sound, the way a user's
    /// click would, and waits until the tab follows it as a main-frame video.
    private func play(_ url: URL, in session: BrowserSession, mode: BrowsingMode) async throws -> WKWebView {
        session.enqueueLoad(url)
        try await wait("The fixture loads (\(mode))") { session.webView?.isLoading == false && session.title == "Float Clip" }
        let webView = try XCTUnwrap(session.webView)
        _ = try await page("document.getElementById('clip').play().catch(e => { window.playError = String(e) }); true", in: webView)
        try await wait("The tab follows the playing clip (\(mode))") {
            FloatingVideos.floatableItem(in: session)?.playing == true
        }
        return webView
    }

    private func assertAdvances(_ webView: WKWebView, _ label: String) async throws {
        let time = "document.getElementById('clip').currentTime"
        let startValue = try await page(time, in: webView)
        let start = try XCTUnwrap(startValue as? Double)
        try await wait("The clip plays on \(label)", timeout: 8) {
            let now = try await self.page(time, in: webView) as? Double ?? start
            // The clip loops every six seconds: a wrap also shows it advanced.
            return now > start + 0.8 || now < start - 0.5
        }
    }

    private func page(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: value) }
            }
        }
    }

    private func button(_ label: String, in root: NSView) -> NSButton? {
        if let button = root as? NSButton, button.accessibilityLabel() == label { return button }
        return root.subviews.lazy.compactMap { self.button(label, in: $0) }.first
    }

    private func find(_ id: String, in root: NSView) -> NSView? {
        if root.accessibilityIdentifier() == id { return root }
        return root.subviews.lazy.compactMap { self.find(id, in: $0) }.first
    }

    private func wait(_ message: String, timeout: TimeInterval = 15, diagnostics: () -> String = { "" },
                      _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out: \(message) \(diagnostics())")
                throw XCTSkip("timed out: \(message)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// A six-second 64×64 clip with a silent AAC track, so WebKit treats an unmuted copy as
/// audible and keeps it playing in a concealed test-host window. Generated on first use.
private enum SoundClip {
    static func mp4() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rain-float-sound-clip.mp4")
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber, size.intValue > 1_000 {
            return url
        }
        try? FileManager.default.removeItem(at: url)
        try await write(to: url)
        return url
    }

    private final class Progress: @unchecked Sendable {
        var frame = 0
        var sample: Int64 = 0
        var videoDone = false
        var audioDone = false
        var finished = false
    }

    private static func write(to url: URL) async throws {
        let seconds = 6, fps = 8, rate = 44_100, chunk = 1_024
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000,
        ])
        video.expectsMediaDataInRealTime = false
        audio.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        guard let format else { throw CocoaError(.fileWriteUnknown) }
        let progress = Progress()
        let queue = DispatchQueue(label: "rain.float.clip")
        let frames = seconds * fps, samples = Int64(seconds * rate)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            func finishIfDone() {
                guard progress.videoDone, progress.audioDone, !progress.finished else { return }
                progress.finished = true
                writer.finishWriting {
                    if writer.status == .completed { continuation.resume() }
                    else { continuation.resume(throwing: writer.error ?? CocoaError(.fileWriteUnknown)) }
                }
            }
            video.requestMediaDataWhenReady(on: queue) {
                while video.isReadyForMoreMediaData, !progress.videoDone {
                    guard progress.frame < frames else {
                        progress.videoDone = true
                        video.markAsFinished()
                        finishIfDone()
                        return
                    }
                    var buffer: CVPixelBuffer?
                    CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
                    guard let buffer else { return }
                    CVPixelBufferLockBaseAddress(buffer, [])
                    if let base = CVPixelBufferGetBaseAddress(buffer) {
                        memset(base, Int32(40 + progress.frame % 80), CVPixelBufferGetBytesPerRow(buffer) * 64)
                    }
                    CVPixelBufferUnlockBaseAddress(buffer, [])
                    adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(progress.frame), timescale: CMTimeScale(fps)))
                    progress.frame += 1
                }
            }
            audio.requestMediaDataWhenReady(on: queue) {
                while audio.isReadyForMoreMediaData, !progress.audioDone {
                    guard progress.sample < samples else {
                        progress.audioDone = true
                        audio.markAsFinished()
                        finishIfDone()
                        return
                    }
                    let count = Int(min(Int64(chunk), samples - progress.sample))
                    var block: CMBlockBuffer?
                    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count * 2, blockAllocator: nil,
                                                       customBlockSource: nil, offsetToData: 0, dataLength: count * 2,
                                                       flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                    guard let block else { return }
                    CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: count * 2)
                    var sample: CMSampleBuffer?
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
                        presentationTimeStamp: CMTime(value: progress.sample, timescale: CMTimeScale(rate)),
                        packetDescriptions: nil, sampleBufferOut: &sample)
                    guard let sample else { return }
                    audio.append(sample)
                    progress.sample += Int64(count)
                }
            }
        }
    }
}
