// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import PDFKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class ShellPolishTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private final class CountingWebView: WKWebView {
        var onLoad: () -> Void = {}
        // G3 resumes unloaded tabs through interactionState rather than load(_:).
        override var interactionState: Any? {
            get { super.interactionState }
            set {
                onLoad()
                super.interactionState = newValue
            }
        }
        override func load(_ request: URLRequest) -> WKNavigation? {
            onLoad()
            return super.load(request)
        }
    }

    private final class LoadCounter: @unchecked Sendable {
        var count = 0
    }

    private var roots: [URL] = []
    private var suites: [String] = []
    private var stores: [UUID] = []
    private var workspaces: [BrowserWorkspace] = []
    private var server: PlaylistFixtureServer?
    private var seed: UIReviewSnapshots.Seed?

    override func tearDown() async throws {
        server?.stop()
        server = nil
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        var closing = workspaces
        workspaces = []
        let created = stores
        stores = []
        await UIReviewSnapshots.release(&closing, removing: created)
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites = []
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots = []
        try await super.tearDown()
    }

    /// Rain doesn't print pages; PDF export and Save As use the same rule.
    func testPDFExportAndSaveAsUseCommittedVisiblePage() async throws {
        executionTimeAllowance = 60
        let fixture = try PlaylistFixtureServer()
        server = fixture
        fixture.setRoutes([
            "/print": "<!doctype html><title>Rain print fixture</title><p>Rain print fixture</p>",
            "/after-export": "<!doctype html><title>Replacement page</title><p>Replacement page</p>",
        ])
        let workspace = track(BrowserWorkspace(
            mode: .privateBrowsing,
            sessionFactory: privateFactory,
            sidebarWidths: makeWidths()
        ))
        let controller = try workspace.newWindow()
        place(controller)
        let browser = try XCTUnwrap(controller.window)
        let exportItem = NSMenuItem(title: "Export as PDF…", action: #selector(BrowserWindowController.exportPagePDF(_:)), keyEquivalent: "")
        XCTAssertNil(controller.session.committedURL)
        XCTAssertFalse(controller.validateUserInterfaceItem(exportItem), "an empty space has nothing to export")
        _ = try workspace.newTab(from: controller)
        XCTAssertNil(controller.session.committedURL)
        XCTAssertFalse(controller.validateUserInterfaceItem(exportItem), "nor does the start page")

        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/print"))
        controller.session.enqueueLoad(page)
        let webView = try await waitForWebView(in: controller)
        try await waitUntil(timeout: 10) {
            controller.session.committedURL == page && webView.isLoading == false
                && controller.session.runtime?.hasCommittedWebPage == true
        }
        browser.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(controller.validateUserInterfaceItem(exportItem))
        XCTAssertTrue(controller.printableWebView === webView)

        let archiveCreated = expectation(description: "fixture web archive created")
        var archiveResult: Result<Data, Error>?
        BrowserWindowController.createPageWebArchive(from: webView) { result in
            archiveResult = result
            archiveCreated.fulfill()
        }
        await fulfillment(of: [archiveCreated], timeout: 10)
        let archiveData = try XCTUnwrap(archiveResult).get()
        XCTAssertFalse(archiveData.isEmpty)
        let archive = try XCTUnwrap(PropertyListSerialization.propertyList(from: archiveData, format: nil) as? [String: Any])
        XCTAssertNotNil(archive["WebMainResource"])

        let exported = expectation(description: "fixture PDF created")
        var pdfResult: Result<Data, Error>?
        BrowserWindowController.createPagePDF(from: try XCTUnwrap(controller.printableWebView)) { result in
            pdfResult = result
            exported.fulfill()
        }
        await fulfillment(of: [exported], timeout: 10)
        let data = try XCTUnwrap(pdfResult).get()
        // A navigation while choosing a destination must not change the captured PDF.
        let replacement = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/after-export"))
        controller.session.enqueueLoad(replacement)
        try await waitUntil(timeout: 10) {
            controller.session.committedURL == replacement && webView.isLoading == false
                && webView.title == "Replacement page"
        }
        let document = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertGreaterThan(document.pageCount, 0)
        XCTAssertTrue(document.string?.contains("Rain print fixture") == true)
        XCTAssertFalse(document.string?.contains("Replacement page") == true)

        XCTAssertEqual(BrowserWindowController.suggestedPDFFilename(for: "/:\n\r\t\u{0000}"), "Untitled.pdf")
        XCTAssertEqual(BrowserWindowController.suggestedPDFFilename(for: "Rain/print: fixture\n"), "Rainprint fixture.pdf")
        XCTAssertEqual(BrowserWindowController.suggestedPDFFilename(for: String(repeating: "a", count: 300)),
                       String(repeating: "a", count: 200) + ".pdf")
        XCTAssertEqual(BrowserWindowController.suggestedPDFFilename(for: String(repeating: "a", count: 199) + "😀"),
                       String(repeating: "a", count: 199) + ".pdf")

        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        XCTAssertNil(AppDelegate.printController(for: other), "non-browser key window must not print")
        XCTAssertTrue(AppDelegate.printController(for: browser) === controller)
    }

    func testFindCountsStepsReturnsFocusAndDoesNotLeak() async throws {
        executionTimeAllowance = 120
        let fixture = try PlaylistFixtureServer()
        server = fixture
        fixture.setRoutes([
            "/three": """
            <!doctype html><title>Three</title><body>
            <span id="m1">rain</span><span id="m2">rain</span><span id="m3">rain</span>
            </body>
            """,
            "/other": "<!doctype html><title>Other</title><p>gone</p>",
        ])
        let workspace = track(BrowserWorkspace(
            mode: .privateBrowsing,
            sessionFactory: privateFactory,
            sidebarWidths: makeWidths()
        ))
        let window = try workspace.newWindow()
        place(window)
        let browser = try XCTUnwrap(window.window)
        browser.makeKeyAndOrderFront(nil)
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/three"))
        window.session.enqueueLoad(page)
        let webView = try await waitForWebView(in: window)
        try await waitUntil { await self.spanCount(in: webView) >= 3 }

        window.presentFind()
        try typeFind("rain", in: window)
        try await waitUntil { self.countText(in: window) == "1 of 3" }
        let firstMatch = await selectionID(in: webView)
        XCTAssertEqual(firstMatch, "m1")

        window.findNext()
        try await waitUntil { self.countText(in: window) == "2 of 3" }
        let secondMatch = await selectionID(in: webView)
        XCTAssertEqual(secondMatch, "m2")

        window.findPrevious()
        try await waitUntil { self.countText(in: window) == "1 of 3" }
        let previousMatch = await selectionID(in: webView)
        XCTAssertEqual(previousMatch, "m1")

        let field = try XCTUnwrap(find("findBar.query", in: browser.contentView) as? NSTextField)
        XCTAssertTrue(browser.makeFirstResponder(field))
        try pressEscape(on: browser)
        XCTAssertFalse(window.session.pageFind.isPresented)
        XCTAssertEqual(window.session.pageFind.query, "rain")
        try await waitUntil { self.focusIsIn(webView, window: browser) }

        window.presentFind()
        let other = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/other"))
        window.session.enqueueLoad(other)
        XCTAssertEqual(window.session.pageFind.query, "")
        try await settle(1.2)
        XCTAssertEqual(window.session.pageFind.query, "")
        XCTAssertEqual(window.session.pageFind.matchCount, 0)
        XCTAssertFalse(window.session.pageFind.isPresented)

        window.session.enqueueLoad(page)
        try await waitUntil { await self.spanCount(in: webView) >= 3 }
        window.presentFind()
        try typeFind("rain", in: window)
        let original = window.session
        _ = try workspace.newTab(from: window)
        let intruder = window.session
        XCTAssertFalse(intruder === original)
        try await settle(1.2)
        XCTAssertEqual(intruder.pageFind.query, "")
        XCTAssertEqual(intruder.pageFind.matchCount, 0)
        XCTAssertFalse(intruder.pageFind.isPresented)
        XCTAssertEqual(original.pageFind.query, "rain")
        try workspace.selectTab(original.id)
        XCTAssertTrue(window.session === original)
        XCTAssertEqual(intruder.pageFind.query, "")
        XCTAssertEqual(intruder.pageFind.matchCount, 0)
    }

    func testUnloadKeepsTheEssentialAndReselectClearsEachPlaceholder() async throws {
        executionTimeAllowance = 120
        let fixture = try PlaylistFixtureServer()
        server = fixture
        fixture.setRoutes([
            "/page": "<!doctype html><title>Loaded</title><p id=\"ready\">ready</p>",
            "/essential": "<!doctype html><title>Essential</title><p id=\"essential\">essential</p>",
        ])
        let counter = LoadCounter()
        let workspace = track(BrowserWorkspace(
            sessionFactory: countingFactory(counter),
            sidebarWidths: makeWidths()
        ))
        let window = try workspace.newWindow()
        place(window)
        let page = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/page"))
        let essentialURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)/essential"))
        window.session.enqueueLoad(page)
        try await waitUntil { counter.count >= 1 && window.session.committedURL?.path == "/page" }
        let pinned = window.session
        try workspace.addTabToEssentials(pinned.id, in: window)
        let pinnedCount = counter.count
        let blank = try workspace.newTab(from: window).session
        XCTAssertEqual(counter.count, pinnedCount)
        let beforeEssential = counter.count
        let essential = try workspace.addEssential(fromFavorite: essentialURL, in: window)
        try workspace.selectEssential(essential.id, from: window)
        try await waitUntil {
            counter.count >= beforeEssential + 1 && window.session.committedURL?.path == "/essential"
        }
        let loaded = counter.count
        let space = try XCTUnwrap(window.spaceKey)
        try workspace.unloadSpace(space)

        XCTAssertTrue(window.session === essential.session)
        XCTAssertFalse(essential.session.presentsUnloadedSpace)
        XCTAssertEqual(window.closableTabID, essential.id)
        XCTAssertEqual(window.sidebarModel.closableID, essential.id)
        XCTAssertEqual(window.sidebarModel.essentials.first { $0.isSelected }?.id, essential.id)
        XCTAssertFalse(window.sidebarModel.pinned.contains { $0.isSelected })
        XCTAssertFalse(window.sidebarModel.normal.contains { $0.isSelected })
        XCTAssertEqual(counter.count, loaded)
        try await waitUntil { self.placeholderGone(in: window) }
        XCTAssertTrue(blank.presentsUnloadedSpace)
        XCTAssertFalse(pinned.presentsUnloadedSpace)

        try workspace.selectTab(blank.id)
        XCTAssertTrue(window.session === blank)
        XCTAssertEqual(window.closableTabID, blank.id)
        XCTAssertFalse(blank.presentsUnloadedSpace)
        XCTAssertFalse(window.sidebarModel.essentials.contains { $0.isSelected })
        try await waitUntil { self.placeholderGone(in: window) }
        try await settle(0.4)
        XCTAssertEqual(counter.count, loaded)

        try workspace.selectEssential(pinned.id, from: window)
        XCTAssertEqual(window.closableTabID, pinned.id)
        try await waitUntil {
            counter.count == loaded
                && !pinned.presentsUnloadedSpace
                && self.placeholderGone(in: window)
        }
        let once = counter.count
        try workspace.selectEssential(pinned.id, from: window)
        try await settle(0.4)
        XCTAssertEqual(counter.count, once)
        XCTAssertTrue(placeholderGone(in: window))

        try workspace.selectEssential(essential.id, from: window)
        XCTAssertTrue(window.session === essential.session)
        XCTAssertEqual(window.closableTabID, essential.id)
        XCTAssertEqual(window.sidebarModel.essentials.first { $0.isSelected }?.id, essential.id)
        XCTAssertFalse(essential.session.presentsUnloadedSpace)
        try await waitUntil { self.placeholderGone(in: window) }
        try await settle(0.4)
        XCTAssertEqual(counter.count, once)
    }

    func testEssentialsGeometryMatchesAcrossHideAndShow() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(6)
        seeded.controller.resizeSidebar(to: 280)
        let browser = try XCTUnwrap(seeded.controller.window)
        browser.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        browser.orderFront(nil)
        browser.contentView?.layoutSubtreeIfNeeded()
        let sidebar = try XCTUnwrap(findAccessibility("sidebar", in: browser.contentView))
        XCTAssertEqual(sidebar.bounds.width, 280, accuracy: 1)
        let grid = try XCTUnwrap(findView(of: EssentialsGridView.self, in: sidebar))
        let restoredWidth = sidebar.bounds.width
        // Regression: fractional three-column widths wrapped the last tile at 254/255.
        for width in [CGFloat(254), 255, restoredWidth] {
            seeded.controller.resizeSidebar(to: width)
            try await waitUntil {
                browser.contentView?.layoutSubtreeIfNeeded()
                return abs(sidebar.bounds.width - width) < 0.5
                    && abs(grid.bounds.width - (sidebar.bounds.width - 2 * ChromeTokens.Arc.rowInset)) < 0.5
                    && abs((self.essentialFrames(in: sidebar).last?.maxX ?? 0) - grid.bounds.width) < 0.5
            }
            let tiles = essentialFrames(in: sidebar)
            XCTAssertEqual(tiles.count, seeded.controller.sidebarModel.essentials.count)
            XCTAssertTrue(tiles.allSatisfy { abs($0.minY - (tiles.first?.minY ?? 0)) < 0.5 })
            try await settle(Motion.chrome.duration)
            for index in seeded.controller.sidebarModel.essentials.indices {
                let path = IndexPath(item: index, section: 0)
                let tile = try XCTUnwrap(grid.item(at: path)?.view)
                let point = NSPoint(x: tile.frame.maxX - 0.1, y: tile.frame.midY)
                XCTAssertEqual(grid.displayedItemID(at: point), grid.displayedItemID(at: path))
            }
        }
        let before = essentialFrames(in: sidebar)
        XCTAssertGreaterThanOrEqual(before.count, 2)
        XCTAssertEqual(grid.convert(grid.bounds, to: sidebar).minX, ChromeTokens.Arc.rowInset, accuracy: 0.5)
        let columns = min(ChromeTokens.Arc.tileMaxColumns, seeded.controller.sidebarModel.essentials.count)
        let firstLine = Array(before.prefix(columns))
        XCTAssertEqual(firstLine.first?.minX ?? -1, 0, accuracy: 0.5)
        XCTAssertEqual(firstLine.last?.maxX ?? -1, grid.bounds.width, accuracy: 0.5)
        for (index, tile) in firstLine.enumerated() {
            XCTAssertEqual(tile.height, ChromeTokens.Arc.tileHeight, accuracy: 0.5)
            if index > 0 { XCTAssertEqual(tile.minX - firstLine[index - 1].maxX, ChromeTokens.Arc.tileGap, accuracy: 0.5) }
        }

        XCTAssertNil(browser.toolbar)
        let back = try XCTUnwrap(findAccessibility("toolbar.back", in: seeded.controller.sidebarWindowControls) as? NSButton)
        XCTAssertFalse(back.isEnabled, "Back is inert without history")
        XCTAssertLessThan(back.alphaValue, 1, "and dimmed")

        // UX-1 drag-latch regression: the final width is adopted at tracking end,
        // without waiting for an unrelated split-resize notification.
        let split = try XCTUnwrap(browser.contentViewController?.children.first as? BrowserSplitViewController)
        let divider = try XCTUnwrap(split.splitView as? ChromeSplitView)
        divider.setPosition(300, ofDividerAt: 0)
        divider.viewDidEndLiveResize()
        XCTAssertEqual(seeded.controller.sidebarPolicy.expandedWidth, sidebar.bounds.width, accuracy: 1)
        let draggedWidth = sidebar.bounds.width
        seeded.controller.peekSidebarForTest()
        browser.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(seeded.controller.sidebarPanelView.bounds.width, draggedWidth, accuracy: 1,
                       "a peek preserves the visible panel width from the last divider drag")
        seeded.controller.endPeekForTest()
        seeded.controller.resizeSidebar(to: restoredWidth)
        try await waitUntil {
            browser.contentView?.layoutSubtreeIfNeeded()
            return abs(sidebar.bounds.width - restoredWidth) < 0.5
                && abs(grid.bounds.width - (sidebar.bounds.width - 2 * ChromeTokens.Arc.rowInset)) < 0.5
        }

        let close = try XCTUnwrap(browser.standardWindowButton(.closeButton))
        let root = try XCTUnwrap(browser.contentView)
        let panel = seeded.controller.sidebarPanelView
        let panelFrame = panel.convert(panel.bounds, to: root)
        let closeBeforeHide = close.convert(close.bounds, to: root)
        XCTAssertEqual(closeBeforeHide.midX, panelFrame.minX + ChromeTokens.Arc.bandLightsCenterX[0], accuracy: 0.5)
        XCTAssertEqual(closeBeforeHide.midY, root.bounds.maxY - ChromeTokens.Arc.bandLightsCenterY, accuracy: 0.5)
        seeded.controller.toggleSidebarCollapsed()
        try await Task.sleep(nanoseconds: 450_000_000)
        browser.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(sidebar.isHiddenOrHasHiddenAncestor)
        // The lights left with the column and are hidden at settle: nothing over the page's corner.
        XCTAssertTrue(close.isHidden)
        XCTAssertLessThan(close.convert(close.bounds, to: root).maxX, root.bounds.minX)
        let card = seeded.controller.pageSurfaceView
        let cardFrame = card.convert(card.bounds, to: browser.contentView)
        // Hidden: the card sits in the same frame on all four sides (`mac-card-chrome` D1).
        let contentBounds = try XCTUnwrap(browser.contentView).bounds
        let inset = cardFrame.minX - contentBounds.minX
        XCTAssertGreaterThan(inset, 0)
        XCTAssertEqual(contentBounds.maxX - cardFrame.maxX, inset, accuracy: 1)
        XCTAssertEqual(cardFrame.minY - contentBounds.minY, inset, accuracy: 1)
        XCTAssertEqual(contentBounds.maxY - cardFrame.maxY, inset, accuracy: 1)

        seeded.controller.toggleSidebarCollapsed()
        try await waitUntil {
            browser.contentView?.layoutSubtreeIfNeeded()
            return abs(sidebar.bounds.width - restoredWidth) < 0.5
                && abs(grid.bounds.width - (sidebar.bounds.width - 2 * ChromeTokens.Arc.rowInset)) < 0.5
                && abs((self.essentialFrames(in: sidebar).last?.maxX ?? 0) - grid.bounds.width) < 0.5
        }
        await UIReviewSnapshots.pump(4)
        browser.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(sidebar.isHiddenOrHasHiddenAncestor)
        let after = essentialFrames(in: sidebar)
        XCTAssertEqual(after.count, before.count)
        for (left, right) in zip(before, after) {
            XCTAssertEqual(left.minX, right.minX, accuracy: 0.5)
            XCTAssertEqual(left.minY, right.minY, accuracy: 0.5)
            XCTAssertEqual(left.width, right.width, accuracy: 0.5)
            XCTAssertEqual(left.height, right.height, accuracy: 0.5)
        }
    }

    func testFooterOverflowFollowsSpaceCountAndAHoverDropMovesTheTab() async throws {
        executionTimeAllowance = 90
        let database = try makeDatabase("footer-overflow")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: quietFactory,
            sidebarWidths: makeWidths()
        ))
        let window = try workspace.newWindow()
        place(window)
        window.resizeSidebar(to: 500)
        let personal = try XCTUnwrap(window.spaceKey)
        let tabID = window.session.id
        try await workspace.createSpace(
            name: "Drop Target",
            profileID: BrowserProfile.personalID,
            symbol: "tray.fill",
            color: "orange",
            in: window
        )
        let target = try XCTUnwrap(window.spaceKey)
        try workspace.show(space: personal, in: window)
        window.window?.contentView?.layoutSubtreeIfNeeded()

        let root = try XCTUnwrap(window.window?.contentView)
        let footerPanel = try XCTUnwrap(findAccessibility("sidebarFooter", in: root))
        try await waitUntil {
            root.layoutSubtreeIfNeeded()
            let allocation = SidebarWidthPolicy.clamp(window.sidebarPolicy.expandedWidth, windowWidth: root.bounds.width)
            return !window.sidebarMotionActive
                && abs(footerPanel.bounds.width - (allocation)) < 0.5
        }
        let hover = try XCTUnwrap(find("space.Drop Target", in: footerPanel) as? SpaceSwitchButton)
        XCTAssertFalse(hover.current)
        let point = NSPoint(x: hover.bounds.midX, y: hover.bounds.midY)
        let rootPoint = hover.convert(point, to: root)
        XCTAssertTrue(root.hitTest(root.convert(rootPoint, to: root.superview)) === hover,
                      "the visible footer dot must receive the drag through the floating panel")
        let stub = tabDrag(of: tabID, window: window.window)
        stub.draggingLocation = hover.convert(point, to: nil)
        var hoveredSpace: SpaceKey?
        let showSpace = try XCTUnwrap(hover.onHover)
        hover.onHover = { key in hoveredSpace = key; showSpace(key) }
        XCTAssertEqual(hover.draggingEntered(stub), .move)
        XCTAssertEqual(hover.draggingUpdated(stub), .move)
        try await waitUntil(timeout: 4) { window.spaceKey == target }
        XCTAssertEqual(hoveredSpace, target, "the half-second hover must reach the space-switch callback")
        window.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.spaceTabRows.contains { $0.id == tabID })
        let dropped = try XCTUnwrap(find("space.Drop Target", in: window.window?.contentView) as? SpaceSwitchButton)
        XCTAssertTrue(dropped.current)
        XCTAssertTrue(dropped.performDragOperation(stub))
        XCTAssertEqual(window.spaceTabRows.map(\.id), [tabID])
        XCTAssertEqual(window.spaceKey, target)
        try workspace.show(space: personal, in: window)
        XCTAssertFalse(window.spaceTabRows.contains { $0.id == tabID })
        stub.draggingPasteboard.releaseGlobally()

        for index in 0..<7 {
            try await workspace.createSpace(
                name: "Extra \(index)",
                profileID: BrowserProfile.personalID,
                symbol: "book.fill",
                color: "blue",
                in: window
            )
        }
        window.resizeSidebar(to: 500)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        let spaces = workspace.orderedSpaces()
        XCTAssertEqual(spaces.count, 9)
        let sidebar = try XCTUnwrap(findAccessibility("sidebar", in: window.window?.contentView))
        let expanded = spaceIcons(in: sidebar)
        XCTAssertEqual(expanded.count, spaces.count)
        for icon in expanded {
            XCTAssertEqual(icon.bounds.size, ChromeTokens.Arc.dotHit)
        }
        XCTAssertNil(find("sidebar.spaceOverflow", in: sidebar))
        let footer = try XCTUnwrap(findAccessibility("sidebarFooter", in: sidebar))
        XCTAssertEqual(footer.bounds.height, ChromeTokens.Arc.footerHeight, accuracy: 0.5)
        let libraryButton = try XCTUnwrap(find("sidebar.library", in: footer))
        let createButton = try XCTUnwrap(find("sidebar.create", in: footer))
        XCTAssertEqual(libraryButton.frame.midX, ChromeTokens.Arc.footerGlyphCenterX, accuracy: 0.5)
        XCTAssertEqual(createButton.frame.midX, footer.bounds.width - ChromeTokens.Arc.footerGlyphCenterX, accuracy: 0.5)
        for (left, right) in zip(expanded, expanded.dropFirst()) {
            XCTAssertEqual(right.frame.midX - left.frame.midX, ChromeTokens.Arc.dotPitch, accuracy: 0.5)
        }
        XCTAssertEqual(((expanded.first?.frame.minX ?? 0) + (expanded.last?.frame.maxX ?? 0)) / 2, footer.bounds.midX, accuracy: 0.5)

        try workspace.switchToSpace(at: 0, from: window)
        try workspace.switchToSpace(at: 8, from: window)
        XCTAssertEqual(window.spaceKey, spaces[8].key)
        let ninth = spaces[8].key

        window.resizeSidebar(to: SidebarWidthPolicy.minimumExpanded)
        try await waitUntil {
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return abs(footer.bounds.width - (window.sidebarPolicy.expandedWidth)) < 0.5
                && abs(sidebar.bounds.width - footer.bounds.width) < 0.5
        }
        let narrowSidebar = try XCTUnwrap(findAccessibility("sidebar", in: window.window?.contentView))
        XCTAssertNotNil(find("sidebar.spaceOverflow", in: narrowSidebar))
        XCTAssertLessThan(spaceIcons(in: narrowSidebar).count, spaces.count)
        let overflow = try XCTUnwrap(find("sidebar.spaceOverflow", in: footer))
        let visible = spaceIcons(in: narrowSidebar)
        // The strip holds the current session (mac-sidebar-details): with the first sessions
        // alone, no dot in the bar was the current one.
        XCTAssertEqual(visible.last?.identifier?.rawValue, "space.\(spaces[8].name)")
        XCTAssertEqual(visible.last?.isAccessibilitySelected(), true)
        XCTAssertLessThanOrEqual(visible.last?.frame.maxX ?? 0, overflow.frame.minX)
        XCTAssertLessThanOrEqual(overflow.frame.maxX, createButton.frame.minX)
        XCTAssertGreaterThanOrEqual(visible.first?.frame.minX ?? 0, libraryButton.frame.maxX)

        try await workspace.deleteSpace(ninth)
        window.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.orderedSpaces().count, 8)

        window.resizeSidebar(to: 500)
        try await waitUntil {
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return abs(footer.bounds.width - (window.sidebarPolicy.expandedWidth)) < 0.5
        }
        XCTAssertNil(find("sidebar.spaceOverflow", in: window.window?.contentView))
        XCTAssertEqual(spaceIcons(in: try XCTUnwrap(findAccessibility("sidebar", in: window.window?.contentView))).count, 8)

        try await workspace.createSpace(
            name: "Extra Last",
            profileID: BrowserProfile.personalID,
            symbol: "folder.fill",
            color: "green",
            in: window
        )
        window.resizeSidebar(to: SidebarWidthPolicy.minimumExpanded)
        try await waitUntil {
            window.window?.contentView?.layoutSubtreeIfNeeded()
            return abs(footer.bounds.width - (window.sidebarPolicy.expandedWidth)) < 0.5
        }
        XCTAssertEqual(workspace.orderedSpaces().count, 9)
        XCTAssertNotNil(find("sidebar.spaceOverflow", in: window.window?.contentView))
        XCTAssertLessThan(spaceIcons(in: try XCTUnwrap(findAccessibility("sidebar", in: window.window?.contentView))).count, 9)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: try XCTUnwrap(window.window), name: "footer-overflow", appearance: .aqua))
    }

    func testHeaderRenameExpandsACollapsedSidebar() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(4)
        place(seeded.controller)
        seeded.controller.toggleSidebarCollapsed()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(seeded.controller.sidebarPolicy.isCollapsed)
        let menu = seeded.controller.makeSpaceHeaderMenu()
        let rename = try XCTUnwrap(menu.items.first { $0.identifier?.rawValue == "space.menu.rename" })
        XCTAssertTrue(rename.isEnabled)
        XCTAssertTrue(NSApp.sendAction(rename.action!, to: rename.target, from: rename))
        XCTAssertFalse(seeded.controller.sidebarPolicy.isCollapsed)
        let editor = try XCTUnwrap(find("spaceHeader.rename", in: seeded.controller.window?.contentView) as? NSTextField)
        XCTAssertFalse(editor.isHidden)

        // Rename from compact-hidden must move the editor back into the split.
        let header = try XCTUnwrap(editor.superview as? SpaceHeaderView)
        header.cancelEditing()
        seeded.controller.toggleCompactMode(nil)
        XCTAssertEqual(seeded.controller.compactMode.state, .hidden)
        XCTAssertTrue(NSApp.sendAction(rename.action!, to: rename.target, from: rename))
        XCTAssertEqual(seeded.controller.compactMode.state, .docked)
        await UIReviewSnapshots.pump(4)
        XCTAssertFalse(editor.isHiddenOrHasHiddenAncestor)
        XCTAssertNotNil(editor.currentEditor())
        header.cancelEditing()
        XCTAssertTrue(editor.isHidden)
    }

    private func typeFind(_ text: String, in window: BrowserWindowController) throws {
        let field = try XCTUnwrap(find("findBar.query", in: window.window?.contentView) as? NSTextField)
        field.stringValue = text
        field.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: field)
        )
    }

    private func pressEscape(on window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ))
        NSApp.sendEvent(event)
    }

    private func focusIsIn(_ webView: WKWebView, window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder === webView { return true }
        guard let view = responder as? NSView else { return false }
        return view === webView || view.isDescendant(of: webView)
    }

    private func settle(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func placeholderGone(in window: BrowserWindowController) -> Bool {
        window.window?.contentView?.layoutSubtreeIfNeeded()
        return findAccessibility("unloadedSpace", in: window.window?.contentView) == nil
    }

    private func tabDrag(of id: UUID, window: NSWindow?) -> TabDragStub {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("rain.shell.tab.\(UUID().uuidString)"))
        pasteboard.declareTypes([TabDrag.pasteboardType], owner: nil)
        pasteboard.setString(id.uuidString, forType: TabDrag.pasteboardType)
        return TabDragStub(pasteboard: pasteboard, location: .zero, window: window)
    }

    private func countText(in window: BrowserWindowController) -> String {
        (find("findBar.count", in: window.window?.contentView) as? NSTextField)?.stringValue ?? ""
    }

    private func spanCount(in webView: WKWebView) async -> Int {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("document.querySelectorAll('span').length") { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.intValue ?? (result as? Int ?? 0))
            }
        }
    }

    private func selectionID(in webView: WKWebView) async -> String {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(
                """
                (function() {
                  const selection = window.getSelection();
                  if (!selection || selection.rangeCount === 0) return "";
                  let node = selection.anchorNode;
                  if (node && node.nodeType === 3) node = node.parentElement;
                  while (node && !node.id) node = node.parentElement;
                  return node && node.id ? node.id : "";
                })()
                """
            ) { result, _ in
                continuation.resume(returning: result as? String ?? "")
            }
        }
    }

    private func waitForWebView(in window: BrowserWindowController) async throws -> WKWebView {
        try await waitUntil { window.session.webView != nil }
        return try XCTUnwrap(window.session.webView)
    }

    private func waitUntil(
        timeout: TimeInterval = 8,
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let stillWaiting = await condition()
        XCTAssertTrue(stillWaiting)
    }

    private func essentialFrames(in sidebar: NSView) -> [NSRect] {
        let grid = findView(of: EssentialsGridView.self, in: sidebar)
        let badges = grid?.subviews.compactMap { $0 as? EssentialBadge } ?? []
        return badges.map { $0.convert($0.bounds, to: grid) }.sorted {
            if abs($0.minY - $1.minY) > 0.5 { return $0.minY < $1.minY }
            return $0.minX < $1.minX
        }
    }

    private func spaceIcons(in sidebar: NSView) -> [NSButton] {
        guard let footer = findAccessibility("sidebarFooter", in: sidebar) else { return [] }
        return footer.subviews.flatMap { buttons(in: $0) }.filter {
            $0.identifier?.rawValue.hasPrefix("space.") == true && $0.identifier?.rawValue != "sidebar.spaceOverflow"
        }
    }

    private func buttons(in view: NSView) -> [NSButton] {
        var found: [NSButton] = []
        if let button = view as? NSButton { found.append(button) }
        for subview in view.subviews { found.append(contentsOf: buttons(in: subview)) }
        return found
    }

    private func ancestorIsHidden(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let view = current {
            if view.isHidden { return true }
            current = view.superview
        }
        return false
    }

    private var quietFactory: @MainActor (UUID, URL?) -> BrowserSession {
        { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
    }

    private var privateFactory: @MainActor (UUID, URL?) -> BrowserSession {
        { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .privateBrowsing),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
                }
            )
        }
    }

    private func countingFactory(_ counter: LoadCounter) -> @MainActor (UUID, URL?) -> BrowserSession {
        { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    let webView = CountingWebView(frame: .zero, configuration: configuration)
                    webView.onLoad = { counter.count += 1 }
                    return webView
                }
            )
        }
    }

    private func makeWidths() -> SidebarWidthStore {
        let name = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").shell.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name) ?? UserDefaults(suiteName: "\(name).fallback")!
        defaults.removePersistentDomain(forName: name)
        suites.append(name)
        return SidebarWidthStore(defaults: defaults)
    }

    private func makeDatabase(_ name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shell-polish-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root.appendingPathComponent("\(name).sqlite")
    }

    private func track(_ workspace: BrowserWorkspace) -> BrowserWorkspace {
        workspaces.append(workspace)
        return workspace
    }

    private func place(_ controller: BrowserWindowController) {
        controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: true)
        controller.window?.orderFront(nil)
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

    private func findView<T: NSView>(of type: T.Type, in root: NSView?) -> T? {
        guard let root else { return nil }
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let found = findView(of: type, in: subview) { return found }
        }
        return nil
    }
}

/// Enough of `NSDraggingInfo` to deliver a tab id to a space icon.
private final class TabDragStub: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .move
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint = .zero
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(pasteboard: NSPasteboard, location: NSPoint, window: NSWindow?) {
        draggingPasteboard = pasteboard
        draggingLocation = location
        draggingDestinationWindow = window
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}

    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }

    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions,
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}

    func resetSpringLoading() {}
}

