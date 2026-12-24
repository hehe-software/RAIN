// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class TabOverviewFlowTests: XCTestCase {
    private var workspaces: [BrowserWorkspace] = []

    override func tearDown() async throws {
        var closing = workspaces
        workspaces.removeAll()
        await UIReviewSnapshots.release(&closing)
    }

    /// Regression: a retained light card reopened in dark kept a white header (now its picture's ground).
    func testRetainedCardResolvesAppearanceAfterReattachment() throws {
        let lightWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 240),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        let darkWindow = NSWindow(contentRect: lightWindow.frame,
                                  styleMask: [.borderless], backing: .buffered, defer: false)
        lightWindow.isReleasedWhenClosed = false
        darkWindow.isReleasedWhenClosed = false
        defer { lightWindow.close(); darkWindow.close() }
        lightWindow.appearance = NSAppearance(named: .aqua)
        darkWindow.appearance = NSAppearance(named: .darkAqua)
        let lightParent = try XCTUnwrap(lightWindow.contentView)
        let darkParent = try XCTUnwrap(darkWindow.contentView)
        let card = TabOverviewCard(item: SidebarModel.Item(id: UUID(), title: "Page", monogram: "P", isSelected: false,
            isLoaded: true, offersPinReset: false, canPin: true, canReplacePinned: false, canAddEssential: true, isStartPage: false))
        lightParent.addSubview(card)
        let light = try XCTUnwrap(card.groundColor)
        card.removeFromSuperview()
        // Force a stale light drawing context while attaching to a dark window.
        // Reattachment must resolve the card's own appearance, without revive().
        lightParent.effectiveAppearance.performAsCurrentDrawingAppearance {
            darkParent.addSubview(card)
        }
        let dark = try XCTUnwrap(card.groundColor)
        var expected: CGColor?
        darkWindow.effectiveAppearance.performAsCurrentDrawingAppearance { expected = NSColor.windowBackgroundColor.cgColor }
        XCTAssertEqual(dark, expected)
        XCTAssertNotEqual(light, dark)
    }

    /// One real fixture-backed path covers ordering, unloaded placeholders, search,
    /// card controls, selection, disk privacy, and private-window cache lifetime.
    func testOverviewFlowDeleteInSearchClosedATabKeepsSnapshotsInMemoryAndPurgesPrivateWindow() async throws {
        // Baseline precedes session creation: background captures also count.
        let before = try diskFiles()
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes([
            "/first": "<html><title>Café Notes</title><body style='background:#eee'>First page</body></html>",
            "/second": "<html><title>Other Page</title><body style='background:#ddd'>Second page</body></html>"
        ], cacheable: false)
        let firstURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/first"))
        let secondURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/second"))
        let workspace = makeWorkspace(mode: .normal)
        let controller = try workspace.newWindow()
        controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        let firstID = controller.session.id
        try await load(firstURL, title: "Café Notes", in: controller)
        try workspace.perform(.addEssential, on: firstID, in: controller)
        XCTAssertFalse(controller.spaceTabRows.contains { $0.id == firstID })
        _ = try workspace.newTab(from: controller)
        let unloadedID = controller.session.id
        // Keep real restore metadata but no runtime: never snapshot this tab.
        controller.session.replaceCommittedURL(secondURL)
        controller.session.unload(resumingAt: secondURL)
        _ = try workspace.newTab(from: controller)
        let selectedID = controller.session.id
        try await load(secondURL, title: "Other Page", in: controller)
        try workspace.selectTab(selectedID) // refresh sidebar's unloaded state
        controller.toolbarAddress.endEditing()
        await UIReviewSnapshots.pump(8)

        let window = try XCTUnwrap(controller.window)
        WindowOrdering.makeKeyAndOrderFront(window)
        AppActivation.activate()
        controller.showTabs(nil)
        let overview = controller.tabOverview
        XCTAssertTrue(overview.isPresented)
        XCTAssertEqual(overview.displayedItems.map(\.id), [firstID] + controller.spaceTabRows.map(\.id))
        XCTAssertEqual(overview.displayedItems.first?.id, firstID, "Pinned tile precedes normal tabs")
        XCTAssertEqual(overview.displayedItems.filter(\.isSelected).map(\.id), [selectedID])
        XCTAssertEqual(overview.cards.first { $0.item?.id == selectedID }?.accessibilityValue() as? String, "Current Tab")
        XCTAssertTrue(overview.selectedIDs.isEmpty, "Tab Overview opens with nothing selected")
        XCTAssertFalse(try XCTUnwrap(overview.cards.first { $0.item?.id == unloadedID }).hasSnapshot)
        XCTAssertNil(overview.cards.last?.item, "Final card creates a new tab")
        try await wait { overview.snapshots.image(for: selectedID) != nil }
        XCTAssertTrue(window.makeFirstResponder(overview.search))
        try await wait {
            guard let editor = overview.search.currentEditor() else { return false }
            return window.firstResponder === editor
        }
        try sendKey("c", code: 8, textEntry: true, to: window)
        try sendKey("a", code: 0, textEntry: true, to: window)
        try sendKey("f", code: 3, textEntry: true, to: window)
        try sendKey("e", code: 14, textEntry: true, to: window)
        XCTAssertEqual(overview.search.stringValue, "cafe")
        XCTAssertEqual(overview.displayedItems.map(\.id), [firstID])
        // Regression: "Delete in Search closed a tab" after Left moved focus.
        let tabIDs = controller.spaceTabRows.map(\.id)
        let overviewIDs = [firstID] + tabIDs
        try sendKey("\u{f702}", code: 123, to: window)
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertEqual(overview.search.stringValue, "cae")
        XCTAssertEqual(controller.spaceTabRows.map(\.id), tabIDs, "Delete in Search closed a tab")
        XCTAssertTrue(workspace.sessionForTabID(firstID)?.runtime != nil, "Delete in Search unloaded a pinned tile")
        XCTAssertTrue(window.firstResponder === overview.search.currentEditor())
        try sendKey("\u{f728}", code: 117, to: window)
        XCTAssertEqual(overview.search.stringValue, "ca")
        XCTAssertEqual(controller.spaceTabRows.map(\.id), tabIDs, "Delete in Search closed a tab")
        XCTAssertTrue(workspace.sessionForTabID(firstID)?.runtime != nil, "Delete in Search unloaded a pinned tile")
        // Select All is a menu key equivalent, which needs an active app; the host never is.
        (window.firstResponder as? NSTextView)?.selectAll(nil)
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertEqual(overview.search.stringValue, "")
        XCTAssertEqual(controller.spaceTabRows.map(\.id), tabIDs, "Delete in Search closed a tab")
        XCTAssertEqual(overview.displayedItems.map(\.id), overviewIDs, "Delete in Search removed a pinned tile")
        XCTAssertTrue(workspace.sessionForTabID(firstID)?.runtime != nil, "Delete in Search unloaded a pinned tile")
        overview.setQuery("127.0.0.1")
        XCTAssertEqual(overview.displayedItems.count, 3)
        overview.setQuery("absent")
        XCTAssertTrue(overview.displayedItems.isEmpty)
        try sendKey("\u{1b}", code: 53, to: window)
        XCTAssertEqual(overview.search.stringValue, "")
        XCTAssertTrue(overview.isPresented, "Escape clears Search before closing")
        try sendKey("\u{f701}", code: 125, to: window)
        XCTAssertTrue(window.firstResponder === overview.view)
        let unloadedIndex = try XCTUnwrap(overview.cards.firstIndex { $0.item?.id == unloadedID })
        overview.moveSelection(by: unloadedIndex - overview.highlightedIndex)
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertFalse(controller.spaceTabRows.contains { $0.id == unloadedID })
        XCTAssertTrue(overview.isPresented)
        try XCTUnwrap(overview.cards.first { $0.item?.id == firstID }).closeControl.performClick(nil)
        let placeholder = try XCTUnwrap(overview.cards.first { $0.item?.id == firstID })
        XCTAssertEqual(overview.displayedItems.map(\.id), [firstID, selectedID])
        XCTAssertEqual(placeholder.item?.isLoaded, false)
        XCTAssertFalse(placeholder.hasSnapshot)
        XCTAssertNil(workspace.sessionForTabID(firstID)?.runtime)
        XCTAssertNil(overview.snapshots.image(for: firstID))
        XCTAssertTrue(overview.isPresented)
        let chosen = try XCTUnwrap(overview.cards.first { $0.item?.id == firstID })
        chosen.performClick(nil)
        try await wait { !overview.isPresented }
        XCTAssertEqual(controller.session.id, firstID)
        try await wait { controller.session.webView?.isLoading == false && controller.session.title == "Café Notes" }
        try assertNoImageWrites(since: before)
        controller.showTabs(nil)
        controller.showTabs(nil)
        XCTAssertFalse(overview.isPresented, "Show Tabs toggles the overview")
        // Regression: open → close → reopen in one display frame left an old
        // zoom completion free to detach the new overview or strand its image.
        do {
            let originalMotion = Motion.playsInTestHost
            Motion.playsInTestHost = true
            defer { Motion.playsInTestHost = originalMotion }
            overview.snapshots.capture(controller.session)
            try await wait { overview.snapshots.image(for: controller.session.id) != nil }
            func containsZoom(_ layer: CALayer?) -> Bool {
                guard let layer else { return false }
                return layer.name == "rain.overview.zoom" || (layer.sublayers ?? []).contains { containsZoom($0) }
            }
            controller.showTabs(nil)
            if !Motion.reduceMotion {
                XCTAssertTrue(containsZoom(overview.view.layer), "Reversal must interrupt an existing zoom")
            }
            overview.dismiss() // No run-loop turn: dismiss within one frame.
            controller.showTabs(nil)
            try await wait {
                overview.isPresented && overview.view.superview != nil
                    && overview.cards.contains { $0.item?.id == selectedID }
            }
            try XCTUnwrap(overview.cards.first { $0.item?.id == selectedID }).performClick(nil)
            try await wait { overview.view.superview == nil }
            XCTAssertEqual(controller.session.id, selectedID)
            XCTAssertFalse(overview.isPresented)
            XCTAssertFalse(containsZoom(window.contentView?.layer))
            XCTAssertFalse(containsZoom(overview.view.layer))
            XCTAssertFalse(overview.view.subviews.contains { $0 is NSImageView }, "No snapshot view survives dismissal")
            XCTAssertTrue(overview.cards.isEmpty)
        }
        // Regression: a New Tab
        // shows a native start page over a blank web view. Opening the overview
        // photographed that blank view and zoomed the white picture to and from its card.
        _ = try workspace.newTab(from: controller)
        let startID = controller.session.id
        controller.toolbarAddress.endEditing()
        await UIReviewSnapshots.pump(8)
        XCTAssertFalse(controller.session.showingPage)
        XCTAssertNotNil(controller.session.webView, "The start page's web view exists behind it")
        controller.showTabs(nil)
        try await Task.sleep(for: .milliseconds(600))
        await UIReviewSnapshots.pump(8)
        XCTAssertNil(overview.snapshots.image(for: startID), "The start page's blank web view was photographed")
        // Its card shows the native start page instead.
        XCTAssertTrue(try XCTUnwrap(overview.cards.first { $0.item?.id == startID }).hasSnapshot)
        let startPicture = try XCTUnwrap(overview.cards.first { $0.item?.id == startID }?.snapshotImage)
        XCTAssertGreaterThan(Self.distinctColors(in: startPicture), 8, "The start page picture is drawn, not a blank fill")
        overview.dismiss()
        try await wait { overview.view.superview == nil }
        // A New Tab that isn't on screen (a restored window's) gets a picture rendered off screen.
        try workspace.selectTab(selectedID)
        await UIReviewSnapshots.pump(8)
        controller.showTabs(nil)
        let backgroundPicture = try XCTUnwrap(overview.cards.first { $0.item?.id == startID }?.snapshotImage)
        XCTAssertGreaterThan(Self.distinctColors(in: backgroundPicture), 8, "The off-screen start page is drawn")
        overview.dismiss()
        try await wait { overview.view.superview == nil }

        // Regression: the overview closed as it does for the current
        // tab, zooming that tab's picture back to full size, and only then came the new tab.
        do {
            let originalMotion = Motion.playsInTestHost
            Motion.playsInTestHost = true
            defer { Motion.playsInTestHost = originalMotion }
            func containsZoom(_ layer: CALayer?) -> Bool {
                guard let layer else { return false }
                return layer.name == "rain.overview.zoom" || (layer.sublayers ?? []).contains { containsZoom($0) }
            }
            overview.snapshots.capture(controller.session)
            try await wait { overview.snapshots.image(for: selectedID) != nil }
            controller.showTabs(nil)
            // Once the way in has ended: a zoom still on its way in has nowhere to go back to.
            try await wait { overview.isPresented && overview.cards.contains { $0.item == nil } && !containsZoom(overview.view.layer) }
            XCTAssertEqual(overview.cards.first { $0.item?.id == selectedID }?.hasSnapshot, true)
            try XCTUnwrap(overview.cards.first { $0.item == nil }).performClick(nil)
            if !Motion.reduceMotion {
                XCTAssertFalse(containsZoom(overview.view.layer), "The old page's picture zooms back before the new tab")
            }
            XCTAssertNotEqual(controller.session.id, selectedID, "The new tab is current as the overview starts to leave")
            try await wait { overview.view.superview == nil }
            controller.toolbarAddress.endEditing()
            try workspace.closeTab(controller.session.id)
            try workspace.selectTab(selectedID)
            await UIReviewSnapshots.pump(8)
        }

        controller.searchTabs(nil)
        XCTAssertTrue(controller.isCommandBarPresented, "Command-bar tab search remains available")
        controller.testingCommandBarClickOutside()

        // Regression: inactive pane A's Find monitor consumed overview Escape.
        // Pinned tiles are profile-wide and cannot participate in a space's split.
        _ = try workspace.newTab(from: controller)
        let paneAID = controller.session.id
        try await load(firstURL, title: "Café Notes", in: controller)
        try workspace.split(in: controller, layout: .sideBySide, tabs: [paneAID, selectedID])
        try workspace.selectTab(paneAID)
        controller.presentFind()
        let paneA = controller.session
        let findBeforeOverview = paneA.pageFind
        XCTAssertTrue(findBeforeOverview.isPresented)
        controller.activateSplitPane(selectedID)
        XCTAssertEqual(controller.session.id, selectedID)
        controller.showTabs(nil)
        XCTAssertTrue(overview.isPresented)
        try sendKey("\u{1b}", code: 53, to: window)
        XCTAssertFalse(overview.isPresented, "Escape must close the overview before any pane's Find")
        XCTAssertEqual(paneA.pageFind, findBeforeOverview, "Inactive pane A's Find must remain unchanged")

        let privateWorkspace = makeWorkspace(mode: .privateBrowsing)
        let privateController = try privateWorkspace.newWindow()
        privateController.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        try await load(firstURL, title: "Café Notes", in: privateController)
        privateController.toolbarAddress.endEditing()
        await UIReviewSnapshots.pump(8)
        privateController.showTabs(nil)
        let privateCache = privateController.tabOverview.snapshots
        try await wait { privateCache.count > 0 }
        XCTAssertEqual(privateController.tabOverview.displayedItems.map(\.id), [privateController.session.id])
        XCTAssertFalse(privateController.tabOverview.actionBar.movesAllowed, "a private window can't move tabs to a session")
        // mac-tab-selection: a private window's close comes back from its toast (it has no ⇧⌘T);
        // the batch lives only while the toast shows. Regression: the toast's end forgot the
        // batch before its Restore ran.
        let privateTab = privateController.session.id
        privateController.tabOverview.close(privateTab)
        XCTAssertTrue(privateController.toast.isShown)
        XCTAssertFalse(privateController.spaceTabRows.contains { $0.id == privateTab })
        privateController.toast.performAction()
        XCTAssertTrue(privateController.spaceTabRows.contains { $0.id == privateTab }, "Restore in a private window brought nothing back")
        XCTAssertNil(privateWorkspace.lastClosedBatch, "and nothing of it stays")
        privateCache.capture(privateController.session) // a late completion must also be discarded
        privateController.window?.close()
        await UIReviewSnapshots.pump(8)
        XCTAssertEqual(privateCache.count, 0)
        XCTAssertTrue(privateCache.tabIDs.isEmpty, "Late snapshot callbacks must not revive private data")
        try assertNoImageWrites(since: before)
    }

    /// The overview's split paths (`mac-tab-overview`), through the real drop handler with a
    /// stand-in drag, since the test host can't drive a system drag: the side follows the pointer
    /// and holds within 8 pt of the middle; the dropped tab lands there and is active; a split's
    /// one card shows both panes and refuses drops; a drop that no longer applies changes nothing;
    /// a card's "Open Right of Current Tab"; and ⌥V on picks, in overview order.
    func testDropCardOnCardSplitsAndSplitViewSplitsPicks() async throws {
        let workspace = makeWorkspace(mode: .normal)
        let controller = try workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        // Short enough that the grid scrolls.
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 520), display: false)
        for _ in 0..<5 { _ = try workspace.newTab(from: controller) }
        controller.toolbarAddress.endEditing()
        await UIReviewSnapshots.pump(8)
        let tabs = controller.spaceTabRows.map(\.id)
        XCTAssertEqual(tabs.count, 6)
        let (a, b, c, d, e, f) = (tabs[0], tabs[1], tabs[2], tabs[3], tabs[4], tabs[5])
        try workspace.selectTab(a)
        WindowOrdering.makeKeyAndOrderFront(window)
        AppActivation.activate()
        let overview = controller.tabOverview
        func card(_ id: UUID) throws -> TabOverviewCard { try XCTUnwrap(overview.cards.first { $0.item?.id == id }) }

        // Regression: in an
        // 800 × 500 window one card filled the page and ran under the bar and off the window.
        // Cards stay small enough to sit two abreast and to fit above the bar.
        window.setFrame(NSRect(x: -4000, y: -4000, width: 800, height: 500), display: false)
        controller.showTabs(nil)
        overview.view.layoutSubtreeIfNeeded()
        do {
            let grid = try XCTUnwrap(overview.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let shown = overview.cards
            XCTAssertGreaterThanOrEqual(shown.count, 2)
            XCTAssertEqual(shown[0].frame.minY, shown[1].frame.minY, accuracy: 0.5, "two cards share the first row")
            let room = grid.contentSize.height - overview.actionBar.frame.maxY
            for card in shown {
                XCTAssertLessThanOrEqual(card.frame.height, room, "a card fits between the grid's top and the bar")
                XCTAssertLessThanOrEqual(card.frame.maxX, grid.contentSize.width - 20, "a card keeps the grid's margin")
            }
            XCTAssertNotNil(shown.last.map { $0.item == nil }, "the + card is in the grid")
        }
        // Opened again with the current tab in the last row, its card clears the bar.
        overview.dismiss()
        try await wait { overview.view.superview == nil }
        try workspace.selectTab(f)
        controller.showTabs(nil)
        overview.view.layoutSubtreeIfNeeded()
        do {
            let grid = try XCTUnwrap(overview.view.subviews.compactMap { $0 as? NSScrollView }.first)
            let current = try card(f)
            let shown = grid.convert(current.frame, from: current.superview)
            let barTop = grid.convert(overview.actionBar.frame, from: overview.actionBar.superview)
            XCTAssertTrue(grid.bounds.contains(shown), "the current tab's card is in view")
            XCTAssertFalse(shown.intersects(barTop), "and clear of the bar")
        }
        try workspace.selectTab(a)
        overview.dismiss()
        try await wait { overview.view.superview == nil }
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 520), display: false)
        controller.showTabs(nil)
        overview.view.layoutSubtreeIfNeeded()

        // Opening draws no focus ring; the keyboard's first move does.
        XCTAssertFalse(overview.cards.contains(where: \.keyboardHighlighted))
        try sendKey("\u{f703}", code: 124, to: window)
        XCTAssertTrue(try card(b).keyboardHighlighted)

        // A drag held at the grid's bottom edge scrolls it; out of the overview, nothing is dimmed.
        let drag = HeldTabDrag(tab: c, window: window)
        defer { drag.release() }
        let grid = try XCTUnwrap(overview.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let clip = grid.contentView
        if let document = grid.documentView, document.frame.height > clip.bounds.height + 40 {
            drag.location = grid.convert(NSPoint(x: grid.bounds.midX, y: grid.isFlipped ? grid.bounds.maxY - 20 : 20), to: nil)
            _ = overview.view.draggingEntered(drag)
            for _ in 0..<10 { _ = overview.view.draggingUpdated(drag) }
            XCTAssertGreaterThan(clip.bounds.origin.y, 40, "held at the bottom edge, the grid scrolls")
            overview.view.draggingExited(drag)
            XCTAssertEqual(try card(c).dragRole, .none, "a drag that leaves the overview leaves no card dimmed")
            clip.scroll(to: .zero)
            grid.reflectScrolledClipView(clip)
        } else {
            XCTFail("the grid must be taller than its view to check autoscroll")
        }

        // C dragged over B: the left half, held there inside 8 pt of the middle, then the right.
        let target = try card(b)
        func point(_ fraction: CGFloat, on card: TabOverviewCard) -> NSPoint {
            card.convert(NSPoint(x: card.bounds.width * fraction, y: card.bounds.height * 0.4), to: nil)
        }
        drag.location = point(0.3, on: target)
        XCTAssertEqual(overview.view.draggingEntered(drag), .move)
        XCTAssertEqual(target.dragRole, .target)
        XCTAssertEqual(target.dropSide, true)
        XCTAssertEqual(try card(c).dragRole, .source)
        drag.location = point(0.505, on: target)
        _ = overview.view.draggingUpdated(drag)
        XCTAssertEqual(target.dropSide, true, "the side shown holds within 8 pt of the middle")
        drag.location = point(0.7, on: target)
        _ = overview.view.draggingUpdated(drag)
        XCTAssertEqual(target.dropSide, false)
        XCTAssertTrue(overview.view.performDragOperation(drag))
        try await wait { !overview.isPresented && overview.view.superview == nil }
        XCTAssertEqual(controller.currentSplit?.tabIDs, [b, c])
        XCTAssertEqual(controller.session.id, c, "the dragged tab is active, not the first of the pair")

        // The split's one card shows both panes, and a tab dropped on it is refused.
        controller.showTabs(nil)
        overview.view.layoutSubtreeIfNeeded()
        let splitCard = try card(c)
        XCTAssertEqual(splitCard.shownTabs.map(\.id), [b, c])
        XCTAssertFalse(overview.cards.contains { $0.item?.id == b }, "one card stands for the split")
        let refused = HeldTabDrag(tab: a, window: window)
        defer { refused.release() }
        refused.location = point(0.5, on: splitCard)
        XCTAssertEqual(overview.view.draggingEntered(refused), [])
        XCTAssertEqual(splitCard.dragRole, .other)
        overview.view.draggingExited(refused)
        XCTAssertEqual(splitCard.dragRole, .none)
        // A drop that no longer applies leaves the overview and its picks as they were.
        overview.clickCard(d, modifiers: .command)
        XCTAssertFalse(overview.dropTab(a, on: c, leading: true))
        XCTAssertTrue(overview.isPresented)
        XCTAssertEqual(overview.selectedIDs, [d])
        overview.dismiss()
        try await wait { overview.view.superview == nil }

        // A card's "Open Left of Current Tab": the card's tab left and active, the current tab right
        // (without `activating`, the current tab would have stayed active).
        try workspace.selectTab(a)
        controller.showTabs(nil)
        let groupCard = try XCTUnwrap(overview.cards.first { $0.shownTabs.count == 2 })
        XCTAssertFalse((groupCard.accessibilityCustomActions() ?? []).contains { $0.name.hasPrefix("Open Left") || $0.name.hasPrefix("Open Right") },
                       "a split's card offers no split")
        let openLeft = try XCTUnwrap(card(d).accessibilityCustomActions()?.first { $0.name == "Open Left of Current Tab" })
        XCTAssertEqual(openLeft.handler?(), true)
        try await wait { !overview.isPresented && overview.view.superview == nil }
        XCTAssertEqual(controller.currentSplit?.tabIDs, [d, a])
        XCTAssertEqual(controller.session.id, d)

        // ⌥V splits the picks in overview order; Split View waits while a pick can't split.
        controller.showTabs(nil)
        overview.clickCard(f, modifiers: .command)
        overview.clickCard(b, modifiers: .command)
        XCTAssertFalse(overview.actionBar.canSplit, "a tab already in a split can't split again")
        overview.clickCard(b, modifiers: .command)
        overview.clickCard(e, modifiers: .command)
        XCTAssertTrue(overview.actionBar.canSplit)
        try sendKey("v", code: 9, flags: .option, to: window)
        try await wait { !overview.isPresented && overview.view.superview == nil }
        XCTAssertEqual(controller.currentSplit?.tabIDs, [e, f], "overview order, not selection order")
        XCTAssertEqual(controller.session.id, e, "the focus card (the last clicked) is active when it is selected")

        // A real press and release on a card (the card's own tracking loop, which `performClick`
        // bypasses) opens its tab: here the split [b, c], shown by b. Regression: a plain click only selected the card and left Tab Overview up.
        controller.showTabs(nil)
        overview.view.layoutSubtreeIfNeeded()
        let pressed = try card(b)
        let inside = pressed.convert(NSPoint(x: pressed.bounds.midX, y: pressed.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: inside, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: false)
        pressed.mouseDown(with: try mouse(.leftMouseDown))
        try await wait { !overview.isPresented && overview.view.superview == nil }
        XCTAssertEqual(controller.session.id, b)
    }

    /// mac-tab-selection, one path through the real overview, workspace, toast and sidebar:
    /// Tab Overview opens with nothing selected and Delete closes nothing; ⇧-click and ⌘-click
    /// add or remove one card (never a tile); a rectangle drawn on empty space with real mouse events selects what it
    /// touches; a search then ⌥A selects only the matches and hands the keyboard to the grid, so
    /// Delete closes them, more than ⇧⌘T's 20-entry stack, as one batch; ⌘Z (the toast's
    /// Restore) puts them back at their places, in their folder, with their split, the current
    /// tab and page history, selected; ⇧⌘T then brings none back twice, and restores a later
    /// batch whole; the sidebar brings a current row far down the list into view; and the check
    /// badge draws no light ring.
    func testSelectCloseRestoreAndRevealFlow() async throws {
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes([
            "/one": "<html><title>localhost history one</title><body>one</body></html>",
            "/two": "<html><title>localhost history two</title><body>two</body></html>",
        ], cacheable: false)
        let one = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/one"))
        let two = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/two"))
        let workspace = makeWorkspace(mode: .normal)
        let controller = try workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 640), display: false)
        // A page with history: the first tab goes one → two.
        try await load(one, title: "localhost history one", in: controller)
        try await load(two, title: "localhost history two", in: controller)
        let history = controller.session.id
        XCTAssertEqual(controller.session.webView?.canGoBack, true)
        // 30 more tabs that never load: 24 on local servers, then 6 others.
        var locals: [UUID] = []
        var others: [UUID] = []
        for index in 0..<30 {
            _ = try workspace.newTab(from: controller)
            let url = try XCTUnwrap(URL(string: index < 24 ? "http://localhost:\(3000 + index)/" : "https://site\(index).example/"))
            controller.session.replaceCommittedURL(url)
            controller.session.unload(resumingAt: url)
            if index < 24 { locals.append(controller.session.id) } else { others.append(controller.session.id) }
        }
        let tile = others.removeFirst()
        try workspace.perform(.addEssential, on: tile, in: controller)
        let key = try XCTUnwrap(controller.spaceKey)
        let catalog = workspace.catalogForTesting
        let folder = try catalog.makeFolder(in: key, title: "Servers", holding: [locals[0], locals[1]])
        try workspace.split(in: controller, layout: .sideBySide, tabs: [locals[2], locals[3]])
        try workspace.selectTab(locals[5])
        controller.toolbarAddress.endEditing()
        await UIReviewSnapshots.pump(8)
        let order = controller.spaceTabRows.map(\.id)
        let matches = [history] + locals
        XCTAssertEqual(order.count, 30)

        WindowOrdering.makeKeyAndOrderFront(window)
        AppActivation.activate()
        controller.showTabs(nil)
        let overview = controller.tabOverview
        overview.view.layoutSubtreeIfNeeded()
        func card(_ id: UUID) throws -> TabOverviewCard { try XCTUnwrap(overview.cards.first { $0.item?.id == id }) }
        XCTAssertTrue(overview.selectedIDs.isEmpty, "Tab Overview opens with nothing selected")
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertEqual(controller.spaceTabRows.map(\.id), order, "Delete at open closed a tab")

        // Real presses through each card's own tracking loop.
        func press(_ target: TabOverviewCard, flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws {
            let inside = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: inside, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1))
            }
            if flags.isEmpty, clicks == 1 { NSApp.postEvent(try event(.leftMouseUp), atStart: false) }
            target.mouseDown(with: try event(.leftMouseDown))
        }
        try press(card(order[1]), flags: .command)
        XCTAssertTrue(overview.isPresented, "a ⌘-click selects, it never opens")
        XCTAssertEqual(overview.selectedIDs, [order[1]])
        // ⇧-click and ⌘-click add or remove just the clicked card, as in Finder's icon view.
        // Regression: with three selected, ⇧-clicking the middle one dropped
        // the far-left one, because ⇧-click made a range.
        try press(card(locals[10]), flags: .shift)
        try press(card(locals[12]), flags: .shift)
        XCTAssertEqual(Set(overview.selectedIDs), [order[1], locals[10], locals[12]])
        try press(card(locals[10]), flags: .shift)
        XCTAssertEqual(Set(overview.selectedIDs), [order[1], locals[12]], "⇧-click takes out only the card it lands on")
        try press(card(tile), flags: .shift)
        XCTAssertEqual(Set(overview.selectedIDs), [order[1], locals[12]], "a pinned tile can't be selected")
        try press(card(others[0]), flags: .command)
        XCTAssertEqual(Set(overview.selectedIDs), [order[1], locals[12], others[0]], "⌘-click adds one card")
        try press(card(others[0]), flags: .command)
        XCTAssertEqual(Set(overview.selectedIDs), [order[1], locals[12]], "and takes it out again")

        // A rectangle from the grid's empty margin across the first two rows' first two columns.
        let grid = try XCTUnwrap(overview.cards.first?.superview)
        let first = try card(order[0]).frame
        let start = NSPoint(x: first.minX - 12, y: first.minY + 4)
        let below = try XCTUnwrap(overview.cards.first { abs($0.frame.minX - first.minX) < 1 && $0.frame.minY > first.maxY })
        let end = NSPoint(x: first.maxX + 30, y: below.frame.midY)
        let band = NSRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y)
        let touched = Set(overview.cards.compactMap { card -> UUID? in
            guard let id = card.item?.id, id != tile, card.frame.intersects(band) else { return nil }
            return id
        })
        XCTAssertGreaterThanOrEqual(touched.count, 3)
        func gridEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: grid.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        NSApp.postEvent(try gridEvent(.leftMouseDragged, at: NSPoint(x: start.x + 20, y: start.y + 20)), atStart: false)
        NSApp.postEvent(try gridEvent(.leftMouseDragged, at: end), atStart: false)
        NSApp.postEvent(try gridEvent(.leftMouseUp, at: end), atStart: false)
        grid.mouseDown(with: try gridEvent(.leftMouseDown, at: start))
        XCTAssertEqual(Set(overview.selectedIDs), touched, "the rectangle selects every card it touches")
        // A click on empty space clears the selection.
        NSApp.postEvent(try gridEvent(.leftMouseUp, at: start), atStart: false)
        grid.mouseDown(with: try gridEvent(.leftMouseDown, at: start))
        XCTAssertTrue(overview.selectedIDs.isEmpty)

        // Filter, then select every match: ⌥A from Search Tabs; the keyboard goes to the grid, so
        // Delete closes them instead of editing the query.
        XCTAssertTrue(window.makeFirstResponder(overview.search))
        overview.setQuery("localhost")
        let matchCards = overview.displayedItems.map(\.id)
        XCTAssertEqual(matchCards.count, matches.count - 1, "the split's two tabs share one card")
        XCTAssertEqual(overview.actionBar.mode, .idle)
        try sendKey("å", code: 0, flags: .option, to: window)
        XCTAssertEqual(Set(overview.selectedIDs), Set(matchCards), "⌥A selects every match")
        XCTAssertTrue(window.firstResponder === overview.view, "a selection hands the keyboard to the grid")
        XCTAssertEqual(overview.actionBar.mode, .many)
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertEqual(overview.search.stringValue, "localhost", "the query stays")
        XCTAssertTrue(Set(controller.spaceTabRows.map(\.id)).isDisjoint(with: matches), "Delete closed the selection")
        XCTAssertEqual(controller.spaceTabRows.count, 30 - matches.count)
        XCTAssertTrue(controller.toast.isShown)
        XCTAssertEqual(controller.toast.message, "Closed \(matches.count) tabs")
        XCTAssertEqual(workspace.lastClosedBatch?.count, matches.count, "one batch, past ⇧⌘T's 20 entries")

        // ⌘Z in the grid is the toast's Restore. A key equivalent: the inactive host has no key
        // window for the application to send it to, so it goes to the window directly.
        let undo = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        XCTAssertTrue(window.performKeyEquivalent(with: undo))
        XCTAssertFalse(controller.toast.isShown)
        XCTAssertEqual(controller.spaceTabRows.map(\.id), order, "every tab is back in its place")
        XCTAssertEqual(catalog.space(key)?.outline.tabs(in: folder.id), [locals[0], locals[1]], "back in its folder")
        XCTAssertTrue(catalog.space(key)?.splits.contains { $0.tabIDs == [locals[2], locals[3]] } == true, "its split re-formed")
        XCTAssertEqual(controller.session.id, locals[5], "the current tab is current again")
        try await wait { Set(overview.selectedIDs) == Set(matchCards) }
        XCTAssertFalse(workspace.canReopenClosedTab, "Restore consumed the batch: ⇧⌘T has nothing left of it")
        XCTAssertNil(try workspace.reopenClosedTab())
        XCTAssertEqual(controller.spaceTabRows.count, 30, "nothing came back twice")

        // A held Delete closes once: its repeats never walk on through the tabs.
        try sendKey("\u{7f}", code: 51, held: true, to: window)
        XCTAssertEqual(controller.spaceTabRows.count, 30, "a repeated Delete closed tabs")

        // The same matches closed again, then one more tab while the toast shows: the second
        // close joins the first, and ⇧⌘T after Tab Overview has closed brings all of them back.
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertEqual(controller.spaceTabRows.count, 30 - matches.count)
        overview.setQuery("")
        try press(card(others[1]), flags: .command)
        try sendKey("\u{7f}", code: 51, to: window)
        XCTAssertEqual(controller.spaceTabRows.count, 30 - matches.count - 1)
        XCTAssertEqual(controller.toast.message, "Closed \(matches.count + 1) tabs", "a close made while the toast shows joins its batch")
        overview.dismiss()
        try await wait { overview.view.superview == nil }
        XCTAssertTrue(controller.toast.isShown, "the toast outlives Tab Overview")
        _ = try workspace.reopenClosedTab()
        XCTAssertEqual(controller.spaceTabRows.map(\.id), order)
        try await wait { !controller.toast.isShown }

        // Page history came back with the tab.
        try workspace.selectTab(history)
        try await wait { controller.session.webView?.url == two && controller.session.webView?.isLoading == false }
        XCTAssertEqual(controller.session.webView?.canGoBack, true, "the restored tab keeps its back list")

        // The sidebar brings a current row far down the list into view: open the last tab from
        // Tab Overview with a click. With motion on, it glides a frame at a time, and the
        // person's scroll stops a glide.
        let motion = Motion.playsInTestHost
        Motion.playsInTestHost = true
        defer { Motion.playsInTestHost = motion }
        let sidebar = controller.sidebarForTesting
        try workspace.selectTab(order[0])
        await UIReviewSnapshots.pump(8)
        try await wait { !sidebar.revealIsPending }
        let last = try XCTUnwrap(order.last)
        XCTAssertFalse(sidebar.tabListVisibleRect.contains(try XCTUnwrap(sidebar.tabRowRect(last))), "the last row starts out of view")
        controller.showTabs(nil)
        overview.view.layoutSubtreeIfNeeded()
        // A real click opens it.
        try press(card(last))
        try await wait { !overview.isPresented && overview.view.superview == nil }
        XCTAssertEqual(controller.session.id, last)
        var glided = false
        try await wait {
            glided = glided || sidebar.revealIsGliding
            guard let row = sidebar.tabRowRect(last) else { return false }
            return !sidebar.revealIsPending && !sidebar.revealIsGliding && sidebar.tabListVisibleRect.contains(row)
        }
        XCTAssertTrue(glided, "the reveal glided rather than jumped")
        try workspace.selectTab(order[0])
        try await wait { sidebar.revealIsGliding }
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: -4, wheel2: 0, wheel3: 0).flatMap { NSEvent(cgEvent: $0) })
        sidebar.tabListScrollForTesting.scrollWheel(with: wheel)
        XCTAssertFalse(sidebar.revealIsGliding, "the person's scroll stops a reveal")

        // The check badge: one disc, no light ring around it on a dark picture.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: OverviewCheckBadge.side, height: OverviewCheckBadge.side))
        host.appearance = NSAppearance(named: .darkAqua)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.black.cgColor
        let badge = OverviewCheckBadge(frame: host.bounds)
        host.addSubview(badge)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let centre = CGFloat(rep.pixelsWide) / 2
        let ring = (OverviewCheckBadge.disc / 2 + 1) * scale
        for step in 0..<16 {
            let angle = CGFloat(step) / 16 * 2 * .pi
            let x = Int(centre + cos(angle) * ring), y = Int(centre + sin(angle) * ring)
            let color = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
            XCTAssertLessThan(color.brightnessComponent, 0.5, "a light ring around the badge at \(x), \(y)")
        }
    }

    /// Distinct colors over a coarse grid: a blank or uniform picture has one or two.
    private static func distinctColors(in image: NSImage) -> Int {
        guard let rep = image.representations.first as? NSBitmapImageRep else { return 0 }
        var colors = Set<[Int]>()
        for y in stride(from: 0, to: rep.pixelsHigh, by: 5) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 5) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                colors.insert([color.redComponent, color.greenComponent, color.blueComponent].map { Int($0 * 255) })
            }
        }
        return colors.count
    }

    private func makeWorkspace(mode: BrowsingMode) -> BrowserWorkspace {
        let workspace = BrowserWorkspace(mode: mode, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: mode),
                           rulesLoader: { _ in [] }, webViewFactory: { configuration in
                // Normal workspace topology with ephemeral page storage, so the
                // disk assertion measures overview writes rather than HTTP caching.
                configuration.websiteDataStore = .nonPersistent()
                return WKWebView(frame: .zero, configuration: configuration)
            })
        }, sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        workspaces.append(workspace)
        return workspace
    }

    private func load(_ url: URL, title: String, in controller: BrowserWindowController) async throws {
        controller.session.addressText = url.absoluteString
        controller.session.submitAddress()
        try await wait { controller.session.webView?.isLoading == false && controller.session.webView?.url == url && controller.session.title == title }
        await UIReviewSnapshots.pump(5)
    }

    private func wait(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), "Overview flow timed out", file: file, line: line)
    }

    private func sendKey(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [],
                         textEntry: Bool = false, held: Bool = false, to window: NSWindow,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        // The host's ordering helper deliberately does not make an inactive
        // app key. Acquire key synchronously before application dispatch; a
        // run-loop turn can let the host's activation guard resign it again.
        if !window.isKeyWindow { window.makeKey() }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: held, keyCode: code))
        if textEntry, !window.isKeyWindow {
            window.sendEvent(event)
        } else {
            // Application dispatch keeps the app's local monitors in the path for
            // Delete/Escape. The concealed test host is never active, so it can't
            // require a real key window; the event carries this window's number,
            // as SplitWindowFlowTests does.
            NSApp.sendEvent(event)
        }
    }

    private struct DiskFile: Equatable {
        let size: Int
        let modified: Date?
    }

    private func diskFiles() throws -> [URL: DiskFile] {
        // Never walk the user's whole home when the host is outside the sandbox.
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let bundleID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let container = home.path.contains("/Containers/") && home.lastPathComponent == "Data"
            ? home
            : home.appendingPathComponent("Library/Containers/\(bundleID)/Data", isDirectory: true)
        let roots = [container, URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)]
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var files: [URL: DiskFile] = [:]
        for root in roots {
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            var failure: Error?
            guard let enumerator = FileManager.default.enumerator(at: root,
                includingPropertiesForKeys: Array(keys), errorHandler: { _, error in
                    if self.isMissingFile(error) { return true }
                    failure = error
                    return false
                }) else { throw CocoaError(.fileReadUnknown) }
            for case let url as URL in enumerator {
                if isWebKitCache(url) { enumerator.skipDescendants(); continue }
                do {
                    let values = try url.resourceValues(forKeys: keys)
                    if values.isRegularFile == true {
                        files[url] = DiskFile(size: values.fileSize ?? 0, modified: values.contentModificationDate)
                    }
                } catch {
                    if !isMissingFile(error) { throw error }
                }
            }
            if let failure { throw failure }
        }
        return files
    }

    private func isWebKitCache(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path.hasSuffix("/Library/Caches/WebKit") || path.contains("/Library/Caches/WebKit/")
            || url.pathComponents.contains("NetworkCache") || url.pathComponents.contains("WebsiteData")
    }

    private func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    private func assertNoImageWrites(since baseline: [URL: DiskFile],
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        for (url, metadata) in try diskFiles() where baseline[url] != metadata {
            let name = url.lastPathComponent.lowercased()
            if name.contains("snapshot") || name.contains("overview") {
                XCTFail("Overview created or modified a snapshot file: \(url.path)", file: file, line: line)
                continue
            }
            let prefix: Data
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                prefix = try handle.read(upToCount: 32) ?? Data()
            } catch {
                if isMissingFile(error) { continue }
                throw error
            }
            let bytes = Array(prefix)
            let png = bytes.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
            let jpeg = bytes.starts(with: [0xff, 0xd8, 0xff])
            let tiff = [[0x49, 0x49, 0x2a, 0x00], [0x4d, 0x4d, 0x00, 0x2a],
                        [0x49, 0x49, 0x2b, 0x00], [0x4d, 0x4d, 0x00, 0x2b]]
                .contains { bytes.starts(with: $0.map(UInt8.init)) }
            let heicBrands = ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1", "msf1"]
            let heic = bytes.count >= 12 && String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp"
                && stride(from: 8, through: bytes.count - 4, by: 4).contains { offset in
                    heicBrands.contains(String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? "")
                }
            XCTAssertFalse(png || jpeg || tiff || heic,
                "Overview wrote image content under the container or temporary directory: \(url.path)", file: file, line: line)
        }
    }
}
