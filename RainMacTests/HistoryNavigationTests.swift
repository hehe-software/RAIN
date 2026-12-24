// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit
import XCTest
@testable import RainMac

/// History events asserted through `BrowserSession` callbacks. Delegate calls go through the
/// session-owned `BrowserRuntime`. The web view never loads a network URL.
@MainActor
final class HistoryNavigationTests: XCTestCase {
    private var owned: [BrowserSession] = []
    /// Separate standard web views that mint real `WKNavigation` tokens. Kept alive for the
    /// whole test so those tokens outlive the assertions, then stopped in `tearDown`.
    private var navigationTokenMakers: [WKWebView] = []

    override func tearDown() {
        for maker in navigationTokenMakers {
            maker.stopLoading()
        }
        navigationTokenMakers.removeAll()
        for session in owned {
            session.close()
        }
        owned.removeAll()
        super.tearDown()
    }

    func testRestoreActivationAndMetadataDoNotInventVisits() async throws {
        let restored = URL(string: "https://restored.example.invalid/page")!
        let moved = URL(string: "https://moved.example.invalid/page")!
        let log = HistoryLog()
        let session = makeSession(committedURL: restored, log: log)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)

        let beforeNavigation = log.snapshot()
        webView.scriptedURL = restored
        webView.scriptedTitle = "Stale title"
        session.noteCommitted()
        session.noteFinished()
        let afterMetadata = log.snapshot()

        let first = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: first)
        runtime.webView(webView, didCommit: first)
        runtime.webView(webView, didCommit: first)
        let atCommit = log.snapshot()

        webView.scriptedTitle = "Restored page"
        runtime.webView(webView, didFinish: first)
        runtime.webView(webView, didFinish: first)
        let atFinish = log.snapshot()

        let reload = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: reload)
        runtime.webView(webView, didCommit: reload)
        let atReload = log.snapshot()

        webView.scriptedURL = moved
        webView.scriptedTitle = "Still the previous title"
        let movedNavigation = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: movedNavigation)
        runtime.webView(webView, didCommit: movedNavigation)
        runtime.webView(webView, didCommit: movedNavigation)
        let atMove = log.snapshot()

        let movedReload = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: movedReload)
        runtime.webView(webView, didCommit: movedReload)
        let atMovedReload = log.snapshot()

        XCTAssertTrue(beforeNavigation.commits.isEmpty)
        XCTAssertTrue(beforeNavigation.titles.isEmpty)
        XCTAssertTrue(beforeNavigation.urlChanges.isEmpty)
        XCTAssertTrue(afterMetadata.commits.isEmpty)
        XCTAssertTrue(afterMetadata.titles.isEmpty)
        XCTAssertTrue(afterMetadata.urlChanges.isEmpty)

        XCTAssertEqual(atCommit.commits.count, 1)
        XCTAssertEqual(atCommit.commits[0].url, restored)
        XCTAssertTrue(atCommit.titles.isEmpty)
        XCTAssertTrue(atCommit.urlChanges.isEmpty)

        XCTAssertEqual(atFinish.titles.count, 1)
        XCTAssertEqual(atFinish.titles[0].id, atCommit.commits[0].id)
        XCTAssertEqual(atFinish.titles[0].url, restored)
        XCTAssertEqual(atFinish.titles[0].title, "Restored page")
        XCTAssertEqual(atFinish.commits.count, 1)

        XCTAssertEqual(atReload.commits.map(\.url), [restored, restored])
        XCTAssertNotEqual(atReload.commits[0].id, atReload.commits[1].id)
        XCTAssertTrue(atReload.urlChanges.isEmpty)
        XCTAssertEqual(atReload.titles.count, 1)

        XCTAssertEqual(atMove.commits.map(\.url), [restored, restored, moved])
        XCTAssertNotEqual(atMove.commits[2].id, atReload.commits[1].id)
        XCTAssertEqual(atMove.urlChanges, [moved])
        XCTAssertEqual(atMove.commits.count, 3)

        XCTAssertEqual(atMovedReload.commits.map(\.url), [restored, restored, moved, moved])
        XCTAssertNotEqual(atMovedReload.commits[3].id, atMove.commits[2].id)
        XCTAssertEqual(atMovedReload.urlChanges, [moved])
        XCTAssertEqual(session.committedURL, moved)
    
        try stepNilCallbacksDoNotMatchOrInvalidateAnIdentifiedNavigation()
        try stepNilStartInvalidatesThePreviousHistoryToken()
        try stepCommittedURLIgnoresDraftsProvisionalFailuresAndNonHTTPCommits()
        try await stepLateTitlesAndRedirectsUpdateOnlyTheCommittedVisit()
}

    /// Regression: finish discarded the visit before late title KVO, and redirects could
    /// write the preceding document's title to the destination's history row.
    private func stepLateTitlesAndRedirectsUpdateOnlyTheCommittedVisit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-titles-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await controller.start()
        XCTAssertTrue(controller.isAvailable)

        let log = HistoryLog()
        let session = makeSession(log: log)
        let sessionID = UUID()
        session.onHistoryCommit = { id, url, _ in
            log.commits.append(HistoryCommit(id: id, url: url))
            controller.recordCommitted(
                sessionID: sessionID, navigationID: id, url: url,
                date: Date(timeIntervalSince1970: 100), privacy: .normal
            )
        }
        session.onHistoryTitle = { id, url, title in
            log.titles.append(HistoryTitle(id: id, url: url, title: title))
            controller.updateTitle(sessionID: sessionID, navigationID: id, url: url, title: title, privacy: .normal)
        }
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        let article = URL(string: "https://late.example.invalid/article?mode=read")!
        let articleVariant = URL(string: "https://late.example.invalid/article/?mode=read#section")!
        let first = try makeNavigation()
        webView.scriptedURL = article
        runtime.webView(webView, didStartProvisionalNavigation: first)
        runtime.webView(webView, didCommit: first)
        runtime.webView(webView, didFinish: first)
        let untitled = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(untitled.map(\.title), ["late.example.invalid"])

        // A post-load title and a fragment/slash change still update the original exact row.
        webView.scriptedURL = articleVariant
        webView.publishTitle("Late article title")
        runtime.webView(webView, didFinish: first)
        webView.publishTitle("Late article title")
        XCTAssertEqual(log.titles.map(\.title), ["Late article title"])
        let firstID = try XCTUnwrap(log.commits.first).id
        controller.updateTitle(
            sessionID: sessionID, navigationID: firstID, url: articleVariant,
            title: "Late article, revised", privacy: .normal
        )
        let named = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(named.map(\.url), [article])
        XCTAssertEqual(named.map(\.title), ["Late article, revised"])
        XCTAssertEqual(named.map(\.visitCount), [1])
        XCTAssertEqual(named.map(\.lastVisit), untitled.map(\.lastVisit))

        // A query or path change is a different page; a rejected observation must not
        // consume the title token, because a later observation can still match.
        for unrelated in ["https://late.example.invalid/article?mode=other", "https://late.example.invalid/other?mode=read"] {
            webView.scriptedURL = URL(string: unrelated)!
            webView.publishTitle("Unrelated page title")
        }
        XCTAssertEqual(log.titles.count, 1)
        webView.scriptedURL = articleVariant
        webView.publishTitle("Current article title")
        XCTAssertEqual(log.titles.last?.title, "Current article title")

        let redirect = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: redirect)
        let titlesBeforeReload = log.titles.count
        webView.publishTitle("Changed during reload")
        XCTAssertEqual(log.titles.count, titlesBeforeReload, "A new navigation must pause the preceding visit's titles")
        webView.scriptedURL = URL(string: "https://redirect.example.invalid/start")!
        webView.publishTitle("Current article title")
        webView.scriptedURL = URL(string: "https://redirect.example.invalid/hop")!
        webView.publishTitle("Current article title")
        let destination = URL(string: "https://destination.example.invalid/final/")!
        webView.scriptedURL = destination
        runtime.webView(webView, didCommit: redirect)
        runtime.webView(webView, didFinish: redirect)
        let afterRedirect = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(Set(afterRedirect.map(\.url)), Set([article, destination]))
        XCTAssertEqual(afterRedirect.first { $0.url == destination }?.title, "destination.example.invalid")
        XCTAssertEqual(log.titles.count, 2, "The preceding page's title must not name the redirect destination")

        // A title reset then a genuine new title may legitimately repeat the prior page's title.
        let titlesBeforeLateUpdates = log.titles.count
        webView.publishTitle(nil)
        webView.publishTitle("Current article title")
        let repeatedTitle = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(repeatedTitle.first { $0.url == destination }?.title, "Current article title")

        webView.scriptedURL = URL(string: "https://destination.example.invalid/final#heading")!
        webView.publishTitle("Redirect destination")
        runtime.webView(webView, didFinish: first)
        runtime.webView(webView, didFail: first, withError: cancelled)
        webView.publishTitle("Redirect destination, updated")
        webView.publishTitle("Redirect destination, over budget")
        XCTAssertEqual(log.titles.count - titlesBeforeLateUpdates, 3, "Only three distinct KVO titles may update one visit")
        let finished = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(log.commits.map(\.url), [article, destination])
        XCTAssertEqual(log.titles.suffix(2).map(\.id), [log.commits[1].id, log.commits[1].id])
        XCTAssertEqual(finished.first { $0.url == destination }?.title, "Redirect destination, updated")
        XCTAssertTrue(finished.allSatisfy { $0.visitCount == 1 })

        // KVO can exhaust its budget before finish; the finish title must still be published.
        let reload = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: reload)
        runtime.webView(webView, didCommit: reload)
        let titlesBeforeLoadingUpdates = log.titles.count
        for number in 1...4 {
            webView.publishTitle("Loading title \(number)")
        }
        XCTAssertEqual(log.titles.count - titlesBeforeLoadingUpdates, 3)
        webView.scriptedTitle = "Finished after title budget"
        runtime.webView(webView, didFinish: reload)
        XCTAssertEqual(log.titles.count - titlesBeforeLoadingUpdates, 4)
        XCTAssertEqual(log.titles.last?.title, "Finished after title budget")
        controller.forgetSession(sessionID)
        session.close()
    }

    func testSupersededNavigationCannotRecordTitleOrInvalidateSuccessor() throws {
        let url = URL(string: "https://same.example.invalid/page")!
        let log = HistoryLog()
        let session = makeSession(log: log)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        webView.scriptedURL = url

        let earlier = try makeNavigation()
        let current = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: earlier)
        XCTAssertTrue(session.isPageLoading)
        runtime.webView(webView, didStartProvisionalNavigation: current)
        XCTAssertTrue(session.isPageLoading)
        webView.scriptedTitle = "Title from the superseded navigation"
        runtime.webView(webView, didCommit: earlier)
        runtime.webView(webView, didFinish: earlier)
        XCTAssertTrue(session.isPageLoading, "A stale finish must not end the current load")
        runtime.webView(webView, didFail: earlier, withError: cancelled)
        XCTAssertTrue(session.isPageLoading, "A stale cancellation must not end the current load")
        runtime.webView(webView, didFailProvisionalNavigation: earlier, withError: cancelled)
        XCTAssertTrue(session.isPageLoading)
        let beforeCurrentCommit = log.snapshot()

        webView.scriptedTitle = "Title from the current navigation"
        runtime.webView(webView, didCommit: current)
        runtime.webView(webView, didFinish: current)
        XCTAssertFalse(session.isPageLoading)
        let afterCurrent = log.snapshot()

        let committed = try makeNavigation()
        let successor = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: committed)
        runtime.webView(webView, didCommit: committed)
        let committedVisit = log.snapshot().commits.last
        webView.scriptedTitle = "Stale title from the committed navigation"
        runtime.webView(webView, didStartProvisionalNavigation: successor)
        runtime.webView(webView, didFinish: committed)
        XCTAssertTrue(session.isPageLoading)
        runtime.webView(webView, didFail: committed, withError: cancelled)
        XCTAssertTrue(session.isPageLoading)
        let afterStaleFinish = log.snapshot()

        webView.scriptedTitle = "Live title"
        runtime.webView(webView, didCommit: successor)
        runtime.webView(webView, didFinish: successor)
        XCTAssertFalse(session.isPageLoading)
        let done = log.snapshot()

        XCTAssertTrue(beforeCurrentCommit.commits.isEmpty)
        XCTAssertTrue(beforeCurrentCommit.titles.isEmpty)
        XCTAssertEqual(afterCurrent.commits.map(\.url), [url])
        XCTAssertEqual(afterCurrent.titles.count, 1)
        XCTAssertEqual(afterCurrent.titles[0].id, afterCurrent.commits[0].id)
        XCTAssertEqual(afterCurrent.titles[0].url, url)
        XCTAssertEqual(afterCurrent.titles[0].title, "Title from the current navigation")

        let committedID = try XCTUnwrap(committedVisit).id
        XCTAssertEqual(afterStaleFinish.commits.map(\.id), [afterCurrent.commits[0].id, committedID])
        XCTAssertEqual(afterStaleFinish.titles.map(\.title), ["Title from the current navigation"])
        XCTAssertEqual(done.commits.map(\.url), [url, url, url])
        XCTAssertNotEqual(done.commits[1].id, done.commits[2].id)
        XCTAssertEqual(done.titles.map(\.title), ["Title from the current navigation", "Live title"])
        XCTAssertEqual(done.titles[1].id, done.commits[2].id)
        XCTAssertEqual(done.titles[1].url, url)
    
        try stepCloseAndTerminationPreventLateHistoryPublication()
}

    private func stepNilCallbacksDoNotMatchOrInvalidateAnIdentifiedNavigation() throws {
        
        let url = URL(string: "https://identified.example.invalid/page")!
        let log = HistoryLog()
        let session = makeSession(log: log)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        webView.scriptedURL = url
        webView.scriptedTitle = "Would be wrong"

        runtime.webView(webView, didStartProvisionalNavigation: nil)
        runtime.webView(webView, didCommit: nil)
        runtime.webView(webView, didFinish: nil)
        runtime.webView(webView, didFail: nil, withError: cancelled)
        runtime.webView(webView, didFailProvisionalNavigation: nil, withError: cancelled)
        runtime.webView(webView, didStartProvisionalNavigation: nil)
        runtime.webView(webView, didCommit: nil)
        let afterAnonymous = log.snapshot()

        let navigation = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: navigation)
        runtime.webView(webView, didCommit: nil)
        runtime.webView(webView, didFinish: nil)
        runtime.webView(webView, didFail: nil, withError: cancelled)
        runtime.webView(webView, didFailProvisionalNavigation: nil, withError: cancelled)
        let afterNilWhileActive = log.snapshot()

        webView.scriptedTitle = "Identified page"
        runtime.webView(webView, didCommit: navigation)
        runtime.webView(webView, didFinish: navigation)
        let done = log.snapshot()

        XCTAssertTrue(afterAnonymous.commits.isEmpty)
        XCTAssertTrue(afterAnonymous.titles.isEmpty)
        XCTAssertTrue(afterNilWhileActive.commits.isEmpty)
        XCTAssertTrue(afterNilWhileActive.titles.isEmpty)
        XCTAssertEqual(done.commits.map(\.url), [url])
        XCTAssertEqual(done.titles.count, 1)
        XCTAssertEqual(done.titles[0].id, done.commits[0].id)
        XCTAssertEqual(done.titles[0].url, url)
        XCTAssertEqual(done.titles[0].title, "Identified page")
    }

    private func stepNilStartInvalidatesThePreviousHistoryToken() throws {
        
        let url = URL(string: "https://cleared.example.invalid/page")!
        let log = HistoryLog()
        let session = makeSession(log: log)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        webView.scriptedURL = url
        webView.scriptedTitle = "Ready title that must not publish"

        let navigation = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: navigation)
        runtime.webView(webView, didCommit: navigation)
        let atCommit = log.snapshot()
        runtime.webView(webView, didStartProvisionalNavigation: nil)
        runtime.webView(webView, didFinish: navigation)
        runtime.webView(webView, didCommit: navigation)
        runtime.webView(webView, didFail: navigation, withError: cancelled)
        let afterNilStart = log.snapshot()

        XCTAssertEqual(atCommit.commits.map(\.url), [url])
        XCTAssertTrue(atCommit.titles.isEmpty)
        XCTAssertEqual(afterNilStart.commits.map(\.id), [atCommit.commits[0].id])
        XCTAssertTrue(afterNilStart.titles.isEmpty)
    }

    func testPrivateInvalidAndProvisionalFailureEmitNoHistory() throws {
        let page = URL(string: "https://private.example.invalid/page")!
        let privateLog = HistoryLog()
        let privateSession = makeSession(
            browsingContext: BrowsingContext(mode: .privateBrowsing),
            log: privateLog
        )
        privateSession.activate()
        let privateRuntime = try XCTUnwrap(privateSession.runtime)
        let privateView = try fixtureView(privateSession)
        privateView.scriptedURL = page
        privateView.scriptedTitle = "Private title"
        let privateNavigation = try makeNavigation()
        privateRuntime.webView(privateView, didStartProvisionalNavigation: privateNavigation)
        privateRuntime.webView(privateView, didCommit: privateNavigation)
        privateRuntime.webView(privateView, didFinish: privateNavigation)
        let privateResult = privateLog.snapshot()

        let rejected: [URL] = [
            URL(string: "about:blank")!,
            URL(string: "mailto:person@example.invalid")!,
            URL(string: "https://user:secret@locked.example.invalid/a")!,
            URL(string: "file:///tmp/rain-history.invalid")!,
        ]
        let rejectedLog = HistoryLog()
        let session = makeSession(log: rejectedLog)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        for url in rejected {
            webView.scriptedURL = url
            webView.scriptedTitle = "Rejected title"
            let navigation = try makeNavigation()
            runtime.webView(webView, didStartProvisionalNavigation: navigation)
            runtime.webView(webView, didCommit: navigation)
            runtime.webView(webView, didFinish: navigation)
        }

        let failedURL = URL(string: "https://failed.example.invalid/page")!
        webView.scriptedURL = failedURL
        webView.scriptedTitle = "Failed title"
        let failed = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: failed)
        runtime.webView(webView, didFailProvisionalNavigation: failed, withError: cancelled)
        runtime.webView(webView, didCommit: failed)
        runtime.webView(webView, didFinish: failed)
        let rejectedResult = rejectedLog.snapshot()

        XCTAssertTrue(privateResult.commits.isEmpty)
        XCTAssertTrue(privateResult.titles.isEmpty)
        XCTAssertTrue(rejectedResult.commits.isEmpty)
        XCTAssertTrue(rejectedResult.titles.isEmpty)
    
        stepRejectedCommittedURLsAreNotRestored()
}

    private func stepCloseAndTerminationPreventLateHistoryPublication() throws {
        
        let url = URL(string: "https://ending.example.invalid/page")!
        let log = HistoryLog()
        let session = makeSession(log: log)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        webView.scriptedURL = url
        webView.scriptedTitle = "Late title"

        let navigation = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: navigation)
        runtime.webView(webView, didCommit: navigation)
        let atCommit = log.snapshot()
        runtime.webViewWebContentProcessDidTerminate(webView)
        runtime.webView(webView, didFinish: navigation)
        runtime.webView(webView, didCommit: navigation)
        let afterTermination = log.snapshot()

        let replacement = try makeNavigation()
        runtime.webView(webView, didStartProvisionalNavigation: replacement)
        runtime.webView(webView, didCommit: replacement)
        let beforeClose = log.snapshot()
        session.close()
        webView.scriptedTitle = "After close"
        runtime.webView(webView, didFinish: replacement)
        runtime.webView(webView, didCommit: replacement)
        let afterClose = log.snapshot()

        XCTAssertEqual(atCommit.commits.map(\.url), [url])
        XCTAssertTrue(atCommit.titles.isEmpty)
        XCTAssertEqual(afterTermination.commits.map(\.id), [atCommit.commits[0].id])
        XCTAssertTrue(afterTermination.titles.isEmpty)
        XCTAssertEqual(beforeClose.commits.count, 2)
        XCTAssertNotEqual(beforeClose.commits[0].id, beforeClose.commits[1].id)
        XCTAssertTrue(beforeClose.titles.isEmpty)
        XCTAssertEqual(afterClose.commits.map(\.id), beforeClose.commits.map(\.id))
        XCTAssertTrue(afterClose.titles.isEmpty)
        XCTAssertNil(session.onHistoryCommit)
        XCTAssertNil(session.onHistoryTitle)
    }

    private func stepCommittedURLIgnoresDraftsProvisionalFailuresAndNonHTTPCommits() throws {
        let restore = URL(string: "https://example.com/keep")!
        let log = HistoryLog()
        let session = makeSession(committedURL: restore, log: log)
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try fixtureView(session)
        let unchanged = session.committedURL

        session.addressText = "draft query"
        runtime.webView(webView, didStartProvisionalNavigation: nil)
        webView.scriptedURL = URL(string: "https://example.com/provisional")
        runtime.webView(
            webView,
            didFailProvisionalNavigation: nil,
            withError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [
                NSLocalizedDescriptionKey: "not found",
            ])
        )
        webView.scriptedURL = URL(string: "about:blank")
        runtime.webView(webView, didCommit: nil)
        session.externalURL = URL(string: "mailto:person@example.com")
        let afterNoise = session.committedURL
        let callbacksAfterNoise = log.snapshot().urlChanges

        let next = URL(string: "https://example.com/next")!
        webView.scriptedURL = next
        runtime.webView(webView, didCommit: nil)
        XCTAssertEqual(unchanged, restore)
        XCTAssertEqual(afterNoise, restore)
        XCTAssertTrue(callbacksAfterNoise.isEmpty)
        XCTAssertEqual(session.committedURL, next)
        XCTAssertEqual(log.snapshot().urlChanges, [next])
    }

    private func stepRejectedCommittedURLsAreNotRestored() {
        let rows = [
            URL(string: "about:blank")!,
            URL(string: "mailto:person@example.com")!,
            URL(string: "https://user:secret@example.com/a")!,
            URL(string: "https:///missing-host")!,
        ]
        for url in rows {
            let session = BrowserSession(committedURL: url)
            XCTAssertNil(session.committedURL, url.absoluteString)
            XCTAssertNil(session.runtime, url.absoluteString)
            XCTAssertNil(session.webView, url.absoluteString)
            session.close()
        }
    }

    private func makeSession(
        committedURL: URL? = nil,
        browsingContext: BrowsingContext? = nil,
        log: HistoryLog
    ) -> BrowserSession {
        let session = BrowserSession(
            committedURL: committedURL,
            browsingContext: browsingContext,
            onCommittedURLChange: { url in
                guard let url else { return }
                log.urlChanges.append(url)
            },
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                HistoryFixtureWebView(frame: .zero, configuration: configuration)
            }
        )
        session.onHistoryCommit = { id, url, _ in
            log.commits.append(HistoryCommit(id: id, url: url))
        }
        session.onHistoryTitle = { id, url, title in
            log.titles.append(HistoryTitle(id: id, url: url, title: title))
        }
        owned.append(session)
        return session
    }

    private func fixtureView(_ session: BrowserSession) throws -> HistoryFixtureWebView {
        try XCTUnwrap(session.webView as? HistoryFixtureWebView)
    }

    /// Real `WKNavigation` from WebKit. A bare `WKNavigation()` has no native backing object and
    /// crashes in `-[WKNavigation dealloc]`. This view is not the session fixture and has no
    /// navigation or UI delegate; tests drive `BrowserRuntime` themselves.
    private func makeNavigation() throws -> WKNavigation {
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let maker = WKWebView(frame: .zero, configuration: configuration)
        navigationTokenMakers.append(maker)
        let token = maker.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        return try XCTUnwrap(token)
    }

    private var cancelled: NSError {
        NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
    }
}

private struct HistoryCommit: Equatable {
    let id: UUID
    let url: URL
}

private struct HistoryTitle: Equatable {
    let id: UUID
    let url: URL
    let title: String
}

private struct HistorySnapshot {
    var commits: [HistoryCommit]
    var titles: [HistoryTitle]
    var urlChanges: [URL]
}

@MainActor
private final class HistoryLog {
    var commits: [HistoryCommit] = []
    var titles: [HistoryTitle] = []
    var urlChanges: [URL] = []

    func snapshot() -> HistorySnapshot {
        HistorySnapshot(commits: commits, titles: titles, urlChanges: urlChanges)
    }
}

private final class HistoryFixtureWebView: WKWebView {
    var scriptedURL: URL?
    var scriptedTitle: String?

    override var url: URL? { scriptedURL }
    override var title: String? { scriptedTitle }

    /// Public KVO drives the runtime's real title observer without network timing or sleeps.
    func publishTitle(_ title: String?) {
        willChangeValue(forKey: "title")
        scriptedTitle = title
        didChangeValue(forKey: "title")
    }

    override func load(_ request: URLRequest) -> WKNavigation? { nil }
}
