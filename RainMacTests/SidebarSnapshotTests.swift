// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest
@testable import RainMac

@MainActor
final class SidebarSnapshotTests: XCTestCase {
    private var seed: UIReviewSnapshots.Seed?
    private var privateWorkspaces: [BrowserWorkspace] = []

    override func tearDown() async throws {
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        var closing = privateWorkspaces
        privateWorkspaces = []
        await UIReviewSnapshots.release(&closing)
        await UIReviewSnapshots.pump(4)
        try await super.tearDown()
    }

    func testCloseShowsOnlyOnHoverAndEmptyTabLeavesItsIconEmpty() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(4)
        let window = try XCTUnwrap(seeded.controller.window)
        window.contentView?.layoutSubtreeIfNeeded()

        let selected = try XCTUnwrap(find("tab.\(seeded.normalIDs[0].uuidString)", in: window.contentView) as? TabRowView)
        XCTAssertFalse(selected.closeAffordanceVisible)
        let selectedClose = try XCTUnwrap(find("close.\(seeded.normalIDs[0].uuidString)", in: selected) as? NSButton)
        XCTAssertTrue(selectedClose.isHidden)

        let idleID = seeded.normalIDs[1]
        let idle = try XCTUnwrap(find("tab.\(idleID.uuidString)", in: window.contentView) as? TabRowView)
        XCTAssertFalse(idle.closeAffordanceVisible)
        XCTAssertFalse(idle.leavesIconEmpty)
        idle.mouseEntered(with: try mouseEvent(in: window))
        XCTAssertTrue(idle.closeAffordanceVisible)
        let idleClose = try XCTUnwrap(find("close.\(idleID.uuidString)", in: idle) as? NSButton)
        XCTAssertFalse(idleClose.isHidden)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-row-hover", appearance: .aqua))
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-row-hover-dark", appearance: .darkAqua))
        idle.mouseExited(with: try mouseEvent(in: window))
        XCTAssertFalse(idle.closeAffordanceVisible)
        // A row the pointer left while the window wasn't key never hears it leave: entering
        // another row, or the window resigning key, ends its hover.
        idle.mouseEntered(with: try mouseEvent(in: window))
        selected.mouseEntered(with: try mouseEvent(in: window))
        XCTAssertFalse(idle.closeAffordanceVisible, "one row under the pointer at a time")
        XCTAssertTrue(selected.closeAffordanceVisible)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        await UIReviewSnapshots.pump(1)
        XCTAssertFalse(selected.closeAffordanceVisible, "no hover once the window isn't key")

        let sidebar = try XCTUnwrap(findAccessibility("sidebar", in: window.contentView))
        XCTAssertEqual(selected.bounds.height, ChromeTokens.Arc.rowHeight, accuracy: 0.5)
        XCTAssertEqual(abs(selected.frame.minY - idle.frame.minY), ChromeTokens.Arc.rowHeight + ChromeTokens.Arc.rowGap, accuracy: 0.5)
        let favicon = try XCTUnwrap(find("tab.favicon", in: selected))
        XCTAssertEqual(favicon.convert(favicon.bounds, to: sidebar).minX, ChromeTokens.Arc.rowIconX, accuracy: 0.5)
        XCTAssertEqual(favicon.bounds.size, NSSize(width: ChromeTokens.Arc.rowFavicon, height: ChromeTokens.Arc.rowFavicon))
        XCTAssertEqual(selected.focusRingMaskBounds.minX, ChromeTokens.Arc.rowInset, accuracy: 0.5)
        XCTAssertEqual(selected.focusRingMaskBounds.maxX, selected.bounds.width - ChromeTokens.Arc.rowInset, accuracy: 0.5)
        // A focused row's outline is the system focus ring, drawn past the wash. The list's clip
        // cut its top where the first row sat flush with the list.
        let tabList = try XCTUnwrap(find("sidebar.tabs.scroll", in: sidebar) as? NSScrollView)
        let reach = try Self.systemRingReach()
        XCTAssertTrue(firstRow(in: tabList) === selected)
        XCTAssertTrue(ringShowsWhole(selected, in: tabList, reach: reach), "the first row's ring shows whole")
        // In a scrolled list, a row that takes focus at the clip's edge brings its whole ring in.
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 300), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        let clip = tabList.contentView
        XCTAssertGreaterThan(try XCTUnwrap(tabList.documentView).frame.height, clip.bounds.height + reach, "the list scrolls")
        window.makeFirstResponder(nil)
        clip.scroll(to: NSPoint(x: 0, y: reach))
        tabList.reflectScrolledClipView(clip)
        XCTAssertFalse(ringShowsWhole(selected, in: tabList, reach: reach))
        XCTAssertTrue(window.makeFirstResponder(selected))
        XCTAssertTrue(ringShowsWhole(selected, in: tabList, reach: reach), "a focused row scrolls its ring into view")
        window.makeFirstResponder(nil)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        selected.mouseEntered(with: try mouseEvent(in: window))
        XCTAssertTrue(selected.closeAffordanceVisible)
        XCTAssertEqual(selectedClose.bounds.size, NSSize(width: ChromeTokens.Arc.rowControlHit, height: ChromeTokens.Arc.rowControlHit))
        selected.mouseExited(with: try mouseEvent(in: window))

        // Rows as Arc draws them. An asleep row's mark and title are at full strength, as an awake one's
        // ("Look like Arc"); VoiceOver still says it is asleep. The current row reads its
        // page title, never its site ("Title only, like Arc"), with no second line.
        XCTAssertTrue((idle.accessibilityValue() as? String)?.contains("Asleep") == true)
        XCTAssertEqual(try XCTUnwrap(find("tab.favicon", in: idle)).alphaValue, 1, accuracy: 0.01)
        let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink = try XCTUnwrap(ChromeTokens.Arc.ink.color(dark: dark).usingColorSpace(.genericGray)).whiteComponent
        XCTAssertEqual(try XCTUnwrap(titleInk(of: idle)), ink, accuracy: 0.01, "an asleep title is not dimmed")
        selected.updateTitle("An article")
        XCTAssertEqual(drawnTitle(of: selected), "An article")
        XCTAssertNil(secondLine(of: selected))
        XCTAssertEqual(drawnTitle(of: idle), idle.displayedTitle)
        XCTAssertNil(secondLine(of: idle))
        // A local server's row shows its host and port on that line, in the same row height.
        let local = try seeded.workspace.catalog.newTab(in: seeded.reading, url: try XCTUnwrap(URL(string: "http://localhost:4321/")), selects: false)
        seeded.workspace.refresh(local.id)
        await UIReviewSnapshots.pump(2)
        window.contentView?.layoutSubtreeIfNeeded()
        let localRow = try XCTUnwrap(find("tab.\(local.id.uuidString)", in: window.contentView) as? TabRowView)
        localRow.layoutSubtreeIfNeeded()
        XCTAssertEqual(secondLine(of: localRow), "localhost:4321")
        XCTAssertEqual(localRow.bounds.height, selected.bounds.height, accuracy: 0.5)
        selected.onActivateSelected?()
        XCTAssertTrue(seeded.controller.toolbarAddress.editing, "a click on the selected row edits its address")
        XCTAssertNotEqual(seeded.controller.addressPresentation, .away, "the field rises over the page")
        seeded.controller.toolbarAddress.endEditing()

        let sidebarController = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        let sections = [
            LibrarySectionRow(title: "Downloads", symbol: "arrow.down.circle", accessibilityIdentifier: "library.section.downloads"),
            LibrarySectionRow(title: "History", symbol: "clock", accessibilityIdentifier: "library.section.history")
        ]
        let originalSession = seeded.controller.session
        let header = try XCTUnwrap(findAccessibility("spaceHeader", in: sidebar) as? SpaceHeaderView)
        let chevron = try XCTUnwrap(find("spaceHeader.menu", in: header) as? NSButton)
        header.mouseExited(with: try mouseEvent(in: window))
        XCTAssertTrue(window.makeFirstResponder(header))
        header.layoutSubtreeIfNeeded()
        XCTAssertFalse(chevron.isHidden)
        XCTAssertTrue(window.makeFirstResponder(chevron))
        header.layoutSubtreeIfNeeded()
        XCTAssertFalse(chevron.isHidden)
        let library = try XCTUnwrap(find("sidebar.library", in: sidebar) as? NSButton)
        XCTAssertTrue(window.makeFirstResponder(library))
        header.layoutSubtreeIfNeeded()
        XCTAssertTrue(chevron.isHidden)
        var selectedSection: Int?
        sidebarController.onSelectLibrarySection = { selectedSection = $0 }
        sidebarController.setLibrarySections(sections, selected: 0)
        XCTAssertTrue(window.firstResponder === library, "Opening Library must not resign unrelated keyboard focus")
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(selected.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(findAccessibility("spaceHeader", in: sidebar)?.accessibilityLabel(), "Library")
        let history = try XCTUnwrap(find("library.section.history", in: sidebar) as? TabRowView)
        XCTAssertEqual(history.bounds.height, selected.bounds.height, accuracy: 0.5)
        let libraryList = try XCTUnwrap(find("sidebar.library.scroll", in: sidebar) as? NSScrollView)
        let downloads = try XCTUnwrap(firstRow(in: libraryList))
        XCTAssertEqual(downloads.identifier?.rawValue, "library.section.downloads")
        XCTAssertTrue(ringShowsWhole(downloads, in: libraryList, reach: reach), "the Library's first row's ring shows whole")
        XCTAssertTrue(history.accessibilityPerformPress())
        XCTAssertEqual(selectedSection, 1)
        sidebarController.setLibrarySections(sections, selected: 1)
        XCTAssertTrue(history === find("library.section.history", in: sidebar))
        XCTAssertTrue(history.isAccessibilitySelected())
        history.mouseEntered(with: try mouseEvent(in: window))
        XCTAssertFalse(history.closeAffordanceVisible)
        XCTAssertTrue(library.isAccessibilitySelected())
        let footer = try XCTUnwrap(findAccessibility("sidebarFooter", in: sidebar))
        XCTAssertFalse(footer.subviews.compactMap { $0 as? SpaceSwitchButton }.contains { $0.current })
        sidebarController.apply(seeded.controller.sidebarModel)
        XCTAssertTrue(selected.isHiddenOrHasHiddenAncestor, "Model refresh must keep Library visible")
        var toggled = false
        sidebarController.onToggleLibrary = { toggled = true }
        library.performClick(nil)
        XCTAssertTrue(toggled)
        sidebarController.setLibrarySections(nil, selected: nil)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(selected.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(library.isAccessibilitySelected())
        XCTAssertTrue(seeded.controller.session === originalSession)
        XCTAssertTrue(selected === find("tab.\(seeded.normalIDs[0].uuidString)", in: sidebar))

        // Tile Close releases its runtime while retaining the profile tile.
        try seeded.workspace.selectEssential(seeded.pinnedID, from: seeded.controller)
        weak var closedRuntime = seeded.controller.session.webView
        let tileSession = seeded.controller.session
        try seeded.workspace.closeTab(seeded.pinnedID)
        await UIReviewSnapshots.pump(4)
        XCTAssertNil(tileSession.webView)
        XCTAssertNil(closedRuntime)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-pinned-unloaded", appearance: .aqua))
        seeded.controller.session.progress = 0.6
        await UIReviewSnapshots.pump(4)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "page-card-progress", appearance: .aqua))
        seeded.controller.session.progress = 1
        await UIReviewSnapshots.pump(4)
        try seeded.workspace.selectTab(seeded.normalIDs[0])

        let before = Set(seeded.controller.sidebarModel.normal.map(\.id))
        _ = try seeded.workspace.newTab(from: seeded.controller)
        await UIReviewSnapshots.pump(3)
        window.contentView?.layoutSubtreeIfNeeded()
        let created = try XCTUnwrap(seeded.controller.sidebarModel.normal.map(\.id).first { !before.contains($0) })
        let empty = try XCTUnwrap(find("tab.\(created.uuidString)", in: window.contentView) as? TabRowView)
        // A blank New Tab's row has no icon, not even a placeholder; the empty slot keeps its title in line with the others.
        XCTAssertTrue(empty.leavesIconEmpty)
        func visible(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(visible) }
        XCTAssertFalse(visible(empty).contains { $0 is NSImageView || $0 is MonogramView }, "no mark in the empty slot")
        func titleX(_ row: NSView, _ title: String) -> CGFloat? {
            visible(row).first { ($0 as? NSButton)?.title == title }.map { row.convert($0.bounds, from: $0).minX }
        }
        let emptyItem = try XCTUnwrap(seeded.controller.sidebarModel.normal.first { $0.id == created })
        let idleItem = try XCTUnwrap(seeded.controller.sidebarModel.normal.first { $0.id == idleID })
        let other = try XCTUnwrap(find("tab.\(idleID.uuidString)", in: window.contentView) as? TabRowView)
        XCTAssertEqual(try XCTUnwrap(titleX(empty, emptyItem.title)), try XCTUnwrap(titleX(other, idleItem.title)), accuracy: 0.5,
                       "its title starts where the other rows' do")

        // The private shell has its own empty page and footer; no normal catalog rows.
        let privateWorkspace = BrowserWorkspace(
            mode: .privateBrowsing,
            sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url,
                    browsingContext: BrowsingContext(mode: .privateBrowsing),
                    rulesLoader: { _ in [] },
                    webViewFactory: { LocalBlankWebView(frame: .zero, configuration: $0) })
            },
            sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults)
        )
        privateWorkspaces.append(privateWorkspace)
        let privateController = try privateWorkspace.newWindow()
        privateController.resizeSidebar(to: 280)
        let privateWindow = try XCTUnwrap(privateController.window)
        privateWindow.setFrame(NSRect(x: -4400, y: -4400, width: 1100, height: 720), display: true)
        await UIReviewSnapshots.pump(4)
        XCTAssertTrue(privateController.sidebarModel.essentials.isEmpty)
        let privateFooter = try XCTUnwrap(findAccessibility("sidebarFooter", in: privateWindow.contentView))
        XCTAssertFalse(privateFooter.isHiddenOrHasHiddenAncestor)
        XCTAssertNotNil(find("sidebar.library", in: privateFooter))
        XCTAssertTrue(try XCTUnwrap(find("sidebar.create", in: privateFooter)).isHidden)
        XCTAssertTrue(privateFooter.subviews.compactMap { $0 as? SpaceSwitchButton }.isEmpty)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: privateWindow, name: "sidebar-private", appearance: .aqua))
    }

    private func mouseEvent(in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ))
    }

    /// How far the system focus ring draws past its mask, measured from AppKit's own drawing.
    private static func systemRingReach() throws -> CGFloat {
        let side = 40, scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side * scale, pixelsHigh: side * scale, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = NSSize(width: side, height: side)
        let mask = NSRect(x: 15, y: 15, width: 10, height: 10)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSFocusRingPlacement.only.set()
        NSBezierPath(rect: mask).fill()
        NSGraphicsContext.restoreGraphicsState()
        let rows = (0..<rep.pixelsHigh).filter { y in rep.colorAt(x: rep.pixelsWide / 2, y: y).map { $0.alphaComponent > 0.02 } ?? false }
        let top = try XCTUnwrap(rows.first, "the ring draws")
        return (CGFloat(side) - mask.maxY) - CGFloat(top) / CGFloat(scale)
    }

    /// The topmost row the list draws.
    private func firstRow(in list: NSScrollView) -> TabRowView? {
        func rows(_ view: NSView) -> [TabRowView] {
            view.isHidden ? [] : ((view as? TabRowView).map { [$0] } ?? view.subviews.flatMap(rows))
        }
        guard let document = list.documentView else { return nil }
        return rows(document).min { a, b in
            let ya = a.convert(a.bounds, to: list.contentView).minY, yb = b.convert(b.bounds, to: list.contentView).minY
            return list.contentView.isFlipped ? ya < yb : ya > yb
        }
    }

    /// Whether the row's focus ring, `reach` past its mask, lies inside the list's clip.
    private func ringShowsWhole(_ row: TabRowView, in list: NSScrollView, reach: CGFloat) -> Bool {
        let ring = row.convert(row.focusRingMaskBounds.insetBy(dx: -reach, dy: -reach), to: list.contentView)
        return list.contentView.bounds.insetBy(dx: -0.25, dy: -0.25).contains(ring)
    }

    private func findAccessibility(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == identifier { return root }
        for child in root.subviews {
            if let found = findAccessibility(identifier, in: child) { return found }
        }
        return nil
    }

    /// The row's muted second line as drawn, or nil when it shows none.
    private func secondLine(of row: TabRowView) -> String? {
        row.layoutSubtreeIfNeeded()
        guard let line = find("tab.secondLine", in: row) as? NSTextField,
              !line.isHidden, line.frame.height > 0, !line.stringValue.isEmpty else { return nil }
        return line.stringValue
    }

    /// The row's title button: its only button with text (close, reset and mute are glyphs).
    private func titleButton(of row: TabRowView) -> NSButton? {
        row.layoutSubtreeIfNeeded()
        return row.subviews.compactMap { $0 as? NSButton }.first { !$0.title.isEmpty }
    }

    /// The text the row's title button draws.
    private func drawnTitle(of row: TabRowView) -> String? { titleButton(of: row)?.title }

    /// The white level the row's title is drawn in, in the row's appearance.
    private func titleInk(of row: TabRowView) -> CGFloat? {
        let title = titleButton(of: row)
        var white: CGFloat?
        row.effectiveAppearance.performAsCurrentDrawingAppearance {
            white = title?.contentTintColor?.usingColorSpace(.genericGray)?.whiteComponent
        }
        return white
    }

    private func find(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.identifier?.rawValue == identifier { return root }
        for subview in root.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }

}
