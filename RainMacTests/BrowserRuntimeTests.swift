// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class BrowserRuntimeTests: XCTestCase {
    /// Regression: Reload after a provisional failure used to reload the preceding page.
    func testFailedLoadRetryHistoryAndAutoplayFlow() async throws {
        executionTimeAllowance = 120
        let settings = BrowserAutoplaySettings.shared
        let defaults = TestHostIsolation.defaults
        let previousSetting = defaults.object(forKey: BrowserAutoplaySettings.allowSoundKey)
        let previousSound = settings.allowSound
        let previousSuppression = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
        defer {
            settings.allowSound = previousSound
            if let previousSetting {
                defaults.set(previousSetting, forKey: BrowserAutoplaySettings.allowSoundKey)
            } else {
                defaults.removeObject(forKey: BrowserAutoplaySettings.allowSoundKey)
            }
            EngineStore.shared.suppressEnginesForTesting = previousSuppression
        }
        let fixture = try PlaylistFixtureServer()
        fixture.setRoutes(["/a": "<title>A</title>A", "/b": "<title>B</title>B", "/c": "<title>C</title>C"])
        defer { fixture.stop() }
        func url(_ port: UInt16, _ path: String) -> URL {
            URL(string: "http://127.0.0.1:\(port)\(path)")!
        }
        for mode in [BrowsingMode.normal, .privateBrowsing] {
            settings.allowSound = false
            let workspace = BrowserWorkspace(mode: mode, sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: mode),
                    rulesLoader: { _ in [] }, webViewFactory: { configuration in
                        configuration.websiteDataStore = .nonPersistent()
                        return RecoveryFlowWebView(frame: .zero, configuration: configuration)
                    })
            })
            defer { workspace.closeAll() }
            let controller = try workspace.newWindow()
            let session = controller.session
            let window = try XCTUnwrap(controller.window)
            window.setContentSize(NSSize(width: 700, height: 450))
            window.orderFront(nil)
            let host = try XCTUnwrap(window.contentView)
            let a = url(fixture.port, "/a")
            session.enqueueLoad(a)
            let webView = try XCTUnwrap(session.webView)
            XCTAssertEqual(webView.configuration.mediaTypesRequiringUserActionForPlayback, MediaTestMode.isEnabled ? .all : .audio)
            try await waitForRecoveryFlow { session.committedURL == a && !webView.isLoading }

            // Regression: missing browser-version tokens caused legacy pages and old-browser warnings.
            let userAgent = try await webView.evaluateJavaScript("navigator.userAgent") as? String ?? ""
            XCTAssertTrue(userAgent.contains("Version/") && userAgent.contains("Safari/605.1.15"), userAgent)

            let reserved = try PlaylistFixtureServer()
            let port = reserved.port
            reserved.stop()
            let failedURL = url(port, "/retry")
            XCTAssertTrue(window.makeFirstResponder(webView))
            session.addressText = failedURL.absoluteString
            session.submitAddress()
            try await waitForRecoveryFlow { session.failedLoad != nil }
            XCTAssertEqual(session.failedLoad?.title, "Can't connect to the server")
            XCTAssertEqual(session.failedLoad?.url, failedURL)
            XCTAssertEqual(session.committedURL, a, "Failed URLs must not replace restored session metadata")
            try await waitForRecoveryFlow {
                host.layoutSubtreeIfNeeded()
                return recoveryRetryButton(in: host) != nil
            }
            let firstRetry = try XCTUnwrap(recoveryRetryButton(in: host))
            try await waitForRecoveryFlow { window.firstResponder === firstRetry && webView.isHidden }
            XCTAssertTrue(session.canReload)

            // Regression: real tab selection preserves each tab's own failed target.
            _ = try workspace.newTab(from: controller)
            let other = controller.session
            let otherURL = url(port, "/other-failure")
            other.enqueueLoad(otherURL)
            try await waitForRecoveryFlow { other.failedLoad?.url == otherURL }
            try workspace.selectTab(session.id)
            XCTAssertTrue(controller.session === session)
            XCTAssertEqual(session.failedLoad?.url, failedURL)
            try await waitForRecoveryFlow {
                host.layoutSubtreeIfNeeded()
                return recoveryRetryButton(in: host).map { window.firstResponder === $0 } ?? false
            }
            // Regression: the inactive failed split pane must not consume Return.
            // Private windows do not support splits; keep their selected-tab retry flow.
            if mode == .normal {
                try workspace.split(in: controller, layout: .sideBySide, tabs: [session.id, other.id])
                try await waitForRecoveryFlow {
                    host.layoutSubtreeIfNeeded()
                    return controller.currentSplit != nil
                }
                XCTAssertEqual(controller.currentSplit?.tabIDs, [session.id, other.id])
            }
            try workspace.selectTab(other.id)
            let otherWebView = try XCTUnwrap(other.webView as? RecoveryFlowWebView)
            try await waitForRecoveryFlow {
                host.layoutSubtreeIfNeeded()
                return other.failedLoadRetryButton.map { window.firstResponder === $0 } ?? false
            }
            let requestsA = try XCTUnwrap(webView as? RecoveryFlowWebView).requests.count
            let requestsB = otherWebView.requests.count
            let enter = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            XCTAssertTrue(window.performKeyEquivalent(with: enter))
            try await waitForRecoveryFlow { otherWebView.requests.count == requestsB + 1 && other.failedLoad != nil }
            XCTAssertEqual((webView as? RecoveryFlowWebView)?.requests.count, requestsA)
            XCTAssertEqual(otherWebView.requests.last?.url, otherURL)
            controller.unsplit(nil)
            try workspace.selectTab(session.id)
            controller.reloadPageIgnoringCache(nil)
            try await waitForRecoveryFlow { session.failedLoad != nil }
            XCTAssertEqual((webView as? RecoveryFlowWebView)?.requests.last?.url, failedURL)
            XCTAssertEqual((webView as? RecoveryFlowWebView)?.requests.last?.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(other.failedLoad?.url, otherURL)
            controller.reloadPage(nil) // The actual ⌘R action on the selected tab.
            try await waitForRecoveryFlow { session.failedLoad != nil }
            XCTAssertEqual(session.failedLoad?.url, failedURL)
            XCTAssertEqual(session.committedURL, a)
            let restarted = try PlaylistFixtureServer(port: port)
            restarted.setRoutes(["/retry": "<title>Recovered</title>Recovered"])
            defer { restarted.stop() }
            try await waitForRecoveryFlow {
                host.layoutSubtreeIfNeeded()
                return recoveryRetryButton(in: host) != nil
            }
            let retry = try XCTUnwrap(recoveryRetryButton(in: host))
            retry.performClick(nil)
            try await waitForRecoveryFlow { session.committedURL == failedURL && !webView.isLoading }
            XCTAssertNil(session.failedLoad)
            XCTAssertEqual(webView.url, failedURL)
            try await waitForRecoveryFlow { window.firstResponder === webView && !webView.isHidden }

            // Navigating the other tab clears its own failure without changing this tab.
            try workspace.selectTab(other.id)
            other.enqueueLoad(a)
            XCTAssertNil(other.failedLoad)
            try await waitForRecoveryFlow { other.committedURL == a && other.webView?.isLoading == false }
            try workspace.selectTab(session.id)
            XCTAssertNil(session.failedLoad)
            XCTAssertEqual(session.committedURL, failedURL)

            // Regression: a failed navigation inside a preview conceals its old document
            // and moves keyboard focus to Retry while the card owns the surface.
            controller.openLinkPreview(a)
            let preview = try XCTUnwrap(controller.linkPreview.session)
            let previewWebView = try XCTUnwrap(preview.webView)
            try await waitForRecoveryFlow { preview.committedURL == a && !previewWebView.isLoading }
            XCTAssertTrue(window.makeFirstResponder(previewWebView))
            let previewReserved = try PlaylistFixtureServer()
            let previewPort = previewReserved.port
            previewReserved.stop()
            preview.enqueueLoad(url(previewPort, "/preview-failure"))
            try await waitForRecoveryFlow {
                host.layoutSubtreeIfNeeded()
                return preview.failedLoadRetryButton.map {
                    preview.failedLoad != nil && previewWebView.isHidden && window.firstResponder === $0
                } ?? false
            }
            controller.linkPreview.dismiss(animated: false)
            XCTAssertFalse(preview.isSelectedPagePane)

            // Both benign delegate errors must leave the recovery page hidden.
            let stalled = try PlaylistFixtureServer()
            defer { stalled.stop() }
            stalled.setRoutes(["/cancel": "<title>Must not commit</title>"])
            stalled.holdResponse(at: "/cancel")
            session.enqueueLoad(url(stalled.port, "/cancel"))
            try await waitForRecoveryFlow { stalled.hasHeldRequest && session.isPageLoading }
            session.stop()
            try await waitForRecoveryFlow { !session.isPageLoading && !webView.isLoading }
            XCTAssertNil(session.failedLoad)
            XCTAssertNil(session.loadError)
            XCTAssertEqual(session.committedURL, failedURL)
            stalled.releaseResponse()

            let runtime = try XCTUnwrap(session.runtime)
            for error in [NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
                          NSError(domain: "WebKitErrorDomain", code: 102)] {
                session.beginProvisional()
                runtime.webView(webView, didFailProvisionalNavigation: nil, withError: error)
                XCTAssertNil(session.failedLoad)
                XCTAssertNil(session.loadError)
            }
            // Build a fresh native back/forward list, then drive the toolbar menu's action.
            let history = BrowserSession(browsingContext: session.browsingContext, rulesLoader: { _ in [] })
            defer { history.close() }
            for path in ["/a", "/b", "/c"] {
                let destination = url(fixture.port, path)
                history.enqueueLoad(destination)
                try await waitForRecoveryFlow { history.committedURL == destination && history.webView?.isLoading == false }
            }
            let back = HistoryNavigationButton(forward: false, session: { history })
            let menu = back.historyMenu()
            XCTAssertEqual(menu.items.map(\.title), ["B", "A"])
            XCTAssertEqual(history.backHistory.map(\.url), [url(fixture.port, "/b"), a])
            let item = menu.item(at: 1)!
            history.loadError = "Previous load failed"
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
            try await waitForRecoveryFlow { history.committedURL == a && history.webView?.isLoading == false }
            XCTAssertNil(history.loadError)
            let forward = HistoryNavigationButton(forward: true, session: { history })
            XCTAssertEqual(forward.historyMenu().items.map(\.title), ["B", "C"])

            settings.allowSound = true
            let allowed = BrowserSession(browsingContext: session.browsingContext, rulesLoader: { _ in [] })
            defer { allowed.close() }
            allowed.activate()
            XCTAssertEqual(allowed.webView?.configuration.mediaTypesRequiringUserActionForPlayback, MediaTestMode.isEnabled ? .all : [])
            XCTAssertEqual(webView.configuration.mediaTypesRequiringUserActionForPlayback, MediaTestMode.isEnabled ? .all : .audio,
                           "Changing the setting applies only to new views")
        }
    }

    func testMetadataRestoreCreatesNoWebViewUntilActivation() {
        let restore = URL(string: "https://example.com/restore")!
        let session = BrowserSession(committedURL: restore)
        XCTAssertNil(session.runtime)
        XCTAssertNil(session.webView)
        XCTAssertEqual(session.committedURL, restore)

        let blank = BrowserSession(committedURL: URL(string: "about:blank"))
        XCTAssertNil(blank.committedURL)
        XCTAssertNil(blank.runtime)
        let external = BrowserSession(committedURL: URL(string: "mailto:person@example.com"))
        XCTAssertNil(external.committedURL)
        XCTAssertNil(external.webView)
        let credentialed = BrowserSession(committedURL: URL(string: "https://user:secret@example.com/a"))
        XCTAssertNil(credentialed.committedURL)
        XCTAssertNil(credentialed.runtime)
        let hostless = BrowserSession(committedURL: URL(string: "https:///missing-host"))
        XCTAssertNil(hostless.committedURL)
        XCTAssertNil(hostless.runtime)
    }

    func testActivationAndRemountKeepTheSameRuntimeAndWebView() throws {
        let session = BrowserSession(rulesLoader: { _ in [WKContentRuleList]() })
        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let webView = try XCTUnwrap(session.webView)
        let mounted = WebHost(webView: webView)
        session.boot()
        let bootedRuntime = session.runtime
        let bootedWebView = session.webView
        XCTAssertTrue(bootedRuntime === runtime)
        XCTAssertTrue(bootedWebView === webView)
        XCTAssertTrue(mounted.webView === bootedWebView)
    }

    /// Unload keeps the metadata and arms a one-shot restore: the next activation builds a
    /// new web view and loads the resume URL there exactly once; further activations load
    /// nothing on either view.
    func testUnloadThenActivationReloadsResumeURLExactlyOnce() async {
        let first = URL(string: "https://example.com/first")!
        let resume = URL(string: "https://example.com/resume")!
        let capture = WebCapture()
        let session = BrowserSession(
            committedURL: first,
            rulesLoader: { _ in [WKContentRuleList]() },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        session.activate()
        var loads = await waitForLoads(capture, view: 0, count: 1)
        XCTAssertEqual(loads, [first])
        XCTAssertNotNil(session.runtime)

        session.unload(resumingAt: resume)
        XCTAssertNil(session.runtime)
        XCTAssertNil(session.webView)
        XCTAssertEqual(session.committedURL, first)
        XCTAssertEqual(session.restoreURL, resume)

        session.activate()
        loads = await waitForLoads(capture, view: 1, count: 1)
        XCTAssertEqual(loads, [resume])
        session.activate()
        for _ in 0..<5 {
            await Task.yield()
        }
        // Per instance: the closed first view loaded only `first`; the second loaded
        // `resume` exactly once.
        XCTAssertEqual(capture.made.count, 2)
        XCTAssertEqual(capture.made[0].loads, [first])
        XCTAssertEqual(capture.made[1].loads, [resume])
    }

    func testCloseWhileRulesAreSuspendedDropsTheLoadAndTheRuntime() async {
        let gate = SuspendedRules()
        defer { gate.resume([]) }
        let capture = WebCapture()
        var session: BrowserSession? = BrowserSession(
            rulesLoader: { _ in try await gate.load() },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        weak var weakSession = session
        let waiting = expectation(description: "rules loader suspended")
        gate.onSuspended = { waiting.fulfill() }
        session?.enqueueLoad(URL(string: "https://example.com/pending")!)
        await fulfillment(of: [waiting], timeout: 2)
        weak var weakRuntime = session?.runtime
        session?.close()
        let runtimeReleased = weakRuntime == nil
        session?.activate()
        let webViewAfterClose = session?.webView
        let message = session?.protectionError
        session = nil
        gate.resume([])
        await Task.yield()
        let loads = capture.loads
        let sessionReleased = weakSession == nil
        XCTAssertTrue(runtimeReleased)
        XCTAssertNil(webViewAfterClose)
        XCTAssertNil(message)
        XCTAssertTrue(sessionReleased)
        XCTAssertTrue(loads.isEmpty)
    }

    func testCloseDuringRestoreReleasesSessionBeforeRulesResume() async {
        let gate = SuspendedRules()
        defer { gate.resume([]) }
        let capture = WebCapture()
        let restore = URL(string: "https://example.com/restore")!
        var session: BrowserSession? = BrowserSession(
            committedURL: restore,
            rulesLoader: { _ in try await gate.load() },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        weak var weakSession = session
        let waiting = expectation(description: "restore rules loader suspended")
        gate.onSuspended = { waiting.fulfill() }
        session?.activate()
        await fulfillment(of: [waiting], timeout: 2)
        weak var weakRuntime = session?.runtime
        session?.close()
        session = nil
        let sessionReleased = weakSession == nil
        let runtimeReleased = weakRuntime == nil
        gate.resume([])
        for _ in 0..<20 {
            await Task.yield()
        }
        let loads = capture.loads
        XCTAssertTrue(sessionReleased)
        XCTAssertTrue(runtimeReleased)
        XCTAssertTrue(loads.isEmpty)
    }

    func testLatestPendingNavigationLoadsWhenRulesFinish() async {
        let gate = SuspendedRules()
        defer { gate.resume([]) }
        let capture = WebCapture()
        let session = BrowserSession(
            rulesLoader: { _ in try await gate.load() },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        let first = URL(string: "https://example.com/first")!
        let second = URL(string: "https://example.com/second")!
        let waiting = expectation(description: "one rules fetch for the latest URL")
        gate.onSuspended = { waiting.fulfill() }
        session.enqueueLoad(first)
        session.enqueueLoad(second)
        await fulfillment(of: [waiting], timeout: 2)
        let loaded = expectation(description: "winning navigation loaded")
        capture.onLoad = { loaded.fulfill() }
        gate.resume([])
        await fulfillment(of: [loaded], timeout: 2)
        let loads = capture.loads
        XCTAssertEqual(loads, [second])
        XCTAssertEqual(gate.continuations.count, 0)
    }

    func testWarmActivationAndNavigationShareOneRulesFetch() async {
        let gate = SuspendedRules()
        defer { gate.resume([]) }
        let capture = WebCapture()
        var fetches = 0
        let session = BrowserSession(
            rulesLoader: { _ in
                fetches += 1
                return try await gate.load()
            },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        let waiting = expectation(description: "shared rules fetch suspended")
        gate.onSuspended = { waiting.fulfill() }
        session.activate()
        session.enqueueLoad(URL(string: "https://example.com/joined")!)
        await fulfillment(of: [waiting], timeout: 2)
        let loaded = expectation(description: "joined navigation loaded")
        capture.onLoad = { loaded.fulfill() }
        gate.resume([])
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(fetches, 1)
        XCTAssertEqual(capture.loads, [URL(string: "https://example.com/joined")!])
    }

    func testFailedPendingURLLoadsOnRetry() async {
        let gate = SuspendedRules()
        defer { gate.resume([]) }
        let capture = WebCapture()
        let url = URL(string: "https://example.com/retry-me")!
        var fetches = 0
        let session = BrowserSession(
            rulesLoader: { retrying in
                fetches += 1
                if !retrying {
                    throw RulesUnavailable()
                }
                return try await gate.load()
            },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        session.enqueueLoad(url)
        let failed = await protectionErrorAppeared(session)
        XCTAssertTrue(failed)
        XCTAssertTrue(capture.loads.isEmpty)
        let waiting = expectation(description: "retry rules suspended")
        gate.onSuspended = { waiting.fulfill() }
        session.retryProtection()
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertTrue(capture.loads.isEmpty)
        let loaded = expectation(description: "pending URL loaded after retry")
        capture.onLoad = { loaded.fulfill() }
        gate.resume([])
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(fetches, 2)
        XCTAssertNil(session.protectionError)
        XCTAssertEqual(capture.loads, [url])
    }

    func testEnqueueLoadThenImmediateCloseNeverInvokesLoader() async {
        var fetches = 0
        let session = BrowserSession(
            rulesLoader: { _ in
                fetches += 1
                return [WKContentRuleList]()
            }
        )
        session.enqueueLoad(URL(string: "https://example.com/never")!)
        session.close()
        for _ in 0..<20 {
            await Task.yield()
        }
        XCTAssertEqual(fetches, 0)
    }

    func testCancelledRulesLoadIsNotAProtectionError() async {
        let capture = WebCapture()
        let finished = expectation(description: "loader returned cancellation")
        let session = BrowserSession(
            rulesLoader: { _ in
                finished.fulfill()
                throw CancellationError()
            },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        session.enqueueLoad(URL(string: "https://example.com/cancel")!)
        await fulfillment(of: [finished], timeout: 2)
        await Task.yield()
        let message = session.protectionError
        let loads = capture.loads
        XCTAssertNil(message)
        XCTAssertTrue(loads.isEmpty)
    }

    /// Reset unloads the runtime and the next activation builds a new web view.
    /// The page host is keyed by that web view, so the mounted view is the new one
    /// and the old one is released. The hosting view is not replaced from outside.
    func testResetRemountsTheReplacementWebViewAndReleasesTheOldOne() async throws {
        let home = URL(string: "https://pinned.example/home")!
        let session = BrowserSession(
            committedURL: home,
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                QuietRemountWebView(frame: .zero, configuration: configuration)
            }
        )
        defer { session.close() }
        session.activate()
        let host = NSHostingView(rootView: TabPageView(session: session, startPage: StartPageModel()))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        weak var released: WKWebView?
        var replacement: WKWebView?
        do {
            let first = try XCTUnwrap(session.webView)
            let mounted = await mountedWebView(first, in: host)
            XCTAssertTrue(mounted === first)
            released = first
            session.unloadToAddress(home)
            session.activate()
            let next = try XCTUnwrap(session.webView)
            XCTAssertFalse(next === first)
            replacement = next
        }
        let next = try XCTUnwrap(replacement)
        let swapped = await mountedWebView(next, in: host) { released }
        XCTAssertTrue(swapped === next)
        XCTAssertNil(released)
        XCTAssertFalse(webViews(in: host).contains { $0 === released })
    }

    /// Layout until `webView` is hosted. `stillHeld` reads a weak reference and must be nil.
    private func mountedWebView(
        _ webView: WKWebView,
        in host: NSView,
        stillHeld: () -> WKWebView? = { nil }
    ) async -> WKWebView? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            host.layoutSubtreeIfNeeded()
            autoreleasepool { }
            let views = webViews(in: host)
            if views.contains(where: { $0 === webView }), stillHeld() == nil { return webView }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return webViews(in: host).first { $0 === webView }
    }
}

private final class QuietRemountWebView: WKWebView {
    override func load(_ request: URLRequest) -> WKNavigation? { nil }
}

private func webViews(in root: NSView) -> [WKWebView] {
    var found: [WKWebView] = []
    if let webView = root as? WKWebView { found.append(webView) }
    for subview in root.subviews {
        found.append(contentsOf: webViews(in: subview))
    }
    return found
}

/// Bounded wait for one recorded web view's load count. Fixed yield counts miss it under load.
@MainActor
private func waitForLoads(_ capture: WebCapture, view index: Int, count: Int) async -> [URL] {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if capture.made.count > index {
            let loads = capture.made[index].loads
            if loads.count >= count { return loads }
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return capture.made.count > index ? capture.made[index].loads : []
}

/// Bounded wait for the rules failure to surface. Fixed yield counts miss it under load.
@MainActor
private func protectionErrorAppeared(_ session: BrowserSession) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
        if session.protectionError != nil { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return session.protectionError != nil
}

private struct RulesUnavailable: Error {}

@MainActor
private final class SuspendedRules {
    var continuations: [CheckedContinuation<[WKContentRuleList], Error>] = []
    var target = 1
    var onSuspended: (() -> Void)?

    func load() async throws -> [WKContentRuleList] {
        let target = target
        return try await withCheckedThrowingContinuation { continuation in
            continuations.append(continuation)
            if continuations.count == target {
                onSuspended?()
                onSuspended = nil
            }
        }
    }

    func resume(_ rules: [WKContentRuleList]) {
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume(returning: rules)
        }
    }
}

private final class WebCapture {
    var webView: RecordingWebView?
    var onLoad: (() -> Void)?
    var loads: [URL] { webView?.loads ?? [] }
    /// Every view created, so tests can assert per instance (unload replaces the view).
    private(set) var made: [RecordingWebView] = []

    func make(_ configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = RecordingWebView(frame: .zero, configuration: configuration)
        webView.onLoad = { [weak self] in self?.onLoad?() }
        self.webView = webView
        made.append(webView)
        return webView
    }
}

private final class RecordingWebView: WKWebView {
    var scriptedURL: URL?
    var loads: [URL] = []
    var onLoad: (() -> Void)?

    override var url: URL? { scriptedURL ?? super.url }

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url {
            loads.append(url)
        }
        onLoad?()
        return nil
    }
}

/// Native controls remain inspectable when the test host conceals its windows.
@MainActor
private func recoveryRetryButton(in root: NSView) -> NSButton? {
    if let button = root as? NSButton, button.identifier?.rawValue == "retryFailedLoad" { return button }
    for child in root.subviews {
        if let button = recoveryRetryButton(in: child) { return button }
    }
    return nil
}

private final class RecoveryFlowWebView: WKWebView {
    private(set) var requests: [URLRequest] = []
    override func load(_ request: URLRequest) -> WKNavigation? {
        requests.append(request)
        return super.load(request)
    }
}

@MainActor
private func waitForRecoveryFlow(
    file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(8))
    while clock.now < deadline {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "RecoveryFlowTimeout", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Timed out waiting for load recovery/history flow at \(file):\(line)"
    ])
}
