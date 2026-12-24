// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Page (element) full screen, as a video player's full-screen button asks for it, from a
/// tab in a real Rain window. Regression: a video in full screen was
/// drawn at the tab's card size in the screen's bottom-left corner, the rest black, because
/// SwiftUI hosted the web view without autoresizing and WebKit's full-screen window sizes it
/// by autoresizing (`WebHostContainer`).
@MainActor
final class ElementFullscreenTests: XCTestCase {
    func testPageFullScreenFillsTheScreenAndReturnsToTheCard() async throws {
        // Opt-in: runs of this test left one display black,
        // with new windows hidden on it, and why is not established (port log, 1.7). Until it
        // is, the install's unit run must not take a display full screen.
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_FULLSCREEN_TEST"] == "1",
                          "Opt in with TEST_RUNNER_RAIN_FULLSCREEN_TEST=1; it takes a display full screen.")
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try XCTSkipIf(session?["CGSSessionScreenIsLocked"] as? Bool == true,
                      "The screen is locked: every window is covered and WebKit refuses full screen. A skip is not a pass.")
        let oldSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
        defer { EngineStore.shared.suppressEnginesForTesting = oldSuppress }
        // Entering full screen activates the app; the test host must hand the keyboard back
        // before the next test (`TestHostIsolationTests`), even when this test fails. In one
        // full run (2026-11-20) a single `deactivate` left the host active for 5 s (why is not
        // established), so it hands the keyboard to the app that had it, and keeps at it.
        let previous = NSWorkspace.shared.frontmostApplication.flatMap {
            $0.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : $0
        }
        addTeardownBlock { @MainActor in
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while NSApp.isActive, ContinuousClock.now < deadline {
                if let previous, !previous.isTerminated { _ = previous.activate(options: []) }
                TestHostActivationGuard.resignIfFront()
                try await Task.sleep(for: .milliseconds(250))
            }
            XCTAssertFalse(NSApp.isActive, "the test host gave the keyboard back (front: "
                + "\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"), "
                + "windows: \(NSApp.windows.filter(\.isVisible).map { String(describing: type(of: $0)) }))")
        }
        let fixture = try PlaylistFixtureServer()
        defer { fixture.stop() }
        fixture.setRoutes(["/v": """
        <html><body style="margin:0"><div id="v" style="width:320px;height:180px;background:#f00">video</div></body></html>
        """])
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/v"))
        let tab = BrowserSession(committedURL: url, rulesLoader: { _ in [] }, webViewFactory: { configuration in
            configuration.websiteDataStore = .nonPersistent()
            return WKWebView(frame: .zero, configuration: configuration)
        })
        let controller = BrowserWindowController(session: tab,
            sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        defer { controller.sealForTeardown() }
        let window = try XCTUnwrap(controller.window)
        // A portrait display when there is one; it is also the spec's portrait case. With separate
        // Spaces per display, only that display goes full screen.
        let screen = try XCTUnwrap(NSScreen.screens.first { $0.frame.height > $0.frame.width }
            ?? NSScreen.screens.first)
        // Nothing may cover the window, not even another app's full-screen space: WebKit
        // refuses full screen for a covered (hidden) page.
        window.level = .floating
        window.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
        window.setFrame(screen.visibleFrame.insetBy(dx: 120, dy: 120), display: true)
        window.orderFront(nil)
        controller.activate()
        let webView = try XCTUnwrap(tab.webView)
        try await waitFor("page loads") {
            webView.url?.path == "/v" && !webView.isLoading && tab.runtime?.hasCommittedDocument == true
        }
        // In one full run (2026-11-20 06:20) the window stayed covered for 10 s, with the
        // screen unlocked and awake; what covered it is not established. Say what did.
        try await waitFor("page visible", diagnostics: { Self.coverage(of: window) }) {
            window.occlusionState.contains(.visible)
        }
        let resting = webView.frame.size

        // `evaluateJavaScript` runs as a user gesture, as the player's button press would.
        // (The async content-world call throws `InvalidTransition` on this SDK.)
        _ = try await webView.evaluateJavaScript(
            "window.fullScreenAnswer = 'pending'; document.getElementById('v').requestFullscreen()"
            + ".then(() => fullScreenAnswer = 'ok', e => fullScreenAnswer = e.message); 0")
        try await waitFor("full screen") { webView.fullscreenState == .inFullscreen }
        let answer = try await webView.evaluateJavaScript("fullScreenAnswer") as? String
        XCTAssertEqual(answer, "ok")
        try await Task.sleep(for: .milliseconds(800))
        let host = try XCTUnwrap(webView.window)
        let content = try XCTUnwrap(host.contentView).bounds
        let placed = webView.convert(webView.bounds, to: nil)
        XCTAssertFalse(host === window, "the page moves to the full-screen window")
        XCTAssertEqual(host.screen?.frame, screen.frame, "full screen stays on the test's display")
        XCTAssertEqual(host.frame.width, try XCTUnwrap(host.screen).frame.width, accuracy: 1)
        XCTAssertEqual(placed.minX, content.minX, accuracy: 1.5, "the page starts at the screen's edge")
        XCTAssertEqual(placed.maxY, content.maxY, accuracy: 1.5, "the page reaches the screen's top")
        XCTAssertEqual(placed.width, content.width, accuracy: 1.5, "the page fills the screen's width")
        XCTAssertEqual(placed.height, content.height, accuracy: 1.5, "the page fills the screen's height")
        let full = try await webView.evaluateJavaScript("innerWidth") as? Double
        XCTAssertEqual(full ?? 0, Double(content.width), accuracy: 2, "the page lays out at full-screen width")

        _ = try await webView.evaluateJavaScript("document.exitFullscreen(); 0")
        try await waitFor("full screen ends") { webView.fullscreenState == .notInFullscreen }
        try await Task.sleep(for: .milliseconds(800))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(webView.window === window, "the page returns to its card")
        XCTAssertEqual(webView.frame.size, resting, "the page fills the card again")
        let back = try await webView.evaluateJavaScript("innerWidth") as? Double
        XCTAssertEqual(back ?? 0, Double(resting.width), accuracy: 2, "the page lays out at the card's width again")
    }

    /// The window's own state, the session's, and every on-screen window above it that
    /// overlaps it (owner and layer; titles need Screen Recording, which the host lacks).
    private static func coverage(of window: NSWindow) -> String {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let frame = window.frame
        let mine = CGRect(x: frame.minX, y: primary - frame.maxY, width: frame.width, height: frame.height)
        let own = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber))
            as? [[String: Any]])?.first
        let onscreen = own?[kCGWindowIsOnscreen as String] as? Bool ?? false
        let above = (CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow],
                                                CGWindowID(window.windowNumber)) as? [[String: Any]] ?? [])
            .compactMap { info -> String? in
                guard let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
                        .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                      bounds.intersects(mine) else { return nil }
                return "\(info[kCGWindowOwnerName as String] as? String ?? "?")@\(info[kCGWindowLayer as String] as? Int ?? -1)"
                    + " \(Int(bounds.minX)),\(Int(bounds.minY)) \(Int(bounds.width))x\(Int(bounds.height))"
            }
        return "occlusion=\(window.occlusionState.rawValue) visible=\(window.isVisible) onscreen=\(onscreen) "
            + "activeSpace=\(window.isOnActiveSpace) screen=\(window.screen?.localizedName ?? "none") frame=\(frame) "
            + "front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none") "
            + "displayAsleep=\(CGDisplayIsAsleep(CGMainDisplayID()) != 0) "
            + "locked=\(session?["CGSSessionScreenIsLocked"] as? Bool ?? false) above=[\(above.joined(separator: "; "))]"
    }

    private func waitFor(_ condition: String, diagnostics: (() -> String)? = nil,
                         _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(condition)" + (diagnostics.map { ": \($0())" } ?? ""))
                throw ElementFullscreenTimeout.expired
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

private enum ElementFullscreenTimeout: Error { case expired }
