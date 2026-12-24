// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PinnedNavigationRuleTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    func testSameSiteNavigationsStayAndAnotherSiteOpensANewTab() {
        let page = url("https://example.com/a")
        XCTAssertEqual(
            PinnedNavigationRule.decide(current: page, destination: url("https://example.com/b"), trigger: .userActivated),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://news.example.co.uk/a"),
                destination: url("https://mail.example.co.uk/b"),
                trigger: .userActivated
            ),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://example.co.uk/a"),
                destination: url("https://evil.co.uk/b"),
                trigger: .userActivated
            ),
            .openInNewTab
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("http://example.com/a"),
                destination: url("https://example.com/b"),
                trigger: .userActivated
            ),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://www.example.com/a"),
                destination: url("https://example.com/b"),
                trigger: .userActivated
            ),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: page,
                destination: url("https://other.example/b"),
                trigger: .userActivated
            ),
            .openInNewTab
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(current: page, destination: url("https://other.example/redirected"), trigger: .unsolicited),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(current: page, destination: url("https://other.example/posted"), trigger: .post),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(current: page, destination: url("https://other.example/frame"), trigger: .subframe),
            .stay
        )
    }

    func testPublicSuffixSeparatesGitHubPagesAndJoinsCoUk() {
        XCTAssertNotEqual(SiteIdentity.siteKey(host: "alice.github.io"), SiteIdentity.siteKey(host: "bob.github.io"))
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://alice.github.io/a"),
                destination: url("https://bob.github.io/b"),
                trigger: .userActivated
            ),
            .openInNewTab
        )
        XCTAssertEqual(SiteIdentity.siteKey(host: "a.example.co.uk"), "example.co.uk")
        XCTAssertEqual(SiteIdentity.siteKey(host: "b.example.co.uk"), "example.co.uk")
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://a.example.co.uk/"),
                destination: url("https://b.example.co.uk/"),
                trigger: .userActivated
            ),
            .stay
        )
    }

    func testWwwCkFollowsTheExceptionRule() {
        XCTAssertEqual(SiteIdentity.siteKey(host: "www.ck"), "www.ck")
        XCTAssertEqual(SiteIdentity.siteKey(host: "blog.www.ck"), "www.ck")
        XCTAssertTrue(SiteIdentity.sameSite("www.ck", "blog.www.ck"))
        XCTAssertFalse(SiteIdentity.sameSite("www.ck", "other.ck"))
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://www.ck/"),
                destination: url("https://blog.www.ck/"),
                trigger: .userActivated
            ),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://www.ck/"),
                destination: url("https://other.ck/"),
                trigger: .userActivated
            ),
            .openInNewTab
        )
    }

    func testIPAddressesAndLocalhostCompareByExactHost() {
        XCTAssertEqual(SiteIdentity.siteKey(host: "127.0.0.1"), "127.0.0.1")
        XCTAssertNotEqual(SiteIdentity.siteKey(host: "127.0.0.1"), SiteIdentity.siteKey(host: "10.0.0.1"))
        XCTAssertEqual(SiteIdentity.siteKey(host: "::1"), "::1")
        XCTAssertNotEqual(SiteIdentity.siteKey(host: "::1"), SiteIdentity.siteKey(host: "2001:db8::1"))
        XCTAssertEqual(SiteIdentity.siteKey(host: "localhost"), "localhost")
        XCTAssertFalse(SiteIdentity.sameSite("localhost", "localhost.localdomain"))
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://127.0.0.1/a"),
                destination: url("https://127.0.0.1/b"),
                trigger: .userActivated
            ),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("http://localhost/a"),
                destination: url("https://localhost/b"),
                trigger: .userActivated
            ),
            .stay
        )
        XCTAssertEqual(
            PinnedNavigationRule.decide(
                current: url("https://127.0.0.1/"),
                destination: url("https://127.0.0.2/"),
                trigger: .userActivated
            ),
            .openInNewTab
        )
    }

    func testSiteIdentityAnswersTheSameKeyFromSeveralThreads() {
        let expected = SiteIdentity.siteKey(host: "alice.github.io")
        let group = DispatchGroup()
        let lock = NSLock()
        var keys: [String] = []
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global().async {
                let key = SiteIdentity.siteKey(host: "alice.github.io")
                lock.lock()
                keys.append(key)
                lock.unlock()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(expected, "alice.github.io")
        XCTAssertEqual(keys, Array(repeating: "alice.github.io", count: 8))
    }

    /// `element.click()` is `.linkActivated` with no real event. It stays in the pin.
    func testScriptedClickWithoutARealEventStaysInThePinnedTab() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let other = url("https://other.example/scripted")
        let decision = harness.session.policy(for: other, mainFrame: true, navigationType: .linkActivated)
        XCTAssertFalse(isCancelled(decision))
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)
    }

    func testTenScriptedClicksOpenNoTabs() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        for index in 0..<10 {
            let decision = harness.session.policy(
                for: url("https://other-\(index).example/"),
                mainFrame: true,
                navigationType: .linkActivated
            )
            XCTAssertFalse(isCancelled(decision))
        }
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)
    }

    /// A mouse-down still counts for downloads. It does not admit a tab from a pin.
    /// The following mouse-up does, and a second navigation in that same second does not.
    func testLeftMouseDownAloneDoesNotOpenATabAndLeftMouseUpOpensOne() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let window = gestureWindow(for: harness)
        try noteMouse(.leftMouseDown, in: window)
        XCTAssertTrue(DownloadUserGesture.isRecent(in: window))
        XCTAssertNil(PinnedActivation.stamp(in: window))
        let fromDown = url("https://other.example/from-down")
        let downDecision = harness.session.policy(for: fromDown, mainFrame: true, navigationType: .linkActivated)
        XCTAssertFalse(isCancelled(downDecision))
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)

        try noteMouse(.leftMouseUp, in: window)
        let fromUp = url("https://other.example/from-up")
        let first = harness.session.policy(for: fromUp, mainFrame: true, navigationType: .linkActivated)
        let second = harness.session.policy(
            for: url("https://later.example/again"),
            mainFrame: true,
            navigationType: .linkActivated
        )
        XCTAssertTrue(isCancelled(first))
        XCTAssertFalse(isCancelled(second))
        await pump()
        XCTAssertEqual(harness.opened, [fromUp])
    }

    func testOneRealEventOpensOnlyOneTab() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let window = gestureWindow(for: harness)
        try noteClick(in: window)
        let first = url("https://first.example/out")
        let second = url("https://second.example/out")
        let openedFirst = harness.session.policy(for: first, mainFrame: true, navigationType: .linkActivated)
        let openedSecond = harness.session.policy(for: second, mainFrame: true, navigationType: .linkActivated)
        XCTAssertTrue(isCancelled(openedFirst))
        XCTAssertFalse(isCancelled(openedSecond))
        await pump()
        XCTAssertEqual(harness.opened, [first])
    }

    func testCrossSitePostStaysInThePinnedTab() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let window = gestureWindow(for: harness)
        try noteClick(in: window)
        let posted = url("https://other.example/submit")
        let decision = harness.session.policy(
            for: posted,
            mainFrame: true,
            navigationType: .formSubmitted,
            httpMethod: "POST"
        )
        XCTAssertFalse(isCancelled(decision))
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)
    }

    /// A timer assigns `location` as `.other`. It stays, and ⌘W (`unloadToAddress`) returns to the pin.
    func testTimerNavigationStaysAndCloseResetsToThePinnedAddress() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let window = gestureWindow(for: harness)
        try noteClick(in: window)
        let moved = url("https://other.example/timer")
        let decision = harness.session.policy(for: moved, mainFrame: true, navigationType: .other)
        XCTAssertFalse(isCancelled(decision))
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)
        harness.session.unloadToAddress(harness.anchor)
        XCTAssertNil(harness.session.committedURL)
        XCTAssertEqual(harness.session.restoreURL, harness.anchor)
        XCTAssertEqual(harness.session.addressText, harness.anchor.absoluteString)
    }

    func testUnloadAndResetDropAPendingOffSiteOpen() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let window = gestureWindow(for: harness)
        try noteClick(in: window)
        let decision = harness.session.policy(
            for: url("https://other.example/pending"),
            mainFrame: true,
            navigationType: .linkActivated
        )
        XCTAssertTrue(isCancelled(decision))
        harness.session.unload(resumingAt: harness.anchor)
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)

        let reset = try makeHarness()
        defer { reset.close() }
        let resetWindow = gestureWindow(for: reset)
        try noteClick(in: resetWindow)
        let resetDecision = reset.session.policy(
            for: url("https://other.example/reset"),
            mainFrame: true,
            navigationType: .linkActivated
        )
        XCTAssertTrue(isCancelled(resetDecision))
        reset.session.unloadToAddress(reset.anchor)
        await pump()
        XCTAssertTrue(reset.opened.isEmpty)
        XCTAssertEqual(reset.session.restoreURL, reset.anchor)
    }

    func testSameSiteClickDoesNotSpendTheGestureAndAMissingHookStays() async throws {
        let harness = try makeHarness()
        defer { harness.close() }
        let window = gestureWindow(for: harness)
        try noteClick(in: window)
        let same = harness.session.policy(
            for: url("https://example.com/inside"),
            mainFrame: true,
            navigationType: .linkActivated
        )
        XCTAssertFalse(isCancelled(same))
        let other = url("https://other.example/after")
        let cross = harness.session.policy(for: other, mainFrame: true, navigationType: .linkActivated)
        XCTAssertTrue(isCancelled(cross))
        await pump()
        XCTAssertEqual(harness.opened, [other])

        harness.opened.removeAll()
        harness.session.onOpenOffSite = nil
        try noteClick(in: window)
        let withoutHook = harness.session.policy(
            for: url("https://third.example/"),
            mainFrame: true,
            navigationType: .linkActivated
        )
        XCTAssertFalse(isCancelled(withoutHook))
        harness.session.onOpenOffSite = { harness.opened.append($0) }
        harness.session.pinnedNavigationSite = nil
        let withoutAnchor = harness.session.policy(
            for: url("https://fourth.example/"),
            mainFrame: true,
            navigationType: .linkActivated
        )
        XCTAssertFalse(isCancelled(withoutAnchor))
        let frame = harness.session.policy(
            for: url("https://fifth.example/"),
            mainFrame: false,
            navigationType: .linkActivated
        )
        if case .allow = frame {
        } else {
            XCTFail("a subframe stays on the existing policy")
        }
        await pump()
        XCTAssertTrue(harness.opened.isEmpty)
    }

    @MainActor
    private final class Harness {
        let session: BrowserSession
        let anchor: URL
        var opened: [URL] = []

        init(session: BrowserSession, anchor: URL) {
            self.session = session
            self.anchor = anchor
        }

        func close() { session.close() }
    }

    private func makeHarness() throws -> Harness {
        let suite = "RainPinPolicy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let harness = Harness(
            session: BrowserSession(
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                },
                pageTextDefaults: defaults,
                readerDefaults: defaults
            ),
            anchor: url("https://example.com/a")
        )
        harness.session.pinnedNavigationSite = { [anchor = harness.anchor] in anchor }
        harness.session.onOpenOffSite = { harness.opened.append($0) }
        // The suite is removed when the test process ends with the domain; drop it now too.
        defaults.removePersistentDomain(forName: suite)
        return harness
    }

    /// The gesture is recorded on this window. The session reads it instead of a web view's
    /// window: embedding a `WKWebView` here crashes the test host on teardown.
    private func gestureWindow(for harness: Harness) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // Calling close() on this window crashes the test host, so callers keep it
        // until the test returns and the last reference drops it.
        window.isReleasedWhenClosed = false
        harness.session.pinnedGestureWindow = { [weak window] in window }
        return window
    }

    private func noteClick(in window: NSWindow) throws {
        try noteMouse(.leftMouseUp, in: window)
    }

    /// Records the event for downloads and for pins. Pin admission keeps only mouse-up and key-down.
    private func noteMouse(_ type: NSEvent.EventType, in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        DownloadUserGesture.note(event, deliveredTo: window)
        PinnedActivation.note(event, deliveredTo: window)
    }

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    private func isCancelled(_ policy: NavigationPolicy) -> Bool {
        if case .cancel = policy { return true }
        return false
    }

    private func pump() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
