// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import WebKit
import XCTest
@testable import RainMac

/// Address Return follows the window interaction gate. Loads stay inside a `WKWebView` subclass.
@MainActor
final class BrowserToolbarSuspensionTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        let defaults = TestHostIsolation.defaults
        let key = BrowserAppearanceSettings.websiteDarkModeKey
        let previous = defaults.object(forKey: key)
        defaults.set(BrowserAppearanceSettings.WebsiteDarkMode.off.rawValue, forKey: key)
        addTeardownBlock {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
    }

    /// The same real window keeps the page a card in its frame (`mac-card-chrome` D1) and
    /// moves its native controls as the sidebar hides and changes sides; a page's theme
    /// colour never reaches the chrome or the address field.
    func testCardSidebarFoldAndNeutralChromeFlow() async throws {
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
        fixture.setRoutes([
            "/tint": "<html><head><meta name=\"theme-color\" content=\"#c9a227\"><title>Tint fixture</title></head><body>Chrome fixture</body></html>",
            "/white": "<html><head><meta name=\"theme-color\" content=\"rgba(255,255,255,0.98)\"><title>White fixture</title></head><body style=\"background:white\">White page</body></html>",
        ])
        defer { fixture.stop() }
        let whiteURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/white"))
        let session = BrowserSession(committedURL: whiteURL, rulesLoader: { _ in [] }, webViewFactory: { configuration in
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
        XCTAssertNotNil(session.runtime, "Activating a restored tab must create its runtime")
        controller.resizeSidebar(to: 280)
        let root = try XCTUnwrap(window.contentView)
        let surface = controller.pageSurfaceView
        let lights = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            try XCTUnwrap(window.standardWindowButton($0))
        }
        let titlebar = try XCTUnwrap(window.titlebarAccessoryViewControllers.compactMap { $0.view as? TitlebarControlsView }.first)
        let doors = controller.sidebarWindowControls.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(doors.map { $0.accessibilityIdentifier() }, ["toolbar.back", "toolbar.forward", "toolbar.reload"])
        /// The lights ride the column: in its top band while it shows, hidden with it.
        func lightsStayInPlace(hidden: Bool) -> Bool {
            if hidden { return lights.allSatisfy(\.isHidden) }
            let panel = controller.sidebarPanelView
            let panelFrame = panel.convert(panel.bounds, to: root)
            let frames = lights.map { $0.convert($0.bounds, to: root) }
            return lights.allSatisfy { !$0.isHidden } && zip(frames, ChromeTokens.Arc.bandLightsCenterX).allSatisfy { frame, x in
                abs(frame.midX - (panelFrame.minX + x)) < 0.5
                    && abs(frame.midY - (root.bounds.maxY - ChromeTokens.Arc.bandLightsCenterY)) < 0.5
            } && frames.allSatisfy { panelFrame.contains($0) }
        }
        func geometryMatches(hidden: Bool, trailing: Bool = false) -> Bool {
            root.layoutSubtreeIfNeeded()
            controller.positionTitlebarControls()
            let frame = surface.convert(surface.bounds, to: root)
            let sidebarFrame = controller.sidebarWindowControls.convert(controller.sidebarWindowControls.bounds, to: root)
            let panel = controller.sidebarPanelView
            let panelFrame = panel.convert(panel.bounds, to: root)
            let page = controller.pageContentView
            let pageFrame = page.convert(page.bounds, to: root)
            let width = SidebarWidthPolicy.clamp(controller.sidebarPolicy.expandedWidth, windowWidth: window.frame.width)
            // The card sits in the frame on every side, and meets a docked column at its edge.
            let inset = ChromeTokens.Arc.cardFrame
            let left = !hidden && !trailing ? panelFrame.maxX : root.bounds.minX + inset
            let right = !hidden && trailing ? panelFrame.minX : root.bounds.maxX - inset
            return !controller.sidebarMotionActive
                && abs(frame.minX - left) < 1 && abs(frame.maxX - right) < 1
                && abs(frame.minY - (root.bounds.minY + inset)) < 1
                && abs(frame.maxY - (root.bounds.maxY - inset)) < 1
                // No top line: the page fills the card.
                && abs(pageFrame.minX - frame.minX) < 1 && abs(pageFrame.maxX - frame.maxX) < 1
                && abs(pageFrame.minY - frame.minY) < 1 && abs(pageFrame.maxY - frame.maxY) < 1
                && (hidden || (abs(sidebarFrame.width - width) < 1
                    && abs(sidebarFrame.height - ChromeTokens.Arc.bandHeight) < 0.5
                    && abs(sidebarFrame.maxY - root.bounds.maxY) < 0.5))
                // A flush column: the window's full height at its edge, square and unstroked.
                && (hidden || (abs(panelFrame.minY - root.bounds.minY) < 0.5
                    && abs(panelFrame.maxY - root.bounds.maxY) < 0.5
                    && abs(trailing ? root.bounds.maxX - panelFrame.maxX : panelFrame.minX) < 0.5
                    && (panel.layer?.cornerRadius ?? 0) == 0 && (panel.layer?.borderWidth ?? 0) == 0))
                && surface.layer?.cornerRadius == ChromeTokens.Arc.cardRadius
                && surface.layer?.cornerCurve == .continuous
                && (surface.layer?.borderWidth ?? 0) > 0
                && (surface.superview?.layer?.shadowOpacity ?? 0) > 0
                && page.layer?.cornerRadius == 0
                && page.layer?.borderWidth == 0
                && page.superview?.layer?.shadowOpacity == 0
                && lightsStayInPlace(hidden: hidden)
        }
        func assertControlsDoNotOverlap(file: StaticString = #filePath, line: UInt = #line) {
            // The lights and the band's doors never overlap, down to the narrowest column.
            let controls = lights.filter { !$0.isHidden } + doors.filter { !$0.isHiddenOrHasHiddenAncestor }
            let frames = controls.map { $0.convert($0.bounds, to: root) }
            for (index, frame) in frames.enumerated() {
                for other in frames.dropFirst(index + 1) {
                    XCTAssertFalse(frame.intersects(other), "Window controls overlap", file: file, line: line)
                }
            }
        }
        try await waitFor("the shown card sits in its frame beside the column") {
            geometryMatches(hidden: false)
        }
        XCTAssertNil(window.toolbar)
        XCTAssertTrue(geometryMatches(hidden: false))
        assertControlsDoNotOverlap()
        let oldWindowAppearance = window.appearance
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            try await waitFor("the card keeps its hairline and shadow in \(name.rawValue)") {
                geometryMatches(hidden: false)
            }
            assertControlsDoNotOverlap()
        }
        window.appearance = oldWindowAppearance
        // Restored sessions must bind the newly created WebKit view.
        try await waitFor("restored fixture finishes loading a committed page with a theme color") {
            return session.showingPage && session.runtime?.hasCommittedDocument == true
                && session.webView?.url == whiteURL && session.webView?.isLoading == false
                && session.webView?.themeColor != nil
        }
        // Regression: a hide/show at 800 left the drag cap at 380 after enlargement.
        window.setFrame(NSRect(x: -4000, y: -4000, width: 800, height: 500), display: false)
        controller.resizeSidebar(to: 275)
        controller.toggleSidebar(nil)
        try await waitFor("small window hides its sidebar") { geometryMatches(hidden: true) }
        controller.toggleSidebar(nil)
        try await waitFor("small window restores its sidebar") { geometryMatches(hidden: false) }
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1600, height: 1000), display: false)
        try await waitFor("enlarged window settles without changing the preferred width") { geometryMatches(hidden: false) }
        let split = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? BrowserSplitViewController }.first)
        split.splitView.setPosition(500, ofDividerAt: 0)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.sidebarWindowControls.bounds.width, 500, accuracy: 1,
                       "Enlarging must reopen the divider's drag range even when no width settle was needed")
        controller.resizeSidebar(to: 500)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 800, height: 500), display: false)
        try await waitFor("shrinking clamps the sidebar and keeps the preferred width") { geometryMatches(hidden: false) }
        XCTAssertEqual(controller.sidebarWindowControls.bounds.width, 380, accuracy: 1)
        XCTAssertEqual(controller.sidebarPolicy.expandedWidth, 500)
        // Exercise the actual split and native titlebar at both size extremes, on both sides.
        for size in [NSSize(width: 800, height: 500), NSSize(width: 1600, height: 1000)] {
            window.setFrame(NSRect(origin: NSPoint(x: -4000, y: -4000), size: size), display: false)
            for requestedWidth: CGFloat in [163, 275, 500] {
                controller.resizeSidebar(to: requestedWidth)
                for side in [BrowserAppearanceSettings.SidebarSide.leading, .trailing] {
                    appearance.sidebarSide = side
                    let trailing = side == .trailing
                    try await waitFor("shown card at \(size), width \(requestedWidth), side \(side)") {
                        geometryMatches(hidden: false, trailing: trailing)
                    }
                    let sidebarFrame = controller.sidebarWindowControls.convert(controller.sidebarWindowControls.bounds, to: root)
                    XCTAssertEqual(sidebarFrame.width, min(requestedWidth, size.width - ChromeTokens.Arc.sidebarWindowSlack), accuracy: 1)
                    XCTAssertTrue(geometryMatches(hidden: false, trailing: trailing))
                    assertControlsDoNotOverlap()
                    controller.toggleSidebar(nil)
                    try await waitFor("hidden card at \(size), width \(requestedWidth), side \(side)") {
                        geometryMatches(hidden: true)
                    }
                    XCTAssertTrue(geometryMatches(hidden: true))
                    assertControlsDoNotOverlap()
                    controller.toggleSidebar(nil)
                    try await waitFor("sidebar restores its clamped width") {
                        geometryMatches(hidden: false, trailing: trailing)
                    }
                }
            }
        }
        // Regression: a revealed compact overlay kept its fixed 500 pt width on shrink.
        controller.resizeSidebar(to: 500)
        controller.peekSidebarForTest()
        let overlay = try XCTUnwrap(controller.foldHost?.overlay)
        let panel = controller.sidebarPanelView
        for side in [BrowserAppearanceSettings.SidebarSide.leading, .trailing] {
            appearance.sidebarSide = side
            for size in [NSSize(width: 800, height: 500), NSSize(width: 1600, height: 1000)] {
                window.setFrame(NSRect(origin: NSPoint(x: -4000, y: -4000), size: size), display: false)
                let expectedWidth = min(500, size.width - ChromeTokens.Arc.sidebarWindowSlack)
                try await waitFor("compact overlay follows resize on \(side) at \(size)") {
                    root.layoutSubtreeIfNeeded()
                    return !overlay.isHidden && abs(panel.bounds.width - expectedWidth) < 1
                }
                let panelFrame = panel.convert(panel.bounds, to: root)
                let edge = side == .leading ? panelFrame.minX : root.bounds.maxX - panelFrame.maxX
                // Peeking: the same flush column over the page, its shadow along the column.
                XCTAssertEqual(edge, 0, accuracy: 1)
                XCTAssertEqual(panelFrame.minY, root.bounds.minY, accuracy: 1)
                XCTAssertEqual(panelFrame.maxY, root.bounds.maxY, accuracy: 1)
                XCTAssertGreaterThan(try XCTUnwrap(overlay.layer?.shadowOpacity), 0)
                let shadow = try XCTUnwrap(overlay.layer?.shadowPath).boundingBox
                XCTAssertEqual(shadow, panel.convert(panel.bounds, to: overlay))
                XCTAssertTrue(lightsStayInPlace(hidden: false), "the lights arrive with a peek")
            }
        }
        controller.endPeekForTest()
        appearance.sidebarSide = .leading
        controller.resizeSidebar(to: 275)
        try await waitFor("compact overlay returns to the docked sidebar") { geometryMatches(hidden: false) }
        // Full screen: AppKit owns the lights and the card fills the screen with no frame or
        // rounding, from entry until exit completes; then the frame comes back.
        appearance.sidebarSide = .trailing
        try await waitFor("trailing sidebar before full-screen entry") { geometryMatches(hidden: false, trailing: true) }
        let notification = Notification(name: NSWindow.willEnterFullScreenNotification, object: window)
        controller.windowWillEnterFullScreen(notification)
        func assertCardFillsTheScreen(file: StaticString = #filePath, line: UInt = #line) {
            root.layoutSubtreeIfNeeded()
            controller.positionTitlebarControls()
            let frame = surface.convert(surface.bounds, to: root)
            let panel = controller.sidebarPanelView
            let panelFrame = panel.convert(panel.bounds, to: root)
            XCTAssertEqual(frame.minX, root.bounds.minX, accuracy: 1, file: file, line: line)
            XCTAssertEqual(frame.maxX, panelFrame.minX, accuracy: 1, file: file, line: line)
            XCTAssertEqual(frame.minY, root.bounds.minY, accuracy: 1, file: file, line: line)
            XCTAssertEqual(frame.maxY, root.bounds.maxY, accuracy: 1, file: file, line: line)
            XCTAssertEqual(surface.layer?.cornerRadius, 0, file: file, line: line)
            XCTAssertEqual(surface.layer?.borderWidth, 0, file: file, line: line)
            XCTAssertEqual(surface.superview?.layer?.shadowOpacity, 0, file: file, line: line)
        }
        assertCardFillsTheScreen()
        controller.windowDidEnterFullScreen(notification)
        // A titlebar layout/reveal must not bring the frame back.
        titlebar.needsLayout = true
        titlebar.layoutSubtreeIfNeeded()
        assertCardFillsTheScreen()
        controller.windowWillExitFullScreen(notification)
        assertCardFillsTheScreen()
        controller.windowDidExitFullScreen(notification)
        try await waitFor("trailing sidebar after full-screen exit") { geometryMatches(hidden: false, trailing: true) }
        assertControlsDoNotOverlap()
        appearance.sidebarSide = .leading
        try await waitFor("leading sidebar after full-screen flow") { geometryMatches(hidden: false) }
        // Regression: ⌘S did nothing. The window takes it before the page,
        // on a Latin or a Russian layout (same key, "ы"); ⇧⌘S stays Save As.
        do {
            func keyDown(_ characters: String, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
                try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 1))
            }
            XCTAssertFalse(controller.sidebarPolicy.isCollapsed)
            XCTAssertTrue(window.performKeyEquivalent(with: try keyDown("s", .command)))
            XCTAssertTrue(controller.sidebarPolicy.isCollapsed)
            XCTAssertTrue(window.performKeyEquivalent(with: try keyDown("ы", .command)))
            XCTAssertFalse(controller.sidebarPolicy.isCollapsed)
            XCTAssertFalse(SplitAwareWindow.isRainFirst(try keyDown("S", [.command, .shift])))
            try await waitFor("⌘S leaves the sidebar shown") { geometryMatches(hidden: false) }
        }
        // The fold (`mac-sidebar-fold` D2, revised 2026-11-27), with motion on, stepped
        // frame by frame over the real loaded page. Regression: the page
        // slid at its old width and resized only when the sidebar landed, so centred content
        // overshot by half the column and jumped back ("hits an invisible wall and shakes"),
        // and a Hide jumped it the other way at the start. Now the card's near edge follows
        // the sidebar every frame: centred content moves one way, never past its end, in
        // small steps; the column and the card never overlap or part by more than the
        // card's frame; the handoff draws nothing new; a reversal continues from the drawn
        // frame.
        do {
            // Measure the app's motion, not this Mac's Reduce Motion setting.
            let previousMotion = appearance.motion
            appearance.motion = .full
            Motion.playsInTestHost = true
            let fold = try XCTUnwrap(controller.foldHost)
            fold.stepsFoldManually = true
            defer {
                fold.stepsFoldManually = false
                Motion.playsInTestHost = false
                appearance.motion = previousMotion
            }
            struct Drawn { let card: CGRect; let column: CGRect?; let lights: [CGFloat] }
            func drawn() -> Drawn {
                let card = surface.convert(surface.bounds, to: root)
                let column = fold.overlay.isHidden ? nil : fold.overlay.convert(fold.overlay.bounds, to: root)
                // A window button is drawn at its frame plus the fold's translation.
                let lightXs = lights.map { $0.convert($0.bounds, to: root).midX + ($0.layer?.transform.m41 ?? 0) }
                return Drawn(card: card, column: column, lights: lightXs)
            }
            /// The column and the card never overlap or part by more than the card's frame,
            /// and the window buttons ride the column.
            func together(_ frames: [Drawn], _ name: String) {
                for frame in frames {
                    guard let column = frame.column else { continue }
                    let gap = frame.card.minX - column.maxX
                    XCTAssertTrue(gap > -0.6 && gap < ChromeTokens.Arc.cardFrame + 0.6,
                                  "\(name): the column and the card stay together (gap \(gap))")
                    for (x, offset) in zip(frame.lights, ChromeTokens.Arc.bandLightsCenterX) {
                        XCTAssertEqual(x - column.minX, offset, accuracy: 1, "\(name): the window buttons ride the column")
                    }
                }
            }
            /// Steps the fold in flight at 120 Hz from `elapsed` until it settles.
            func steps(from elapsed: Double = 0, until stop: Double = .infinity) throws -> [Drawn] {
                let duration = try XCTUnwrap(fold.foldDuration)
                var frames: [Drawn] = []
                var t = elapsed
                while controller.sidebarMotionActive, t < min(stop, duration + 0.1) {
                    t += 1.0 / 120
                    fold.stepFold(toElapsed: min(t, stop))
                    frames.append(drawn())
                }
                return frames
            }
            func glides(_ frames: [Drawn], _ name: String) {
                let centres = frames.map(\.card.midX)
                guard let first = centres.first, let last = centres.last else { return XCTFail("\(name): no frames") }
                let travel = abs(last - first)
                XCTAssertGreaterThan(travel, 50, "\(name): centred content travels")
                let direction: CGFloat = last > first ? 1 : -1
                for (a, b) in zip(centres, centres.dropFirst()) {
                    XCTAssertGreaterThanOrEqual((b - a) * direction, -0.5, "\(name): centred content never moves back")
                    XCTAssertLessThanOrEqual(abs(b - a), travel * 0.2, "\(name): centred content never jumps")
                }
                for frame in frames {
                    XCTAssertLessThanOrEqual((frame.card.midX - last) * direction, 0.5, "\(name): never past its end")
                }
                together(frames, name)
                XCTAssertTrue(lights.allSatisfy { CATransform3DIsIdentity($0.layer?.transform ?? CATransform3DIdentity) },
                              "\(name): the handoff gives the window buttons their own frames back")
            }
            let docked = drawn()
            controller.toggleSidebar(nil)
            XCTAssertTrue(controller.sidebarMotionActive)
            glides([docked] + (try steps()), "hide")
            XCTAssertTrue(geometryMatches(hidden: true))
            XCTAssertTrue(fold.overlay.isHidden)
            let hidden = drawn()
            controller.toggleSidebar(nil)
            glides([hidden] + (try steps()), "show")
            XCTAssertTrue(geometryMatches(hidden: false))
            XCTAssertEqual(drawn().card, docked.card, "a hide and a show give the card its frame back")
            // Reversals, both ways, 60 ms in: every part turns from the frame last drawn, with
            // its velocity there; nothing jumps or parts at the turn.
            let span = abs(docked.card.midX - hidden.card.midX)
            func turns(_ name: String, from rest: Drawn) throws {
                controller.toggleSidebar(nil)
                let out = try steps(until: 0.06)
                controller.toggleSidebar(nil)
                let back = try steps()
                let turn = [rest] + out + back
                for (a, b) in zip(turn.map(\.card.midX), turn.dropFirst().map(\.card.midX)) {
                    XCTAssertLessThanOrEqual(abs(b - a), span * 0.2, "\(name): no jump at the turn")
                }
                together(turn, name)
            }
            try turns("hide turned back", from: docked)
            XCTAssertTrue(geometryMatches(hidden: false))
            controller.toggleSidebar(nil)
            _ = try steps()
            try turns("show turned back", from: hidden)
            XCTAssertTrue(geometryMatches(hidden: true))
            // Left to its own clock (a display link, or a timer where nothing draws), a fold
            // lands, and nothing it superseded acts later.
            fold.stepsFoldManually = false
            controller.toggleSidebar(nil)
            try await waitFor("the fold lands on its own") { geometryMatches(hidden: false) }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertTrue(geometryMatches(hidden: false))
            XCTAssertFalse(fold.overlay.isHidden)
            XCTAssertEqual(fold.target, .docked)
            XCTAssertEqual(try XCTUnwrap(window.contentViewController?.children.first as? BrowserSplitViewController)
                .reservationView?.bounds.width ?? 0,
                SidebarWidthPolicy.clamp(controller.sidebarPolicy.expandedWidth, windowWidth: window.frame.width), accuracy: 1)
            XCTAssertTrue(lightsStayInPlace(hidden: false))
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/tint"))
        session.enqueueLoad(url)
        try await waitFor("second fixture commits") {
            session.webView?.url == url && session.webView?.isLoading == false && session.webView?.themeColor != nil
        }
        // Back in the sidebar's band loads the previous page (`mac-card-chrome` D3); with
        // nothing further back it is dimmed and inert.
        let backDoor = doors[0]
        try await waitFor("Back is available after a second page") { backDoor.isEnabled && backDoor.alphaValue == 1 }
        backDoor.performClick(nil)
        try await waitFor("Back returns to the first page") {
            session.webView?.url == whiteURL && session.webView?.isLoading == false && !backDoor.isEnabled
        }
        XCTAssertLessThan(backDoor.alphaValue, 1)
        XCTAssertTrue(doors[1].isEnabled, "Forward is available after Back")
        XCTAssertEqual((doors[1] as? HistoryNavigationButton)?.historyMenu().items.count, 1, "holding Forward lists the page ahead")
        // Regression: the held list opened over the button, so the first
        // entry sat under the pointer and the release chose it. It hangs below the button.
        let forwardDoor = try XCTUnwrap(doors[1] as? HistoryNavigationButton)
        let origin = forwardDoor.convert(forwardDoor.historyMenuOrigin, to: nil)
        XCTAssertLessThan(origin.y, forwardDoor.convert(forwardDoor.bounds, to: nil).minY, "the history list hangs under the button")
        // Regression: ending address editing blocked in NSTextCheckingController.
        controller.toolbarAddress.endEditing()
        let sharedEditor = try XCTUnwrap(window.fieldEditor(true, for: nil) as? NSTextView)
        // Compare the shared editor in the same control context on both sides.
        // AppKit installs a field's completion policy when it begins editing;
        // a freshly created, unattached editor is not Find's baseline.
        func findQuery(in view: NSView) -> NSSearchField? {
            if view.identifier?.rawValue == "findBar.query" { return view as? NSSearchField }
            return view.subviews.lazy.compactMap { findQuery(in: $0) }.first
        }
        controller.presentFind()
        let findField = try XCTUnwrap(findQuery(in: root))
        XCTAssertTrue(findField.currentEditor() === sharedEditor)
        let originalSpellChecking = sharedEditor.isContinuousSpellCheckingEnabled
        let originalCheckingTypes = sharedEditor.enabledTextCheckingTypes
        window.makeFirstResponder(nil)
        let originalIdleCheckingTypes = sharedEditor.enabledTextCheckingTypes
        controller.hideFindBanner(nil)
        let addressField = controller.toolbarAddress.field
        let dedicatedEditor = try XCTUnwrap(addressField.cell?.fieldEditor(for: addressField))
        XCTAssertFalse(dedicatedEditor === sharedEditor)
        XCTAssertFalse(dedicatedEditor.isContinuousSpellCheckingEnabled)
        XCTAssertEqual(dedicatedEditor.enabledTextCheckingTypes, 0)
        // The address field and its suggestions keep their own neutral colours while the page's
        // theme changes (`mac-card-chrome` D9), with readable editing and selection, and the
        // list hangs under the field at its width.
        controller.focusAddress()
        try await waitFor("address editor receives focus") { controller.commandBarFieldIsFocused }
        controller.testingSetCommandBarQuery("example.invalid")
        for (theme, components) in [("#112233", [17, 34, 51]), ("#ffffff", [255, 255, 255]), ("#E53935", [229, 57, 53])] {
            _ = try await session.webView?.evaluateJavaScript(
                "document.querySelector('meta[name=\"theme-color\"]').content = '\(theme)'"
            )
            try await waitFor("the page publishes its theme colour") {
                root.layoutSubtreeIfNeeded()
                guard let theme = session.webView?.themeColor?.usingColorSpace(.sRGB) else { return false }
                return zip([theme.redComponent, theme.greenComponent, theme.blueComponent], components)
                    .allSatisfy { abs($0 - CGFloat($1) / 255) < 0.001 }
            }
            let address = controller.toolbarAddress
            let editor = try XCTUnwrap(address.field.currentEditor() as? NSTextView)
            XCTAssertTrue(editor === dedicatedEditor)
            XCTAssertFalse(editor === sharedEditor)
            XCTAssertFalse(editor.isContinuousSpellCheckingEnabled)
            XCTAssertEqual(editor.enabledTextCheckingTypes, 0)
            XCTAssertEqual(editor.textColor, address.chromeForeground)
            let selection = try XCTUnwrap(editor.selectedTextAttributes[.backgroundColor] as? NSColor)
            let fill = try XCTUnwrap(address.containerFillColor.usingColorSpace(.sRGB))
            let foreground = address.chromeForeground
            var neutral = NSColor.clear
            address.effectiveAppearance.performAsCurrentDrawingAppearance {
                neutral = ChromeTokens.Arc.cardGround.color(dark: SidebarAppearance.isDark).usingColorSpace(.sRGB)!
            }
            XCTAssertEqual(fill.alphaComponent, 1)
            XCTAssertEqual(fill.redComponent, neutral.redComponent, accuracy: 0.002, "The page's theme must not tint the field: \(theme)")
            XCTAssertGreaterThanOrEqual(ToolbarAddressView.contrastRatio(foreground, fill), 4.5, theme)
            XCTAssertGreaterThanOrEqual(ToolbarAddressView.contrastRatio(foreground,
                ToolbarAddressView.composite(selection, over: fill)), 4.5, theme)
            let panelView = try XCTUnwrap(controller.commandBarWindow?.contentView)
            let panelLayer = try XCTUnwrap(panelView.layer)
            let panelFill = try XCTUnwrap(panelLayer.backgroundColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
            XCTAssertEqual(panelFill.alphaComponent, 1)
            XCTAssertEqual(panelFill.redComponent, neutral.redComponent, accuracy: 0.002, "The list matches the field: \(theme)")
            XCTAssertGreaterThanOrEqual(ToolbarAddressView.contrastRatio(foreground, panelFill), 4.5, theme)
            func rowSurfaces(in view: NSView) -> [CommandBarRowSurface] {
                (view as? CommandBarRowSurface).map { [$0] }
                    ?? view.subviews.flatMap { rowSurfaces(in: $0) }
            }
            let surfaces = rowSurfaces(in: panelView)
            XCTAssertFalse(surfaces.isEmpty)
            for surface in surfaces {
                let chosen = surface.isChosen, pressed = surface.isPressed
                defer { surface.isChosen = chosen; surface.isPressed = pressed }
                // Idle, selected/hovered, and pressed text use their actual drawing backgrounds.
                for (selected, pressing) in [(false, false), (true, false), (false, true)] {
                    surface.isChosen = selected
                    surface.isPressed = pressing
                    let background = surface.textBackground
                    XCTAssertGreaterThanOrEqual(ToolbarAddressView.contrastRatio(surface.foreground, background), 4.5, theme)
                    XCTAssertGreaterThanOrEqual(ToolbarAddressView.contrastRatio(
                        ToolbarAddressView.composite(surface.secondaryColor, over: background), background), 4.5, theme)
                }
            }
            let panelFrame = try XCTUnwrap(controller.commandBarFrame)
            let fieldFrame = window.convertToScreen(address.convert(address.bounds, to: nil))
            XCTAssertEqual(panelFrame.width, fieldFrame.width, accuracy: 1)
            XCTAssertEqual(panelFrame.minX, fieldFrame.minX, accuracy: 1)
            XCTAssertEqual(panelFrame.maxY, fieldFrame.minY - 6, accuracy: 1)
        }
        // Light or dark changing with the list open: the list follows at once (mac-controls
        // slice 3; it kept the appearance it opened in).
        let appearanceSettings = BrowserAppearanceSettings.shared
        let priorAppearance = appearanceSettings.appearance
        defer { appearanceSettings.appearance = priorAppearance }
        let listLayer = try XCTUnwrap(controller.commandBarWindow?.contentView?.layer)
        for flip in [BrowserAppearanceSettings.Appearance.dark, .light] {
            appearanceSettings.appearance = flip
            let expected = try XCTUnwrap(ChromeTokens.Arc.cardGround.color(dark: flip == .dark).usingColorSpace(.sRGB))
            try await waitFor("the open list follows \(flip)") {
                guard let fill = listLayer.backgroundColor.flatMap({ NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }) else { return false }
                return abs(fill.redComponent - expected.redComponent) < 0.002
            }
        }
        // Regression: standard blue selection over saturated orange failed 4.5:1.
        let orange = NSColor(srgbRed: 1, green: 64.0 / 255, blue: 0, alpha: 1)
        let fill = NSColor.black.withAlphaComponent(0.09)
        let selection = ToolbarAddressView.selectionBackground(
            strip: orange, fill: fill,
            accent: NSColor(srgbRed: 0, green: 122.0 / 255, blue: 1, alpha: 1), foreground: .black
        )
        XCTAssertGreaterThanOrEqual(ToolbarAddressView.contrastRatio(.black, ToolbarAddressView.composite(
            selection, over: ToolbarAddressView.composite(fill, over: orange)
        )), 4.5)
        controller.toolbarAddress.endEditing()
        controller.presentFind()
        let findEditor = try XCTUnwrap(findField.currentEditor() as? NSTextView)
        XCTAssertTrue(findEditor === sharedEditor)
        XCTAssertEqual(findEditor.isContinuousSpellCheckingEnabled, originalSpellChecking)
        XCTAssertEqual(findEditor.enabledTextCheckingTypes, originalCheckingTypes)
        window.makeFirstResponder(nil)
        session.pageFind.isPresented = false
        XCTAssertEqual(sharedEditor.isContinuousSpellCheckingEnabled, originalSpellChecking)
        XCTAssertEqual(sharedEditor.enabledTextCheckingTypes, originalIdleCheckingTypes)
    }

    private func waitFor(_ condition: String, until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(condition)")
                throw NSError(domain: "BrowserToolbarSuspensionTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: condition])
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func testSubmitAddressHonorsInteractionGateAndDetachedTarget() async throws {
        let capture = RecordingWebViewBox()
        let session = BrowserSession(
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                capture.make(configuration)
            }
        )
        let controller = BrowserWindowController(session: session)
        var interact = false
        controller.canInteract = { interact }
        defer {
            controller.canInteract = nil
            session.close()
            controller.window?.orderOut(nil)
            controller.contentViewController = nil
            controller.window?.contentView = nil
            capture.webView = nil
            controller.close()
        }

        session.activate()
        let runtime = try XCTUnwrap(session.runtime)
        let ready = ContinuousClock().now.advanced(by: .seconds(2))
        while !runtime.protectionReady, ContinuousClock().now < ready {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(runtime.protectionReady)

        let frozenDraft = "frozen.example.invalid/stay"
        session.addressText = frozenDraft
        controller.submitAddress()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(capture.loads, [])
        XCTAssertEqual(session.addressText, frozenDraft)

        let allowed = URL(string: "https://open.example.invalid/go")!
        let loaded = expectation(description: "allowed address load")
        capture.onLoad = { loaded.fulfill() }
        interact = true
        session.addressText = allowed.absoluteString
        controller.submitAddress()
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(capture.loads, [allowed])

        controller.detachAddress()
        session.addressText = "https://detached.example.invalid/next"
        controller.submitAddress()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(capture.loads, [allowed])
        XCTAssertEqual(session.addressText, "https://detached.example.invalid/next")
    }
}

@MainActor
private final class RecordingWebViewBox {
    var webView: RecordingWebView?
    var onLoad: (() -> Void)?
    var loads: [URL] { webView?.loads ?? [] }

    func make(_ configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = RecordingWebView(frame: .zero, configuration: configuration)
        webView.onLoad = { [weak self] in self?.onLoad?() }
        self.webView = webView
        return webView
    }
}

private final class RecordingWebView: WKWebView {
    var loads: [URL] = []
    var onLoad: (() -> Void)?

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url {
            loads.append(url)
        }
        onLoad?()
        return nil
    }
}
