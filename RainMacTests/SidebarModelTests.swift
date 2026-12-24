// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class SidebarModelTests: XCTestCase {
    private var seed: UIReviewSnapshots.Seed?

    override func tearDown() async throws {
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        try await super.tearDown()
    }

    func testPrivateFaviconIsolationAndRetryAfterCommit() async throws {
        let fixture = try PlaylistFixtureServer()
        defer { fixture.stop() }
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/page"))
        let key = SidebarFaviconStore.key(for: page)
        fixture.setRoutes(["/page": "<html><head><link rel='icon' href='/assets/icon.png'></head><body>Icon</body></html>"])
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        // A declared icon must contain visible pixels; transparent icons keep the monogram.
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                bitmap.setColor(NSColor(deviceRed: 0, green: 0.4, blue: 1, alpha: 1), atX: x, y: y)
            }
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        fixture.servePNG(path: "/assets/icon.png", data: png)
        let session = BrowserSession(browsingContext: BrowsingContext(mode: .privateBrowsing),
            rulesLoader: { _ in [] }, webViewFactory: { configuration in
                configuration.websiteDataStore = .nonPersistent()
                return WKWebView(frame: .zero, configuration: configuration)
            })
        let sidebar = SidebarViewController()
        sidebar.mediaForTab = { id in id == session.id ? session : nil }
        var model = SidebarModel.empty
        model.isPrivate = true
        model.normal = [SidebarModel.Item(id: session.id, title: "Icon", monogram: "I", isSelected: true,
            isLoaded: false, offersPinReset: false, canPin: false, canReplacePinned: false,
            canAddEssential: false, isStartPage: false, faviconKey: key)]
        // Two private sidebars share only the private lifetime, never the normal cache.
        let second = SidebarViewController()
        second.apply(model)
        sidebar.apply(model)
        let privateStore = SidebarFaviconStore.acquirePrivate()
        defer {
            sidebar.shutdown()
            second.shutdown()
            SidebarFaviconStore.releasePrivate()
            session.close()
        }
        let missDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !privateStore.isMissing(key), ContinuousClock.now < missDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(privateStore.isMissing(key))
        XCTAssertFalse(SidebarFaviconStore.shared.isMissing(key))
        session.enqueueLoad(page)
        let iconDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while privateStore.image(for: key) == nil, ContinuousClock.now < iconDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(privateStore.image(for: key), "The committed DOM must retry the earlier ICO miss")
        let row = try XCTUnwrap(find("tab.\(session.id.uuidString)", in: sidebar.view) as? TabRowView)
        XCTAssertTrue(row.siteIcon === privateStore.image(for: key))
        XCTAssertNil(SidebarFaviconStore.shared.image(for: key))
        sidebar.shutdown()
        XCTAssertNotNil(privateStore.image(for: key), "Another private window still owns the store")
        second.shutdown()
        SidebarFaviconStore.releasePrivate()
        XCTAssertNil(privateStore.image(for: key), "Last private window clears the old store")
        let fresh = SidebarFaviconStore.acquirePrivate()
        XCTAssertFalse(fresh === privateStore)
        XCTAssertFalse(fresh.isMissing(key))
        XCTAssertNil(fresh.image(for: key))
        // The deferred release balances this acquisition.
    }

    func testArcSidebarContents() async throws {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        let blankPage = try XCTUnwrap(URL(string: "https://blank.example.invalid/"))
        let blankKey = SidebarFaviconStore.key(for: blankPage)
        // A valid image with no visible pixels must leave the fallback in place.
        let transparent = NSImage(size: NSSize(width: 16, height: 16))
        transparent.lockFocus()
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill(using: .copy)
        transparent.unlockFocus()
        SidebarFaviconStore.shared.store(transparent, for: blankKey)
        XCTAssertNil(SidebarFaviconStore.shared.image(for: blankKey))
        icon.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 16, height: 16).fill()
        icon.unlockFocus()
        let page = try XCTUnwrap(URL(string: "https://one.example.invalid/"))
        SidebarFaviconStore.shared.store(icon, for: SidebarFaviconStore.key(for: page))
        defer { SidebarFaviconStore.shared.reset() }

        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        // The window's titlebar safe area settles after the seeded window is shown.
        await UIReviewSnapshots.pump(2)
        let window = try XCTUnwrap(seeded.controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        // Regression (2026-11-12): the start page's favicon hook was never wired, so every
        // Favorites and Suggestions tile drew a letter even when the window had the icon.
        let startPage = seeded.controller.startPageForTesting
        XCTAssertTrue(startPage.favicon(for: page) === icon)
        try seeded.workspace.removeEssential(seeded.essentialIDs[0], in: seeded.controller)
        try seeded.workspace.removeEssential(seeded.essentialIDs[1], in: seeded.controller)
        try seeded.workspace.removeEssential(seeded.pinnedID, in: seeded.controller)
        window.contentView?.layoutSubtreeIfNeeded()
        let sidebar = try XCTUnwrap(findAccessibility("sidebar", in: window.contentView))
        let header = try XCTUnwrap(findAccessibility("spaceHeader", in: sidebar))
        let topRow = seeded.controller.sidebarWindowControls
        let topFrame = topRow.convert(topRow.bounds, to: sidebar)
        let labelFrame = header.convert(header.bounds, to: sidebar)
        let gap = sidebar.isFlipped ? labelFrame.minY - topFrame.maxY : topFrame.minY - labelFrame.maxY
        XCTAssertGreaterThanOrEqual(gap, -1)
        XCTAssertLessThanOrEqual(gap, 10, "Space label must sit directly below the traffic-light row")
        let grid = try XCTUnwrap(findAccessibility("essentialsGrid", in: sidebar))
        XCTAssertTrue(grid.isHidden)
        XCTAssertNil(findView(of: EssentialBadge.self, in: sidebar))
        if let well = findAccessibility("essentials.dropTarget", in: sidebar) {
            XCTAssertTrue(well.isHidden)
        }
        XCTAssertNil(findAccessibility("essentials.placeholder", in: sidebar))

        let row = try XCTUnwrap(find("tab.\(seeded.normalIDs[0].uuidString)", in: sidebar) as? TabRowView)
        row.layoutSubtreeIfNeeded()
        let favicon = try XCTUnwrap(find("tab.favicon", in: row))
        // Wait for the actual row presentation, rather than a fixed number of
        // run-loop turns while the restored session publishes its sidebar model.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !(row.siteIcon === icon && !favicon.isHidden), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(row.siteIcon === icon)
        XCTAssertFalse(favicon.isHidden)

        let before = seeded.controller.session.id
        let newTab = try XCTUnwrap(find("newTabButton", in: sidebar) as? NSButton)
        newTab.performClick(nil)
        XCTAssertNotEqual(seeded.controller.session.id, before)

        let personal = try XCTUnwrap(find("space.Personal", in: sidebar) as? NSButton)
        personal.performClick(nil)
        XCTAssertEqual(seeded.controller.sidebarModel.spaceName, "Personal")
    }

    /// The x on the New tab row read as that row's close and closed every unpinned tab. Clear sits at the end of the line under the pinned rows, shows
    /// while the pointer is on that line, and needs that line. A drag across the line pins
    /// and unpins.
    func testThePinsLineClearsAndTakesDragsAcrossIt() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(2)
        let window = try XCTUnwrap(seeded.controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let model = { seeded.controller.sidebarModel }
        let sidebar = try XCTUnwrap(findAccessibility("sidebar", in: window.contentView))
        let list = try XCTUnwrap(findScroll(in: sidebar)?.documentView)
        let clear = try XCTUnwrap(find("closeUnpinned", in: sidebar) as? NSButton)
        let newTabRow = try XCTUnwrap(find("newTabButton", in: sidebar)?.superview as? NewTabRowView)
        let line = try XCTUnwrap(clear.superview)
        XCTAssertEqual(line.identifier?.rawValue, "pins.line")
        XCTAssertTrue(newTabRow.subviews.allSatisfy { !($0 is ChromeButton) }, "The New tab row has no close of its own")
        let shown = { !clear.isHidden && clear.alphaValue > 0 }
        func move(to view: NSView, _ point: NSPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            ))
            list.mouseMoved(with: event)
        }
        let onLine = { NSPoint(x: line.bounds.midX, y: line.bounds.midY) }

        // No pinned rows, no line, no Clear: ⇧⌘K still clears.
        XCTAssertTrue(model().pinned.isEmpty)
        XCTAssertFalse(model().normal.isEmpty)
        try move(to: line, onLine())
        await UIReviewSnapshots.pump(2)
        XCTAssertTrue(clear.isHidden)
        XCTAssertTrue(line.isHidden)

        let kept = try XCTUnwrap(model().normal.first?.id)
        try seeded.workspace.pinTab(kept)
        await waitFor("The tab becomes a pinned row") { model().pinned.map(\.id) == [kept] && !line.isHidden }
        window.contentView?.layoutSubtreeIfNeeded()

        // Across the line (mac-session-pins D6): a tab let go above it is pinned there, a pinned
        // row moves among them, and one let go under the line is a tab there again, the same tab.
        let sidebarController = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        let backdrop = try XCTUnwrap(sidebarController.view as? SidebarBackdrop)
        var cues: [TrackpadFeedback.Cue] = []
        let performer = TrackpadFeedback.performer
        TrackpadFeedback.performer = { cues.append($0) }
        defer { TrackpadFeedback.performer = performer }
        func row(_ id: UUID) throws -> NSView { try XCTUnwrap(find("tab.\(id.uuidString)", in: sidebar)) }
        func point(on view: NSView, down: CGFloat) -> NSPoint {
            view.convert(NSPoint(x: view.bounds.midX, y: view.isFlipped ? view.bounds.height * down : view.bounds.height * (1 - down)), to: backdrop)
        }
        func settle() async {
            await UIReviewSnapshots.pump(4)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let tabs = model().normal.map(\.id)
        XCTAssertGreaterThanOrEqual(tabs.count, 3)
        XCTAssertEqual(backdrop.tabOperation?(tabs[1], point(on: try row(tabs[0]), down: 0.5), false), true)
        XCTAssertEqual(backdrop.tabOperation?(tabs[1], point(on: try row(kept), down: 0.2), false), true)
        XCTAssertEqual(cues, [.threshold], "One tick as the drag crosses the line")
        XCTAssertEqual(findView(of: SidebarDropMark.self, in: sidebar)?.isHidden, false, "The mark shows among the pinned rows")
        XCTAssertEqual(backdrop.tabOperation?(tabs[1], point(on: try row(kept), down: 0.2), true), true)
        await waitFor("The tab let go above the pinned row is pinned before it") { model().pinned.map(\.id) == [tabs[1], kept] }
        XCTAssertFalse(model().normal.contains { $0.id == tabs[1] })
        await settle()
        XCTAssertEqual(backdrop.tabOperation?(tabs[1], point(on: try row(kept), down: 0.8), true), true)
        await waitFor("The pinned row moves after the other") { model().pinned.map(\.id) == [kept, tabs[1]] }
        await settle()
        XCTAssertEqual(backdrop.tabOperation?(tabs[1], point(on: try row(tabs[2]), down: 0.2), true), true)
        await waitFor("The pinned row let go under the line is a tab there") {
            model().pinned.map(\.id) == [kept] && model().normal.map(\.id) == tabs
        }
        await settle()
        // Over the rows but off the line, Clear stays away from the rows' own close buttons.
        try move(to: newTabRow, NSPoint(x: newTabRow.bounds.midX, y: newTabRow.bounds.midY))
        await UIReviewSnapshots.pump(2)
        XCTAssertTrue(clear.isHidden)
        try move(to: line, onLine())
        await waitFor("Clear shows while the pointer is on the line", shown)
        window.contentView?.layoutSubtreeIfNeeded()
        // The line's band is 9 tall; a click just past it, on Clear's own frame, still reaches
        // Clear through the window's hit test.
        let edge = NSPoint(x: clear.frame.midX, y: line.isFlipped ? clear.frame.maxY - 1 : clear.frame.minY + 1)
        XCTAssertFalse(line.bounds.contains(edge))
        let root = try XCTUnwrap(window.contentView?.superview)
        XCTAssertTrue(root.hitTest(root.convert(line.convert(edge, to: nil), from: nil)) === clear)
        // Key status ends the hover: the exit never comes while the window isn't key.
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        await waitFor("Clear hides when the window resigns key") { clear.isHidden }

        try move(to: line, onLine())
        await waitFor("Clear shows again", shown)
        clear.performClick(nil)
        await waitFor("Clear closes the tabs under the line") { model().normal.isEmpty }
        XCTAssertEqual(model().pinned.map(\.id), [kept])
        await waitFor("Clear hides with nothing left to clear") { clear.isHidden }

        // With no tabs under the line, a pinned row let go there is the first tab, its mark
        // under the line; over its own place nothing moves. The next drag ticks again.
        backdrop.onDragFinished?()
        await settle()
        cues.removeAll()
        XCTAssertEqual(backdrop.tabOperation?(kept, point(on: try row(kept), down: 0.5), false), false)
        XCTAssertEqual(backdrop.tabOperation?(kept, point(on: newTabRow, down: 0.5), false), true)
        XCTAssertEqual(cues, [.threshold])
        let mark = try XCTUnwrap(findView(of: SidebarDropMark.self, in: sidebar))
        XCTAssertGreaterThan(mark.frame.midY, line.convert(line.bounds, to: mark.superview).maxY, "The mark isn't under the line")
        XCTAssertEqual(backdrop.tabOperation?(kept, point(on: newTabRow, down: 0.5), true), true)
        await waitFor("The last pinned row let go under the line is the only tab") {
            model().pinned.isEmpty && model().normal.map(\.id) == [kept]
        }
    }

    /// A tab that loads while it is not selected keeps its own spinner; neighbors stay
    /// still, across a collapse cycle, and an essential's state never sticks to a cell.
    func testBackgroundTabSpinsOnItsOwnLoad() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(3)
        let window = try XCTUnwrap(seeded.controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let pinned = try XCTUnwrap(seeded.workspace.sessionForTabID(seeded.pinnedID))
        let essential = try XCTUnwrap(seeded.workspace.sessionForTabID(seeded.essentialIDs[0]))
        let pinnedRow = try XCTUnwrap(find("essential.\(seeded.pinnedID.uuidString)", in: window.contentView) as? EssentialBadge)
        let selectedRow = try XCTUnwrap(find("tab.\(seeded.normalIDs[0].uuidString)", in: window.contentView) as? TabRowView)
        let otherRow = try XCTUnwrap(find("tab.\(seeded.normalIDs[1].uuidString)", in: window.contentView) as? TabRowView)
        let tile = try XCTUnwrap(find("essential.\(seeded.essentialIDs[0].uuidString)", in: window.contentView) as? EssentialBadge)
        let mate = try XCTUnwrap(find("essential.\(seeded.essentialIDs[1].uuidString)", in: window.contentView) as? EssentialBadge)

        // The restored selection loads its page (the fixture really loads about:blank).
        // Wait until every row settles before reading the baseline.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while clock.now < deadline {
            if !selectedRow.showsLoading, !pinnedRow.loading, !otherRow.showsLoading, !tile.loading, !mate.loading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(selectedRow.showsLoading)
        XCTAssertFalse(pinnedRow.loading)
        XCTAssertFalse(tile.loading)

        pinned.progress = 0.4
        await waitFor("pinned row spins while its own tab loads") { pinnedRow.loading }
        XCTAssertFalse(selectedRow.showsLoading)
        XCTAssertFalse(otherRow.showsLoading)
        XCTAssertFalse(tile.loading)

        essential.progress = 0.3
        await waitFor("the essential's tile spins") { tile.loading }
        XCTAssertFalse(mate.loading)

        // Collapse and expand reconfigure rows and the grid; each control replays its
        // own tab's state rather than the selection's.
        seeded.controller.toggleSidebarCollapsed()
        try await Task.sleep(nanoseconds: 350_000_000)
        seeded.controller.toggleSidebarCollapsed()
        try await Task.sleep(nanoseconds: 350_000_000)
        await UIReviewSnapshots.pump(3)
        let pinnedRowExpanded = try XCTUnwrap(find("essential.\(seeded.pinnedID.uuidString)", in: window.contentView) as? EssentialBadge)
        await waitFor("the pinned row keeps its spinner across the collapse cycle") { pinnedRowExpanded.loading }
        let tileExpanded = try XCTUnwrap(find("essential.\(seeded.essentialIDs[0].uuidString)", in: window.contentView) as? EssentialBadge)
        await waitFor("the essential keeps its spinner across the collapse cycle") { tileExpanded.loading }
        let mateExpanded = try XCTUnwrap(find("essential.\(seeded.essentialIDs[1].uuidString)", in: window.contentView) as? EssentialBadge)
        XCTAssertFalse(mateExpanded.loading)

        // Removing the essential drops its tile; the sibling keeps its own (empty) state.
        try seeded.workspace.removeEssential(seeded.essentialIDs[0], in: seeded.controller)
        await UIReviewSnapshots.pump(3)
        XCTAssertNil(find("essential.\(seeded.essentialIDs[0].uuidString)", in: window.contentView))
        let mateAfterRemoval = try XCTUnwrap(find("essential.\(seeded.essentialIDs[1].uuidString)", in: window.contentView) as? EssentialBadge)
        XCTAssertFalse(mateAfterRemoval.loading)

        // An in-flight essential load lands in a second same-profile window immediately,
        // before the next progress tick.
        let secondEssential = try XCTUnwrap(seeded.workspace.sessionForTabID(seeded.essentialIDs[1]))
        secondEssential.progress = 0.5
        await waitForEssentialLoading(controller: seeded.controller, window: window, id: seeded.essentialIDs[1])
        let second = try seeded.workspace.newWindow()
        await UIReviewSnapshots.pump(4)
        await waitForEssentialLoading(controller: second, window: try XCTUnwrap(second.window), id: seeded.essentialIDs[1])
        second.window?.close()

        // Completion stops the spinner everywhere.
        pinned.progress = 1
        secondEssential.progress = 1
        await UIReviewSnapshots.pump(3)
        let pinnedRowDone = try XCTUnwrap(find("essential.\(seeded.pinnedID.uuidString)", in: window.contentView) as? EssentialBadge)
        XCTAssertFalse(pinnedRowDone.loading)
        let mateDone = try XCTUnwrap(find("essential.\(seeded.essentialIDs[1].uuidString)", in: window.contentView) as? EssentialBadge)
        XCTAssertFalse(mateDone.loading)
    }

    /// Waits with short suspensions until the essential's OWN live cell shows its load.
    /// Reads the collection's currently represented item by ID, not a possibly-recycled
    /// badge found by tree walk.
    private func waitForEssentialLoading(
        controller: BrowserWindowController,
        window: NSWindow,
        id: UUID
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while clock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if representedEssentialCell(id, in: window)?.isLoading == true { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let cached = controller.sidebarLastReportedProgress(for: id)
        let cell = representedEssentialCell(id, in: window)
        XCTFail("essential \(id) never showed its load; cachedProgress=\(String(describing: cached)) cell=\(cell.map { String(describing: ObjectIdentifier($0)) } ?? "none") cellItem=\(cell?.itemID?.uuidString ?? "none")")
    }

    /// The collection-view cell currently representing an essential in `window`.
    private func representedEssentialCell(_ id: UUID, in window: NSWindow) -> EssentialCell? {
        guard let grid = findView(of: EssentialsGridView.self, in: window.contentView) else { return nil }
        return grid.representedCell(for: id)
    }

    private func findView<T: NSView>(of type: T.Type, in root: NSView?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = findView(of: type, in: subview) { return found }
        }
        return nil
    }

    /// Polls across main-actor turns with a short suspension; progress reporting hops once.
    private func waitFor(_ label: String, _ condition: @escaping () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while clock.now < deadline, !condition() {
            await UIReviewSnapshots.pump(1)
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), label)
    }

    private func findScroll(in root: NSView?) -> NSScrollView? {
        guard let root else { return nil }
        if let scroll = root as? NSScrollView,
           scroll.identifier?.rawValue == "sidebar.tabs.scroll" { return scroll }
        for subview in root.subviews {
            if let found = findScroll(in: subview) { return found }
        }
        return nil
    }

    private func find(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.identifier?.rawValue == identifier { return root }
        for subview in root.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }

    private func findAccessibility(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == identifier { return root }
        for subview in root.subviews {
            if let found = findAccessibility(identifier, in: subview) { return found }
        }
        return nil
    }
}
