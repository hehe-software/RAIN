// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class SidebarMediaFlowTests: XCTestCase {
    private var workspaces: [BrowserWorkspace] = []

    override func tearDown() async throws {
        var closing = workspaces
        workspaces = []
        try await withDeadline("Web view teardown", timeout: 15) {
            await UIReviewSnapshots.release(&closing)
        }
        try await super.tearDown()
    }

    func testBackgroundMediaControlsAndDismissalInNormalAndPrivateWindows() async throws {
        let fixture = try await withDeadline("Media fixture generation", timeout: 30) {
            try await ClipFixture.mp4()
        }
        let media = try RangeMediaServer(body: Data(contentsOf: fixture))
        let pages = try PlaylistFixtureServer()
        defer { pages.stop(); media.stop() }
        pages.setRoutes(["/watch": """
            <!doctype html><title>Sidebar Clip</title>
            <video id="clip" loop muted playsinline src="http://127.0.0.1:\(media.port)/clip.mp4"></video>
            """, "/frame": """
            <!doctype html><title>Framed Clip</title>
            <video id="inner" loop playsinline src="http://127.0.0.1:\(media.port)/clip.mp4"></video>
            """])
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(pages.port)/watch"))
        for mode in [BrowsingMode.normal, .privateBrowsing] {
            // Both test modes use an ephemeral context; no real profile data is touched.
            let workspace = BrowserWorkspace(mode: mode, sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url,
                    browsingContext: BrowsingContext(mode: mode),
                    rulesLoader: { _ in [] }, webViewFactory: { config in
                        config.websiteDataStore = .nonPersistent()
                        config.mediaTypesRequiringUserActionForPlayback = []
                        // The test host conceals windows. Do not suspend script
                        // delivery while waiting for real background media events.
                        config.preferences.inactiveSchedulingPolicy = .none
                        return WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
                    })
            })
            workspaces.append(workspace)
            let controller = try workspace.newWindow()
            let playing = controller.session
            playing.enqueueLoad(url)
            try await wait("Initial media page loads (\(mode))") { playing.webView?.isLoading == false && playing.title == "Sidebar Clip" }
            _ = try workspace.newTab(from: controller)
            let background = controller.session
            let webView = try XCTUnwrap(playing.webView)
            // A page-authored relay body used to manufacture a native tile, even
            // with no playing media. Neither arbitrary nor well-shaped payloads
            // may enter the isolated sidebar reporting channel.
            _ = try await evaluate("""
                for (const payload of [
                    {sidebar:true,key:'fake',event:'play',playing:true,pip:true},
                    {sidebar:true,key:'a'.repeat(32)+':'+ 'b'.repeat(32),event:'play',
                     title:'Forged\\u202Etitle',playing:true,muted:false,volume:1,video:true}
                ]) {
                    const node = document.createElement('script');
                    node.type = 'application/rain-media';
                    node.setAttribute('data-rain-kind', 'media');
                    node.textContent = JSON.stringify(payload);
                    document.documentElement.appendChild(node);
                }
                void 0;
                """, in: webView)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertNil(playing.sidebarMedia.current, "Forged relay payload created a tile")
            XCTAssertNil(controller.mediaTargetID)
            try await settle(playing, visible: false)
            _ = try await evaluate("document.querySelector('video').play().catch(error => { window.playError = String(error); }); void 0;", in: webView)
            try await wait("Initial background play report arrives (\(mode))") { playing.sidebarMedia.current?.playing == true }
            let root = try XCTUnwrap(controller.window?.contentView)
            let tile = try XCTUnwrap(find("sidebar.media", in: root))
            XCTAssertFalse(tile.isHidden)
            XCTAssertEqual(tile.accessibilityLabel(), "Now Playing, Sidebar Clip")
            // A paused tile belongs to the selected tab. With a nonmedia tab
            // selected, only playing background media is eligible as fallback.
            try workspace.selectTab(playing.id)
            try await settle(playing, visible: true)
            try click("Pause", in: tile)
            try await wait("Pause report arrives (\(mode))") { playing.sidebarMedia.current?.playing == false }
            let elementPaused = try await evaluate("document.querySelector('video').paused", in: webView) as? Bool
            XCTAssertEqual(elementPaused, true)
            try click("Play", in: tile)
            try await wait("Resume report arrives (\(mode))") { playing.sidebarMedia.current?.playing == true }
            let elementPlaying = try await evaluate("!document.querySelector('video').paused", in: webView) as? Bool
            XCTAssertEqual(elementPlaying, true)
            try workspace.selectTab(background.id)
            let originalKey = try XCTUnwrap(playing.sidebarMedia.current?.key)
            // Task 3.50: the clone must start after the hide lands. WebKit pauses the
            // page's silent media when it hides; a clone started just before that was
            // paused with the original within ~20 ms, too briefly for a poll to see.
            try await settle(playing, visible: false)
            // Task 3.50: what the page and the tab's media state say when a wait times out.
            let mediaState: () async throws -> String = {
                let page = try await self.evaluate("""
                    JSON.stringify([document.visibilityState, ...['clip', 'newer'].map(id => document.getElementById(id)?.paused)])
                    """, in: webView)
                return "page[visibility,clip paused,newer paused]=\(String(describing: page)) " +
                    "command=\(playing.sidebarMedia.lastCommandOutcome) current=\(String(describing: playing.sidebarMedia.current?.key.suffix(8))) " +
                    "original=\(originalKey.suffix(8)) items=[\(playing.sidebarMedia.diagnosticReport)] " +
                    "events=\(playing.sidebarMedia.diagnosticEvents.joined(separator: " "))"
            }
            // A playing element must outrank a newer paused element in this tab.
            _ = try await evaluate("""
                const newer = document.querySelector('video').cloneNode(true);
                newer.id = 'newer'; document.body.appendChild(newer);
                newer.play().catch(error => { window.playError = String(error); });
                void 0;
                """, in: webView)
            try await wait("Newer element play report arrives (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.diagnosticItems.contains { $0.key != originalKey && $0.playing }
            }
            let newerKey = try XCTUnwrap(playing.sidebarMedia.diagnosticItems.first { $0.key != originalKey }?.key)
            // The clone starts muted, so the tile stays on the element the user controlled.
            XCTAssertEqual(playing.sidebarMedia.current?.key, originalKey, "A muted element took the tile from the one the user controlled")
            _ = try await evaluate("document.getElementById('newer').pause();", in: webView)
            let playbackScript = """
                (() => {
                    const original = document.getElementById('clip');
                    const newer = document.getElementById('newer');
                    return {paused: original.paused, currentTime: original.currentTime,
                            newerPaused: newer.paused, playError: window.playError || ''};
                })()
                """
            let beforeValue = try await evaluate(playbackScript, in: webView)
            let before = try XCTUnwrap(beforeValue as? [String: Any])
            let startTime = try XCTUnwrap(before["currentTime"] as? Double)
            let wasPaused = try XCTUnwrap(before["paused"] as? Bool)
            let reportsBeforeResume = playing.sidebarMedia.diagnosticReport
            var advancing = false
            let diagnostics: () async throws -> String = {
                let first = try await self.evaluate(playbackScript, in: webView) as? [String: Any]
                try await Task.sleep(for: .milliseconds(250))
                let now = try await self.evaluate(playbackScript, in: webView) as? [String: Any]
                let firstTime = first?["currentTime"] as? Double
                let nowTime = now?["currentTime"] as? Double
                let advancingNow = firstTime != nil && nowTime != nil && firstTime != nowTime
                return "originalKey=\(originalKey), newerKey=\(newerKey); " +
                    "before=\(before), advancing=\(advancingNow), " +
                    "sample=\(String(describing: first)), now=\(String(describing: now)); " +
                    "reportsBeforeResume=[\(reportsBeforeResume)]; " +
                    "reportsNow=[\(playing.sidebarMedia.diagnosticReport)]; " +
                    "current=\(playing.sidebarMedia.current?.key ?? "nil")"
            }
            if wasPaused {
                _ = try await evaluate("document.getElementById('clip').play().catch(error => { window.playError = String(error); }); void 0;", in: webView)
            }
            try await wait("Original element really plays after newer pauses (\(mode))", diagnostics: diagnostics) {
                let nowValue = try await self.evaluate(playbackScript, in: webView)
                let now = try XCTUnwrap(nowValue as? [String: Any])
                let time = try XCTUnwrap(now["currentTime"] as? Double)
                // The fixture loops: a wrap also proves that playback advanced.
                advancing = time != startTime
                return now["paused"] as? Bool == false && now["newerPaused"] as? Bool == true && advancing
            }
            try await wait("Paused newer media masked ongoing playback (\(mode))", diagnostics: diagnostics) {
                playing.sidebarMedia.current?.key == originalKey && playing.sidebarMedia.current?.playing == true
            }
            try click("Unmute", in: tile)
            try await wait("Unmute report arrives (\(mode))") { playing.sidebarMedia.current?.muted == false }
            let elementMuted = try await evaluate("document.querySelector('video').muted", in: webView) as? Bool
            XCTAssertEqual(elementMuted, false)
            let audioRow = try XCTUnwrap(find("tab.\(playing.id.uuidString)", in: root) as? TabRowView)
            XCTAssertTrue((audioRow.accessibilityValue() as? String)?.contains("Playing audio") == true)
            // A newer silent element must not mask audible media in the same tab.
            _ = try await evaluate("""
                document.getElementById('newer').muted = true;
                document.getElementById('newer').play().catch(error => { window.playError = String(error); }); void 0;
                """, in: webView)
            _ = try await evaluate("document.getElementById('clip').play().catch(error => { window.playError = String(error); }); void 0;", in: webView)
            try await wait("Both elements play, one audible (\(mode))", diagnostics: diagnostics) {
                playing.sidebarMedia.playingCount == 2 && playing.sidebarMedia.audibleCount == 1
            }
            // Regression (2026-11-18): WebKit resumed the muted element when the tab
            // showed again, it took the tile as the newest player, and Mute and Pause
            // went to it while the audible video kept playing.
            XCTAssertEqual(playing.sidebarMedia.current?.key, originalKey, "A muted element took the tile from audible media")
            XCTAssertTrue((audioRow.accessibilityValue() as? String)?.contains("Playing audio") == true)
            for collapsed in [false, true] {
                if collapsed { controller.toggleSidebarCollapsed() }
                try click("Mute", in: audioRow)
                try await wait("Tab speaker mutes all elements (\(mode), collapsed=\(collapsed))") { playing.sidebarMedia.playingCount == 2 && playing.sidebarMedia.audibleCount == 0 }
                let allMuted = try await evaluate("Array.from(document.querySelectorAll('video')).every(v => v.muted)", in: webView) as? Bool
                XCTAssertEqual(allMuted, true)
                XCTAssertTrue((audioRow.accessibilityValue() as? String)?.contains("Muted") == true)
                try click("Unmute", in: audioRow)
                try await wait("Tab speaker unmutes all elements (\(mode), collapsed=\(collapsed))") { playing.sidebarMedia.audibleCount == 2 }
                let allUnmuted = try await evaluate("Array.from(document.querySelectorAll('video')).every(v => !v.muted && v.volume > 0)", in: webView) as? Bool
                XCTAssertEqual(allUnmuted, true)
            }
            controller.toggleSidebarCollapsed()
            _ = try await evaluate("document.getElementById('clip').volume = 0; document.getElementById('newer').volume = 0; void 0;", in: webView)
            try await wait("Zero volume is muted (\(mode))") { playing.sidebarMedia.playingCount == 2 && playing.sidebarMedia.audibleCount == 0 }
            XCTAssertTrue((audioRow.accessibilityValue() as? String)?.contains("Muted") == true)
            try click("Unmute", in: audioRow)
            try await wait("Unmute restores zero-volume elements (\(mode))") { playing.sidebarMedia.audibleCount == 2 }
            _ = try await evaluate("document.getElementById('newer').pause();", in: webView)
            try await wait("Original target restored (\(mode))") { playing.sidebarMedia.current?.key == originalKey }
            XCTAssertEqual(controller.session.id, background.id)
            // A second playing tab must not steal A's controls after A is
            // explicitly selected and an event-driven refresh follows a mute.
            background.enqueueLoad(url)
            try await wait("Second media tab loads (\(mode))") { background.webView?.isLoading == false && background.title == "Sidebar Clip" }
            let otherWebView = try XCTUnwrap(background.webView)
            _ = try await evaluate("document.querySelector('video').play().catch(error => { window.playError = String(error); }); void 0;", in: otherWebView)
            try await wait("Second tab play report arrives (\(mode))") { background.sidebarMedia.current?.playing == true }
            let beforeLifecycle = try XCTUnwrap(playing.sidebarMedia.current)
            // WebKit pauses hidden muted script-started video
            try workspace.selectTab(background.id)
            XCTAssertEqual(controller.mediaTargetID, background.id)
            for event in ["pagehide", "pageshow"] {
                _ = try await evaluate("window.dispatchEvent(new PageTransitionEvent('\(event)', {persisted:true})); void 0;", in: webView)
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(playing.sidebarMedia.current?.key, beforeLifecycle.key, "Synthetic \(event) removed media")
                XCTAssertEqual(playing.sidebarMedia.current?.started, beforeLifecycle.started, "Synthetic \(event) reordered media")
                XCTAssertEqual(controller.mediaTargetID, background.id, "Synthetic \(event) stole controls")
            }
            try workspace.selectTab(playing.id)
            XCTAssertEqual(controller.mediaTargetID, playing.id)
            // Task 3.50: let A's show and B's hide land before acting on A.
            try await settle(playing, visible: true)
            try await settle(background, visible: false)
            // B's hide paused its silent video. Play it again, hidden, so B really
            // plays while A's controls are used below.
            _ = try await evaluate("document.querySelector('video').play().catch(error => { window.playError = String(error); }); void 0;", in: otherWebView)
            try await wait("Second tab plays hidden (\(mode))") { background.sidebarMedia.current?.playing == true }
            XCTAssertEqual(controller.mediaTargetID, playing.id, "A hidden playing tab took the selected tab's controls")
            let mediaControl = try XCTUnwrap(tile as? SidebarMediaView)
            let muteItem = try XCTUnwrap(mediaControl.menu?.items.first { $0.representedObject as? String == "mute" })
            XCTAssertTrue(mediaControl.validateMenuItem(muteItem))
            mediaControl.performMediaAction(muteItem)
            try await wait("Selected tab mute report arrives (\(mode))", diagnostics: mediaState) { playing.sidebarMedia.current?.muted == true }
            XCTAssertEqual(controller.mediaTargetID, playing.id, "Mute switched the controls to another tab")
            // Pausing selected A must leave its controls on A while B plays.
            try click("Pause", in: tile)
            try await wait("Selected media pauses while another tab plays", diagnostics: mediaState) {
                playing.sidebarMedia.current?.playing == false
            }
            XCTAssertEqual(controller.mediaTargetID, playing.id, "Pause switched controls away from the selected tab")
            try workspace.selectTab(background.id)
            try workspace.selectTab(playing.id)
            XCTAssertEqual(controller.mediaTargetID, playing.id, "Reselecting paused media lost its controls")
            try click("Play", in: tile)
            try await wait("Selected media resumes") { playing.sidebarMedia.current?.playing == true }
            _ = try await evaluate("document.querySelector('video').pause();", in: otherWebView)
            try await wait("Second tab pause report arrives (\(mode))") { background.sidebarMedia.current?.playing == false }
            // ⌘P's Now Playing (mac-now-playing D2), with another tab on screen: the tabs
            // holding media, newest start first. A plays with sound, so WebKit keeps it
            // playing hidden; B holds paused media. A private window's ⌘P lists no
            // sessions yet (its spaces aren't in `orderedSpaces`), so only the normal
            // window has rows to check.
            if mode == .normal {
                try click("Unmute", in: tile)
                try await wait("A plays with sound (\(mode))") { playing.sidebarMedia.audibleCount == 1 }
                _ = try workspace.newTab(from: controller)
                try await settle(playing, visible: false)
                // Hidden, WebKit may pause A (it started without a click); play it as the tile would.
                if !playing.sidebarMedia.isPlaying { await playing.sidebarMedia.togglePlayback(in: webView) }
                try await wait("A plays hidden (\(mode))", diagnostics: mediaState) { playing.sidebarMedia.isPlaying }
                controller.showSessionsPalette(nil)
                let palette = PalettePanelController.shared
                defer { palette.close(refocus: false) }
                let rows = try XCTUnwrap(palette.state.sections.first)
                XCTAssertEqual(rows.title, "Now Playing")
                XCTAssertEqual(rows.items.map(\.id), [playing.id, background.id].map { "nowPlaying.\($0.uuidString)" })
                // ⌘P opens on the sessions, not on a player, and Space there is just typing: the
                // reported bug, where the first Space in ⌘P started a paused video.
                XCTAssertNil(palette.state.selectedMedia, "⌘P opened on a player")
                guard case .session? = palette.state.selectedItem else { return XCTFail("⌘P didn't open on a session") }
                let field = try XCTUnwrap(palette.searchField)
                for _ in 0..<50 where field.currentEditor() == nil { try await Task.sleep(for: .milliseconds(20)) }
                let typing = try XCTUnwrap(field.currentEditor() as? NSTextView, "The search field isn't editing")
                // Hidden, A may already have been paused by WebKit (it started without a click),
                // which is the owner's case: compare with the state before the key.
                let aBefore = playing.sidebarMedia.isPlaying, bBefore = background.sidebarMedia.isPlaying
                typing.insertText(" ", replacementRange: typing.selectedRange())
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertEqual(field.stringValue, " ", "Space wasn't typed")
                XCTAssertEqual(playing.sidebarMedia.isPlaying, aBefore, "Space in a fresh ⌘P played or paused a video")
                XCTAssertEqual(background.sidebarMedia.isPlaying, bBefore, "Space in a fresh ⌘P played or paused a video")
                typing.selectAll(nil)
                typing.insertText("", replacementRange: typing.selectedRange())
                // ⌥P plays or pauses the first Now Playing row from the session row, before the
                // field types "π" (mac-controls); a second ⌥P flips it back.
                let panel = try XCTUnwrap(field.window as? PalettePanel)
                let optionP = {
                    panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
                        timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{3c0}",
                        charactersIgnoringModifiers: "p", isARepeat: false, keyCode: 35)))
                }
                let firstBefore = playing.sidebarMedia.isPlaying
                try optionP()
                try await wait("⌥P plays or pauses from ⌘P (\(mode))", diagnostics: mediaState) {
                    playing.sidebarMedia.isPlaying != firstBefore
                }
                XCTAssertEqual(field.stringValue, "", "⌥P typed into the search")
                try optionP()
                try await wait("⌥P flips it back (\(mode))", diagnostics: mediaState) { playing.sidebarMedia.isPlaying == firstBefore }
                // In Sessions, where no player is listed, ⌥P is left to type.
                palette.state.scope = .sessions
                try optionP()
                XCTAssertEqual(field.stringValue, "\u{3c0}", "⌥P acted on a player that isn't listed")
                typing.selectAll(nil)
                typing.insertText("", replacementRange: typing.selectedRange())
                palette.state.scope = .all
                // Moved onto the player's row with ↑, Space plays or pauses it and types nothing;
                // the row follows in place.
                palette.state.move(-2)
                XCTAssertEqual(palette.state.selectedMedia?.id, playing.id)
                let space = {
                    let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "The search field isn't editing")
                    editor.insertText(" ", replacementRange: editor.selectedRange())
                    XCTAssertEqual(field.stringValue, "", "Space was typed into the search")
                    XCTAssertNotNil(field.currentEditor(), "Space ended editing")
                }
                let before = playing.sidebarMedia.isPlaying
                try space()
                try await wait("Space plays or pauses from ⌘P (\(mode))", diagnostics: mediaState) {
                    playing.sidebarMedia.isPlaying != before && palette.state.nowPlaying.first?.playing == !before
                }
                XCTAssertEqual(palette.state.query, "")
                XCTAssertEqual(palette.state.nowPlaying.map(\.id), [playing.id, background.id], "Space moved the row")
                XCTAssertEqual(palette.state.selectedMedia?.id, playing.id, "Space moved the selection")
                try space()
                try await wait("Space flips it back from ⌘P (\(mode))", diagnostics: mediaState) {
                    playing.sidebarMedia.isPlaying == before && palette.state.nowPlaying.first?.playing == before
                }
                XCTAssertEqual(palette.state.nowPlaying.map(\.id), [playing.id, background.id], "Space moved the row back")
                // Return goes to the tab.
                palette.choose(try XCTUnwrap(palette.state.selectedItem))
                XCTAssertFalse(palette.isShown)
                XCTAssertEqual(controller.session.id, playing.id)
            }
            // A selected paused tab now owns its tile. Use a nonmedia tab to
            // exercise the playing-background fallback and Go to Tab action.
            _ = try workspace.newTab(from: controller)
            try click("Go to Tab", in: tile)
            XCTAssertEqual(controller.session.id, playing.id)
            try click("Dismiss", in: tile)
            XCTAssertTrue(tile.isHidden)
            _ = try await evaluate("document.title = 'Updated Clip'; document.querySelector('video').pause();", in: webView)
            XCTAssertNil(playing.sidebarMedia.current)
            _ = try await evaluate("document.querySelector('video').play().catch(error => { window.playError = String(error); }); void 0;", in: webView)
            try await wait("Dismissed media reappears after a new play event (\(mode))") { playing.sidebarMedia.current?.playing == true && !tile.isHidden && tile.accessibilityLabel() == "Now Playing, Updated Clip" }
            XCTAssertEqual(tile.accessibilityLabel(), "Now Playing, Updated Clip")
            // The paused-video bug (2026-11-24): the tile's Pause stops every element of the
            // tab, not only the one it follows, so a second player with sound can't go on.
            _ = try await evaluate("""
                for (const video of document.querySelectorAll('video')) {
                    video.muted = false; video.volume = 1;
                    if (video.paused) video.play().catch(error => { window.playError = String(error); });
                }
                void 0;
                """, in: webView)
            try await wait("Two players with sound (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.playingCount == 2 && playing.sidebarMedia.audibleCount == 2
            }
            // A third player inside a frame: Pause reaches every frame, not only the tile's.
            _ = try await evaluate("""
                const frame = document.createElement('iframe');
                frame.id = 'inner-frame';
                frame.src = '/frame';
                frame.onload = () => frame.contentDocument.getElementById('inner').play().catch(error => { window.playError = String(error); });
                document.body.appendChild(frame);
                void 0;
                """, in: webView)
            let innerPaused = "document.getElementById('inner-frame')?.contentDocument?.getElementById('inner')?.paused"
            try await wait("The frame's player plays (\(mode))", diagnostics: mediaState) {
                try await self.evaluate(innerPaused, in: webView) as? Bool == false
            }
            try click("Pause", in: tile)
            try await wait("Pause stops every element (\(mode))", diagnostics: mediaState) { playing.sidebarMedia.playingCount == 0 }
            let allPaused = try await evaluate("Array.from(document.querySelectorAll('video')).every(v => v.paused)", in: webView) as? Bool
            XCTAssertEqual(allPaused, true)
            try await wait("Pause stops the frame's player (\(mode))", diagnostics: mediaState) {
                try await self.evaluate(innerPaused, in: webView) as? Bool == true
            }
            // The frame goes, and with it the player the tile followed (the newest with sound).
            _ = try await evaluate("document.getElementById('inner-frame').remove(); void 0;", in: webView)
            try await wait("The frame's player leaves the tab (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.diagnosticItems.count == 2
            }
            let followed = try XCTUnwrap(playing.sidebarMedia.current?.key)
            try click("Play", in: tile)
            try await wait("Play resumes only the followed element (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.current?.key == followed && playing.sidebarMedia.current?.playing == true
            }
            XCTAssertEqual(playing.sidebarMedia.playingCount, 1)
            // The owner's bug had this shape, in a background tab: the page paused the element
            // the tile follows, and another kept playing with sound. The tile stays on the tab
            // and offers Pause, and Pause stops the other one. WebKit pauses media a script
            // started when its tab hides, so both start again once the tab is hidden.
            _ = try workspace.newTab(from: controller)
            try await settle(playing, visible: false)
            _ = try await evaluate("""
                for (const video of document.querySelectorAll('video')) {
                    if (video.paused) video.play().catch(error => { window.playError = String(error); });
                }
                void 0;
                """, in: webView)
            try await wait("Two players with sound in the background (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.playingCount == 2 && playing.sidebarMedia.audibleCount == 2 &&
                    controller.mediaTargetID == playing.id
            }
            // Mute then Unmute on the tile marks the element it follows.
            try click("Mute", in: tile)
            try await wait("The tile mutes the element it follows (\(mode))", diagnostics: mediaState) { playing.sidebarMedia.audibleCount == 1 }
            let focused = try XCTUnwrap(playing.sidebarMedia.current?.key)
            let focusedElement = try await evaluate("Array.from(document.querySelectorAll('video')).find(v => v.muted)?.id", in: webView)
            let elementID = try XCTUnwrap(focusedElement as? String)
            try click("Unmute", in: tile)
            try await wait("The tile unmutes it (\(mode))", diagnostics: mediaState) { playing.sidebarMedia.audibleCount == 2 }
            _ = try await evaluate("document.getElementById('\(elementID)').pause();", in: webView)
            try await wait("The page pauses the followed element (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.current?.key == focused && playing.sidebarMedia.current?.playing == false &&
                    playing.sidebarMedia.audibleCount == 1
            }
            XCTAssertEqual(controller.mediaTargetID, playing.id, "A tab still playing with sound lost the tile")
            try click("Pause", in: tile)
            try await wait("Pause stops the player the tile doesn't follow (\(mode))", diagnostics: mediaState) {
                playing.sidebarMedia.playingCount == 0
            }
            // Navigation invalidates both the frame target and the tile.
            playing.enqueueLoad(URL(string: "about:blank")!)
            try await wait("Navigation clears media controls (\(mode))") { playing.sidebarMedia.current == nil && tile.isHidden }
        }
    }

    private func click(_ label: String, in root: NSView) throws {
        let button = try XCTUnwrap(button(label, in: root), "No \(label) button")
        if let row = root as? TabRowView {
            row.superview?.layoutSubtreeIfNeeded()
            row.layoutSubtreeIfNeeded()
            let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: row.superview)
            let target = try XCTUnwrap(row.hitTest(center) as? NSButton, "Speaker center did not hit a button")
            XCTAssertTrue(target === button, "Speaker click hit another control")
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(target.action), to: target.target, from: target))
        } else {
            button.performClick(nil)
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
    private struct DeadlineExceeded: Error, CustomStringConvertible {
        let description: String
    }

    /// An unstructured race deliberately does not join a stuck WebKit/fixture
    /// operation: a task group would still wait for its cancelled child forever.
    private func withDeadline<Value>(
        _ message: String, timeout: TimeInterval = 10,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            var pending: CheckedContinuation<Value, Error>? = continuation
            let operationTask = Task { @MainActor in
                let result: Result<Value, Error>
                do { result = .success(try await operation()) }
                catch { result = .failure(error) }
                pending?.resume(with: result)
                pending = nil
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(timeout))
                guard let continuation = pending else { return }
                pending = nil
                operationTask.cancel()
                continuation.resume(throwing: DeadlineExceeded(description: "Timed out after \(timeout)s: \(message)"))
            }
        }
    }

    private func evaluate(_ script: String, in webView: WKWebView) async throws -> Any? {
        try await withDeadline("JavaScript: \(script.prefix(160))") {
            try await withCheckedThrowingContinuation { continuation in
                // Completion handlers avoid the async WebKit bridge in the hidden
                // host. Never return/await play(): its promise can remain pending.
                DispatchQueue.main.async {
                    webView.evaluateJavaScript(script) { value, error in
                        DispatchQueue.main.async {
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume(returning: value) }
                        }
                    }
                }
            }
        }
    }

    /// `selectTab` returns before WebKit tells the page: the visibility change goes out
    /// with the next activity-state update, measured landing ~20 ms after a script the
    /// test sent next. WebKit pauses a page's silent media in the same step that hides it,
    /// and resumes what it paused when the page shows again, so starting or controlling
    /// media before then races WebKit (task 3.50). Wait until the page reports its new
    /// visibility and the tab's reports agree with the page on what plays.
    private func settle(_ session: BrowserSession, visible: Bool, line: Int = #line) async throws {
        let webView = try XCTUnwrap(session.webView)
        let script = """
            [document.visibilityState,
             Array.from(document.querySelectorAll('video, audio')).filter(m => !m.paused && !m.ended).length]
            """
        let expected = visible ? "visible" : "hidden"
        try await wait("Page sees its tab \(visible ? "shown" : "hidden") (line \(line))", diagnostics: {
            let page = try await self.evaluate(script, in: webView)
            return "page[visibility,playing]=\(String(describing: page)) reported playing=\(session.sidebarMedia.playingCount)"
        }) {
            let page = try await self.evaluate(script, in: webView) as? [Any]
            return page?.first as? String == expected && page?.last as? Int == session.sidebarMedia.playingCount
        }
    }

    private func wait(
        _ message: String, timeout: TimeInterval = 15,
        diagnostics: (() async throws -> String)? = nil,
        _ condition: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                let detail: String
                do { detail = try await diagnostics?() ?? "" }
                catch { detail = "Diagnostics failed: \(error)" }
                throw DeadlineExceeded(description: "Timed out after \(timeout)s: \(message) \(detail)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
