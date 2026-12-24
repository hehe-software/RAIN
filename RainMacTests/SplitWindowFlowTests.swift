// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import SwiftUI
import XCTest
@testable import RainMac

@MainActor
final class SplitWindowFlowTests: XCTestCase {
    private var workspaces: [BrowserWorkspace] = []
    private var stores: [UUID] = []
    private var suites: [String] = []
    private var savedTabbing = false
    private var savedSuppress = false

    override func setUp() {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
    }

    override func tearDown() async throws {
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing)
        for id in stores { await removeStoreWithTimeout(id) }
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        stores = []
        suites = []
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
    }

    /// Regression: changing split chrome must not recreate runtimes or navigate panes.
    func testSplitWindowFlowPreservesRuntimesAndRestoresFractions() async throws {
        let profileID = UUID()
        let workspace = try makeWorkspace(profileID: profileID)
        let controller = try XCTUnwrap(workspace.controllers.first)
        controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        var sessions = [controller.session]
        for _ in 0..<3 {
            _ = try workspace.newTab(from: controller)
            sessions.append(controller.session)
        }
        for (index, session) in sessions.enumerated() {
            let url = try XCTUnwrap(URL(string: "https://pane\(index).example/"))
            session.enqueueLoad(url)
            session.replaceCommittedURL(url)
        }
        await UIReviewSnapshots.pump(6)
        let webViews = try sessions.map { try XCTUnwrap($0.webView as? SplitRecordingWebView) }
        let counts = webViews.map(\.navigationCount)
        try workspace.selectTab(sessions[0].id)
        controller.splitSideBySide(nil) // The ⌃⌘V responder action.
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.currentSplit?.tabIDs, Array(sessions.prefix(2)).map(\.id))
        // Each pane is its own card: the gap between them shows the window frame, so two
        // blank panes never read as one.
        let window = try XCTUnwrap(controller.window)
        let card = controller.pageSurfaceView.convert(controller.pageSurfaceView.bounds, to: nil)
        let panes = controller.splitPaneFrames.values.sorted { $0.minX < $1.minX }
        let content = try XCTUnwrap(controller.libraryPageHostForTesting.subviews.first)
        let gap = content.convert(NSPoint(x: (panes[0].maxX + panes[1].minX) / 2, y: panes[0].midY), to: nil)
        let frameSpot = NSPoint(x: card.maxX + ChromeTokens.Arc.cardFrame / 2, y: gap.y)
        XCTAssertEqual(windowPixel(window, at: gap), windowPixel(window, at: frameSpot))
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: -100, y: 0))
        XCTAssertEqual(try XCTUnwrap(controller.currentSplit).fractions[0], 0.07, accuracy: 1e-9)
        controller.unsplit(nil)

        // A active, Command-click B then A leaves only B selected.
        let sidebar = try XCTUnwrap(descendant(SidebarViewController.self, in: controller.window?.contentViewController))
        sidebar.selectRow(sessions[1].id, modifiers: .command)
        sidebar.selectRow(sessions[0].id, modifiers: .command)
        let splitMenu = NSMenuItem(title: "Split", action: #selector(BrowserWindowController.splitSideBySide(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateUserInterfaceItem(splitMenu))
        controller.splitSideBySide(nil)
        XCTAssertEqual(controller.currentSplit?.tabIDs, [sessions[1].id, sessions[2].id], "Execution must use the same sole selection as validation")
        controller.unsplit(nil)
        try workspace.selectTab(sessions[0].id)

        let context = NSMenuItem(title: "Split 3 Tabs", action: #selector(BrowserWindowController.splitSelectedTabs(_:)), keyEquivalent: "")
        context.representedObject = Array(sessions.prefix(3)).map(\.id)
        controller.splitSelectedTabs(context) // The context menu's grid action.
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let grid = try XCTUnwrap(controller.currentSplit)
        XCTAssertEqual(controller.splitPaneFrames, grid.frames(in: controller.splitLayoutBounds, gap: ChromeTokens.splitGap))
        XCTAssertTrue(controller.window?.makeFirstResponder(webViews[0]) == true)
        try workspace.selectNextTab() // Ctrl-Tab follows this command path.
        XCTAssertTrue(controller.window?.firstResponder === webViews[1])
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: controller.window!.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        NSApp.sendEvent(key)
        XCTAssertTrue(controller.session === sessions[1], "The next key must not restore the old pane")
        XCTAssertTrue(controller.session === sessions[1])
        XCTAssertEqual(controller.sidebarModel.closableID, sessions[1].id)
        XCTAssertTrue(controller.toolbarAddress.boundSession === sessions[1])
        controller.window?.makeFirstResponder(webViews[2])
        XCTAssertTrue(controller.session === sessions[2])
        XCTAssertTrue(controller.toolbarAddress.boundSession === sessions[2])
        controller.focusAddress()
        await UIReviewSnapshots.pump(2)
        XCTAssertEqual(controller.commandBarQuery, "https://pane2.example/")
        // The field rises over the focused pane only: centred on it, not on the canvas.
        XCTAssertNotEqual(controller.addressPresentation, .away)
        let focusedPane = try XCTUnwrap(controller.splitPaneFrames[sessions[2].id])
        let pageHost = controller.libraryPageHostForTesting
        let raisedField = controller.toolbarAddress.convert(controller.toolbarAddress.bounds, to: pageHost)
        XCTAssertEqual(raisedField.midX, pageHost.convert(focusedPane, from: pageHost.subviews.first).midX, accuracy: 1)
        controller.toolbarAddress.endEditing()

        try workspace.closeTab(sessions[2].id)
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 2)
        try workspace.closeTab(sessions[1].id)
        XCTAssertNil(controller.currentSplit)
        XCTAssertEqual(controller.session.id, sessions[0].id)
        controller.splitSideBySide(nil)
        controller.activateSplitPane(sessions[3].id)
        controller.unsplit(nil) // ⌃⌘U keeps both tabs and the active selection.
        XCTAssertEqual(controller.spaceTabRows.count, 2)
        XCTAssertEqual(controller.session.id, sessions[3].id)
        XCTAssertEqual(controller.sidebarModel.closableID, sessions[3].id)
        XCTAssertTrue(sessions[0].webView === webViews[0])
        XCTAssertTrue(sessions[3].webView === webViews[3])
        XCTAssertEqual(webViews.map(\.navigationCount), counts)

        controller.splitStacked(nil)
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: controller.splitLayoutBounds.height * 0.3))
        let split = try XCTUnwrap(controller.currentSplit)
        let encoded = try JSONEncoder().encode(workspace.captureSnapshot())
        let restored = try makeWorkspace(profileID: profileID, seed: false)
        try restored.restore(snapshot: JSONDecoder().decode(SessionSnapshot2.self, from: encoded))
        let again = try XCTUnwrap(restored.controllers.first)
        XCTAssertEqual(again.currentSplit, split)
        XCTAssertEqual(again.session.id, sessions[3].id)
        again.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(again.splitPaneFrames, split.frames(in: again.splitLayoutBounds, gap: ChromeTokens.splitGap))
        XCTAssertEqual(again.sidebarModel.closableID, sessions[3].id)
    }

    /// Regression: tab-menu rearrangement must preserve live pages and persist pane order.
    func testTabMenuSplitsArrangesAndUnsplits() async throws {
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        var sessions = [controller.session]
        for _ in 0..<4 {
            _ = try workspace.newTab(from: controller)
            sessions.append(controller.session)
        }
        let fresh = try makeWorkspace(profileID: UUID())
        let pairController = try XCTUnwrap(fresh.controllers.first)
        var pair = [pairController.session]
        _ = try fresh.newTab(from: pairController)
        pair.append(pairController.session)
        let all = sessions + pair
        for (index, session) in all.enumerated() {
            let url = try XCTUnwrap(URL(string: "https://menu-pane\(index).example/"))
            session.enqueueLoad(url)
            session.replaceCommittedURL(url)
            session.title = "Menu Pane \(index)"
        }
        await UIReviewSnapshots.pump(6)
        let runtimes = try all.map { try XCTUnwrap($0.runtime) }
        let views = try all.map { try XCTUnwrap($0.webView as? SplitRecordingWebView) }
        let navigations = views.map(\.navigationCount)
        let sidebar = try XCTUnwrap(descendant(SidebarViewController.self, in: controller.window?.contentViewController))
        let pairSidebar = try XCTUnwrap(descendant(SidebarViewController.self, in: pairController.window?.contentViewController))

        func menu(_ id: UUID, sidebar: SidebarViewController, controller: BrowserWindowController) throws -> NSMenu {
            let row = try XCTUnwrap((controller.sidebarModel.pinned + controller.sidebarModel.normal).first { $0.id == id })
            return sidebar.menu(for: row, section: controller.sidebarModel.pinned.contains { $0.id == id } ? .pinned : .normal)
        }
        func send(_ path: [String], in menu: NSMenu, to target: BrowserWindowController) throws {
            var current = menu
            for title in path.dropLast() { current = try XCTUnwrap(current.item(withTitle: title)?.submenu) }
            let item = try XCTUnwrap(current.item(withTitle: try XCTUnwrap(path.last)))
            XCTAssertTrue(item.isEnabled)
            XCTAssertTrue(target.validateMenuItem(item))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        func unchanged() {
            for index in all.indices {
                XCTAssertTrue(all[index].runtime === runtimes[index])
                XCTAssertTrue(all[index].webView === views[index])
            }
            XCTAssertEqual(views.map(\.navigationCount), navigations)
        }
        func check(_ ids: [UUID], _ layout: Session2Split.Layout, controller: BrowserWindowController, workspace: BrowserWorkspace) throws {
            let split = try XCTUnwrap(controller.currentSplit)
            XCTAssertEqual(split.tabIDs, ids)
            XCTAssertEqual(split.layout, layout)
            XCTAssertTrue(split.fractions.allSatisfy { $0 >= SessionSnapshot2.minimumPaneFraction })
            XCTAssertEqual(split.fractions.reduce(0, +), 1, accuracy: 1e-9)
            let snapshot = try JSONDecoder().decode(SessionSnapshot2.self, from: workspace.captureSnapshot().encodedData())
            XCTAssertEqual(snapshot.spaces.flatMap(\.splits).first { $0.id == split.id }, split)
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(controller.splitPaneFrames, split.frames(in: controller.splitLayoutBounds, gap: ChromeTokens.splitGap))
            unchanged()
        }
        let ids = sessions.map(\.id)
        sidebar.selectRow(ids[0], modifiers: [])
        sidebar.selectRow(ids[4], modifiers: .shift)
        let oversized = try menu(ids[0], sidebar: sidebar, controller: controller)
        XCTAssertFalse(try XCTUnwrap(oversized.item(withTitle: "Split")?.submenu?.item(withTitle: "A split holds up to four tabs")).isEnabled)
        sidebar.selectRow(ids[2], modifiers: .shift)
        try send(["Split", "Grid"], in: menu(ids[0], sidebar: sidebar, controller: controller), to: controller)
        try check(Array(ids.prefix(3)), .grid, controller: controller, workspace: workspace)
        controller.dragSplitDivider(.gridColumns, to: NSPoint(x: controller.splitLayoutBounds.width * 0.5, y: 0))
        let favorite = try workspace.addEssential(fromFavorite: URL(string: "https://favorite.example/")!, in: controller)
        try workspace.selectEssential(favorite.id, from: controller)
        try send(["Split", "Swap With", "Menu Pane 1"], in: menu(ids[0], sidebar: sidebar, controller: controller), to: controller)
        try send(["Split", "Layout", "Grid"], in: menu(ids[0], sidebar: sidebar, controller: controller), to: controller)
        XCTAssertTrue(controller.session === favorite.session, "Background split commands must keep the Favorite displayed")
        XCTAssertEqual(try workspace.captureSnapshot().windows.first { $0.id == controller.windowID }?.selectedEssentialID, favorite.id)
        XCTAssertNil(controller.currentSplit)
        // Restore the original order before continuing the foreground flow.
        try send(["Split", "Swap With", "Menu Pane 1"], in: menu(ids[0], sidebar: sidebar, controller: controller), to: controller)
        try workspace.selectTab(ids[0])
        controller.dragSplitDivider(.gridColumns, to: NSPoint(x: controller.splitLayoutBounds.width * 0.5, y: 0))
        let positionShares = try XCTUnwrap(controller.currentSplit).fractions
        let thirdTitle = try XCTUnwrap(controller.sidebarModel.normal.first { $0.id == ids[2] }?.title)
        try send(["Split", "Swap With", thirdTitle], in: menu(ids[0], sidebar: sidebar, controller: controller), to: controller)
        try check([ids[2], ids[1], ids[0]], .grid, controller: controller, workspace: workspace)
        XCTAssertEqual(controller.currentSplit?.fractions, positionShares)
        XCTAssertEqual(controller.session.id, ids[0], "Swapping positions keeps the active tab")
        controller.activateSplitPane(ids[2])
        try send(["Split", "Remove from Split"], in: menu(ids[2], sidebar: sidebar, controller: controller), to: controller)
        try check([ids[1], ids[0]], .sideBySide, controller: controller, workspace: workspace)
        XCTAssertEqual(controller.session.id, ids[1], "Removing the active first pane selects its nearest survivor")
        XCTAssertEqual(try XCTUnwrap(controller.currentSplit).fractions[0], positionShares[1] / (positionShares[1] + positionShares[2]), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(controller.currentSplit).fractions[1], positionShares[2] / (positionShares[1] + positionShares[2]), accuracy: 1e-9)
        try send(["Split", "Add to Split"], in: menu(ids[3], sidebar: sidebar, controller: controller), to: controller)
        try check([ids[1], ids[0], ids[3]], .sideBySide, controller: controller, workspace: workspace)
        try send(["Split", "Layout", "Stacked"], in: menu(ids[1], sidebar: sidebar, controller: controller), to: controller)
        try check([ids[1], ids[0], ids[3]], .stacked, controller: controller, workspace: workspace)
        let arranged = try menu(ids[1], sidebar: sidebar, controller: controller)
        XCTAssertEqual(arranged.item(withTitle: "Split")?.submenu?.item(withTitle: "Layout")?.submenu?.item(withTitle: "Stacked")?.state, .on)
        pairSidebar.selectRow(pair[0].id, modifiers: [])
        let partnerTitle = try XCTUnwrap(pairController.sidebarModel.normal.first { $0.id == pair[1].id }?.title)
        try send(["Split", "Split With", partnerTitle], in: menu(pair[0].id, sidebar: pairSidebar, controller: pairController), to: pairController)
        try check(pair.map(\.id), .sideBySide, controller: pairController, workspace: fresh)
        try send(["Split", "Unsplit"], in: menu(pair[0].id, sidebar: pairSidebar, controller: pairController), to: pairController)
        XCTAssertNil(pairController.currentSplit)
        XCTAssertTrue(try fresh.captureSnapshot().spaces.allSatisfy { $0.splits.isEmpty })
        unchanged()
        try send(["Split", "Split With", partnerTitle], in: menu(pair[0].id, sidebar: pairSidebar, controller: pairController), to: pairController)
        try check(pair.map(\.id), .sideBySide, controller: pairController, workspace: fresh)
        try send(["Split", "Remove from Split"], in: menu(pair[0].id, sidebar: pairSidebar, controller: pairController), to: pairController)
        XCTAssertNil(pairController.currentSplit)
        XCTAssertTrue(try fresh.captureSnapshot().spaces.allSatisfy { $0.splits.isEmpty })
        XCTAssertEqual(pairController.spaceTabRows.map(\.id), pair.map(\.id))
        unchanged()
        // With motion, the split's bar leaves while its tabs stay as rows: the current one
        // keeps its wash (a leaving row drops its own wash, 2026-12-08).
        let settings = BrowserAppearanceSettings.shared
        let previousMotion = settings.motion
        settings.motion = .full
        Motion.playsInTestHost = true
        defer {
            Motion.playsInTestHost = false
            settings.motion = previousMotion
        }
        if let window = controller.window { WindowOrdering.makeKeyAndOrderFront(window) }
        try send(["Split", "Unsplit"], in: menu(ids[1], sidebar: sidebar, controller: controller), to: controller)
        let currentID = try XCTUnwrap(controller.closableTabID)
        var pending: [NSView] = [sidebar.view]
        var currentRow: TabRowView?
        while let view = pending.popLast() {
            if let row = view as? TabRowView, row.representedTabID == currentID, !row.departedStack { currentRow = row }
            pending.append(contentsOf: view.subviews)
        }
        XCTAssertTrue(try XCTUnwrap(currentRow).drawsWashForTesting, "unsplitting took the current row's wash")
        XCTAssertNil(controller.currentSplit)
        XCTAssertTrue(try workspace.captureSnapshot().spaces.allSatisfy { $0.splits.isEmpty })
        XCTAssertEqual(controller.spaceTabRows.map(\.id), ids)
        unchanged()
    }

    func testLinkDropEmptyAndPreviewCreationRespectPrivacy() async throws {
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let first = controller.session
        let link = try XCTUnwrap(URL(string: "https://linked.example/page"))
        first.rainWebViewOpenInSplit(link)
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 2)
        let linkedID = try XCTUnwrap(controller.currentSplit?.tabIDs.last)
        await UIReviewSnapshots.pump(5)
        let linked = try XCTUnwrap(workspace.sessionForTabID(linkedID))
        XCTAssertEqual((linked.webView as? SplitRecordingWebView)?.requestedURLs, [link])
        controller.unsplit(nil)
        controller.newSplit(nil)
        let emptyID = try XCTUnwrap(controller.currentSplit?.tabIDs.last)
        let empty = try XCTUnwrap(workspace.sessionForTabID(emptyID))
        XCTAssertFalse(empty.showingPage)
        controller.activateSplitPane(emptyID)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        // A blank pane in the Address Field style: the field rests over the active pane only.
        XCTAssertNotNil(find("addressFieldPage", in: controller.window?.contentView))
        XCTAssertEqual(controller.addressPresentation, .resting)
        let paneFrame = try XCTUnwrap(controller.splitPaneFrames[emptyID])
        let field = controller.toolbarAddress
        let host = controller.libraryPageHostForTesting
        let fieldInHost = field.convert(field.bounds, to: host)
        XCTAssertEqual(fieldInHost.midX, host.convert(paneFrame, from: host.subviews.first).midX, accuracy: 1,
                       "the field centres on the active pane")
        controller.unsplit(nil)

        controller.openLinkPreview(link)
        let abandoned = try XCTUnwrap(controller.linkPreview.session)
        try workspace.selectTab(first.id)
        XCTAssertNil(controller.linkPreview.session, "Removing the owning card must dismiss its preview")
        XCTAssertTrue(abandoned.closed)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: controller.window!.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53))
        XCTAssertFalse(controller.linkPreview.handleKey(escape), "Hidden previews must release their keyboard handling")

        controller.openLinkPreview(link)
        await UIReviewSnapshots.pump(5)
        let preview = try XCTUnwrap(controller.linkPreview.session)
        let web = try XCTUnwrap(preview.webView as? SplitRecordingWebView)
        let count = web.navigationCount
        let button = try XCTUnwrap(find("linkPreviewSplit", in: controller.window?.contentView) as? NSButton)
        XCTAssertTrue(button.isEnabled)
        button.performClick(nil)
        XCTAssertNil(controller.linkPreview.session)
        XCTAssertTrue(controller.currentSplit?.tabIDs.contains(preview.id) == true)
        XCTAssertTrue(workspace.sessionForTabID(preview.id)?.webView === web)
        XCTAssertEqual(web.navigationCount, count)

        let privateWorkspace = try makeWorkspace(profileID: UUID(), mode: .privateBrowsing)
        let privateWindow = try privateWorkspace.newWindow()
        let firstPrivate = privateWindow.session.id
        _ = try privateWorkspace.newTab(from: privateWindow)
        // A private window's page takes no tab dropped on it (`mac-sidebar-drag-split`).
        let privateHost = privateWindow.libraryPageHostForTesting
        let privateDrag = HeldTabDrag(tab: firstPrivate, window: try XCTUnwrap(privateWindow.window))
        privateDrag.location = privateHost.convert(NSPoint(x: privateHost.bounds.midX, y: privateHost.bounds.midY), to: nil)
        XCTAssertEqual(privateHost.draggingEntered(privateDrag), [])
        privateDrag.release()
        privateWindow.splitSideBySide(nil)
        privateWindow.newSplit(nil)
        privateWindow.session.rainWebViewOpenInSplit(link)
        XCTAssertNil(privateWindow.currentSplit)
        XCTAssertFalse(privateWindow.session.rainWebViewCanSplit())
        privateWindow.openLinkPreview(link)
        let privateSplit = try XCTUnwrap(find("linkPreviewSplit", in: privateWindow.window?.contentView) as? NSButton)
        XCTAssertFalse(privateSplit.isEnabled)
        privateSplit.performClick(nil)
        XCTAssertNil(privateWindow.currentSplit)
        privateWindow.linkPreview.dismiss()
        XCTAssertThrowsError(try privateWorkspace.captureSnapshot())
    }

    /// `mac-sidebar-drag-split`: a sidebar tab dragged onto the page, through the page host's own
    /// dragging-destination methods (a stand-in for the system's drag), the window, the workspace
    /// and the catalog. The outline is where the page lands; a split takes drops up to four;
    /// refusals and an exit change nothing.
    func testTabDropOnPageSplitsWherePreviewShows() async throws {
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1500, height: 820), display: false)
        let a = controller.session.id
        var others: [UUID] = []
        for _ in 0..<7 {
            _ = try workspace.newTab(from: controller)
            others.append(controller.session.id)
        }
        let (b, c, d, e, f, g, pinned) = (others[0], others[1], others[2], others[3], others[4], others[5], others[6])
        // A pinned row needs a web address.
        try XCTUnwrap(workspace.sessionForTabID(pinned)).replaceCommittedURL(URL(string: "https://pinned.example/"))
        try workspace.pinTab(pinned)
        // E and F are split together elsewhere in the session.
        try workspace.split(in: controller, layout: .sideBySide, tabs: [e, f])
        try workspace.selectTab(a)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNil(controller.currentSplit)

        let host = controller.libraryPageHostForTesting
        XCTAssertTrue(host.registeredDraggedTypes.contains(TabDrag.pasteboardType), "the host's root takes the drop")
        var cues: [TrackpadFeedback.Cue] = []
        let performer = TrackpadFeedback.performer
        TrackpadFeedback.performer = { cues.append($0) }
        defer { TrackpadFeedback.performer = performer }
        let canvas = try XCTUnwrap(host.subviews.first)
        /// A window point at fractions of `frame` (canvas coordinates, flipped).
        func at(_ x: CGFloat, _ y: CGFloat, of frame: CGRect) -> NSPoint {
            canvas.convert(NSPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y), to: nil)
        }
        func frame(_ id: UUID) throws -> CGRect { try XCTUnwrap(controller.splitPaneFrames[id]) }
        var drag: HeldTabDrag?
        func enter(_ tab: UUID, at point: NSPoint) -> NSDragOperation {
            drag?.release()
            let stub = HeldTabDrag(tab: tab, window: window)
            drag = stub
            stub.location = point
            return host.draggingEntered(stub)
        }
        func move(to point: NSPoint) throws -> NSDragOperation {
            let stub = try XCTUnwrap(drag)
            stub.location = point
            return host.draggingUpdated(stub)
        }
        func drop() throws -> Bool {
            let stub = try XCTUnwrap(drag)
            let dropped = host.performDragOperation(stub)
            host.concludeDragOperation(stub)
            stub.release()
            drag = nil
            return dropped
        }
        func settle() async {
            await UIReviewSnapshots.pump(3)
            window.contentView?.layoutSubtreeIfNeeded()
        }

        // One page: the left half, held past the middle by the hysteresis, then the right half.
        let page = canvas.bounds
        XCTAssertEqual(enter(b, at: at(0.3, 0.5, of: page)), .move)
        let left = try XCTUnwrap(controller.splitDropPreviewFrame)
        XCTAssertEqual(left.minX, page.minX, accuracy: 0.5)
        XCTAssertEqual(left.width, (page.width - ChromeTokens.splitGap) / 2, accuracy: 0.5)
        XCTAssertEqual(try move(to: canvas.convert(NSPoint(x: page.midX + 4, y: page.midY), to: nil)), .move)
        XCTAssertEqual(controller.splitDropPreviewFrame, left, "the side shown holds within the hysteresis")
        XCTAssertEqual(try move(to: at(0.7, 0.5, of: page)), .move)
        let right = try XCTUnwrap(controller.splitDropPreviewFrame)
        XCTAssertEqual(right.maxX, page.maxX, accuracy: 0.5)
        XCTAssertEqual(cues, [.alignment], "one tick when the half changes, none on entry")
        XCTAssertTrue(try drop())
        await settle()
        XCTAssertEqual(controller.currentSplit?.tabIDs, [a, b])
        XCTAssertEqual(controller.session.id, b, "the dropped tab is the active page")
        XCTAssertEqual(try frame(b), right, "the page lands where the outline was")
        XCTAssertNil(controller.splitDropPreviewFrame)

        // Onto one page of the split: C on B's left half. A stays put; B gives up half its share.
        let aBefore = try frame(a)
        XCTAssertEqual(enter(c, at: at(0.2, 0.5, of: try frame(b))), .move)
        let landing = try XCTUnwrap(controller.splitDropPreviewFrame)
        XCTAssertTrue(try drop())
        await settle()
        let split = try XCTUnwrap(controller.currentSplit)
        XCTAssertEqual(split.tabIDs, [a, c, b])
        assertShares(split.fractions, [0.5, 0.25, 0.25])
        XCTAssertEqual(try frame(c), landing)
        XCTAssertEqual(try frame(a).minX, aBefore.minX)
        XCTAssertEqual(try frame(a).width, aBefore.width, accuracy: ChromeTokens.splitGap / 2 + 0.01,
                       "another page moves by at most half the new gap")

        // A quarter page has no room for two halves of 160 pt: a note under it, no outline.
        XCTAssertLessThan(try frame(c).width, 2 * Session2Split.minimumDropExtent + ChromeTokens.splitGap)
        XCTAssertEqual(enter(d, at: at(0.3, 0.5, of: try frame(c))), [])
        XCTAssertEqual(controller.splitDropNote, .noRoom)
        XCTAssertNil(controller.splitDropPreviewFrame)
        // A page already shown in the split takes no drop anywhere.
        XCTAssertEqual(enter(b, at: at(0.3, 0.5, of: try frame(a))), [])
        XCTAssertNil(controller.splitDropNote)
        XCTAssertNil(controller.splitDropPreviewFrame)

        // A tab that is split with F elsewhere moves here; F stays an ordinary tab.
        XCTAssertEqual(enter(e, at: at(0.8, 0.5, of: try frame(a))), .move)
        XCTAssertTrue(try drop())
        await settle()
        XCTAssertEqual(controller.currentSplit?.tabIDs, [a, e, c, b])
        let splits = try workspace.captureSnapshot().spaces.flatMap(\.splits)
        XCTAssertEqual(splits.count, 1, "the pair E left dissolved")
        XCTAssertFalse(splits.contains { $0.tabIDs.contains(f) })

        // A full split: the note, no outline, and a refused drop that changes nothing.
        let full = controller.currentSplit
        XCTAssertEqual(enter(d, at: at(0.5, 0.5, of: try frame(a))), [])
        XCTAssertEqual(controller.splitDropNote, .full)
        XCTAssertNil(controller.splitDropPreviewFrame)
        XCTAssertFalse(try drop())
        XCTAssertNil(controller.splitDropNote)
        XCTAssertEqual(controller.currentSplit, full)

        // Refusals show nothing: a page already shown, a pinned row. An exit clears the outline.
        controller.unsplit(nil)
        try workspace.selectTab(a)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(enter(a, at: at(0.3, 0.5, of: page)), [])
        XCTAssertEqual(enter(pinned, at: at(0.3, 0.5, of: page)), [])
        XCTAssertNil(controller.splitDropPreviewFrame)
        XCTAssertNil(controller.splitDropNote)
        // Escape: AppKit takes the drag off the page and ends it.
        XCTAssertEqual(enter(g, at: at(0.3, 0.5, of: page)), .move)
        XCTAssertNotNil(controller.splitDropPreviewFrame)
        host.draggingExited(drag)
        if let drag { host.draggingEnded(drag) }
        XCTAssertNil(controller.splitDropPreviewFrame)
        drag?.release()
        drag = nil
        XCTAssertNil(controller.currentSplit, "a cancelled drag changes nothing")

        // A stacked split takes the top and bottom halves of the page under the pointer.
        try workspace.split(in: controller, layout: .stacked, tabs: [a, b])
        try workspace.selectTab(a)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(enter(g, at: at(0.5, 0.8, of: try frame(a))), .move)
        let below = try XCTUnwrap(controller.splitDropPreviewFrame)
        XCTAssertTrue(try drop())
        await settle()
        XCTAssertEqual(controller.currentSplit?.layout, .stacked)
        XCTAssertEqual(controller.currentSplit?.tabIDs, [a, g, b])
        assertShares(try XCTUnwrap(controller.currentSplit).fractions, [0.25, 0.25, 0.5])
        XCTAssertEqual(try frame(g), below)

        // A zoomed page takes no drop.
        controller.toggleZoomPane(nil)
        XCTAssertEqual(enter(c, at: at(0.5, 0.5, of: page)), [])
        XCTAssertNil(controller.splitDropPreviewFrame)
        drag?.release()
    }

    /// mac-panes and mac-trackpad-feedback through a real window: New Pane (⌘Return) fits the
    /// page area and leaves the new pane active and typing-ready, the fourth pane ends it,
    /// a divider snaps to even and ticks once there and once at its limit, Balance Panes evens
    /// the shares, and the Keyboard Shortcuts panel lists New Pane from the live menus.
    func testNewPaneFitSnapBalanceAndShortcutsPanel() async throws {
        var cues: [TrackpadFeedback.Cue] = []
        let performer = TrackpadFeedback.performer
        TrackpadFeedback.performer = { cues.append($0) }
        defer { TrackpadFeedback.performer = performer }
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        // Taller than wide, like the owner's portrait display.
        window.setFrame(NSRect(x: -4000, y: -4000, width: 760, height: 1100), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        let first = controller.session
        let url = try XCTUnwrap(URL(string: "https://first.example/"))
        first.enqueueLoad(url)
        first.replaceCommittedURL(url)

        let newPane = NSMenuItem(title: "New Pane", action: #selector(BrowserWindowController.newSplit(_:)), keyEquivalent: "\r")
        controller.newSplit(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        let two = try XCTUnwrap(controller.currentSplit)
        XCTAssertEqual(two.layout, .stacked, "a portrait page area stacks the new pane")
        XCTAssertEqual(two.tabIDs.first, first.id)
        XCTAssertEqual(controller.session.id, two.tabIDs.last, "the new pane is active")
        XCTAssertFalse(controller.session.showingPage)
        XCTAssertNotEqual(controller.addressPresentation, .away, "the new pane's address field is up")

        // Dragged just off the middle, the divider rests on it: one tick. Further along it moves
        // freely without a tick; at a pane's minimum it ticks once more, however far it goes.
        let height = controller.splitLayoutBounds.height
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: height * 0.4))
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: height / 2 + 4))
        XCTAssertEqual(try XCTUnwrap(controller.currentSplit).fractions[0], 0.5, accuracy: 1e-9)
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: height / 2 + 3))
        XCTAssertEqual(cues, [.alignment])
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: height * 0.7))
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: height + 100))
        controller.dragSplitDivider(.panes(after: 0), to: NSPoint(x: 0, y: height + 200))
        controller.endSplitDividerDrag()
        XCTAssertEqual(cues, [.alignment, .alignment])
        XCTAssertNotEqual(try XCTUnwrap(controller.currentSplit).fractions[0], 0.5)

        controller.newSplit(nil)
        let three = try XCTUnwrap(controller.currentSplit)
        XCTAssertEqual(three.tabIDs.count, 3)
        XCTAssertEqual(three.layout, .stacked, "three panes still have room stacked")
        XCTAssertEqual(three.fractions, Session2Split.equalFractions(count: 3))
        controller.newSplit(nil)
        let four = try XCTUnwrap(controller.currentSplit)
        XCTAssertEqual(four.layout, .grid, "four stacked panes would be too short")
        XCTAssertEqual(controller.session.id, four.tabIDs.last)
        XCTAssertFalse(controller.validateUserInterfaceItem(newPane), "a split holds four panes")
        controller.newSplit(nil)
        XCTAssertEqual(controller.currentSplit?.tabIDs, four.tabIDs)

        controller.dragSplitDivider(.gridColumns, to: NSPoint(x: controller.splitLayoutBounds.width * 0.2, y: 0))
        controller.endSplitDividerDrag()
        XCTAssertNotEqual(try XCTUnwrap(controller.currentSplit).fractions, Session2Split.equalFractions(count: 4))
        controller.balancePanes(nil)
        XCTAssertEqual(try XCTUnwrap(controller.currentSplit).fractions, Session2Split.equalFractions(count: 4))
        XCTAssertEqual(controller.currentSplit?.layout, .grid)

        // ⌘/ lists the menus' shortcuts; typing in its search field, which has the keyboard as it
        // opens, finds New Pane with its keys. Inside the panel ⌘/ closes it, Escape clears the
        // search and then closes it, and another shortcut closes it and passes on to the window.
        let panel = ShortcutsPanelController.shared
        panel.show(over: window, menu: NSApp.mainMenu)
        defer { panel.close() }
        func typeInPanel(_ text: String) throws -> NSTextView {
            let editor = try XCTUnwrap(panel.searchField?.currentEditor() as? NSTextView, "the search field has the keyboard")
            editor.insertText(text, replacementRange: editor.selectedRange())
            return editor
        }
        _ = try typeInPanel("pane")
        XCTAssertEqual(panel.model.query, "pane")
        let rows = panel.model.shown.sections.flatMap(\.rows)
        XCTAssertTrue(rows.contains { $0.title == "New Pane" && $0.keys == ["⌘", "↩"] }, "\(rows.map(\.title))")
        XCTAssertTrue(rows.allSatisfy { $0.searchText.contains("pane") })
        panel.model.query = "cmd return"
        XCTAssertTrue(panel.model.shown.sections.flatMap(\.rows).contains { $0.title == "New Pane" })
        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code))
        }
        func panelWindow() throws -> ShortcutsPanel { try XCTUnwrap(window.childWindows?.compactMap { $0 as? ShortcutsPanel }.first) }
        XCTAssertTrue(try panelWindow().performKeyEquivalent(with: key("/", 44, .command)))
        XCTAssertNil(window.childWindows?.first { $0 is ShortcutsPanel }, "⌘/ closes it")
        panel.show(over: window, menu: NSApp.mainMenu)
        _ = try panelWindow().performKeyEquivalent(with: key("a", 0, .command))
        XCTAssertNotNil(window.childWindows?.first { $0 is ShortcutsPanel }, "⌘A stays with the search field")
        _ = try panelWindow().performKeyEquivalent(with: key("м", 9, .command))
        XCTAssertNotNil(window.childWindows?.first { $0 is ShortcutsPanel }, "⌘V on a Russian layout stays too")
        XCTAssertFalse(try panelWindow().performKeyEquivalent(with: key("w", 13, .command)), "⌘W goes on to the window")
        XCTAssertNil(window.childWindows?.first { $0 is ShortcutsPanel })
        panel.show(over: window, menu: NSApp.mainMenu)
        let editor = try typeInPanel("pane")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(panel.searchField?.stringValue, "")
        XCTAssertEqual(panel.model.query, "")
        XCTAssertNotNil(window.childWindows?.first { $0 is ShortcutsPanel }, "Escape clears the search first")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(window.childWindows?.first { $0 is ShortcutsPanel }, "a second Escape closes it")
        // The same with the keyboard off the field.
        panel.show(over: window, menu: NSApp.mainMenu)
        _ = try typeInPanel("pane")
        try panelWindow().makeFirstResponder(nil)
        try panelWindow().cancelOperation(nil)
        XCTAssertEqual(panel.model.query, "")
        XCTAssertNotNil(window.childWindows?.first { $0 is ShortcutsPanel }, "Escape off the field clears first too")
        try panelWindow().cancelOperation(nil)
        XCTAssertNil(window.childWindows?.first { $0 is ShortcutsPanel })
    }

    /// mac-pane-controls D1–D2 through the Split menu's items, found by their shortcuts:
    /// focus by direction in a 2 × 2 grid (no wrap), Zoom Pane covering the others without
    /// unloading them, and zoom ending on another pane and on unsplit.
    func testZoomPaneAndFocusByDirectionThroughTheMenu() async throws {
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1200, height: 800), display: false)
        var sessions = [controller.session]
        for _ in 0..<3 { sessions.append(try workspace.newTab(from: controller).session) }
        for (index, session) in sessions.enumerated() {
            let url = try XCTUnwrap(URL(string: "https://pane\(index).example/"))
            session.enqueueLoad(url)
            session.replaceCommittedURL(url)
        }
        let ids = sessions.map(\.id)
        try workspace.selectTab(ids[0])
        let grid = NSMenuItem(title: "Split 4 Tabs", action: #selector(BrowserWindowController.splitSelectedTabs(_:)), keyEquivalent: "")
        grid.representedObject = ids
        controller.splitSelectedTabs(grid)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.currentSplit?.layout, .grid)

        func send(_ key: Int, _ modifiers: NSEvent.ModifierFlags, enabled: Bool = true) throws {
            let item = try XCTUnwrap(Self.menuItem(String(UnicodeScalar(UInt16(key))!), modifiers, in: NSApp.mainMenu))
            XCTAssertEqual(controller.validateUserInterfaceItem(item), enabled, item.title)
            if enabled { XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: controller, from: item)) }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        // 0 1 / 2 3
        try send(NSRightArrowFunctionKey, [.control, .command])
        XCTAssertEqual(controller.session.id, ids[1])
        try send(NSDownArrowFunctionKey, [.control, .command])
        XCTAssertEqual(controller.session.id, ids[3])
        try send(NSRightArrowFunctionKey, [.control, .command], enabled: false)
        try send(NSDownArrowFunctionKey, [.control, .command], enabled: false)

        let modelFrames = controller.splitPaneFrames
        let cards = { (0 ..< 4).compactMap { self.findLabel("Pane \($0 + 1) of 4", in: window.contentView) } }
        XCTAssertEqual(cards().count, 4)
        try send(0x0D, [.shift, .command]) // Zoom Pane, ⇧⌘Return
        try await waitFor("the zoom settles") { cards().filter { !$0.isHidden }.count == 1 }
        XCTAssertTrue(controller.isPaneZoomed)
        let zoomedCard = try XCTUnwrap(cards().first { !$0.isHidden })
        XCTAssertEqual(zoomedCard.frame, controller.splitLayoutBounds, "the active pane's card fills the page area")
        XCTAssertTrue(find("split.divider.1", in: window.contentView)?.isHidden == true, "no dividers while zoomed")
        XCTAssertTrue(sessions.allSatisfy { $0.webView?.window === window }, "covered panes keep their pages mounted")
        let zoom = try XCTUnwrap(Self.menuItem("\r", [.shift, .command], in: NSApp.mainMenu))
        XCTAssertTrue(controller.validateUserInterfaceItem(zoom))
        XCTAssertEqual(zoom.state, .on)
        try send(0x0D, [.shift, .command])
        XCTAssertFalse(controller.isPaneZoomed)
        XCTAssertEqual(cards().filter { !$0.isHidden }.count, 4, "the others are back before the card shrinks")
        try await waitFor("the zoom ends") { controller.splitPaneFrames == modelFrames }

        // Pinching steps through the same levels: out zooms the pane under the fingers, in
        // unzooms, in again shows all tabs.
        XCTAssertEqual(controller.pinchOutcome(for: 0.3), .zoomPane(ids[3]))
        controller.performPinch(controller.pinchOutcome(for: 0.3))
        XCTAssertTrue(controller.isPaneZoomed)
        XCTAssertEqual(controller.pinchOutcome(for: 0.3), nil, "already zoomed")
        XCTAssertEqual(controller.pinchOutcome(for: -0.3), .unzoomPane)
        controller.performPinch(controller.pinchOutcome(for: -0.3))
        XCTAssertFalse(controller.isPaneZoomed)
        XCTAssertEqual(controller.pinchOutcome(for: -0.3), .showTabs)
        XCTAssertEqual(controller.pinchOutcome(for: 0.1), nil, "under the threshold nothing happens")

        try send(0x0D, [.shift, .command])
        try send(NSLeftArrowFunctionKey, [.control, .command])
        XCTAssertEqual(controller.session.id, ids[2])
        XCTAssertFalse(controller.isPaneZoomed, "another pane ends zoom")
        try await waitFor("the panes are back") { cards().filter { !$0.isHidden }.count == 4 }

        // D3, through the pointer: in a pane's top band its controls show after a short dwell
        // over that pane's top-trailing corner and act on that pane; leaving hides them.
        func point(nearTopOf id: UUID, down: CGFloat = 10) throws -> CGPoint {
            let frame = try XCTUnwrap(controller.splitPaneFrames[id])
            return CGPoint(x: frame.midX, y: frame.minY + down)
        }
        let controls = controller.movePanePointer(to: try point(nearTopOf: ids[1]))
        XCTAssertTrue(controls.isHidden, "not before the dwell")
        try await waitFor("the controls show over pane 2") { !controls.isHidden }
        let paneTwo = try XCTUnwrap(controller.splitPaneFrames[ids[1]])
        XCTAssertEqual(controls.frame.minY, paneTwo.minY + PaneControlsView.inset, accuracy: 1)
        XCTAssertEqual(controls.frame.maxX, paneTwo.maxX - PaneControlsView.inset, accuracy: 1)
        // Its buttons name their keys from the menus (mac-controls slice 4).
        func paneButton(_ id: String, in root: NSView) -> NSButton? {
            if let button = root as? NSButton, button.accessibilityIdentifier() == id { return button }
            return root.subviews.lazy.compactMap { paneButton(id, in: $0) }.first
        }
        let zoomButton = try XCTUnwrap(paneButton("paneControls.zoom", in: controls))
        XCTAssertEqual(zoomButton.toolTip, "Zoom Pane (⇧⌘↩)")
        // A click at its centre reaches it through the capsule's material and stack. Without a
        // display cycle (a locked screen) the fade and the layout wait, so the check does both.
        controls.layoutSubtreeIfNeeded()
        let zoomCentre = zoomButton.convert(NSPoint(x: zoomButton.bounds.midX, y: zoomButton.bounds.midY), to: controls.superview)
        let shownAlpha = controls.alphaValue
        controls.alphaValue = 1
        XCTAssertTrue(controls.hitTest(zoomCentre) === zoomButton)
        controls.alphaValue = shownAlpha
        controller.movePanePointer(to: try point(nearTopOf: ids[1], down: 200))
        try await waitFor("leaving the band hides them") { controls.isHidden }
        // Close acts on its pane and leaves the active pane where it is.
        controller.movePanePointer(to: try point(nearTopOf: ids[3]))
        try await waitFor("the controls show over pane 4") { !controls.isHidden }
        XCTAssertFalse(controls.isEnabled(.newPane), "four panes: no room for another")
        controls.press(.close)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.currentSplit?.tabIDs, [ids[0], ids[1], ids[2]], "the closed pane's tab left")
        XCTAssertNil(workspace.sessionForTabID(ids[3]))
        XCTAssertEqual(controller.session.id, ids[2], "closing another pane leaves the active one")
        // Zoom from the controls; a new pane while zoomed ends the zoom.
        controller.movePanePointer(to: try point(nearTopOf: ids[1]))
        try await waitFor("the controls show over pane 2 again") { !controls.isHidden }
        controls.press(.zoom)
        XCTAssertEqual(controller.session.id, ids[1])
        XCTAssertTrue(controller.isPaneZoomed)
        controller.newSplit(nil)
        XCTAssertFalse(controller.isPaneZoomed, "a new member ends zoom")
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 4)
        // A raised address field over the active pane takes its controls away.
        controller.activateSplitPane(ids[0])
        controller.movePanePointer(to: try point(nearTopOf: ids[0]))
        try await waitFor("the controls show over pane 1") { !controls.isHidden }
        controller.focusAddress(nil)
        XCTAssertTrue({ if case .raised = controller.addressPresentation { return true }; return false }())
        try await waitFor("the raised field takes their place") { controls.isHidden }

        try send(0x0D, [.shift, .command])
        controller.unsplit(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(controller.isPaneZoomed)
        try send(0x0D, [.shift, .command], enabled: false)
        controller.movePanePointer(to: CGPoint(x: 50, y: 10))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(controls.isHidden, "no controls without a split")
    }

    private func waitFor(_ condition: String, timeout: Duration = .seconds(3), _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !predicate() {
            guard ContinuousClock.now < deadline else { XCTFail("Timed out: \(condition)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// mac-pane-controls D4: Float Pane takes the active pane's tab out of its split into the
    /// floating pane with its own page, and every way out keeps that page: Split docks it,
    /// Expand shows it as the tab, Escape leaves it a tab, selecting it in the sidebar shows
    /// it, closing it ends the float. Each step waits past the fades, where a pane's card
    /// could still take its page back.
    func testFloatPaneKeepsItsPageThroughEveryExit() async throws {
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1200, height: 800), display: false)
        let first = controller.session
        let second = try workspace.newTab(from: controller).session
        for (index, session) in [first, second].enumerated() {
            let url = try XCTUnwrap(URL(string: "https://float\(index).example/"))
            session.enqueueLoad(url)
            session.replaceCommittedURL(url)
        }
        await UIReviewSnapshots.pump(5)
        let web = try XCTUnwrap(second.webView as? SplitRecordingWebView)
        let navigations = web.navigationCount
        let float = try XCTUnwrap(Self.menuItem(titled: "Float Pane", in: NSApp.mainMenu))
        func split() throws {
            try workspace.selectTab(first.id)
            controller.splitSideBySide(nil)
            XCTAssertEqual(controller.currentSplit?.tabIDs, [first.id, second.id])
            controller.activateSplitPane(second.id)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func floatSecond() throws {
            XCTAssertTrue(controller.validateUserInterfaceItem(float))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(float.action), to: controller, from: float))
            XCTAssertNil(controller.currentSplit, "a pair unsplits")
            XCTAssertTrue(controller.session === first, "the other pane is active")
            XCTAssertTrue(controller.linkPreview.floatedSession === second)
        }
        func settle() async {
            try? await Task.sleep(for: .milliseconds(700))
            await UIReviewSnapshots.pump(5)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func button(_ id: String) throws -> NSButton { try XCTUnwrap(find(id, in: window.contentView) as? NSButton, id) }

        try split()
        try floatSecond()
        XCTAssertTrue(second.pageDialogVisible, "a floating page can show its dialogs")
        await settle()
        XCTAssertTrue(second.webView === web && web.window === window, "the floating pane keeps the page after the pane's fade")
        XCTAssertNil(second.pageCardHost, "no card holds it while it floats")
        XCTAssertTrue(try button("linkPreviewSplit").isEnabled)
        // In the window, its Close keeps the key the preview handles (a set tooltip once
        // vanished on first hover, slice 4).
        let previewClose = try button("linkPreviewClose")
        if let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0) {
            previewClose.mouseEntered(with: event)
        }
        XCTAssertEqual(previewClose.toolTip, "Close (esc)")
        try button("linkPreviewSplit").performClick(nil)
        await settle()
        XCTAssertEqual(controller.currentSplit?.tabIDs, [first.id, second.id], "Split docks it back")
        XCTAssertNil(controller.linkPreview.session)
        XCTAssertNotNil(second.pageCardHost, "its pane's card holds the page again")

        controller.activateSplitPane(second.id)
        try floatSecond()
        try button("linkPreviewExpand").performClick(nil)
        await settle()
        XCTAssertTrue(controller.session === second, "Expand shows it as the tab")
        XCTAssertNil(controller.currentSplit)
        XCTAssertNotNil(second.pageCardHost)

        try split()
        try floatSecond()
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(controller.linkPreview.handleKey(escape))
        await settle()
        XCTAssertNil(controller.linkPreview.session)
        XCTAssertFalse(second.closed, "closing the float leaves an ordinary tab")
        XCTAssertFalse(second.isSelectedPagePane)
        XCTAssertTrue(workspace.sessionForTabID(second.id) === second)
        XCTAssertTrue(controller.session === first)

        try split()
        try floatSecond()
        try workspace.selectTab(second.id)
        await settle()
        XCTAssertNil(controller.linkPreview.session, "selecting it ends the float")
        XCTAssertTrue(controller.session === second)
        XCTAssertNotNil(second.pageCardHost, "its card has the page")

        // An animated close, then the tab selected while the float still fades out.
        try split()
        try floatSecond()
        controller.linkPreview.dismiss()
        try workspace.selectTab(second.id)
        await settle()
        XCTAssertTrue(controller.session === second)
        XCTAssertNotNil(second.pageCardHost, "the fading float leaves the page with its card")
        XCTAssertTrue(web.window === window)
        XCTAssertEqual(web.navigationCount, navigations, "no exit reloaded the page")

        // Three panes: the split keeps the other two, and Split docks into that split.
        let third = try workspace.newTab(from: controller).session
        let thirdURL = try XCTUnwrap(URL(string: "https://float2.example/"))
        third.enqueueLoad(thirdURL)
        third.replaceCommittedURL(thirdURL)
        try workspace.selectTab(first.id)
        let three = NSMenuItem(title: "Split 3 Tabs", action: #selector(BrowserWindowController.splitSelectedTabs(_:)), keyEquivalent: "")
        three.representedObject = [first.id, second.id, third.id]
        controller.splitSelectedTabs(three)
        controller.activateSplitPane(second.id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(float.action), to: controller, from: float))
        XCTAssertEqual(controller.currentSplit?.tabIDs, [first.id, third.id], "the other two stay split")
        XCTAssertTrue(controller.linkPreview.floatedSession === second)
        try button("linkPreviewSplit").performClick(nil)
        await settle()
        XCTAssertEqual(Set(controller.currentSplit?.tabIDs ?? []), [first.id, second.id, third.id], "it rejoins that split")
        XCTAssertNotNil(second.pageCardHost)

        // A blank pane has nothing to float.
        controller.newSplit(nil)
        XCTAssertFalse(controller.session.showingPage)
        XCTAssertFalse(controller.validateUserInterfaceItem(float), "a blank pane can't float")

        // Closing a floated tab ends its float.
        controller.activateSplitPane(third.id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(float.action), to: controller, from: float))
        XCTAssertTrue(controller.linkPreview.floatedSession === third)
        try workspace.closeTab(third.id)
        await settle()
        XCTAssertNil(controller.linkPreview.session, "closing the tab ends the float")

        // Unloading the space takes the floated page's runtime: the float ends, the tab stays.
        controller.activateSplitPane(second.id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(float.action), to: controller, from: float))
        XCTAssertTrue(controller.linkPreview.floatedSession === second)
        try workspace.unloadSpace(try XCTUnwrap(controller.spaceKey))
        await settle()
        XCTAssertNil(controller.linkPreview.session, "an unloaded page stops floating")
        XCTAssertFalse(second.closed)
    }

    private static func menuItem(titled title: String, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.title == title, item.action != nil { return item }
            if let found = menuItem(titled: title, in: item.submenu) { return found }
        }
        return nil
    }

    private static func menuItem(_ key: String, _ modifiers: NSEvent.ModifierFlags, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.keyEquivalent == key, item.keyEquivalentModifierMask == modifiers { return item }
            if let found = menuItem(key, modifiers, in: item.submenu) { return found }
        }
        return nil
    }

    private func findLabel(_ label: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityLabel() == label { return root }
        for child in root.subviews { if let match = findLabel(label, in: child) { return match } }
        return nil
    }

    /// One accessibility flow covers start page, sidebar rows, toolbar, split and find.
    /// Walk the public accessibility tree, not a handpicked list of controls.
    func testChromeAccessibilityTreeHasNamedControlsThroughoutWindowFlow() async throws {
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        var auditedControls = 0
        func audit(_ window: NSWindow) {
            window.contentView?.layoutSubtreeIfNeeded()
            var visited = Set<ObjectIdentifier>()
            let standardButtons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton, .fullScreenButton]
                .compactMap { window.standardWindowButton($0) }
            let standardSubroles = Set(["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"])
            func walk(_ object: AnyObject) {
                // NSButton's cell is an implementation detail; VoiceOver sees its control.
                if let cell = object as? NSCell, let control = cell.controlView {
                    walk(control)
                    return
                }
                guard visited.insert(ObjectIdentifier(object)).inserted,
                      let element = object as? NSAccessibilityProtocol else { return }
                // AppKit's scroller parts (arrows, page areas) are system elements VoiceOver names itself.
                if object is NSScroller { return }
                if standardButtons.contains(where: { $0 === object })
                    || standardSubroles.contains(element.accessibilitySubrole()?.rawValue ?? "") { return }
                let role = element.accessibilityRole()
                let identifier = element.accessibilityIdentifier() ?? ""
                let custom = ["sidebar", "essentialsGrid", "spaceHeader", "sidebarFooter", "toolbar.addressCapsule", "sidebar.windowControls", "commandBar"].contains(identifier)
                    || identifier.hasPrefix("tab.") || identifier.hasPrefix("essential.")
                    || identifier.hasPrefix("tabOverview.") || identifier.hasPrefix("newSpace.")
                let namedRole = role == .button || role == .popUpButton || role == .radioButton || role == .splitter
                if (namedRole || custom) && element.isAccessibilityElement() {
                    auditedControls += 1
                    let names = [element.accessibilityLabel(), element.accessibilityTitle()]
                    let named = names.compactMap { $0 }.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    let view = object as? NSView
                    let parent = view?.superview.map { String(describing: type(of: $0)) }
                        ?? element.accessibilityParent().map { String(describing: type(of: $0)) } ?? "none"
                    let details = "identifier=\(identifier), class=\(type(of: object)), superview=\(parent), frame=\(view?.frame ?? element.accessibilityFrame()), role=\(String(describing: role))"
                    XCTAssertTrue(named, "Unlabeled accessibility control: \(details)")
                    XCTAssertNotNil(role, "Custom controls need an accessibility role: \(details)")
                }
                for child in element.accessibilityChildren() ?? [] { walk(child as AnyObject) }
            }
            walk(window)
        }
        let url = try XCTUnwrap(URL(string: "https://accessibility.example/"))
        controller.testingOfferPersonalStartPage(StartPageContent(
            favorites: [StartPageFavorite(id: UUID(), url: url, title: "Example", host: "accessibility.example", monogram: "E")],
            reading: [StartPageReadingItem(id: UUID(), url: url, title: "Example Reading", host: "accessibility.example")], playlist: []))
        var sidebar = controller.sidebarModel
        sidebar.essentials = [SidebarModel.Item(id: UUID(), title: "Essential Example", monogram: "E", isSelected: false, isLoaded: false, offersPinReset: false, canPin: false, canReplacePinned: false, canAddEssential: false, isStartPage: false)]
        controller.presentSidebar(sidebar)
        await UIReviewSnapshots.pump(4)
        audit(window)
        XCTAssertNil(window.toolbar)
        _ = try workspace.newTab(from: controller)
        controller.splitSideBySide(nil)
        await UIReviewSnapshots.pump(4)
        audit(window)
        controller.peekSidebarForTest()
        await UIReviewSnapshots.pump(4)
        audit(window)
        controller.endPeekForTest()
        controller.unsplit(nil)
        controller.session.showingPage = true
        controller.presentFind()
        await UIReviewSnapshots.pump(4)
        audit(window)
        controller.hideFindBanner(nil)
        controller.showTabs(nil)
        await UIReviewSnapshots.pump(4)
        XCTAssertTrue(controller.tabOverview.isPresented)
        XCTAssertFalse(controller.tabOverview.cards.isEmpty)
        audit(window)
        controller.tabOverview.dismiss()
        let profile = try XCTUnwrap(workspace.profileList().first)
        controller.presentNewSpace(profiles: workspace.profileList(), currentProfileID: profile.id,
                                   suggestedName: { _ in "Audit Space" })
        await UIReviewSnapshots.pump(4)
        XCTAssertNotNil(find("newSpace.page", in: window.contentView))
        audit(window)
        controller.dismissNewSpace()
        // SwiftUI panes (Settings ▸ Passwords) vend no in-process accessibility children without an
        // assistive client; the keyboard-only UI test audits that pane through XCUITest instead.
        XCTAssertGreaterThan(auditedControls, 10, "An empty or disconnected accessibility tree must fail the audit")
    }

    private func assertShares(_ shares: [Double], _ expected: [Double], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(shares.count, expected.count, file: file, line: line)
        for (share, value) in zip(shares, expected) { XCTAssertEqual(share, value, accuracy: 1e-9, file: file, line: line) }
    }

    private func makeWorkspace(profileID: UUID, mode: BrowsingMode = .normal, seed: Bool = true) throws -> BrowserWorkspace {
        if !stores.contains(profileID) { stores.append(profileID) }
        let suite = "rain.split.tests.\(UUID().uuidString)"
        suites.append(suite)
        let workspace = BrowserWorkspace(
            mode: mode,
            sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: mode), rulesLoader: { _ in [] }, webViewFactory: { SplitRecordingWebView(frame: .zero, configuration: $0) })
            },
            spaceLibrary: LibrarySpaceCatalog(profiles: [BrowserProfile(id: profileID, name: "Split Tests")], groups: [], appearances: []),
            sidebarWidths: SidebarWidthStore(defaults: UserDefaults(suiteName: suite)!)
        )
        workspace.onFailure = { XCTFail("Split command failed: \($0)") }
        workspaces.append(workspace)
        if mode == .normal && seed {
            let tab = try Session2Tab(id: UUID())
            let ref = Session2SpaceRef.default(profileID: profileID)
            let seed = try SessionSnapshot2(
                windows: [Session2Window(id: UUID(), frame: nil, space: ref)],
                spaces: [Session2SpaceState(space: ref, tabs: [tab], pinnedTabs: [], selectedTabID: tab.id, splits: [])],
                essentials: []
            )
            try workspace.restore(snapshot: seed)
        }
        return workspace
    }

    private func descendant<T: NSViewController>(_ type: T.Type, in root: NSViewController?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for child in root.children { if let match = descendant(type, in: child) { return match } }
        return nil
    }

    /// A window point's colour from the window's own layers (frame, cards, hairlines; web
    /// content draws out of process and isn't in them).
    private func windowPixel(_ window: NSWindow, at point: NSPoint) -> [UInt8] {
        guard let root = window.contentView, let layer = root.layer,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        root.layoutSubtreeIfNeeded()
        let local = root.convert(point, from: nil)
        let width = Int(root.bounds.width), height = Int(root.bounds.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            layer.render(in: context)
        }
        let x = min(max(Int(local.x), 0), width - 1)
        let y = min(max(root.isFlipped ? Int(local.y) : height - 1 - Int(local.y), 0), height - 1)
        return Array(bytes[(y * width + x) * 4 ..< (y * width + x) * 4 + 4])
    }

    /// The async WebKit removal API can withhold its callback after a service exit.
    /// Bound the callback itself, rather than only the retry count around an await.
    private func removeStoreWithTimeout(_ id: UUID) async {
        let deadline = ContinuousClock.now + .seconds(10)
        var lastError: Error?
        repeat {
            let finished = expectation(description: "WebKit must finish removing split-test store \(id) within 2 seconds")
            var completed = false
            WKWebsiteDataStore.remove(forIdentifier: id) { error in
                lastError = error
                completed = true
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 2)
            guard completed else { return }
            if lastError == nil { return }
            try? await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTFail("Split-test store \(id) remained in use for 10 seconds: \(String(describing: lastError))")
    }

    private func find(_ id: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == id { return root }
        for child in root.subviews { if let match = find(id, in: child) { return match } }
        return nil
    }
}

private final class SplitRecordingWebView: WKWebView {
    var requestedURLs: [URL] = []
    var navigationCount = 0
    override func load(_ request: URLRequest) -> WKNavigation? {
        navigationCount += 1
        if let url = request.url { requestedURLs.append(url) }
        return nil
    }
    override func reload() -> WKNavigation? { navigationCount += 1; return nil }
}
