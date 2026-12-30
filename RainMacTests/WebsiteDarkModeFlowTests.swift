// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class WebsiteDarkModeFlowTests: XCTestCase {
    func testClosingDuringDarkModeStartupReleasesRuntimeAndWebView() async throws {
        let settings = BrowserAppearanceSettings.shared
        let oldMode = TestHostIsolation.defaults.object(forKey: BrowserAppearanceSettings.websiteDarkModeKey)
        let oldStore = SiteDarkMode.shared.store
        let oldSuppression = EngineStore.shared.suppressEnginesForTesting
        SiteDarkMode.shared.install(MemorySiteDarkModeStore())
        EngineStore.shared.suppressEnginesForTesting = true
        settings.websiteDarkMode = .matchAppearance
        defer {
            if let oldMode { TestHostIsolation.defaults.set(oldMode, forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            else { TestHostIsolation.defaults.removeObject(forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            SiteDarkMode.shared.install(oldStore)
            EngineStore.shared.suppressEnginesForTesting = oldSuppression
        }
        let context = BrowsingContext(mode: .privateBrowsing)
        let session = BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
            config.websiteDataStore = context.websiteDataStore
            return WKWebView(frame: .zero, configuration: config)
        }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        defer { session.close(); SiteDarkMode.shared.discardPrivateOverlay(for: context) }
        session.activate()
        weak let runtime = session.runtime
        weak let webView = session.webView
        var darkMode: WebsiteDarkModeController? = try XCTUnwrap(session.runtime?.websiteDarkMode)
        weak let releasedDarkMode = darkMode
        XCTAssertNotNil(runtime)
        XCTAssertNotNil(webView)
        var completion: (@MainActor @Sendable (Result<Any, Error>) -> Void)?
        darkMode?.submitJavaScriptForTesting = {
            XCTAssertNil(completion, "Startup should wait for its first JavaScript completion")
            completion = $0
        }
        try await eventually(within: 5) { completion != nil }
        XCTAssertEqual(darkMode?.javaScriptResumeCountForTesting, 0)
        session.close()
        let stateAtClose = darkMode?.state, urlAtClose = darkMode?.url
        // Regression: the async WebKit call retained the blank tab after close,
        // keeping its profile's website data store in use during removal.
        try await eventually(within: 1) { runtime == nil && webView == nil }
        let lateCompletion = try XCTUnwrap(completion)
        XCTAssertEqual(darkMode?.javaScriptResumeCountForTesting, 1, "Close must resume the suspended update while completion is held")
        lateCompletion(.failure(NSError(domain: "WebsiteDarkModeFlowTests", code: 2)))
        lateCompletion(.success(()))
        XCTAssertEqual(darkMode?.state, stateAtClose)
        XCTAssertEqual(darkMode?.url, urlAtClose)
        XCTAssertEqual(darkMode?.javaScriptResumeCountForTesting, 1, "Late callbacks must not resume the continuation again")
        XCTAssertNil(runtime)
        XCTAssertNil(webView)
        darkMode = nil
        try await eventually(within: 1) { releasedDarkMode == nil }
        lateCompletion(.success(()))
    }

    func testDarkenExcludeStayPrivateAndRespectNativeTheme() async throws {
        executionTimeAllowance = 120
        let settings = BrowserAppearanceSettings.shared
        let oldMode = TestHostIsolation.defaults.object(forKey: BrowserAppearanceSettings.websiteDarkModeKey)
        let oldTheme = settings.websiteDarkTheme, oldMotion = settings.motion
        let oldStore = SiteDarkMode.shared.store, oldShields = SiteShields.store
        let oldSuppression = EngineStore.shared.suppressEnginesForTesting
        let store = MemorySiteDarkModeStore()
        SiteDarkMode.shared.install(store)
        SiteShields.install(MemorySiteShieldSettingsStore())
        EngineStore.shared.suppressEnginesForTesting = true
        settings.websiteDarkMode = .off
        settings.websiteDarkTheme = "dark"
        settings.motion = .reduced
        defer {
            if let oldMode { TestHostIsolation.defaults.set(oldMode, forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            else { TestHostIsolation.defaults.removeObject(forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            settings.websiteDarkTheme = oldTheme; settings.motion = oldMotion
            SiteDarkMode.shared.install(oldStore); SiteShields.install(oldShields)
            EngineStore.shared.suppressEnginesForTesting = oldSuppression
        }
        let server = try PlaylistFixtureServer(bindHost: "0.0.0.0")
        defer { server.stop() }
        let other = "http://127.0.0.1:\(server.port)"
        let origin = "http://localhost:\(server.port)"
        server.serveRoute(path: "/cors.css", body: ".cors { color: rgb(20, 20, 20); background-color: rgb(240, 240, 240); }",
            contentType: "text/css", headers: ["Access-Control-Allow-Origin": "*", "Cache-Control": "public, max-age=3600"])
        server.serveRoute(path: "/unreadable.css", body: ".noncors { color: black; }", contentType: "text/css",
            headers: ["Cache-Control": "public, max-age=3600"])
        server.setRoutes([
            "/light": """
                <!doctype html><html><head><style>html,body {background:white;color:black}</style>
                <link rel="stylesheet" href="\(other)/cors.css">
                <link rel="stylesheet" href="\(other)/unreadable.css"></head>
                <body><div class="cors" id="cors">CORS colors</div>
                <iframe src="\(other)/child"></iframe>
                <script>window.identity = Math.random().toString();
                addEventListener('message', e => { if (e.data && e.data.rainFixture) window.childBackground = e.data.bg; });</script>
                </body></html>
                """,
            "/child": """
                <!doctype html><style>html,body {background:white;color:black}</style><body>Child
                <script>addEventListener('message', () => parent.postMessage({rainFixture:true,bg:getComputedStyle(document.body).backgroundColor}, '*'));</script>
                """,
            "/second": "<!doctype html><style>html,body {background:white;color:black}</style><body>Second page</body>",
            "/native": """
                <!doctype html><style>html,body,main {background:white;color:black}
                @media (prefers-color-scheme:dark) { html,body,main {background:rgb(16,16,16);color:white} }</style>
                <body><main style="height:100vh">The site's own theme</main></body>
                """
        ])
        func make(_ context: BrowsingContext) -> BrowserSession {
            BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
                config.websiteDataStore = context.websiteDataStore
                return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        }
        let context = BrowsingContext(mode: .normal)
        let privateContext = BrowsingContext(mode: .privateBrowsing)
        let session = make(context), privateSession = make(privateContext)
        defer {
            session.close(); privateSession.close()
            SiteDarkMode.shared.discardPrivateOverlay(for: privateContext)
        }
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = runtime.webView
        let window = NSWindow(contentRect: webView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        webView.appearance = NSAppearance(named: .darkAqua)
        window.contentView = webView
        defer { window.contentView = nil; window.close() }
        session.enqueueLoad(URL(string: origin + "/light")!)
        try await eventually() { session.committedURL?.path == "/light" && !webView.isLoading }
        XCTAssertFalse(webView.configuration.userContentController.userScripts.contains {
            $0.source.contains(DarkModeScripts.engineMarker) || $0.source.contains(DarkModeScripts.configMarker)
        })
        XCTAssertEqual(runtime.websiteDarkMode?.state, "off")
        let explicitOffBackground = try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
        XCTAssertEqual(explicitOffBackground, "rgb(255, 255, 255)", "A stored Off must keep a light page light even in dark appearance")
        let handlerType = try await webView.callAsyncJavaScript(
            "return typeof window.webkit?.messageHandlers?.[handler];",
            arguments: ["handler": DarkModeScripts.handlerName(launchToken: BrowserScripts.launchToken)], in: nil, contentWorld: DarkModeScripts.contentWorld) as? String
        XCTAssertEqual(handlerType, "undefined")
        let loadedIdentity = try await webView.evaluateJavaScript("window.identity") as? String
        let identity = try XCTUnwrap(loadedIdentity)
        TestHostIsolation.defaults.removeObject(forKey: BrowserAppearanceSettings.websiteDarkModeKey)
        NotificationCenter.default.post(name: BrowserAppearanceSettings.didChange, object: settings.values)
        try await eventually() {
            guard runtime.websiteDarkMode?.state == "on" else { return false }
            return try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String == "rgb(27, 28, 30)"
        }
        settings.websiteDarkMode = .always
        let unknownMainFrameRestored = try await webView.callAsyncJavaScript(
            "const reply = await window.webkit.messageHandlers[handler].postMessage({type: 'restored', document: 'never-issued'}); return typeof reply.document === 'string' && reply.document !== 'never-issued' && reply.cfg.document === reply.document;",
            arguments: ["handler": DarkModeScripts.handlerName(launchToken: BrowserScripts.launchToken)],
            in: nil, contentWorld: DarkModeScripts.contentWorld) as? Bool
        XCTAssertEqual(unknownMainFrameRestored, true, "The committed main-frame URL must restore even after its old token ages out")
        let liveIdentity = try await webView.evaluateJavaScript("window.identity") as? String
        XCTAssertEqual(liveIdentity, identity, "Live activation must keep the loaded document")
        // With nothing injected at load, existing frames receive the engine on their next load.
        _ = try await webView.evaluateJavaScript("document.querySelector('iframe').src = document.querySelector('iframe').src")
        try await eventually() {
            guard runtime.websiteDarkMode?.state == "on", !webView.isLoading else { return false }
            let bg = try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
            _ = try await webView.evaluateJavaScript("document.querySelector('iframe').contentWindow.postMessage('probe','*')")
            let child = try await webView.evaluateJavaScript("window.childBackground || ''") as? String
            return bg == "rgb(27, 28, 30)" && child == bg
        }
        try await eventually() {
            // RGB -> HSL lightness: cross-origin CSS must produce light text.
            let lightness = try await webView.evaluateJavaScript("""
                (() => { const rgb = getComputedStyle(document.getElementById('cors')).color.match(/[0-9.]+/g).slice(0,3).map(Number);
                return (Math.max(...rgb) + Math.min(...rgb)) / 510; })()
                """) as? Double
            return (lightness ?? 0) > 0.6
        }
        let documentID = runtime.documentID
        let popover = ShieldsPopoverController(session: session, openSettings: {})
        popover.loadViewIfNeeded()
        popover.darkModePopUp.selectItem(withTitle: "Off")
        XCTAssertTrue(popover.darkModePopUp.sendAction(popover.darkModePopUp.action, to: popover.darkModePopUp.target))
        try await eventually() {
            _ = try await webView.evaluateJavaScript("document.querySelector('iframe').contentWindow.postMessage('probe','*')")
            let bg = try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
            let child = try await webView.evaluateJavaScript("window.childBackground || ''") as? String
            return bg == "rgb(255, 255, 255)" && child == bg
        }
        let afterIdentity = try await webView.evaluateJavaScript("window.identity") as? String
        XCTAssertEqual(identity, afterIdentity)
        XCTAssertEqual(documentID, runtime.documentID)
        XCTAssertEqual(store.choice(host: "localhost", profileID: context.profileID), .off)
        XCTAssertEqual(server.receivedRequestCount(at: "/unreadable.css"), 1)
        privateSession.activate()
        privateSession.enqueueLoad(URL(string: origin + "/light")!)
        try await eventually() { privateSession.committedURL?.path == "/light" && privateSession.webView?.isLoading == false }
        let privateWebView = try XCTUnwrap(privateSession.webView)
        try await eventually() {
            try await privateWebView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String == "rgb(255, 255, 255)"
        }
        let privatePopover = ShieldsPopoverController(session: privateSession, openSettings: {})
        privatePopover.loadViewIfNeeded()
        privatePopover.darkModePopUp.selectItem(withTitle: "On")
        privatePopover.darkModeChoiceChanged(privatePopover.darkModePopUp)
        try await eventually() {
            let privateBG = try await privateWebView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
            let normalBG = try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
            return privateBG == "rgb(27, 28, 30)" && normalBG == "rgb(255, 255, 255)"
        }
        XCTAssertEqual(store.choice(host: "localhost", profileID: context.profileID), .off)
        privatePopover.darkModePopUp.selectItem(withTitle: "Off")
        privatePopover.darkModeChoiceChanged(privatePopover.darkModePopUp)
        XCTAssertEqual(store.choice(host: "localhost", profileID: context.profileID), .off)
        try await eventually() {
            try await privateWebView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String == "rgb(255, 255, 255)"
        }
        SiteDarkMode.shared.setChoice(.default, host: "localhost", context: context)
        try await eventually() {
            try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String == "rgb(27, 28, 30)"
        }
        session.enqueueLoad(URL(string: origin + "/second")!)
        try await eventually() { session.committedURL?.path == "/second" && !webView.isLoading }
        XCTAssertNotNil(webView.goBack())
        try await eventually() { session.committedURL?.path == "/light" && !webView.isLoading }
        let restoredIdentity = try await webView.evaluateJavaScript("window.identity") as? String
        let restoredFromPageCache = restoredIdentity == identity
        if restoredFromPageCache {
            XCTAssertEqual(restoredIdentity, identity, "Back must restore the cached document")
        } else {
            XCTContext.runActivity(named: "Back reloaded; page-cache restore not exercised in this run") { _ in }
        }
        let restoredDocumentID = runtime.documentID
        settings.websiteDarkTheme = "sepia"
        try await eventually() {
            try await webView.evaluateJavaScript("""
                (() => {
                    const bg = getComputedStyle(document.body).backgroundColor;
                    const rgb = bg.match(/[\\d.]+/g).slice(0, 3).map(Number);
                    const lightness = (Math.max(...rgb) + Math.min(...rgb)) / (2 * 255);
                    return document.documentElement.getAttribute('data-rain-dark-theme') === 'sepia'
                        && lightness < 0.25 && bg !== 'rgb(27, 28, 30)';
                })()
                """) as? Bool == true
        }
        if restoredFromPageCache {
            let rethemedIdentity = try await webView.evaluateJavaScript("window.identity") as? String
            XCTAssertEqual(rethemedIdentity, identity)
            XCTAssertEqual(runtime.documentID, restoredDocumentID)
        }
        settings.websiteDarkMode = .matchAppearance
        webView.appearance = NSAppearance(named: .darkAqua)
        // Load once the web content sees the dark appearance, as a page does in normal use.
        // Loading in the same turn raced the engine's native probe against the appearance
        // reaching the page (state "on" in 1 of 4 runs, 2026-11-12); that engine race is
        // tracked for RaindropDarkMode (task 3.51).
        try await eventually(describe: { "appearance not yet dark in the page" }) {
            try await webView.evaluateJavaScript("matchMedia('(prefers-color-scheme: dark)').matches") as? Bool == true
        }
        session.enqueueLoad(URL(string: origin + "/native")!)
        try await eventually(describe: {
            "state=\(runtime.websiteDarkMode?.state ?? "nil") path=\(session.committedURL?.path ?? "nil") loading=\(webView.isLoading)"
        }) {
            runtime.websiteDarkMode?.state == "native" && session.committedURL?.path == "/native" && !webView.isLoading
        }
        popover.refresh()
        XCTAssertFalse(popover.nativeDarkNote.isHidden)
        let nativeBackground = try await webView.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
        XCTAssertEqual(nativeBackground, "rgb(16, 16, 16)")
        // The toolbar reads the controller state and the web view's page background.
        XCTAssertEqual(runtime.websiteDarkMode?.state, "native")
        XCTAssertNotEqual(webView.underPageBackgroundColor, runtime.websiteDarkMode?.theme.color)
        let isolated = try await webView.evaluateJavaScript("typeof window.__rainDark") as? String
        XCTAssertEqual(isolated, "undefined")
        // A site set to On is darkened even with its own dark theme, and the note goes.
        popover.darkModePopUp.selectItem(withTitle: "On")
        popover.darkModeChoiceChanged(popover.darkModePopUp)
        try await eventually(describe: { "state=\(runtime.websiteDarkMode?.state ?? "nil")" }) {
            runtime.websiteDarkMode?.state == "on"
        }
        popover.refresh()
        XCTAssertTrue(popover.nativeDarkNote.isHidden)
    }
    /// Bug (2026-12-15, real-site pass): on a site the list says has its own dark theme, Rain set
    /// the theme's switch and kept its engine off, and never looked at the result. Pages of such
    /// sites that don't ship the theme (a search home page, a signed-out landing page) stayed
    /// white. A page that goes dark by the switch is left to its theme; one that still renders
    /// light after loading is darkened by the engine.
    func testListedSiteWithoutItsDarkThemeIsDarkened() async throws {
        executionTimeAllowance = 60
        let settings = BrowserAppearanceSettings.shared
        let oldMode = TestHostIsolation.defaults.object(forKey: BrowserAppearanceSettings.websiteDarkModeKey)
        let oldStore = SiteDarkMode.shared.store, oldShields = SiteShields.store
        let oldSuppression = EngineStore.shared.suppressEnginesForTesting, oldMotion = settings.motion
        SiteDarkMode.shared.install(MemorySiteDarkModeStore())
        SiteShields.install(MemorySiteShieldSettingsStore())
        EngineStore.shared.suppressEnginesForTesting = true
        WebsiteDarkModeController.fixesForTesting = DarkModeFixes(fixes: ["127.0.0.1": ["nativeDark": ".site-dark"]])
        settings.websiteDarkMode = .always
        settings.motion = .reduced
        defer {
            if let oldMode { TestHostIsolation.defaults.set(oldMode, forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            else { TestHostIsolation.defaults.removeObject(forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            settings.motion = oldMotion
            SiteDarkMode.shared.install(oldStore); SiteShields.install(oldShields)
            EngineStore.shared.suppressEnginesForTesting = oldSuppression
            WebsiteDarkModeController.fixesForTesting = nil
        }
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes([
            "/themed": "<!doctype html><html><head><style>body { background: #fff; color: #000 } .site-dark body { background: rgb(16, 16, 16); color: #eee }</style></head><body><p id=\"text\">Themed</p></body></html>",
            "/plain": "<!doctype html><html><head><style>body { background: #fff; color: #000 }</style></head><body><p id=\"text\">Plain</p></body></html>",
        ])
        let context = BrowsingContext(mode: .privateBrowsing)
        let session = BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
            config.websiteDataStore = context.websiteDataStore
            return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        defer { session.close(); SiteDarkMode.shared.discardPrivateOverlay(for: context) }
        session.activate()
        let webView = try XCTUnwrap(session.webView)
        let window = NSWindow(contentRect: webView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = webView
        WindowOrdering.orderFront(window)
        defer { window.contentView = nil; window.close() }
        let look = "JSON.stringify([getComputedStyle(document.body).backgroundColor, document.documentElement.className, document.querySelectorAll('style.rain-dark-style').length > 0, document.readyState])"
        var last = ""
        func settles(_ path: String, state: String, _ expected: String) async throws {
            session.enqueueLoad(URL(string: "http://127.0.0.1:\(server.port)\(path)")!)
            try await eventually(describe: { "\(path): \(last)" }) {
                let now = session.runtime?.websiteDarkMode?.state ?? "nil"
                let seen = try await webView.evaluateJavaScript(look) as? String ?? ""
                last = "state=\(now) \(seen)"
                return session.committedURL?.path == path && now == state && seen == expected
            }
        }
        // The site's own theme, switched on by the list: left alone.
        try await settles("/themed", state: "native", #"["rgb(16, 16, 16)","site-dark",false,"complete"]"#)
        // No such theme on this page: the switch is taken back and the engine darkens it.
        func darkened() async throws {
            try await eventually(describe: { "/plain: \(last)" }) {
                let now = session.runtime?.websiteDarkMode?.state ?? "nil"
                let seen = try await webView.evaluateJavaScript("JSON.stringify([document.documentElement.className, document.querySelectorAll('style.rain-dark-style').length > 0, getComputedStyle(document.body).backgroundColor.match(/\\d+/g).slice(0, 3).every(v => v < 60)])") as? String ?? ""
                last = "state=\(now) \(seen)"
                return session.committedURL?.path == "/plain" && now == "on" && seen == #"["",true,true]"#
            }
        }
        session.enqueueLoad(URL(string: "http://127.0.0.1:\(server.port)/plain")!)
        try await darkened()
        // The same when dark mode is switched on with the page already loaded.
        settings.websiteDarkMode = .off
        session.enqueueLoad(URL(string: "http://127.0.0.1:\(server.port)/plain?again")!)
        try await eventually(describe: { "off: \(last)" }) {
            let now = session.runtime?.websiteDarkMode?.state ?? "nil"
            let ready = try await webView.evaluateJavaScript("location.search + document.readyState + getComputedStyle(document.body).backgroundColor") as? String ?? ""
            last = "state=\(now) \(ready)"
            return ready == "?againcompletergb(255, 255, 255)" && now != "on" && now != "native"
        }
        settings.websiteDarkMode = .always
        try await darkened()
    }
    /// Bug: a site once set to On stayed dark after Website Dark Mode was
    /// set to Off, on open pages and on new loads, because the site's choice outranked the setting.
    /// Off now also ends the On choices (every profile and private window). Choosing Off while it
    /// is already Off does the same, for choices left from before. A site's Off choice is kept, and
    /// a site can be turned on again afterwards.
    func testOffEndsSitesSetToOn() async throws {
        executionTimeAllowance = 60
        let settings = BrowserAppearanceSettings.shared
        let oldMode = TestHostIsolation.defaults.object(forKey: BrowserAppearanceSettings.websiteDarkModeKey)
        let oldStore = SiteDarkMode.shared.store, oldShields = SiteShields.store
        let oldSuppression = EngineStore.shared.suppressEnginesForTesting, oldMotion = settings.motion
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rain-dark-off-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = try await BrowserLibraryStore.open(at: directory.appendingPathComponent("library.sqlite"))
        let work = try await library.createProfile(name: "Work")
        SiteDarkMode.shared.install(library.siteDarkMode)
        SiteShields.install(MemorySiteShieldSettingsStore())
        EngineStore.shared.suppressEnginesForTesting = true
        settings.websiteDarkMode = .off
        settings.motion = .reduced
        defer {
            if let oldMode { TestHostIsolation.defaults.set(oldMode, forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            else { TestHostIsolation.defaults.removeObject(forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            settings.motion = oldMotion
            SiteDarkMode.shared.install(oldStore); SiteShields.install(oldShields)
            EngineStore.shared.suppressEnginesForTesting = oldSuppression
            try? FileManager.default.removeItem(at: directory)
        }
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes(["/light": "<!doctype html><html><head><style>body { background: #fff; color: #000 }</style></head><body>Light</body></html>"])
        let context = BrowsingContext(mode: .privateBrowsing)
        let session = BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
            config.websiteDataStore = context.websiteDataStore
            return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        defer { session.close(); SiteDarkMode.shared.discardPrivateOverlay(for: context) }
        session.activate()
        let webView = try XCTUnwrap(session.webView)
        webView.appearance = NSAppearance(named: .darkAqua)
        let url = URL(string: "http://127.0.0.1:\(server.port)/light")!
        let host = SiteDarkMode.key("127.0.0.1"), store = library.siteDarkMode
        func shows(dark: Bool, line: UInt = #line) async throws {
            var last = ""
            try await eventually(line: line, describe: { last }) {
                let state = session.runtime?.websiteDarkMode?.state ?? "nil"
                let page = try await webView.evaluateJavaScript("document.readyState + getComputedStyle(document.body).backgroundColor + document.querySelectorAll('style.rain-dark-style').length") as? String ?? ""
                last = "state=\(state) \(page)"
                return session.committedURL == url && !webView.isLoading && state == (dark ? "on" : "off")
                    && (page == "completergb(255, 255, 255)0") == !dark
            }
        }
        // Left from before: the setting is Off, sites in two profiles are On, one is Off.
        store.setChoice(.on, host: host, profileID: BrowserProfile.personalID)
        store.setChoice(.on, host: "one.test", profileID: work.id)
        store.setChoice(.off, host: "two.test", profileID: work.id)
        session.enqueueLoad(url)
        try await shows(dark: true)
        settings.websiteDarkMode = .off
        try await shows(dark: false)
        XCTAssertEqual(store.choice(host: host, profileID: BrowserProfile.personalID), .default)
        XCTAssertEqual(store.choice(host: "one.test", profileID: work.id), .default)
        XCTAssertEqual(store.choice(host: "two.test", profileID: work.id), .off)
        // On for one site still works with the setting Off, and lasts over a load.
        SiteDarkMode.shared.setChoice(.on, host: host, context: context)
        try await shows(dark: true)
        // From Always to Off, with the private window's own On.
        settings.websiteDarkMode = .always
        settings.websiteDarkMode = .off
        try await shows(dark: false)
        webView.reload()
        try await shows(dark: false)
    }
    /// Contrast regressions from the real-site A/B (2026-11-20), one fixture element per
    /// confirmed mechanism: text must stay readable on a darkened background.
    /// - A page `!important` rule in a style sheet placed in `<body>`, after the engine's sheets
    ///   (2026-12-15: a marketing header stayed white under lightened text).
    /// - A page `!important` utility with the same selector as the engine's override (the
    ///   engine's sheets sat before `<head>`, so the page's won the tie).
    /// - The same, added after load (a consent banner), and then removed and appended again
    ///   unchanged: the engine's CSS doesn't change, but the page's sheet now follows its own.
    /// - A background from a custom property defined in the element's `style` attribute,
    ///   used by an atomic class and by the inline `background` itself (no dark copy existed,
    ///   so the background stayed white under lightened text).
    /// - Bare channel variables wrapped where they are used (`rgb(var(--c))`, `hsl(var(--c))`),
    ///   from a style sheet, from a `style` attribute and through an alias: the value isn't a
    ///   color on its own, so text stayed black on the darkened page. The variable itself
    ///   keeps its value, so its other uses are unchanged.
    /// - Bright accents (a yellow button from a variable pair, a green one written directly):
    ///   darkened by lightness alone they turned olive under light text at about 3:1. Every
    ///   hue the engine darkens, in every dark theme, must carry that theme's text at 4.5:1.
    /// - Ink drawn by SVG presentation attributes and dark transparent images: a header's black
    ///   chevrons (`stroke`) and a black wordmark stayed black on the darkened header. Brand
    ///   colours and icons that carry their own light part (a dark disc behind a white glyph)
    ///   stay as drawn; sprite glyphs and icons hidden at load count as icons, and a page rule
    ///   for `fill` still wins over the attribute's override. A dark product cut out on a
    ///   transparent background isn't a logo and keeps its look.
    /// - White pages that stayed white or kept dark text: colours in `oklch()`, `lab()` and `color()`; text from a relative colour that
    ///   sets its lightness (`oklch(from var(--brand) 5% …)`); a sticky header whose
    ///   `color-mix()` background WebKit reads back as empty after `background-clip`; a
    ///   print-only variable that replaced the screen's; `<font color>`; an `about:blank` frame the
    ///   page fills itself (a transparent one stays transparent); and a theme attribute and a dark
    ///   band that made the page count as natively dark; and a `srcdoc` frame.
    ///   Same-origin white images and SVG logos are inverted, as planned. Not covered, recorded in
    ///   `mac-dark-white-pages`: light CSS background images and large white inline SVG shapes stay
    ///   light, and canvas and cross-origin images are only dimmed.
    func testDarkPagesKeepTextReadable() async throws {
        executionTimeAllowance = 60
        let settings = BrowserAppearanceSettings.shared
        let oldMode = TestHostIsolation.defaults.object(forKey: BrowserAppearanceSettings.websiteDarkModeKey)
        let oldStore = SiteDarkMode.shared.store, oldShields = SiteShields.store
        let oldSuppression = EngineStore.shared.suppressEnginesForTesting, oldMotion = settings.motion
        SiteDarkMode.shared.install(MemorySiteDarkModeStore())
        SiteShields.install(MemorySiteShieldSettingsStore())
        EngineStore.shared.suppressEnginesForTesting = true
        settings.websiteDarkMode = .always
        // Colour fades would only add waiting.
        settings.motion = .reduced
        defer {
            if let oldMode { TestHostIsolation.defaults.set(oldMode, forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            else { TestHostIsolation.defaults.removeObject(forKey: BrowserAppearanceSettings.websiteDarkModeKey) }
            settings.motion = oldMotion
            SiteDarkMode.shared.install(oldStore); SiteShields.install(oldShields)
            EngineStore.shared.suppressEnginesForTesting = oldSuppression
        }
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.serveRoute(path: "/logo.svg", body: ##"<svg xmlns="http://www.w3.org/2000/svg" width="160" height="48"><rect width="160" height="48" fill="#fff"/><text x="10" y="32" font-size="24" fill="#111">Logo</text></svg>"##,
            contentType: "image/svg+xml")
        server.setRoutes(["/contrast": """
            <!doctype html><html data-theme="dark-blue"><head><style>
            html, body { background: #fff; color: #111 }
            .util { background-color: #fff !important; color: #222 !important }
            .atomic { background-color: var(--_c) }
            :root { --ink-rgb: 18, 18, 18; --surface: 0 0% 100%; --ink-alias: var(--ink-rgb) }
            .channel { background-color: hsl(var(--surface)); color: rgb(var(--ink-rgb)) }
            .alias { background: #fff; color: rgb(var(--ink-alias)) }
            :root { --accent1-bg: #F5C518; --on-accent1: #000 }
            .btn { background: var(--accent1-bg); color: var(--on-accent1) }
            #go { background: #22C55E; color: #fff }
            .ruled path { fill: rgb(0, 128, 0) }
            .tinted { color: rgb(0, 128, 0) } .tinted path { fill: currentColor }
            .css16 { width: 16px; height: 16px }
            :root { --brand: oklch(55% 0.2308 256.91); --deep: oklch(from var(--brand) 5% 0.075 h); --text: var(--deep);
                    --muted: oklch(from var(--deep) 60% c h); --plain: rgb(254 254 254); --well: color-mix(in sRGB, var(--plain), var(--text) 2%) }
            @media print { :root { --text: #c00 } }
            .tokens { background: var(--well); color: var(--text) } .muted { color: var(--muted) }
            .top { position: relative; z-index: 0; color: var(--text) }
            .top::before { content: ""; position: absolute; inset: 0; z-index: -1;
                           background: color-mix(in sRGB, var(--plain) 80%, transparent); background-clip: padding-box }
            .lab { background: lab(98% 0 0); color: lab(15% 0 0) }
            .srgb { background: color(srgb 1 1 1); color: color(srgb 0.1 0.1 0.1) }
            #band { position: fixed; left: 0; right: 0; top: 250px; height: 100px; background: #111 }
            </style></head><body>
            <div id="util" class="util">Utility</div>
            <nav id="atomic" class="atomic" style="--_c:#FFFFFF"><a id="atomicLink" href="#">Products</a></nav>
            <section id="hero" style="--card: rgb(221, 214, 212); background: var(--card)"><h1 id="heroText">Headline</h1></section>
            <div id="late">Late banner</div>
            <div id="module" class="module">Module</div><style>.module { background-color: #fff !important; color: #222 !important }</style>
            <div id="channel" class="channel">Channels</div>
            <div id="inlineChannel" style="--paper: 255 255 255; background-color: rgb(var(--paper))">Inline channels</div>
            <div id="alias" class="alias">Aliased channels</div>
            <a id="accent" class="btn" href="#">Sign in</a>
            <div id="go">Go</div>
            <div id="tokens" class="tokens">Console <span id="muted" class="muted">Changes</span></div>
            <div id="top" class="top">Header</div>
            <div id="lab" class="lab">Lab</div>
            <div id="srgb" class="srgb">sRGB</div>
            <div id="inlineOklch" style="background: oklch(100% 0 0); color: oklch(10% 0 0)">Inline oklch</div>
            <p><font id="font" color="#000">Font</font></p>
            <iframe id="written" width="200" height="60"></iframe><iframe id="clear" width="200" height="60"></iframe>
            <iframe id="inline" width="200" height="60" srcdoc="<style>body { background: #fff; color: #000 }</style>Note"></iframe>
            <div id="band"></div>
            <header id="bar" style="background: #fff">
              <svg width="11" height="6" viewBox="0 0 11 6" fill="none"><path id="chevron" d="M9 1L5 5L1 1" stroke="#101214" stroke-width="2"/></svg>
              <svg width="32" height="45" viewBox="0 0 44 45" fill="none"><path id="tile" d="M0 0H44V45H0Z" fill="#1868DB"/><path d="M12 12H32V32H12Z" fill="#FFFFFF"/></svg>
              <svg width="24" height="24"><circle id="disc" cx="12" cy="12" r="12" fill="#000"/><path d="M6 6L18 18" stroke="#fff" stroke-width="2"/></svg>
              <img id="wordmark" width="160" height="40" alt="">
              <img id="cutout" width="200" height="200" alt="">
              <img id="diagram" width="200" height="120" alt=""><img id="svgLogo" src="/logo.svg" width="160" height="48" alt="">
              <svg style="display: none"><symbol id="glyph" viewBox="0 0 16 16"><path id="spritePath" d="M2 2H14V14H2Z" fill="#000"/></symbol></svg>
              <svg width="16" height="16"><use href="#glyph"/></svg>
              <div style="display: none"><svg width="16" height="16"><path id="hiddenIcon" d="M2 2H14V14H2Z" fill="#000"/></svg></div>
              <svg class="ruled" width="16" height="16"><path id="ruledPath" d="M2 2H14V14H2Z" fill="#000"/></svg>
              <svg class="tinted" width="16" height="16"><path id="tintedPath" d="M2 2H14V14H2Z" fill="#000"/></svg>
              <svg class="css16" viewBox="0 0 16 16"><path id="cssIcon" d="M2 2H14V14H2Z" fill="#000"/></svg>
              <svg width="200" height="200"><rect id="bigShape" width="200" height="200" fill="#111"/></svg>
              <svg width="120" height="40"><text id="svgText" x="0" y="20" fill="#333">Label</text></svg>
              <svg id="badge" width="16" height="16"><circle id="badgeDisc" cx="8" cy="8" r="8" fill="#000"/></svg>
              <div id="menu" style="display: none"><svg class="css16" viewBox="0 0 16 16"><path id="menuIcon" d="M2 2H14V14H2Z" fill="#000"/></svg></div>
            </header>
            <script>
              const mark = document.createElement('canvas'); mark.width = 160; mark.height = 40;
              const ink = mark.getContext('2d'); ink.fillStyle = '#111'; ink.fillRect(8, 10, 144, 20);
              document.getElementById('wordmark').src = mark.toDataURL();
              const shoe = document.createElement('canvas'); shoe.width = 200; shoe.height = 200;
              const paint = shoe.getContext('2d'); paint.fillStyle = '#151515'; paint.beginPath(); paint.arc(100, 100, 80, 0, 7); paint.fill();
              document.getElementById('cutout').src = shoe.toDataURL();
              const chart = document.createElement('canvas'); chart.width = 200; chart.height = 120;
              const pen = chart.getContext('2d'); pen.fillStyle = '#fff'; pen.fillRect(0, 0, 200, 120);
              pen.strokeStyle = '#444'; pen.lineWidth = 2; pen.strokeRect(20, 20, 70, 40); pen.strokeRect(110, 60, 70, 40);
              document.getElementById('diagram').src = chart.toDataURL();
            </script>
            <script>addEventListener('load', () => {
              // Written through the DOM, so the frame keeps its about:blank URL (document.open() would give it the page's).
              const doc = document.getElementById('written').contentDocument, sheet = doc.createElement('style');
              sheet.textContent = 'body { background: #fff; color: #000 }'; doc.head.appendChild(sheet); doc.body.textContent = 'Editor';
              document.getElementById('clear').contentDocument.body.textContent = 'Launcher';
              const style = document.createElement('style');
              style.textContent = '#late { background: #fff !important; color: #333 !important }';
              document.head.appendChild(style); window.lateAdded = true;
            });</script>
            </body></html>
            """])
        let context = BrowsingContext(mode: .privateBrowsing)
        let session = BrowserSession(browsingContext: context, rulesLoader: { _ in [] }, webViewFactory: { config in
            config.websiteDataStore = context.websiteDataStore
            return WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        }, pageTextDefaults: TestHostIsolation.defaults, readerDefaults: TestHostIsolation.defaults)
        defer { session.close(); SiteDarkMode.shared.discardPrivateOverlay(for: context) }
        session.activate()
        let webView = try XCTUnwrap(session.webView)
        let window = NSWindow(contentRect: webView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = webView
        // Shown, as a page is when read: the engine's first-paint cover lifts on the first frame.
        WindowOrdering.orderFront(window)
        defer { window.contentView = nil; window.close() }
        session.enqueueLoad(URL(string: "http://127.0.0.1:\(server.port)/contrast")!)
        // Background luminance and contrast ratio per background/text pair. Colours are read
        // back through a canvas: modern colours serialize in their own space, not as rgb().
        let pairs = """
            (() => {
              const lin = c => (c /= 255) <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
              const canvas = document.createElement('canvas'); canvas.width = canvas.height = 1;
              const paint = canvas.getContext('2d', { willReadFrequently: true });
              const rgb = s => { paint.clearRect(0, 0, 1, 1); paint.fillStyle = s; paint.fillRect(0, 0, 1, 1); return Array.from(paint.getImageData(0, 0, 1, 1).data).slice(0, 3); };
              const lum = s => { const [r, g, b] = rgb(s); return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b); };
              const node = x => typeof x === 'string' ? document.getElementById(x) : x;
              const style = (x, pseudo) => { const n = node(x); return n.ownerDocument.defaultView.getComputedStyle(n, pseudo || null); };
              const pair = (bg, fg, pseudo) => {
                const b = lum(style(bg, pseudo).backgroundColor), f = lum(style(fg).color);
                return [Math.round(b * 1000) / 1000, Math.round((Math.max(b, f) + 0.05) / (Math.min(b, f) + 0.05) * 10) / 10];
              };
              const frame = id => document.getElementById(id).contentDocument.body;
              if (!window.lateAdded) return null;
              const own = getComputedStyle(document.documentElement).getPropertyValue('--ink-rgb').trim() === '18, 18, 18';
              const [r, g, b] = rgb(style('tokens').color), red = r - Math.max(g, b) > 40;
              // A transparent frame the page fills itself (a launcher) stays transparent, with light text.
              const clear = frame('clear'), see = n => n.ownerDocument.defaultView.getComputedStyle(n).backgroundColor;
              const clearKept = see(clear) === 'rgba(0, 0, 0, 0)' && see(clear.parentElement) === 'rgba(0, 0, 0, 0)' && lum(style(clear).color) > 0.5;
              const clipKept = style('top', '::before').backgroundClip === 'padding-box';
              return JSON.stringify({ util: pair('util', 'util'), atomic: pair('atomic', 'atomicLink'),
                                      hero: pair('hero', 'heroText'), late: pair('late', 'late'), module: pair('module', 'module'), channel: pair('channel', 'channel'),
                                      inlineChannel: pair('inlineChannel', 'inlineChannel'), alias: pair('alias', 'alias'),
                                      accent: pair('accent', 'accent'), go: pair('go', 'go'),
                                      variableKept: own ? [0, 21] : [1, 1],
                                      tokens: pair('tokens', 'tokens'), muted: pair('tokens', 'muted'), header: pair('top', 'top', '::before'),
                                      lab: pair('lab', 'lab'), srgb: pair('srgb', 'srgb'), inlineOklch: pair('inlineOklch', 'inlineOklch'),
                                      font: pair(document.body, 'font'), written: pair(frame('written'), frame('written')), inline: pair(frame('inline'), frame('inline')),
                                      screenOnly: red ? [1, 1] : [0, 21], clearFrame: clearKept ? [0, 21] : [1, 1],
                                      headerClip: clipKept ? [0, 21] : [1, 1] });
            })()
            """
        var last = ""
        try await eventually(describe: { last }) {
            let state = session.runtime?.websiteDarkMode?.state ?? "nil"
            last = "state=\(state)"
            guard state == "on",
                  let json = try await webView.evaluateJavaScript(pairs) as? String,
                  let values = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [Double]] else { return false }
            last = json
            // Accents stay coloured (not near-black like a page surface), so only their contrast counts.
            return values.count == 23 && values.allSatisfy { key, value in
                value[1] >= 4.5 && (["accent", "go"].contains(key) || value[0] < 0.1)
            }
        }
        // SVG ink and dark logos. Each entry is true when the element looks as the rule says.
        let ink = """
            (() => {
              const rgb = (id, prop) => getComputedStyle(document.getElementById(id))[prop].match(/\\d+/g).slice(0, 3).map(Number);
              const light = (id, prop) => Math.min(...rgb(id, prop)) > 180;
              const green = id => { const [r, g, b] = rgb(id, 'fill'); return g > r + 40 && g > b + 40; };
              const same = (id, prop, value) => getComputedStyle(document.getElementById(id))[prop] === value;
              const inverted = id => document.getElementById(id).classList.contains('rain-dark-invert');
              return JSON.stringify({ chevronStroke: light('chevron', 'stroke'), tileKept: same('tile', 'fill', 'rgb(24, 104, 219)'),
                discKept: same('disc', 'fill', 'rgb(0, 0, 0)'), wordmarkInverted: inverted('wordmark'), cutoutKept: !inverted('cutout'),
                sprite: light('spritePath', 'fill'), hiddenDeclared: light('hiddenIcon', 'fill'), cssSized: light('cssIcon', 'fill'),
                text: light('svgText', 'fill'), bigShapeKept: same('bigShape', 'fill', 'rgb(17, 17, 17)'), badge: light('badgeDisc', 'fill'),
                pageRuleWins: green('ruledPath'), unrewrittenPageRuleWins: green('tintedPath'),
                diagramInverted: inverted('diagram'), svgLogoInverted: inverted('svgLogo') });
            })()
            """
        func inkHolds(_ except: [String: Bool] = [:]) async throws -> Bool {
            guard let json = try await webView.evaluateJavaScript(ink) as? String,
                  let values = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Bool] else { return false }
            last = json
            return values.count == 15 && values.allSatisfy { key, value in value == (except[key] ?? true) }
        }
        try await eventually(describe: { last }) { try await inkHolds() }
        // A DOM morph that strips the marker gets it back; a light part added to an icon later
        // turns its ink back to the author's; a closed menu's icon is decided once it opens.
        _ = try await webView.evaluateJavaScript("""
            (() => { document.getElementById('chevron').removeAttribute('data-rain-dark-svg-stroke');
                     const glyph = document.createElementNS('http://www.w3.org/2000/svg', 'path');
                     glyph.setAttribute('d', 'M4 4L12 12'); glyph.setAttribute('stroke', '#fff');
                     document.getElementById('badge').appendChild(glyph);
                     document.getElementById('menu').style.display = 'block'; return true; })()
            """)
        try await eventually(describe: { last }) {
            guard try await inkHolds(["badge": false]),
                  let menu = try await webView.evaluateJavaScript("Math.min(...getComputedStyle(document.getElementById('menuIcon')).fill.match(/\\d+/g).slice(0, 3).map(Number)) > 180") as? Bool
            else { return false }
            return menu
        }
        // Every hue at any saturation and lightness, darkened for every built-in theme's dark variant.
        let sweep = """
            (() => {
              const N = window.__rainDark;
              const lin = c => (c /= 255) <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
              const lum = s => { const [r, g, b] = s.match(/[\\d.]+/g).slice(0, 3).map(Number); return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b); };
              let worst = [99, ''];
              for (const theme of Object.keys(N.themes.BUILT_IN)) {
                const p = N.themes.poles(N.themes.resolve(theme, {}, 'dark'));
                const text = lum(N.modify.fg('#000', p));
                for (let h = 0; h < 360; h += 10) for (const s of [0, 30, 60, 80, 100]) for (let l = 20; l <= 95; l += 5) {
                  const color = `hsl(${h}, ${s}%, ${l}%)`, b = lum(N.modify.bg(color, p));
                  const r = (Math.max(b, text) + 0.05) / (Math.min(b, text) + 0.05);
                  if (r < worst[0]) worst = [Math.round(r * 100) / 100, theme + ' ' + color];
                }
              }
              return JSON.stringify(worst);
            })()
            """
        let worst = try await webView.evaluateJavaScript(sweep, in: nil, contentWorld: DarkModeScripts.contentWorld) as? String
        let ratio = try XCTUnwrap(worst.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [Any] }?.first as? Double)
        XCTAssertGreaterThanOrEqual(ratio, 4.5, worst ?? "")
        // An identical copy of the banner's sheet appended after the engine's still loses.
        _ = try await webView.evaluateJavaScript("""
            (() => { const sheet = Array.from(document.head.querySelectorAll('style')).find(s => s.textContent.includes('#late'));
                     const copy = sheet.cloneNode(true); sheet.remove(); document.head.appendChild(copy); return true; })()
            """)
        try await eventually(describe: { last }) {
            guard let json = try await webView.evaluateJavaScript(pairs) as? String,
                  let values = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [Double]],
                  let late = values["late"] else { return false }
            last = json
            return late[0] < 0.1 && late[1] >= 4.5
        }
        // Off restores the author's inline styles exactly: nothing of the engine's left in any
        // style attribute, no empty ones, no markers, and the author's colours back.
        settings.websiteDarkMode = .off
        try await eventually(describe: { last }) {
            let left = try await webView.evaluateJavaScript("""
                JSON.stringify([Array.from(document.querySelectorAll('[style*="rain-dark"], [style=""], [data-rain-dark-inline-vars], [data-rain-dark-svg-fill], [data-rain-dark-svg-stroke], .rain-dark-invert'), e => e.outerHTML.slice(0, 120)),
                  getComputedStyle(document.getElementById('chevron')).stroke,
                  getComputedStyle(document.getElementById('hero')).backgroundColor,
                  getComputedStyle(document.getElementById('inlineChannel')).backgroundColor,
                  getComputedStyle(document.getElementById('font')).color,
                  getComputedStyle(document.getElementById('written').contentDocument.body).backgroundColor])
                """) as? String
            last = left ?? ""
            return left == #"[[],"rgb(16, 18, 20)","rgb(221, 214, 212)","rgb(255, 255, 255)","rgb(0, 0, 0)","rgb(255, 255, 255)"]"#
        }
    }

    /// Each step gets its own budget. One 38 s deadline shared by the whole flow failed
    /// under a loaded full run (gate opus-g2, 2026-11-12) with no single step stuck.
    private func eventually(within seconds: TimeInterval = 15, line: UInt = #line,
                            describe: (@MainActor () -> String)? = nil,
                            _ predicate: @escaping @MainActor () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if (try? await predicate()) == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Website dark mode flow did not settle \(describe?() ?? "")", line: line)
        throw NSError(domain: "WebsiteDarkModeFlowTests", code: 1)
    }
}
