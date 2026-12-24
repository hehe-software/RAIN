// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Reader extraction and per-site text size. Pages are local fixtures. example.org and example.com are served with `loadSimulatedRequest` and are not resolved on the network.
@MainActor
final class ReaderTests: XCTestCase {
    private var sessions: [BrowserSession] = []
    private var windows: [NSWindow] = []
    private var ruleDirectories: [URL] = []
    private var previousSuppress = false

    override func setUp() async throws {
        previousSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        SiteShields.install(MemorySiteShieldSettingsStore())
    }

    override func tearDown() async throws {
        ReaderMenu.sessionForTesting = nil
        ContentRuleListIO.storeOverride = nil
        for session in sessions {
            session.close()
        }
        sessions = []
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows = []
        for directory in ruleDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        ruleDirectories = []
        EngineStore.shared.suppressEnginesForTesting = previousSuppress
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        SiteShields.install(MemorySiteShieldSettingsStore())
    }

    func testArticleFixtureExtractsAndANonArticleResetsTheReader() async throws {
        executionTimeAllowance = 120
        let articleURL = try XCTUnwrap(URL(string: "https://example.org/article"))
        let notesURL = try XCTUnwrap(URL(string: "https://example.org/notes"))
        let documents = [
            Self.documentKey(articleURL): Data(Self.articleHTML.utf8),
            Self.documentKey(notesURL): Data(Self.notesHTML.utf8),
        ]
        let session = openSimulated(articleURL, documents: documents)
        let ready = await waitUntil {
            session.readerAvailability.isReaderable
                && !session.readerAvailability.isShowing
                && session.webView?.isLoading == false
                && session.webView?.url == articleURL
        }
        XCTAssertTrue(ready, "article fixture was not readerable url=\(session.webView?.url?.absoluteString ?? "")")

        session.showReader()
        let extracted = await waitUntil {
            session.reader.article?.html.contains("careful reader") == true
                && !session.readerAvailability.isPreparing
        }
        let article = try XCTUnwrap(session.reader.article, session.reader.error ?? "article missing")
        XCTAssertTrue(extracted, "extract did not finish error=\(session.reader.error ?? "nil")")
        XCTAssertTrue(article.title.contains("Reading"))
        XCTAssertTrue(article.html.contains("careful reader"))
        XCTAssertFalse(article.html.contains("<script"))
        XCTAssertFalse(article.html.contains("onclick"))
        XCTAssertFalse(article.html.contains("onerror"))
        XCTAssertFalse(article.html.contains("javascript:"))
        XCTAssertTrue(session.readerAvailability.isShowing)
        XCTAssertTrue(session.readerAvailability.isReaderable)

        let webView = try XCTUnwrap(session.webView)
        XCTAssertEqual(webView.url, articleURL)
        let navigation = await evalString(webView, "document.getElementById('original-navigation') ? 'yes' : 'no'")
        XCTAssertEqual(navigation, "yes")
        let pageWorld = await evalString(webView, "typeof Readability + ' ' + typeof DOMPurify + ' ' + typeof isProbablyReaderable")
        XCTAssertEqual(pageWorld, "undefined undefined undefined")

        session.enqueueLoad(notesURL)
        let cleared = await waitUntil { session.reader.article == nil && !session.readerAvailability.isShowing }
        XCTAssertTrue(cleared, "the article stayed up after navigation")
        let settled = await waitUntil {
            session.webView?.isLoading == false && session.webView?.url == notesURL
        }
        XCTAssertTrue(settled, "notes fixture did not commit")
        XCTAssertNil(session.reader.article)
        let notesView = try XCTUnwrap(session.webView)
        let applied = await session.reader.probe(notesView)
        XCTAssertTrue(applied)
        XCTAssertFalse(session.reader.isAvailable)
        XCTAssertFalse(session.readerAvailability.isReaderable)
        XCTAssertFalse(session.readerAvailability.isShowing)
        XCTAssertNil(session.reader.article)
    }

    func testPageZoomFollowsTheSiteAndPrivateWindowsStoreNothing() async throws {
        executionTimeAllowance = 120
        let suite = "rain-page-zoom-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let org = try XCTUnwrap(URL(string: "https://example.org/story"))
        let com = try XCTUnwrap(URL(string: "https://example.com/story"))
        let documents = [
            Self.documentKey(org): Data(Self.plainHTML("org").utf8),
            Self.documentKey(com): Data(Self.plainHTML("com").utf8),
        ]
        let session = openSimulated(org, documents: documents, defaults: defaults)
        let loaded = await waitUntil {
            session.webView?.isLoading == false && session.webView?.url == org && session.showingPage
        }
        XCTAssertTrue(loaded, "example.org did not commit")
        session.setPageTextPercent(125)
        XCTAssertEqual(session.pageTextPercent, 125)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: BrowserProfile.personalID, host: "example.org", defaults: defaults), 125)
        session.webView?.pageZoom = 1
        session.reload()
        let reloaded = await waitUntil {
            session.webView?.isLoading == false
                && session.webView?.url?.host == "example.org"
                && abs((session.webView?.pageZoom ?? 0) - 1.25) < 0.001
        }
        XCTAssertTrue(reloaded, "stored 125% was not applied on reload zoom=\(session.webView?.pageZoom ?? -1)")
        XCTAssertEqual(session.pageTextPercent, 125)

        session.enqueueLoad(com)
        let otherHost = await waitUntil {
            session.webView?.isLoading == false
                && session.webView?.url == com
                && abs((session.webView?.pageZoom ?? 0) - 1) < 0.001
        }
        XCTAssertTrue(otherHost, "example.com picked up example.org zoom=\(session.webView?.pageZoom ?? -1)")
        XCTAssertEqual(session.pageTextPercent, 100)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: BrowserProfile.personalID, host: "example.com", defaults: defaults), 100)
        let otherProfile = UUID()
        XCTAssertEqual(BrowserPageTextSize.displayPercent(url: org, profileID: otherProfile, defaults: defaults), 100)

        session.enqueueLoad(org)
        let returned = await waitUntil {
            session.webView?.isLoading == false
                && session.webView?.url == org
                && abs((session.webView?.pageZoom ?? 0) - 1.25) < 0.001
        }
        XCTAssertTrue(returned, "example.org did not restore 125% zoom=\(session.webView?.pageZoom ?? -1)")

        let privateSession = openSimulated(
            org,
            documents: documents,
            defaults: defaults,
            context: BrowsingContext(mode: .privateBrowsing)
        )
        let privateLoaded = await waitUntil {
            privateSession.webView?.isLoading == false
                && privateSession.webView?.url == org
                && abs((privateSession.webView?.pageZoom ?? 0) - 1) < 0.001
        }
        XCTAssertTrue(privateLoaded, "private window read stored zoom=\(privateSession.webView?.pageZoom ?? -1)")
        XCTAssertEqual(privateSession.pageTextPercent, 100)
        privateSession.setPageTextPercent(200)
        XCTAssertEqual(privateSession.pageTextPercent, 200)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: BrowserProfile.personalID, host: "example.org", defaults: defaults), 125)
        privateSession.reload()
        let privateReloaded = await waitUntil {
            privateSession.webView?.isLoading == false
                && privateSession.webView?.url == org
                && abs((privateSession.webView?.pageZoom ?? 0) - 1) < 0.001
                && privateSession.pageTextPercent == 100
        }
        XCTAssertTrue(privateReloaded, "private reload kept zoom=\(privateSession.webView?.pageZoom ?? -1) percent=\(privateSession.pageTextPercent)")
        XCTAssertEqual(BrowserPageTextSize.load(profileID: BrowserProfile.personalID, host: "example.org", defaults: defaults), 125)
    }

    func testReaderSettingsStayOnTheProfileAndTitlesAreEscaped() throws {
        let suite = "rain-reader-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let personal = BrowserProfile.personalID
        let work = UUID()
        let settings = BrowserReaderSettings(font: .charter, theme: .sepia, scale: 1.3)
        settings.save(profileID: personal, defaults: defaults)
        XCTAssertEqual(BrowserReaderSettings.load(profileID: personal, defaults: defaults), settings)
        XCTAssertEqual(BrowserReaderSettings.load(profileID: work, defaults: defaults), BrowserReaderSettings())

        let article = ReaderArticle(
            url: URL(string: "https://example.org/story")!,
            title: "<script>bad</script>",
            byline: "A & B",
            html: "<p>Safe</p>"
        )
        let document = article.document(settings: settings, dark: true)
        XCTAssertTrue(document.contains("&lt;script&gt;bad&lt;/script&gt;"))
        XCTAssertFalse(document.contains("<script>"))
        XCTAssertTrue(document.contains("A &amp; B"))
        XCTAssertTrue(document.contains("default-src 'none'"))
        XCTAssertTrue(document.contains("#f4ecd8"))
        XCTAssertTrue(document.contains("--reader-size: 26.00px"))
        XCTAssertTrue(document.contains("Charter, Georgia, serif"))

        let session = BrowserSession(
            browsingContext: BrowsingContext(mode: .privateBrowsing),
            rulesLoader: { _ in [] },
            readerDefaults: defaults
        )
        sessions.append(session)
        XCTAssertEqual(session.readerSettings, settings)
        let edited = BrowserReaderSettings(font: .georgia, theme: .black, scale: 1.5)
        session.updateReaderSettings(edited)
        XCTAssertEqual(session.readerSettings, edited)
        XCTAssertEqual(BrowserReaderSettings.load(profileID: personal, defaults: defaults), settings)
    }

    func testBlockedImageIsNeverRequestedInNormalOrPrivateReader() async throws {
        executionTimeAllowance = 180
        let list = try await compileBlockList(named: "rain.reader.blocked-image", pattern: "blocked.png")
        let server = try ReaderFixtureServer(documentHTML: "pending")
        defer { server.stop() }
        let imageURL = "http://127.0.0.1:\(server.port)/blocked.png"
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/article"))
        server.setPages(documentHTML: Self.readerPage(image: imageURL, link: nil))
        enableShields(on: "127.0.0.1", context: nil)

        let normal = openLive(page, rules: [list])
        host(normal)
        try await assertBlockedImageStaysUnrequested(normal, server: server)

        let context = BrowsingContext(mode: .privateBrowsing)
        enableShields(on: "127.0.0.1", context: context)
        let privateSession = openLive(page, rules: [list], context: context)
        host(privateSession)
        try await assertBlockedImageStaysUnrequested(privateSession, server: server)

        let fallback = ReaderViewController(contentRules: .blockingUnavailable)
        fallback.loadViewIfNeeded()
        fallback.render(
            article: ReaderArticle(
                url: page,
                title: "Reading",
                byline: "",
                html: "<p id=\"mark\">careful reader</p><img src=\"http://127.0.0.1:\(server.port)/fallback.png\" alt=\"tracked\">"
            ),
            settings: BrowserReaderSettings()
        )
        let text = await waitForScript(
            fallback.webView,
            "document.getElementById('mark') ? document.getElementById('mark').textContent : ''",
            containing: "careful reader"
        )
        XCTAssertTrue(text.contains("careful reader"), "fallback document did not render")
        try await Task.sleep(nanoseconds: 400_000_000)
        let body = await evalString(fallback.webView, "document.body.innerHTML") ?? ""
        XCTAssertFalse(body.contains("fallback.png"), "remote image stayed in the document when rules were missing")
        XCTAssertEqual(server.count("/fallback.png"), 0)
        fallback.detach()
    }

    func testAppearanceChangeUsesThePublishedBlockListInNormalAndPrivateReader() async throws {
        executionTimeAllowance = 180
        let server = try ReaderFixtureServer(documentHTML: "pending")
        defer { server.stop() }
        server.setHeaderLines(["Content-Security-Policy: img-src 'none'"])
        let imageURL = "http://127.0.0.1:\(server.port)/fresh.png"
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/article"))
        server.setPages(documentHTML: Self.readerPage(image: imageURL, link: nil, blocksPageImages: true))

        try await assertPublishedRulesBlockFreshImage(server: server, page: page, context: nil)
        RuleListStore.shared.resetForTesting()
        LiveContentRules.shared.clearPublishedGeneration()
        let context = BrowsingContext(mode: .privateBrowsing)
        try await assertPublishedRulesBlockFreshImage(server: server, page: page, context: context)
        XCTAssertEqual(server.count("/fresh.png"), 0)
    }

    func testDelayedReaderExtractionNeverShowsThePreviousArticle() async throws {
        executionTimeAllowance = 120
        let articleURL = try XCTUnwrap(URL(string: "https://example.org/article"))
        let nextURL = try XCTUnwrap(URL(string: "https://example.org/notes"))
        let documents = [
            Self.documentKey(articleURL): Data(Self.articleHTML.utf8),
            Self.documentKey(nextURL): Data(Self.notesHTML.utf8),
        ]
        let session = openSimulated(articleURL, documents: documents)
        let ready = await waitUntil {
            session.readerAvailability.isReaderable && session.webView?.isLoading == false && session.webView?.url == articleURL
        }
        XCTAssertTrue(ready, "article fixture was not ready")
        let gate = AsyncGate()
        session.reader.beforeShowForTesting = { await gate.wait() }
        let document = session.reader.documentGeneration
        session.showReader()
        let waiting = await waitUntil { gate.arrivals >= 1 }
        XCTAssertTrue(waiting, "extract task did not start")
        session.enqueueLoad(nextURL)
        let reset = await waitUntil { session.reader.documentGeneration != document }
        XCTAssertTrue(
            reset,
            "navigation did not reset the reader url=\(session.webView?.url?.absoluteString ?? "") provisional=\(session.runtime?.isMainFrameProvisional == true)"
        )
        gate.resume()
        let settled = await waitUntil {
            session.webView?.isLoading == false && session.webView?.url == nextURL && !session.reader.isPreparing
        }
        XCTAssertTrue(settled, "next page did not commit url=\(session.webView?.url?.absoluteString ?? "")")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(session.reader.article)
        XCTAssertFalse(session.readerAvailability.isShowing)
        session.reader.beforeShowForTesting = nil
    }

    func testUnloadAndPinnedResetDismissTheReader() async throws {
        executionTimeAllowance = 120
        let away = try XCTUnwrap(URL(string: "https://example.org/article"))
        let pinned = try XCTUnwrap(URL(string: "https://example.org/pinned"))
        let documents = [
            Self.documentKey(away): Data(Self.articleHTML.utf8),
            Self.documentKey(pinned): Data(Self.plainHTML("pinned").utf8),
        ]
        let session = openSimulated(away, documents: documents)
        host(session)
        let ready = await waitUntil {
            session.readerAvailability.isReaderable && session.webView?.isLoading == false
        }
        XCTAssertTrue(ready, "pinned fixture was not readerable")
        session.showReader()
        let shown = await waitUntil {
            session.reader.article != nil && ReaderPresenter.shared.isPresenting(session.id)
        }
        XCTAssertTrue(shown, "reader overlay was not presented")
        let tab = BrowserTab(session: session, pinnedURL: pinned)
        tab.unloadToPinnedAddress()
        XCTAssertNil(session.runtime)
        XCTAssertNil(session.reader.article)
        XCTAssertFalse(session.reader.isPreparing)
        XCTAssertFalse(session.readerAvailability.isShowing)
        XCTAssertFalse(ReaderPresenter.shared.isPresenting(session.id))
        XCTAssertEqual(session.restoreURL, pinned)
        XCTAssertNil(session.committedURL)

        let held = openSimulated(away, documents: documents)
        host(held)
        let heldReady = await waitUntil {
            held.readerAvailability.isReaderable && held.webView?.isLoading == false
        }
        XCTAssertTrue(heldReady, "unload fixture was not readerable")
        let gate = AsyncGate()
        held.reader.beforeShowForTesting = { await gate.wait() }
        held.showReader()
        let waiting = await waitUntil { gate.arrivals >= 1 }
        XCTAssertTrue(waiting, "extract task did not start before unload")
        held.unload(resumingAt: away)
        XCTAssertNil(held.runtime)
        XCTAssertNil(held.reader.article)
        XCTAssertFalse(ReaderPresenter.shared.isPresenting(held.id))
        gate.resume()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertNil(held.reader.article)
        XCTAssertFalse(held.reader.isPreparing)
        XCTAssertFalse(held.readerAvailability.isShowing)
        held.reader.beforeShowForTesting = nil
    }

    func testOpeningReaderInAnotherWindowKeepsTheFirstWindowUsable() async throws {
        executionTimeAllowance = 120
        let firstURL = try XCTUnwrap(URL(string: "https://example.org/article"))
        let secondURL = try XCTUnwrap(URL(string: "https://example.com/article"))
        let documents = [
            Self.documentKey(firstURL): Data(Self.articleHTML.utf8),
            Self.documentKey(secondURL): Data(Self.articleHTML.utf8),
        ]
        let first = openSimulated(firstURL, documents: documents)
        let second = openSimulated(secondURL, documents: documents)
        let windowA = host(first)
        host(second)
        let ready = await waitUntil {
            first.readerAvailability.isReaderable
                && second.readerAvailability.isReaderable
                && first.webView?.isLoading == false
                && second.webView?.isLoading == false
        }
        XCTAssertTrue(ready, "both windows were not readerable")
        first.showReader()
        let firstShown = await waitUntil {
            first.reader.article != nil && ReaderPresenter.shared.isPresenting(first.id)
        }
        XCTAssertTrue(firstShown, "reader did not open in A")
        let overlayA = ReaderPresenter.shared.overlayWindow(for: first.id)
        XCTAssertNotNil(overlayA)
        XCTAssertTrue(windowA.childWindows?.contains { $0 === overlayA } == true)
        XCTAssertEqual(menuTitle(for: first), "Hide Reader")

        second.showReader()
        let secondShown = await waitUntil {
            second.reader.article != nil && ReaderPresenter.shared.isPresenting(second.id)
        }
        XCTAssertTrue(secondShown, "reader did not open in B")
        XCTAssertTrue(ReaderPresenter.shared.isPresenting(first.id))
        XCTAssertTrue(windowA.childWindows?.contains { $0 === overlayA } == true)
        XCTAssertNotEqual(
            ReaderPresenter.shared.overlayWindow(for: first.id),
            ReaderPresenter.shared.overlayWindow(for: second.id)
        )
        XCTAssertEqual(menuTitle(for: first), "Hide Reader")
        XCTAssertEqual(menuTitle(for: second), "Hide Reader")

        first.hideReader()
        XCTAssertFalse(ReaderPresenter.shared.isPresenting(first.id))
        XCTAssertNil(first.reader.article)
        XCTAssertEqual(menuTitle(for: first), "Show Reader")
        XCTAssertTrue(ReaderPresenter.shared.isPresenting(second.id))

        first.showReader()
        let reopened = await waitUntil {
            first.reader.article != nil && ReaderPresenter.shared.isPresenting(first.id)
        }
        XCTAssertTrue(reopened, "reader in A did not reopen")
        XCTAssertEqual(menuTitle(for: first), "Hide Reader")
        XCTAssertTrue(ReaderPresenter.shared.isPresenting(second.id))
        XCTAssertEqual(menuTitle(for: second), "Hide Reader")
    }

    func testZoomDuringDeferredNavigationWritesNothingToTheWrongSite() async throws {
        executionTimeAllowance = 120
        let suite = "rain-page-zoom-deferred-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = try ReaderFixtureServer(documentHTML: Self.plainHTML("alpha"))
        defer { server.stop() }
        server.setPages(documentHTML: Self.plainHTML("alpha"), pages: ["/next": Self.plainHTML("beta")])
        let alpha = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/page"))
        let beta = try XCTUnwrap(URL(string: "http://localhost:\(server.port)/next"))
        let profile = BrowserProfile.personalID
        BrowserPageTextSize.save(110, profileID: profile, host: "127.0.0.1", defaults: defaults)
        BrowserPageTextSize.save(180, profileID: profile, host: "localhost", defaults: defaults)
        let session = openLive(alpha, rules: [], defaults: defaults)
        let loaded = await waitUntil {
            session.webView?.isLoading == false
                && session.webView?.url?.host == "127.0.0.1"
                && session.pageTextPercent == 110
        }
        XCTAssertTrue(loaded, "alpha did not commit percent=\(session.pageTextPercent) url=\(session.webView?.url?.absoluteString ?? "")")
        server.hold("/next")
        session.enqueueLoad(beta)
        let pending = await waitUntil { session.runtime?.isMainFrameProvisional == true }
        XCTAssertTrue(
            pending,
            "navigation did not stay provisional url=\(session.webView?.url?.absoluteString ?? "") provisional=\(session.runtime?.isMainFrameProvisional == true)"
        )
        XCTAssertFalse(session.canAdjustPageZoom)
        session.zoomIn()
        session.setPageTextPercent(250)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: profile, host: "127.0.0.1", defaults: defaults), 110)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: profile, host: "localhost", defaults: defaults), 180)
        server.releaseHold("/next")
        let committed = await waitUntil {
            session.runtime?.isMainFrameProvisional != true
                && session.webView?.url?.host == "localhost"
                && session.pageTextPercent == 180
        }
        XCTAssertTrue(
            committed,
            "beta did not restore its stored zoom percent=\(session.pageTextPercent) url=\(session.webView?.url?.absoluteString ?? "")"
        )
        XCTAssertEqual(BrowserPageTextSize.load(profileID: profile, host: "127.0.0.1", defaults: defaults), 110)
        session.zoomIn()
        XCTAssertEqual(session.pageTextPercent, 190)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: profile, host: "localhost", defaults: defaults), 190)
        XCTAssertEqual(BrowserPageTextSize.load(profileID: profile, host: "127.0.0.1", defaults: defaults), 110)
    }

    func testReaderLinkClickNavigatesTheOriginatingTabAndCancelsForbiddenSchemes() async throws {
        executionTimeAllowance = 180
        let server = try ReaderFixtureServer(documentHTML: "pending")
        defer { server.stop() }
        let next = "http://127.0.0.1:\(server.port)/next"
        let article = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/article"))
        server.setPages(
            documentHTML: Self.readerPage(image: nil, link: next),
            pages: ["/next": Self.plainHTML("next")]
        )
        let session = openLive(article, rules: [])
        host(session)
        let ready = await waitUntil {
            session.readerAvailability.isReaderable && session.webView?.isLoading == false && session.webView?.url == article
        }
        XCTAssertTrue(ready, "article fixture was not readerable")
        session.showReader()
        let readerView = try await waitForReaderWebView(session)
        let linked = await waitForScript(
            readerView,
            "document.querySelector('a[href*=\"/next\"]') ? 'yes' : 'no'",
            containing: "yes"
        )
        XCTAssertEqual(linked, "yes", "extracted article did not keep the fixture link")
        let idle = await waitUntil { !readerView.isLoading }
        XCTAssertTrue(idle, "reader document was still loading")
        let controller = try XCTUnwrap(ReaderPresenter.shared.readerViewController(for: session.id))
        // WebKit drops javascript: before the navigation delegate when page script is off.
        // Deliver the action to that same delegate; a file: load below is a real web-view navigation.
        let javaScriptURL = try XCTUnwrap(URL(string: "javascript:alert(1)"))
        let javaScriptAction = FixedNavigationAction(url: javaScriptURL, type: .linkActivated)
        var javaScriptPolicy: WKNavigationActionPolicy?
        controller.webView(readerView, decidePolicyFor: javaScriptAction) { javaScriptPolicy = $0 }
        XCTAssertEqual(javaScriptPolicy, .cancel)
        readerView.load(URLRequest(url: URL(string: "file:///tmp/rain-reader-forbidden")!))
        let cancelledFile = await waitUntil {
            controller.decidedNavigations.contains { $0.url.hasPrefix("file:") && $0.action == "cancel" }
        }
        let decisions = controller.decidedNavigations.map { "\($0.action) \($0.url)" }.joined(separator: " | ")
        XCTAssertTrue(
            controller.decidedNavigations.contains { $0.url.hasPrefix("javascript:") && $0.action == "cancel" },
            "javascript: was not cancelled decisions=\(decisions)"
        )
        XCTAssertTrue(cancelledFile, "file: was not cancelled decisions=\(decisions)")
        XCTAssertEqual(session.webView?.url, article, "forbidden navigation changed the tab decisions=\(decisions)")
        XCTAssertNotNil(session.reader.article)
        XCTAssertTrue(ReaderPresenter.shared.isPresenting(session.id))

        let clickedNext = await evalString(readerView, "document.querySelector('a[href*=\"/next\"]').click(); 'clicked'")
        XCTAssertEqual(clickedNext, "clicked")
        let moved = await waitUntil {
            session.webView?.url?.path == "/next"
                && session.reader.article == nil
                && !ReaderPresenter.shared.isPresenting(session.id)
        }
        XCTAssertTrue(
            moved,
            "originating tab did not open the link url=\(session.webView?.url?.absoluteString ?? "") showing=\(session.readerAvailability.isShowing)"
        )
        XCTAssertTrue(controller.decidedNavigations.contains { $0.url.contains("/next") && $0.action == "open" })
    }

    func testReaderViewDisablesScriptAndUsesANonpersistentStore() async {
        executionTimeAllowance = 60
        let controller = ReaderViewController()
        controller.loadViewIfNeeded()
        XCTAssertFalse(controller.webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(controller.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(controller.webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically)
        var opened: [URL] = []
        controller.onOpenLink = { opened.append($0) }
        let article = ReaderArticle(
            url: URL(string: "https://reader.example/article")!,
            title: "Reading",
            byline: "",
            html: "<p id=\"mark\">careful reader</p>"
        )
        controller.render(article: article, settings: BrowserReaderSettings())
        var text = ""
        let attempts = Int(12 / 0.05)
        for _ in 0..<attempts {
            text = await evalString(controller.webView, "document.getElementById('mark') ? document.getElementById('mark').textContent : ''") ?? ""
            if text.contains("careful reader") { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(text.contains("careful reader"), "reader document did not stay in the reader opened=\(opened) text=\(text)")
        XCTAssertTrue(opened.isEmpty)
        controller.detach()
    }

    private func openSimulated(
        _ url: URL,
        documents: [String: Data],
        defaults: UserDefaults = UserDefaults(suiteName: "rain-reader-unused")!,
        context: BrowsingContext? = nil
    ) -> BrowserSession {
        let session = BrowserSession(
            committedURL: url,
            browsingContext: context ?? BrowsingContext(mode: .normal),
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                configuration.websiteDataStore = .nonPersistent()
                let view = SimulatedWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                view.documents = documents
                return view
            },
            pageTextDefaults: defaults,
            readerDefaults: defaults
        )
        sessions.append(session)
        session.activate()
        // The sanitization fixture raises an alert from its broken image's onerror.
        // Answer through the dialog seam so a hosted fixture cannot wait on a sheet.
        session.runtime?.pageDialogs.presenter = ReaderFixtureDialogPresenter()
        return session
    }

    private func waitUntil(timeoutSeconds: Double = 12, _ predicate: () -> Bool) async -> Bool {
        let attempts = Int(timeoutSeconds / 0.05)
        for _ in 0..<attempts {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return predicate()
    }

    private func evalString(_ webView: WKWebView, _ script: String) async -> String? {
        let value = try? await webView.evaluateJavaScript(script)
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private func openLive(
        _ url: URL,
        rules: [WKContentRuleList],
        defaults: UserDefaults = UserDefaults(suiteName: "rain-reader-unused")!,
        context: BrowsingContext? = nil
    ) -> BrowserSession {
        let session = BrowserSession(
            committedURL: url,
            browsingContext: context ?? BrowsingContext(mode: .normal),
            rulesLoader: { _ in rules },
            webViewFactory: { configuration in
                configuration.websiteDataStore = .nonPersistent()
                return WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
            },
            pageTextDefaults: defaults,
            readerDefaults: defaults
        )
        sessions.append(session)
        session.activate()
        return session
    }

    @discardableResult
    private func host(_ session: BrowserSession) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 900, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.webView
        window.orderFront(nil)
        windows.append(window)
        return window
    }

    private func enableShields(on host: String, context: BrowsingContext?) {
        var settings = SiteShieldSettings.defaults(for: host)
        settings.shieldsEnabled = true
        SiteShields.setShields(settings, forHost: host, context: context)
    }

    private func assertPublishedRulesBlockFreshImage(
        server: ReaderFixtureServer,
        page: URL,
        context: BrowsingContext?
    ) async throws {
        enableShields(on: "127.0.0.1", context: context)
        let session = openLive(page, rules: [], context: context)
        host(session)
        let ready = await waitUntil {
            session.readerAvailability.isReaderable && session.webView?.isLoading == false && session.webView?.url == page
        }
        XCTAssertTrue(ready, "fresh-image page was not readerable url=\(session.webView?.url?.absoluteString ?? "")")
        XCTAssertEqual(server.count("/fresh.png"), 0, "the page requested the image before Reader opened")
        session.showReader()
        let readerView = try await waitForReaderWebView(session)
        let opened = await waitForScript(
            readerView,
            "document.body && document.body.innerText.length > 40 ? 'yes' : 'no'",
            containing: "yes"
        )
        XCTAssertEqual(opened, "yes", "reader document did not render")
        let before = await evalString(readerView, "document.body.innerHTML") ?? ""
        XCTAssertFalse(before.contains("fresh.png"), "reader included the image before the blocking generation was attached")
        XCTAssertEqual(server.count("/fresh.png"), 0, "reader requested the image before the blocking generation")

        try await publishBlockList(named: "rain.reader.fresh-\(UUID().uuidString)", pattern: "fresh.png")
        var settings = session.readerSettings
        settings.theme = settings.theme == .sepia ? .gray : .sepia
        session.updateReaderSettings(settings)
        let src = await waitForScript(
            readerView,
            "document.querySelector('img') ? document.querySelector('img').getAttribute('src') : ''",
            containing: "fresh.png"
        )
        XCTAssertTrue(src.contains("fresh.png"), "appearance rerender stripped the image instead of attaching the published rules src=\(src)")
        var seen: [Int] = []
        for _ in 0..<10 {
            seen.append(server.count("/fresh.png"))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertEqual(seen, Array(repeating: 0, count: seen.count), "uncached image was requested counts=\(seen)")
    }

    private func publishBlockList(named identifier: String, pattern: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rain-reader-rules-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        ruleDirectories.append(directory)
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        ContentRuleListIO.storeOverride = store
        defer { ContentRuleListIO.storeOverride = nil }
        let json = #"[{"trigger":{"url-filter":"\#(pattern)"},"action":{"type":"block"}}]"#
        try await ContentRuleListIO.compile(identifier: identifier, json: json)
        let reloaded = await RuleListStore.shared.reload(standard: [identifier], aggressive: [])
        XCTAssertTrue(reloaded, "rule generation did not reload")
        LiveContentRules.shared.replace(RuleListStore.shared.lists)
    }

    private func compileBlockList(named identifier: String, pattern: String) async throws -> WKContentRuleList {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "rain-reader-rules-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        ruleDirectories.append(directory)
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        ContentRuleListIO.storeOverride = store
        let json = #"[{"trigger":{"url-filter":"\#(pattern)"},"action":{"type":"block"}}]"#
        try await ContentRuleListIO.compile(identifier: identifier, json: json)
        let lookedUp = await ContentRuleListIO.lookUp(identifier: identifier)
        let list = try XCTUnwrap(lookedUp)
        ContentRuleListIO.storeOverride = nil
        return list
    }

    private func assertBlockedImageStaysUnrequested(_ session: BrowserSession, server: ReaderFixtureServer) async throws {
        let ready = await waitUntil {
            session.readerAvailability.isReaderable && session.webView?.isLoading == false
        }
        XCTAssertTrue(ready, "blocked-image page was not readerable url=\(session.webView?.url?.absoluteString ?? "")")
        XCTAssertEqual(server.count("/blocked.png"), 0, "the page requested the blocked image before Reader opened")
        session.showReader()
        let readerView = try await waitForReaderWebView(session)
        let src = await waitForScript(
            readerView,
            "document.querySelector('img') ? document.querySelector('img').getAttribute('src') : ''",
            containing: "blocked.png"
        )
        XCTAssertTrue(src.contains("blocked.png"), "reader stripped the image instead of attaching rules src=\(src)")
        var seen: [Int] = []
        for _ in 0..<10 {
            seen.append(server.count("/blocked.png"))
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertEqual(seen, Array(repeating: 0, count: seen.count), "blocked image was requested counts=\(seen)")
    }

    private func waitForReaderWebView(_ session: BrowserSession) async throws -> WKWebView {
        let appeared = await waitUntil {
            session.reader.article != nil && ReaderPresenter.shared.readerWebView(for: session.id) != nil
        }
        XCTAssertTrue(appeared, "reader web view was not presented article=\(session.reader.article != nil)")
        return try XCTUnwrap(ReaderPresenter.shared.readerWebView(for: session.id))
    }

    private func waitForScript(_ webView: WKWebView, _ script: String, containing needle: String) async -> String {
        var latest = ""
        for _ in 0..<160 {
            latest = await evalString(webView, script) ?? ""
            if latest.contains(needle) { return latest }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return latest
    }

    private func menuTitle(for session: BrowserSession) -> String {
        let menu = NSMenu()
        ReaderMenu.shared.install(into: menu)
        let item = menu.items[0]
        ReaderMenu.sessionForTesting = session
        _ = ReaderMenu.shared.validateUserInterfaceItem(item)
        return item.title
    }

    private static func documentKey(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }

    private static let paragraph = String(
        repeating: "A careful reader can focus on this long article, with useful explanations and a clear subject. ",
        count: 10
    )

    private static let articleHTML = """
    <!doctype html><html><head><meta charset="utf-8"><title>Reading &amp; Rain</title></head><body>
    <nav id="original-navigation">Navigation</nav>
    <article><h1>Reading &amp; Rain</h1><p>\(paragraph)</p><p>\(paragraph)</p>
    <script>window.__rainReaderInjected = true</script>
    <a href="javascript:alert(1)" onclick="alert(1)">Unsafe action</a>
    <img src="data:image/png;base64,AAAA" onerror="alert(1)">
    </article></body></html>
    """

    private static let notesHTML = """
    <!doctype html><html><head><meta charset="utf-8"><title>Index</title></head><body>
    <nav>Home</nav><p>Short.</p>
    </body></html>
    """

    private static func plainHTML(_ title: String) -> String {
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>\(title)</title></head><body><p>\(title)</p></body></html>"
    }

    private static func readerPage(image: String?, link: String?, blocksPageImages: Bool = false) -> String {
        let imageHTML = image.map { "<figure><img src=\"\($0)\" alt=\"tracked\"></figure>" } ?? ""
        let linkHTML = link.map { "<p><a href=\"\($0)\">Continue reading the full story</a></p>" } ?? ""
        let pagePolicy = blocksPageImages
            ? "<meta http-equiv=\"Content-Security-Policy\" content=\"img-src 'none'\">"
            : ""
        return """
        <!doctype html><html><head><meta charset="utf-8">\(pagePolicy)<title>Reading &amp; Rain</title></head><body>
        <article><h1>Reading &amp; Rain</h1>
        <p>\(paragraph)</p>
        \(imageHTML)
        \(linkHTML)
        <p>\(paragraph)</p>
        </article></body></html>
        """
    }

}

/// A navigation action whose URL the Reader delegate can decide. WebKit does not build one for `javascript:`.
@MainActor
private final class FixedNavigationAction: WKNavigationAction {
    private let storedRequest: URLRequest
    private let storedType: WKNavigationType

    init(url: URL, type: WKNavigationType) {
        storedRequest = URLRequest(url: url)
        storedType = type
        super.init()
    }

    override var request: URLRequest { storedRequest }
    override var navigationType: WKNavigationType { storedType }
}

@MainActor
private final class ReaderFixtureDialogPresenter: PageDialogPresenting {
    func present(_ request: PageDialogRequest, in window: NSWindow,
                 answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
        answer(PageDialogResponse())
        return {}
    }
}

@MainActor
private final class SimulatedWebView: WKWebView {
    var documents: [String: Data] = [:]
    private var simulating = false

    override func load(_ request: URLRequest) -> WKNavigation? {
        guard !simulating, let url = request.url, let data = documents[Self.key(url)] else {
            return super.load(request)
        }
        simulating = true
        defer { simulating = false }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/html; charset=utf-8"]
        ) else {
            return super.load(request)
        }
        return loadSimulatedRequest(request, response: response, responseData: data)
    }

    override func reload() -> WKNavigation? {
        guard let url = self.url, documents[Self.key(url)] != nil else { return super.reload() }
        return load(URLRequest(url: url))
    }

    private static func key(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
}

/// Pauses the Reader extract task until the test has started the next navigation.
private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrived = 0

    var arrivals: Int {
        lock.lock()
        defer { lock.unlock() }
        return arrived
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            arrived += 1
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume()
        }
    }
}

/// Loopback fixture with a request counter. A held path accepts the connection and delays the response.
private final class ReaderFixtureServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var documentHTML: String
    private var pages: [String: String] = [:]
    private var counts: [String: Int] = [:]
    private var heldPaths: Set<String> = []
    private var headerLines: [String] = []
    private var stopped = false

    init(documentHTML: String) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 32) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EPERM)
        }
        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        self.fd = fd
        self.documentHTML = documentHTML
        port = UInt16(bigEndian: boundAddress.sin_port)
        Thread { [weak self] in self?.serve() }.start()
    }

    func setPages(documentHTML: String, pages: [String: String] = [:]) {
        lock.lock()
        self.documentHTML = documentHTML
        self.pages = pages
        lock.unlock()
    }

    func setHeaderLines(_ lines: [String]) {
        lock.lock()
        headerLines = lines
        lock.unlock()
    }

    func hold(_ path: String) {
        lock.lock()
        heldPaths.insert(path)
        lock.unlock()
    }

    func releaseHold(_ path: String) {
        lock.lock()
        heldPaths.remove(path)
        lock.unlock()
    }

    func count(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[path] ?? 0
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if already { return }
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }

    private func serve() {
        while true {
            lock.lock()
            let done = stopped
            lock.unlock()
            if done { return }
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            Thread { [weak self] in self?.handle(client) }.start()
        }
    }

    private func handle(_ client: Int32) {
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        let request = readRequest(client)
        let path = requestPath(request)
        lock.lock()
        counts[path, default: 0] += 1
        let html = documentHTML
        let extra = pages
        let paused = heldPaths.contains(path)
        let headers = headerLines
        lock.unlock()
        if paused {
            while true {
                lock.lock()
                let keep = heldPaths.contains(path) && !stopped
                lock.unlock()
                if !keep { break }
                usleep(20_000)
            }
            lock.lock()
            let done = stopped
            lock.unlock()
            if done {
                close(client)
                return
            }
        }
        let body = extra[path] ?? html
        let type = path.hasSuffix(".png") ? "image/png" : "text/html; charset=utf-8"
        send(client, http(type: type, body: body, headers: headers))
        close(client)
    }

    private func readRequest(_ client: Int32) -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count < 8192 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
            if data.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func requestPath(_ request: String) -> String {
        guard let line = request.split(separator: "\r\n", maxSplits: 1).first else { return "/" }
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        let raw = String(parts[1])
        let path = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return path.isEmpty ? "/" : path
    }

    private func http(type: String, body: String, headers: [String]) -> String {
        let extra = headers.map { "\($0)\r\n" }.joined()
        return "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\n\(extra)Connection: close\r\n\r\n\(body)"
    }

    private func send(_ client: Int32, _ text: String) {
        text.withCString { pointer in
            var offset = 0
            let total = strlen(pointer)
            while offset < total {
                let wrote = write(client, pointer.advanced(by: offset), total - offset)
                if wrote <= 0 { return }
                offset += wrote
            }
        }
    }
}
