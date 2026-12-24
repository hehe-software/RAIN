// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// `mac-card-chrome` D1/D2: with no top line the page card reaches up under AppKit's
/// transparent titlebar, where a titlebar accessory forwards clicks. A real click just
/// under the window's top edge must reach the page (a link opens),
/// with the sidebar shown and hidden; the band's doors and the frame around the card are
/// reached through the same route. Regression: the accessory's clip
/// view once took every click meant for the controls under it.
@MainActor
final class TitlebarClickTests: XCTestCase {
    func testClicksUnderTheWindowTopReachThePageTheDoorsAndTheFrame() async throws {
        let appearance = BrowserAppearanceSettings.shared
        let oldSide = appearance.sidebarSide
        let oldSuppress = EngineStore.shared.suppressEnginesForTesting
        appearance.sidebarSide = .leading
        EngineStore.shared.suppressEnginesForTesting = true
        defer {
            appearance.sidebarSide = oldSide
            EngineStore.shared.suppressEnginesForTesting = oldSuppress
        }
        let fixture = try PlaylistFixtureServer()
        defer { fixture.stop() }
        // The link fills the page's top 40 px; the page records where each press landed.
        fixture.setRoutes([
            "/top": """
            <html><head><title>Top</title></head><body style="margin:0">
            <a id="top" href="/next" style="display:block;height:40px;background:#eee">top link</a>
            <script>window.downs = []; addEventListener('mousedown', e => downs.push(e.clientY));</script>
            </body></html>
            """,
            "/next": "<html><head><title>Next</title></head><body>next</body></html>",
        ])
        let top = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/top"))
        let session = BrowserSession(committedURL: top, rulesLoader: { _ in [] }, webViewFactory: { configuration in
            configuration.websiteDataStore = .nonPersistent()
            return WKWebView(frame: .zero, configuration: configuration)
        })
        let controller = BrowserWindowController(session: session,
            sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        defer { controller.sealForTeardown() }
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        window.orderFront(nil)
        controller.activate()
        let themeFrame = try XCTUnwrap(window.contentView?.superview)
        let webView = try XCTUnwrap(session.webView)

        func waitFor(_ condition: String, _ predicate: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while try await !predicate() {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Timed out waiting for \(condition)")
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        func loaded(_ path: String) async throws {
            try await waitFor("\(path) loads") {
                webView.url?.path == path && !webView.isLoading && session.runtime?.hasCommittedDocument == true
            }
        }
        /// What the window's own hit-testing finds at a window point: the theme frame, titlebar
        /// accessory included, as `NSWindow.sendEvent` routes a press.
        func target(at point: NSPoint) -> NSView? {
            themeFrame.hitTest(themeFrame.convert(point, from: nil))
        }
        /// A press delivered where the window's hit-test sends it. (The test host is never the
        /// active app, so `sendEvent` would treat it as a first click that only activates the
        /// window; the system's own events are covered on screen by `AddressFieldUITests`.)
        func click(at point: NSPoint) throws {
            let hit = try XCTUnwrap(target(at: point))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
            }
        }

        try await loaded("/top")
        for layout in ["sidebar shown", "sidebar hidden"] {
            if layout == "sidebar hidden" {
                controller.toggleSidebar(nil)
                try await waitFor("the sidebar hides") { !controller.sidebarMotionActive && controller.compactMode.state == .hidden }
            }
            window.contentView?.layoutSubtreeIfNeeded()
            let card = controller.pageSurfaceView.convert(controller.pageSurfaceView.bounds, to: nil)
            let topEdge = window.contentView?.convert(window.contentView?.bounds ?? .zero, to: nil).maxY ?? 0
            // 20 pt under the window's top: inside the card, under AppKit's titlebar.
            let point = NSPoint(x: card.midX, y: topEdge - 20)
            XCTAssertTrue(card.contains(point), layout)
            // SwiftUI swaps the web view in a turn after the load commits.
            do {
                try await waitFor("\(layout): the web view is under the window's top") {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return target(at: point)?.isDescendant(of: webView) == true
                }
            } catch {
                let web = webView.window == nil ? "not in the window" : "\(webView.convert(webView.bounds, to: nil))"
                XCTFail("\(layout): \(target(at: point).map { String(describing: type(of: $0)) } ?? "nil") at \(point); web view \(web), showingPage \(session.showingPage)")
                throw error
            }
            try click(at: point)
            try await waitFor("\(layout): the press reaches the page") {
                (try await webView.evaluateJavaScript("downs.length") as? Int ?? 0) > 0
            }
            try await loaded("/next")
            // The frame above the card, under the titlebar, is window chrome: it drags and zooms.
            let frameTop = NSPoint(x: card.midX, y: (card.maxY + topEdge) / 2)
            XCTAssertTrue(target(at: frameTop) is WindowFrameDragView, layout)
            // So is the frame beside the card, below the titlebar.
            let frameSide = NSPoint(x: card.maxX + (window.frame.width - card.maxX) / 2, y: card.midY)
            XCTAssertTrue(target(at: frameSide) is WindowFrameDragView, layout)
            session.enqueueLoad(top)
            try await loaded("/top")
        }
        // The band's doors, under the titlebar too, take their own clicks.
        controller.toggleSidebar(nil)
        try await waitFor("the sidebar shows") { !controller.sidebarMotionActive && controller.compactMode.state == .docked }
        window.contentView?.layoutSubtreeIfNeeded()
        let doors = controller.sidebarWindowControls.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        XCTAssertEqual(doors.count, 3)
        for door in doors {
            let frame = door.convert(door.bounds, to: nil)
            XCTAssertTrue(target(at: NSPoint(x: frame.midX, y: frame.midY))?.isDescendant(of: door) == true,
                          door.accessibilityIdentifier())
        }
    }
}
