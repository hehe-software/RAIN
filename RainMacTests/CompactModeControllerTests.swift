// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import CoreGraphics
import XCTest
@testable import RainMac

@MainActor
final class CompactModeControllerTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    func testWindowCompactFlowAndCloseUnpinnedPresentsOnce() async throws {
        let oldSide = BrowserAppearanceSettings.shared.sidebarSide
        BrowserAppearanceSettings.shared.sidebarSide = .leading
        defer { BrowserAppearanceSettings.shared.sidebarSide = oldSide }
        let clock = FakeCompactClock()
        let id = UUID()
        let store = SidebarWidthStore(defaults: TestHostIsolation.defaults)
        let controller = BrowserWindowController(
            session: BrowserSession(browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] }, webViewFactory: { QuietWebView(frame: .zero, configuration: $0) }),
            windowID: id, sidebarWidths: store, compactClock: clock)
        defer { controller.sealForTeardown() }
        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let host = try XCTUnwrap(controller.compactInput)
        let mode = host.mode
        let frame = host.contentScreenFrame
        let edge = NSPoint(x: frame.minX + 2, y: frame.midY)
        let outside = NSPoint(x: frame.midX, y: frame.midY)
        controller.toggleCompactMode(nil)
        XCTAssertTrue(store.isCompact(for: id))
        let restored = BrowserWindowController(
            session: BrowserSession(rulesLoader: { _ in [] }, webViewFactory: { QuietWebView(frame: .zero, configuration: $0) }),
            windowID: id, sidebarWidths: store, compactClock: clock)
        XCTAssertEqual(restored.compactMode.state, .hidden, "compact state restores per window")
        restored.sealForTeardown()
        XCTAssertNotNil(host.mouseMonitor)
        for phase in [SpaceSwipeGesture.Phase.began, .changed, .ended, .momentum] {
            XCTAssertEqual(controller.receiveSpaceSwipe(phase: phase, deltaX: -300, deltaY: 0), .ignore,
                           "hidden compact sidebar must leave page gestures alone")
        }
        host.pointerMoved(to: edge)
        clock.advance(by: 1)
        XCTAssertEqual(mode.state, .hidden, "⌃⌘S disarms the edge until the pointer leaves it")
        host.pointerMoved(to: outside)
        host.pointerMoved(to: edge)
        XCTAssertEqual(mode.state, .hidden, "compact waits for the dwell")
        clock.advance(by: CompactModeController.dwell)
        XCTAssertEqual(mode.state, .peeking)
        window.contentView?.layoutSubtreeIfNeeded()
        let panel = controller.sidebarPanelView
        let overlay = panel.convert(panel.bounds, to: window.contentView)
        let card = controller.pageSurfaceView.convert(controller.pageSurfaceView.bounds, to: window.contentView)
        let root = try XCTUnwrap(window.contentView).bounds
        // A flush column over the card, which keeps its hidden frame (the same inset all round).
        XCTAssertEqual(overlay.maxY, root.maxY, accuracy: 0.5)
        XCTAssertEqual(overlay.minY, root.minY, accuracy: 0.5)
        XCTAssertEqual(overlay.minX, root.minX, accuracy: 0.5)
        XCTAssertGreaterThan(overlay.maxX, card.minX)
        XCTAssertEqual(card.minX - root.minX, root.maxY - card.maxY, accuracy: 0.5)
        let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        XCTAssertFalse(lights.contains(where: \.isHidden), "the lights arrive with a peek")
        XCTAssertTrue(lights.allSatisfy { overlay.contains($0.convert($0.bounds, to: window.contentView)) })
        XCTAssertNil(window.toolbar)
        for (appearance, name) in [(NSAppearance.Name.aqua, "compact-overlay-light"), (.darkAqua, "compact-overlay-dark")] {
            UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: name, appearance: appearance))
        }
        _ = controller.receiveSpaceSwipe(phase: .began, deltaX: 0, deltaY: 0)
        XCTAssertEqual(controller.receiveSpaceSwipe(phase: .changed, deltaX: -120, deltaY: 0), .tracking(-120))
        let menu = NSMenu()
        host.menuTrackingChanged(menu, began: true, fromSidebar: true)
        host.pointerMoved(to: outside)
        clock.advance(by: 1)
        XCTAssertEqual(mode.state, .peeking, "a menu holds the peek")
        host.menuTrackingChanged(menu, began: false, fromSidebar: false)
        clock.advance(by: CompactModeController.grace / 2)
        XCTAssertEqual(mode.state, .peeking)
        clock.advance(by: CompactModeController.grace / 2)
        XCTAssertEqual(mode.state, .hidden)
        XCTAssertEqual(controller.receiveSpaceSwipe(phase: .ended, deltaX: 0, deltaY: 0), .ignore)
        host.pointerMoved(to: edge)
        clock.advance(by: CompactModeController.dwell)
        // Tabs opens the dropdown without relying on field focus in the quiet host.
        controller.searchTabs(nil)
        XCTAssertTrue(controller.isCommandBarPresented)
        host.pointerMoved(to: outside)
        clock.advance(by: 1)
        XCTAssertEqual(mode.state, .peeking, "Tabs dropdown holds the peek")
        // ⌘S is a toggle both ways: in compact mode it docks the
        // sidebar and leaves compact mode, even from a hidden (collapsed) policy.
        controller.toggleSidebarCollapsed()
        XCTAssertTrue(controller.sidebarPolicy.isCollapsed)
        controller.toggleSidebar(nil)
        XCTAssertEqual(mode.state, .docked)
        XCTAssertFalse(controller.sidebarPolicy.isCollapsed)
        XCTAssertFalse(store.isCompact(for: id))
        XCTAssertNil(host.mouseMonitor)
        // ⌘S hides; the sidebar peeks the moment the pointer comes back to the edge
        // (`mac-card-chrome` D5), and ⌘S on the peek docks it.
        controller.toggleSidebar(nil)
        XCTAssertEqual(mode.state, .hidden)
        XCTAssertNotNil(host.mouseMonitor)
        host.pointerMoved(to: edge)
        XCTAssertEqual(mode.state, .hidden, "an explicit hide disarms the edge")
        host.pointerMoved(to: outside)
        host.pointerMoved(to: edge)
        XCTAssertEqual(mode.state, .peeking, "a ⌘S-hidden sidebar peeks at once")
        controller.toggleSidebar(nil)
        XCTAssertEqual(mode.state, .docked)
        XCTAssertFalse(controller.sidebarPolicy.isCollapsed)
        XCTAssertNil(host.mouseMonitor)
        XCTAssertNil(host.globalMonitor)
        XCTAssertEqual(clock.pendingCount, 0)
        let split = try XCTUnwrap(window.contentViewController?.children.first as? BrowserSplitViewController)
        XCTAssertEqual(split.splitViewItems.count, 2)
        controller.sealForTeardown()

        // Task 3.19: the empty-space close path must project the sidebar once.
        var seed: UIReviewSnapshots.Seed? = try UIReviewSnapshots.makeSeededBrowser()
        let seeded = try XCTUnwrap(seed)
        try seeded.workspace.show(space: seeded.work, in: seeded.controller)
        _ = try seeded.workspace.newTab(from: seeded.controller)
        let before = seeded.controller.sidebarPresentationCount
        try seeded.workspace.closeUnpinned(in: seeded.controller)
        XCTAssertTrue(seeded.controller.sidebarModel.normal.isEmpty)
        XCTAssertEqual(seeded.controller.sidebarPresentationCount - before, 1)
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
    }

    /// One owner (`mac-sidebar-fold` D1): hiding, compact mode and its reveal never
    /// reparent the sidebar or rebuild its rows, on either side, and accessibility
    /// sees exactly one sidebar while it shows and none while it is away.
    func testSidebarSideMirrorsAnOpenWindowAcrossHideAndShow() async throws {
        let oldSide = BrowserAppearanceSettings.shared.sidebarSide
        defer { BrowserAppearanceSettings.shared.sidebarSide = oldSide }
        var seed: UIReviewSnapshots.Seed? = try UIReviewSnapshots.makeSeededBrowser()
        let controller = try XCTUnwrap(seed?.controller)
        let window = try XCTUnwrap(controller.window)
        let root = try XCTUnwrap(window.contentView)
        let split = try XCTUnwrap(window.contentViewController?.children.first as? BrowserSplitViewController)
        let panel = controller.sidebarPanelView
        let sidebarRoot = try XCTUnwrap(controller.foldHost?.sidebar.view)
        func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants(type, in: $0) }
        }
        func visibleSidebarLandmarks() -> Int {
            var count = 0
            var pending: [Any] = [root]
            while let element = pending.popLast() {
                // AppKit's own tree decides what is hidden; only page content is skipped.
                if element is WKWebView { continue }
                guard let object = element as? NSAccessibilityProtocol else { continue }
                if object.accessibilityIdentifier() == "sidebar" { count += 1 }
                pending.append(contentsOf: object.accessibilityChildren() ?? [])
            }
            return count
        }
        let rows = descendants(TabRowView.self, in: panel).map(ObjectIdentifier.init)
        XCTAssertFalse(rows.isEmpty)
        func assertSameSidebar(_ moment: String) {
            XCTAssertTrue(panel.isDescendant(of: sidebarRoot), moment)
            XCTAssertTrue(sidebarRoot.superview === controller.foldHost?.overlay, moment)
            XCTAssertEqual(descendants(TabRowView.self, in: panel).map(ObjectIdentifier.init), rows, moment)
            XCTAssertFalse(split.splitViewItems.contains { $0.viewController is SidebarViewController }, moment)
        }
        controller.resizeSidebar(to: 280)
        for side in [BrowserAppearanceSettings.SidebarSide.trailing, .leading] {
            BrowserAppearanceSettings.shared.sidebarSide = side
            root.layoutSubtreeIfNeeded()
            let trailing = side == .trailing
            XCTAssertEqual(split.splitViewItems.last?.viewController is SidebarReservationController, trailing)
            let room = try XCTUnwrap(split.reservationView)
            XCTAssertEqual(room.bounds.width, 280, accuracy: 1)
            XCTAssertEqual(panel.bounds.width, 280, accuracy: 1)
            XCTAssertEqual(visibleSidebarLandmarks(), 1, "one sidebar for VoiceOver on \(side)")
            func findCreate(_ view: NSView) -> NSView? {
                if view.identifier?.rawValue == "sidebar.create" { return view }
                return view.subviews.lazy.compactMap { findCreate($0) }.first
            }
            let create = try XCTUnwrap(findCreate(panel))
            let footer = try XCTUnwrap(create.superview as? SidebarFooterView)
            let library = try XCTUnwrap(footer.subviews.first { $0.identifier?.rawValue == "sidebar.library" })
            XCTAssertFalse(library.isHiddenOrHasHiddenAncestor)
            XCTAssertLessThan(library.frame.maxX, create.frame.minX)
            controller.toggleSidebarCollapsed()
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertTrue(panel.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(split.splitViewItems.first { $0.viewController is SidebarReservationController }?.isCollapsed == true)
            XCTAssertEqual(visibleSidebarLandmarks(), 0, "a hidden sidebar is out of accessibility")
            assertSameSidebar("hidden on \(side)")
            let host = try XCTUnwrap(controller.compactInput)
            XCTAssertEqual(host.side, trailing ? .trailing : .leading)
            let frame = host.contentScreenFrame
            host.pointerMoved(to: NSPoint(x: frame.midX, y: frame.midY))
            host.pointerMoved(to: NSPoint(x: trailing ? frame.maxX - 2 : frame.minX + 2, y: frame.midY))
            XCTAssertEqual(controller.compactMode.state, .peeking)
            root.layoutSubtreeIfNeeded()
            XCTAssertFalse(panel.isHiddenOrHasHiddenAncestor)
            XCTAssertEqual(visibleSidebarLandmarks(), 1, "the revealed overlay is the one sidebar")
            assertSameSidebar("revealed on \(side)")
            // ⌘S on the peek docks it.
            controller.toggleSidebar(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
            root.layoutSubtreeIfNeeded()
            XCTAssertFalse(panel.isHiddenOrHasHiddenAncestor)
            XCTAssertEqual(room.bounds.width, 280, accuracy: 1)
            XCTAssertEqual(visibleSidebarLandmarks(), 1)
            assertSameSidebar("docked again on \(side)")
        }
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
    }

    private static let frame = CGRect(x: 0, y: 0, width: 1000, height: 800)
    private static let sidebarWidth: CGFloat = 240

    private typealias Edge = CompactModeController

    /// ⌘S and ⌃⌘S share the edge (`mac-card-chrome` D5): an explicit hide disarms
    /// it until the pointer leaves and comes back; ⌘S peeks at once, compact only
    /// after the dwell (a brief touch does nothing); leaving compact cancels a
    /// pending arrival and returns to ⌘S's policy; docked and idle schedule nothing.
    func testExplicitHidePeeksAtOnceAndCompactAfterTheDwell() {
        let (controller, clock) = makeController()
        let edge = Edge.edge - 1

        // Docked: movement changes nothing and schedules nothing.
        move(controller, x: edge, y: 400)
        XCTAssertEqual(controller.state, .docked)
        XCTAssertEqual(clock.pendingCount, 0)

        // ⌘S with the pointer already on the edge: no peek until it leaves and returns.
        controller.setSidebarHidden(true)
        XCTAssertEqual(controller.state, .hidden)
        move(controller, x: edge, y: 401)
        XCTAssertEqual(controller.state, .hidden)
        move(controller, x: 400, y: 400)
        // A selection dragged from the page to the edge doesn't reveal it; once the
        // button is up the edge works again.
        move(controller, x: edge, y: 400, pageDrag: true)
        XCTAssertEqual(controller.state, .hidden, "a page drag never reveals the sidebar")
        XCTAssertEqual(clock.pendingCount, 0)
        move(controller, x: edge, y: 400)
        XCTAssertEqual(controller.state, .peeking, "a ⌘S-hidden sidebar peeks at once")
        XCTAssertEqual(clock.pendingCount, 0)

        // ⌃⌘S from there: compact, disarmed.
        controller.toggleCompact()
        XCTAssertTrue(controller.isCompact)
        XCTAssertEqual(controller.state, .hidden)
        move(controller, x: edge, y: 400)
        XCTAssertEqual(clock.pendingCount, 0)
        move(controller, x: 400, y: 400)

        // Compact: a brief touch doesn't peek; resting on the edge for the dwell does,
        // and moving along the edge doesn't restart the wait.
        move(controller, x: edge, y: 400)
        clock.advance(by: Edge.dwell / 2)
        move(controller, x: 400, y: 400)
        clock.advance(by: Edge.dwell)
        XCTAssertEqual(controller.state, .hidden, "compact waits")
        move(controller, x: edge, y: 400)
        clock.advance(by: Edge.dwell / 2)
        move(controller, x: edge, y: 300)
        clock.advance(by: Edge.dwell / 2)
        XCTAssertEqual(controller.state, .peeking)

        // Leaving compact while an arrival is pending cancels it and returns to
        // ⌘S's policy (still hidden), disarmed.
        controller.toggleCompact()
        controller.toggleCompact()
        move(controller, x: 400, y: 400)
        move(controller, x: edge, y: 400)
        XCTAssertEqual(clock.pendingCount, 1)
        controller.toggleCompact()
        XCTAssertFalse(controller.isCompact)
        XCTAssertEqual(controller.state, .hidden)
        XCTAssertEqual(clock.pendingCount, 0)

        // ⌘S again docks; ⌃⌘S out of compact then docks too.
        controller.setSidebarHidden(false)
        XCTAssertEqual(controller.state, .docked)
        controller.toggleCompact()
        controller.toggleCompact()
        XCTAssertEqual(controller.state, .docked)
        XCTAssertEqual(clock.pendingCount, 0)
    }

    /// The grace before a peek leaves: boundaries, cancelled by coming back over
    /// the sidebar, counted from when the pointer left (outside reports can't
    /// extend it); holds block it, nested holds need every release. The overshoot
    /// past the window counts only after crossing from inside, after the dwell.
    func testGraceHoldsAndOvershoot() {
        let (controller, clock) = makeController()
        controller.setSidebarHidden(true)
        move(controller, x: 400, y: 400)
        move(controller, x: 1, y: 400)
        XCTAssertEqual(controller.state, .peeking)

        // Over the sidebar keeps it; leaving starts the grace.
        move(controller, x: Self.sidebarWidth - 1, y: 400)
        XCTAssertEqual(clock.pendingCount, 0)
        move(controller, x: 400, y: 400)
        clock.advance(by: Edge.grace - 0.001)
        XCTAssertEqual(controller.state, .peeking)
        clock.advance(by: 0.001)
        XCTAssertEqual(controller.state, .hidden)
        XCTAssertEqual(clock.pendingCount, 0)

        // Back within the grace cancels it; repeated outside reports don't extend it.
        move(controller, x: 1, y: 400)
        move(controller, x: 400, y: 400)
        clock.advance(by: Edge.grace / 2)
        move(controller, x: 120, y: 400)
        XCTAssertEqual(clock.pendingCount, 0)
        move(controller, x: 400, y: 400)
        clock.advance(by: Edge.grace / 2)
        move(controller, x: 600, y: 700)
        clock.advance(by: Edge.grace / 2)
        XCTAssertEqual(controller.state, .hidden)

        // Holds block the leave even with the pointer away; the grace starts at the last release.
        move(controller, x: 1, y: 400)
        controller.holdBegan(.menu)
        controller.holdBegan(.commandBar)
        move(controller, x: 400, y: 400)
        clock.advance(by: 1)
        controller.holdEnded(.menu)
        clock.advance(by: 1)
        XCTAssertEqual(controller.state, .peeking)
        controller.holdEnded(.commandBar)
        clock.advance(by: Edge.grace)
        XCTAssertEqual(controller.state, .hidden)

        // Overshoot: arriving from off the window doesn't count...
        move(controller, x: -200, y: 400)
        move(controller, x: -10, y: 300)
        move(controller, x: -Edge.overshoot + 1, y: 400)
        clock.advance(by: 1)
        XCTAssertEqual(controller.state, .hidden)
        // ...crossing out of the window does, once the pointer rests for the dwell;
        // each move restarts the wait.
        move(controller, x: 400, y: 400)
        move(controller, x: -10, y: 400)
        clock.advance(by: Edge.dwell / 2)
        move(controller, x: -12, y: 400)
        clock.advance(by: Edge.dwell / 2)
        XCTAssertEqual(controller.state, .hidden)
        clock.advance(by: Edge.dwell / 2)
        XCTAssertEqual(controller.state, .peeking)
        // While peeking the overshoot still counts as the sidebar; off a screen it doesn't.
        move(controller, x: -20, y: 400)
        XCTAssertEqual(clock.pendingCount, 0)
        move(controller, x: -20, y: 400, onScreen: false)
        clock.advance(by: Edge.grace)
        XCTAssertEqual(controller.state, .hidden)
    }

    /// The edge's boundaries on both sides, the overshoot's reach, and the full
    /// screen corner left to the system.
    func testEdgeGeometry() {
        struct Case {
            var x: CGFloat
            var y: CGFloat
            var side: CompactModeController.SidebarSide = .leading
            var fullScreen = false
            var expected: Bool
        }
        let w = Self.frame.width
        let h = Self.frame.height
        let cases: [Case] = [
            Case(x: Edge.edge - 0.5, y: 400, expected: true),
            Case(x: Edge.edge, y: 400, expected: false),
            Case(x: 1, y: h - 1, expected: true),
            Case(x: 1, y: h - Edge.fullScreenCorner + 1, fullScreen: true, expected: false),
            Case(x: 1, y: h - Edge.fullScreenCorner - 1, fullScreen: true, expected: true),
            Case(x: -Edge.overshoot + 1, y: 400, expected: true),
            Case(x: -Edge.overshoot, y: 400, expected: false),
            Case(x: -1, y: h + 1, expected: false),
            Case(x: w - Edge.edge + 0.5, y: 400, side: .trailing, expected: true),
            Case(x: w - Edge.edge - 0.5, y: 400, side: .trailing, expected: false),
            Case(x: w + Edge.overshoot - 1, y: 400, side: .trailing, expected: true),
        ]
        for entry in cases {
            let (controller, clock) = makeController()
            controller.toggleCompact()
            // Seen inside, so the edge is armed and an overshoot crossed out.
            move(controller, x: 500, y: 400, side: entry.side)
            move(controller, x: entry.x, y: entry.y, side: entry.side, fullScreen: entry.fullScreen)
            clock.advance(by: Edge.dwell)
            XCTAssertEqual(controller.state, entry.expected ? .peeking : .hidden,
                           "point (\(entry.x), \(entry.y)) on the \(entry.side) side, full screen \(entry.fullScreen)")
        }
    }

    // MARK: Helpers

    private func makeController() -> (CompactModeController, FakeCompactClock) {
        let clock = FakeCompactClock()
        return (CompactModeController(clock: clock), clock)
    }

    private func move(
        _ controller: CompactModeController,
        x: CGFloat,
        y: CGFloat,
        side: CompactModeController.SidebarSide = .leading,
        fullScreen: Bool = false,
        onScreen: Bool = true,
        pageDrag: Bool = false
    ) {
        controller.pointerMoved(
            to: CGPoint(x: x, y: y),
            windowFrame: Self.frame,
            sidebarSide: side,
            sidebarWidth: Self.sidebarWidth,
            fullScreen: fullScreen,
            onScreen: onScreen,
            pageDrag: pageDrag
        )
    }

    // MARK: Fake clock

    /// Fires due actions when `advance(by:)` crosses their deadline. Cheap and
    /// single-threaded: the suite runs on the main actor, like the controller.
    @MainActor
    private final class FakeCompactClock: CompactClock {
        private struct Entry {
            var due: TimeInterval
            var action: @MainActor () -> Void
        }

        private var now: TimeInterval = 0
        private var nextID = 0
        private var entries: [Int: Entry] = [:]

        var pendingCount: Int { entries.count }

        func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any Cancellable {
            let id = nextID
            nextID += 1
            entries[id] = Entry(due: now + delay, action: action)
            return Token { [weak self] in
                self?.entries[id] = nil
            }
        }

        func advance(by seconds: TimeInterval) {
            now += seconds
            while let next = entries.min(by: { $0.value.due < $1.value.due }), next.value.due <= now + 1e-9 {
                entries[next.key] = nil
                next.value.action()
            }
        }
    }

    @MainActor
    private final class Token: Cancellable {
        private var onCancel: (@MainActor () -> Void)?

        init(_ onCancel: @escaping @MainActor () -> Void) { self.onCancel = onCancel }

        func cancel() {
            onCancel?()
            onCancel = nil
        }
    }
}
