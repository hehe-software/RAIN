// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// mac-tab-sleep: tabs sleep by hand, after the idle time and under memory pressure, but
/// never on screen, holding typed text, or on a never-sleep site.
@MainActor
final class TabSleepFlowTests: XCTestCase {
    private var seed: UIReviewSnapshots.Seed?
    private var suite = ""

    override func tearDown() async throws {
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        if !suite.isEmpty { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try await super.tearDown()
    }

    private func makeSeed() async throws -> UIReviewSnapshots.Seed {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(4)
        return seeded
    }

    /// Wakes tabs by showing each, then shows `back` again.
    private func wake(_ ids: [UUID], back: UUID, in workspace: BrowserWorkspace) async throws {
        for id in ids + [back] {
            try workspace.selectTab(id)
            await UIReviewSnapshots.pump(2)
        }
        for _ in 0..<100 where ids.contains(where: { workspace.sessionForTabID($0)?.isPageLoading == true }) {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testTabsSleepByHandAfterTheIdleTimeAndUnderPressureButNotWhenKeptAwake() async throws {
        let seeded = try await makeSeed()
        let workspace = seeded.workspace
        let controller = seeded.controller
        let ids = seeded.normalIDs
        let window = try XCTUnwrap(controller.window)
        let sidebar = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        func awake(_ id: UUID) -> Bool { workspace.sessionForTabID(id)?.runtime != nil }
        try await wake([ids[1], ids[2], ids[3]], back: ids[0], in: workspace)
        XCTAssertTrue([ids[0], ids[1], ids[2], ids[3]].allSatisfy(awake))

        // By hand, from the row's menu: not the tab on screen; another one sleeps, keeps its
        // title and reads as asleep, and wakes at the same address.
        func sleepItem(_ id: UUID) throws -> NSMenuItem {
            let item = try XCTUnwrap(controller.sidebarModel.normal.first { $0.id == id })
            return try XCTUnwrap(sidebar.menu(for: item, section: .normal).items.first { $0.title == "Sleep Tab" })
        }
        XCTAssertFalse(try sleepItem(ids[0]).isEnabled, "the tab on screen can't sleep")
        let title = try XCTUnwrap(workspace.sessionForTabID(ids[1])?.title)
        let address = try XCTUnwrap(workspace.sessionForTabID(ids[1])?.committedURL)
        let item = try sleepItem(ids[1])
        XCTAssertTrue(item.isEnabled)
        NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        XCTAssertFalse(awake(ids[1]))
        XCTAssertEqual(workspace.sessionForTabID(ids[1])?.title, title)
        await UIReviewSnapshots.pump(4)
        window.contentView?.layoutSubtreeIfNeeded()
        let row = try XCTUnwrap(find("tab.\(ids[1].uuidString)", in: window.contentView))
        XCTAssertTrue((row.accessibilityValue() as? String)?.contains("Asleep") == true)

        // Sleep Other Tabs: everything of the session but the tab on screen.
        let other = NSMenuItem(title: "Sleep Other Tabs", action: #selector(BrowserWindowController.sleepOtherTabs(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateMenuItem(other))
        controller.sleepOtherTabs(nil)
        XCTAssertFalse(awake(ids[2]) || awake(ids[3]))
        XCTAssertTrue(awake(ids[0]))
        XCTAssertFalse(controller.validateMenuItem(other), "nothing left to put to sleep")

        // Waking a tab makes a fresh web view, blank white until its page draws. Until then the
        // page view shows the card's ground, not the web view (the white flash, 2026-11-25).
        try workspace.selectTab(ids[2])
        let woken = try XCTUnwrap(workspace.sessionForTabID(ids[2]))
        XCTAssertTrue(awake(ids[2]))
        XCTAssertFalse(woken.pageDrawn)
        // The moment the page starts to show (its load begins), the web view must not be shown yet.
        for _ in 0..<400 where !woken.showingPage { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(woken.showingPage)
        XCTAssertFalse(TabPageView.showsWebView(woken), "no blank web view before the page draws")
        for _ in 0..<80 where !woken.pageDrawn { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(woken.pageDrawn, "once the page has drawn, it shows")
        XCTAssertEqual(woken.runtime?.firstPaintPathForTesting, "frames",
                       "shown by its first frames, not at the commit and not by the fallback")
        XCTAssertTrue(TabPageView.showsWebView(woken))
        try workspace.selectTab(ids[0])
        controller.sleepOtherTabs(nil)

        // By themselves, on the workspace's sleeper with an injected clock and a 30-minute
        // timing. A never-sleep site, typed text and an agent keep their tabs awake.
        suite = "rain.tabsleep.tests.\(UUID().uuidString)"
        let settings = TabSleepSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        settings.timing = .thirtyMinutes
        var clock = Date(timeIntervalSinceReferenceDate: 0)
        let sleeper = TabSleeper(workspace: workspace, settings: settings, now: { clock })
        workspace.tabSleeper = sleeper
        try await wake([ids[1], ids[2], ids[3], ids[4]], back: ids[0], in: workspace)
        XCTAssertEqual(workspace.sessionForTabID(ids[1])?.committedURL, address, "it woke where it slept")
        XCTAssertEqual(sleeper.check(), [], "the clock starts")
        settings.setNeverSleeps("www.TWO.example.invalid", true)
        XCTAssertEqual(settings.neverSleepSites, ["two.example.invalid"])
        workspace.sessionForTabID(ids[2])?.noteTypedText(key: "field", typed: true)
        let agentTab = try XCTUnwrap(workspace.sessionForTabID(ids[4]))
        agentTab.agentHeld = true
        defer { agentTab.agentHeld = false }
        // Shown at 25 minutes, the fourth tab's clock restarts when it leaves the screen.
        clock += 25 * 60
        try workspace.selectTab(ids[3])
        try workspace.selectTab(ids[0])
        clock += 6 * 60
        XCTAssertEqual(sleeper.check(), [], "31 minutes in, nothing has been off screen 30")
        clock += 25 * 60
        XCTAssertEqual(sleeper.check(), [ids[3]], "30 minutes after it left, it sleeps; the guarded tabs don't")
        XCTAssertTrue(awake(ids[1]) && awake(ids[2]) && awake(ids[4]) && awake(ids[0]))

        // Memory pressure. A warning takes the tabs off screen five minutes or more; the one
        // just shown stays. Critical pressure takes the rest that may sleep, oldest first.
        workspace.sessionForTabID(ids[2])?.noteTypedText(key: "field", typed: false)
        try await wake([ids[3]], back: ids[0], in: workspace)
        clock += 2 * 60
        XCTAssertEqual(sleeper.relieve(critical: false), [ids[2]])
        agentTab.agentHeld = false
        XCTAssertEqual(sleeper.relieve(critical: true), [ids[4], ids[3]])
        XCTAssertTrue(awake(ids[1]) && awake(ids[0]), "the never-sleep site and the tab on screen stay")

        // Never turns both off.
        settings.setNeverSleeps("two.example.invalid", false)
        settings.timing = .never
        XCTAssertEqual(sleeper.relieve(critical: true), [])
        clock += 24 * 60 * 60
        XCTAssertEqual(sleeper.check(), [])

        // Never Sleep This Site from the row's menu, on the app's own list.
        try workspace.perform(.neverSleepSite, on: ids[1], in: controller)
        defer { TabSleepSettings.shared.setNeverSleeps("two.example.invalid", false) }
        XCTAssertTrue(TabSleepSettings.shared.neverSleepSites.contains("two.example.invalid"))
        XCTAssertEqual(workspace.commandState(for: ids[1])?.siteNeverSleeps, true)
        try workspace.perform(.neverSleepSite, on: ids[1], in: controller)
        XCTAssertFalse(TabSleepSettings.shared.neverSleepSites.contains("two.example.invalid"))
    }

    /// D6 with a real page: trusted typing marks the tab, deleting the text or the page
    /// clearing it before it hides unmarks it, and the page can't fake either.
    func testTypedTextKeepsATabAwakeUntilTheFieldIsEmptyAgain() async throws {
        let seeded = try await makeSeed()
        let workspace = seeded.workspace
        let ids = seeded.normalIDs
        let window = try XCTUnwrap(seeded.controller.window)
        let session = try XCTUnwrap(workspace.sessionForTabID(ids[0]))
        let webView = try XCTUnwrap(session.webView)
        webView.loadHTMLString("<!doctype html><input id=f><textarea id=t>draft</textarea>", baseURL: URL(string: "https://form.example.invalid/")!)
        for _ in 0..<100 {
            if (try? await webView.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('f')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let hidden = try await webView.evaluateJavaScript("typeof window.webkit?.messageHandlers?.rainFormEdits === 'undefined'")
        XCTAssertEqual(hidden as? Bool, true, "the page can't reach the handler")

        // A page's own input event doesn't count. Like React, the page rewrites the field's
        // default value as the person types, which mustn't hide their text.
        _ = try await webView.evaluateJavaScript("""
            const f = document.getElementById('f');
            f.addEventListener('input', () => { f.defaultValue = f.value; });
            f.value = 'x'; f.dispatchEvent(new Event('input', {bubbles: true})); f.value = ''; f.focus(); true
            """)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(session.holdsTypedText)

        func press(_ characters: String, keyCode: UInt16) throws {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(webView)
            for kind: NSEvent.EventType in [.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
            }
        }
        func eventually(_ value: Bool, _ message: String) async throws {
            for _ in 0..<60 where session.holdsTypedText != value { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(session.holdsTypedText, value, message)
        }
        try press("a", keyCode: 0)
        try await eventually(true, "typing marks it")
        try press("\u{7F}", keyCode: 51)
        try await eventually(false, "deleting the text unmarks it")
        try press("b", keyCode: 11)
        try await eventually(true, "typing again marks it")
        try workspace.selectTab(ids[1])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(session.holdsTypedText, "hidden with the text in it, still held, whatever the default value says")

        // Back on screen, Return sends a one-line field: not held any more. The key waits for
        // the page to be back in the window with the field focused.
        try workspace.selectTab(ids[0])
        for _ in 0..<60 {
            if webView.window != nil {
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(webView)
                let focused = try? await webView.evaluateJavaScript("const f = document.getElementById('f'); f.focus(); document.activeElement === f")
                if focused as? Bool == true { break }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try press("\r", keyCode: 36)
        try await eventually(false, "Return sent it")

        // Typed again, then the page clears the field itself (as after sending) and hides.
        // Whether WebKit counts the test window as visible varies (a locked screen hides every
        // page), so the hide is the page's own `pagehide` here rather than a tab switch.
        try press("c", keyCode: 8)
        try await eventually(true, "typing marks it again")
        _ = try await webView.evaluateJavaScript("document.getElementById('f').value = ''; window.dispatchEvent(new Event('pagehide')); true")
        try await eventually(false, "hidden with the field empty, nothing typed is held")
    }

    private func find(_ identifier: String, in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view.identifier?.rawValue == identifier { return view }
        for child in view.subviews { if let found = find(identifier, in: child) { return found } }
        return nil
    }
}
