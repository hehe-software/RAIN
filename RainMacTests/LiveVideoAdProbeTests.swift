// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

/// Opt-in diagnosis of video-site ads on a live page (2026-11-12). Real-site URLs come
/// from the environment, never from the repository:
///   TEST_RUNNER_RAIN_LIVE_AD_URL     a watch page to open
///   TEST_RUNNER_RAIN_LIVE_ENGINE     a copy of a serialized engine (engine.dat) built from the full lists
/// Logs, once a second, what the page's player data and player state say about ads and the
/// site's ad-blocker wall, and starts muted playback so the time shows the video plays.
@MainActor
final class LiveVideoAdProbeTests: XCTestCase {
    private var workspace: BrowserWorkspace?

    override func tearDown() async throws {
        workspace?.closeAll(recordClosedTabs: false)
        workspace = nil
        EngineStore.shared.engineOverride = nil
        try await super.tearDown()
    }

    func testLiveVideoPageAdState() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raw = environment["RAIN_LIVE_AD_URL"], let url = URL(string: raw),
              let enginePath = environment["RAIN_LIVE_ENGINE"] else {
            throw XCTSkip("Opt in with TEST_RUNNER_RAIN_LIVE_AD_URL and TEST_RUNNER_RAIN_LIVE_ENGINE")
        }
        executionTimeAllowance = 120
        let engine = try XCTUnwrap(AdblockEngine(serialized: try Data(contentsOf: URL(fileURLWithPath: enginePath))))
        XCTAssertTrue(engine.useResources(json: try XCTUnwrap(BrowserFilterStorage.bundledResourcesJSON())))
        EngineStore.shared.publishForTesting(engine)

        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, _ in
            BrowserSession(
                id: id,
                browsingContext: BrowsingContext(mode: .privateBrowsing),
                webViewFactory: { configuration in
                    WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
                }
            )
        })
        self.workspace = workspace
        let controller = try workspace.newWindow()
        controller.window?.setContentSize(NSSize(width: 1280, height: 800))
        WindowOrdering.orderFront(controller.window)
        let session = controller.session
        for _ in 0..<100 where session.runtime?.protectionReady != true { try await Task.sleep(for: .milliseconds(100)) }
        let runtime = try XCTUnwrap(session.runtime)
        runtime.requestLoad(url)

        let probe = """
            (() => {
              const r = window.ytInitialPlayerResponse;
              const p = document.querySelector('#movie_player');
              let data = null; try { data = p && p.getVideoData ? p.getVideoData() : null; } catch (e) {}
              const v = document.querySelector('video');
              return JSON.stringify({
                href: location.pathname + location.search,
                initialAdPlacements: r ? (r.adPlacements ? r.adPlacements.length : 0) : 'none',
                initialPlayerAds: r ? (r.playerAds ? r.playerAds.length : 0) : 'none',
                initialAdSlots: r ? (r.adSlots ? r.adSlots.length : 0) : 'none',
                adShowing: !!document.querySelector('.ad-showing, .ad-interrupting'),
                title: data ? data.title : null,
                videoID: data ? data.video_id : null,
                time: v ? Math.round(v.currentTime) + '/' + Math.round(v.duration || 0) : null,
                iframes: document.querySelectorAll('iframe').length,
                scriptRewritten: [...document.scripts].some(s => s.textContent.includes('onAbnormalityDetected') && /serverContract|js_ld|writeEmbed/.test(s.textContent)),
                fetchScriptRemoved: ![...document.scripts].some(s => s.id && s.textContent.includes('window,"fetch"')),
                wall: !!document.querySelector('ytd-enforcement-message-view-model'),
                playability: (() => { try { return p.getPlayerResponse().playabilityStatus.status; } catch (e) { return null; } })(),
                agentTail: (() => { try { return window.ytcfg.data_.INNERTUBE_CONTEXT.client.userAgent.slice(-24); } catch (e) { return null; } })(),
                fetchNative: Function.prototype.toString.call(window.fetch).indexOf('[native code]') !== -1
              });
            })()
            """
        for second in 1...20 {
            try await Task.sleep(for: .seconds(1))
            if second == 3 {
                _ = try? await session.webView?.evaluateJavaScript("(() => { const v = document.querySelector('video'); if (v && v.paused) { v.muted = true; v.play(); } })(); 0")
            }
            let state = (try? await session.webView?.evaluateJavaScript(probe)) as? String ?? "unavailable"
            print("RAINAD t=\(second)s scriptlets=\(runtime.injectedScriptletCount) \(state)")
        }
    }
}
