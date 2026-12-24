// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest
@testable import RainMac

/// mac-sidebar-folders slice 1: folders in a session's sidebar, kept beside the session in a
/// file of their own, so no save, relaunch or older build loses or doubles a tab.
@MainActor
final class SidebarFoldersFlowTests: XCTestCase {
    private var held: [SpaceCatalog] = []
    private var workspaces: [BrowserWorkspace] = []
    private var suites: [String] = []
    private var seed: UIReviewSnapshots.Seed?
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        var catalogs = held
        held = []
        await UIReviewSnapshots.release(&catalogs)
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing)
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites = []
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    func testFoldersSurviveSavingRelaunchAndAnOlderBuildInBetween() async throws {
        let personal = BrowserProfile.personalID
        let library = LibrarySpaceCatalog(profiles: [BrowserProfile(id: personal, name: "Personal")], groups: [], appearances: [])
        let main = Session2SpaceRef.default(profileID: personal)
        let key = SpaceKey.persisted(main)
        let tabs = try (0..<6).map { try Session2Tab(id: UUID(), url: URL(string: "https://t\($0).example/")!) }
        let window = Session2Window(id: UUID(), frame: nil, space: main)
        let start = try SessionSnapshot2(windows: [window], spaces: [
            Session2SpaceState(space: main, tabs: tabs, pinnedTabs: [], selectedTabID: tabs[0].id, splits: []),
        ], essentials: [])
        let catalog = SpaceCatalog(library: library)
        held.append(catalog)
        try catalog.apply(start, library: library)
        let work = try catalog.makeFolder(in: key, title: "Work", holding: [tabs[1].id, tabs[2].id])
        let inner = try catalog.makeFolder(in: key, title: "Inner", at: .inside(work.id, nil), holding: [tabs[3].id])
        try catalog.setFolder(work.id, folded: true)
        let saved = try catalog.snapshot()
        XCTAssertEqual(saved.spaces.first?.tabs.map(\.id), tabs.map(\.id), "session.json lists every tab, flat, in the outline's order")
        XCTAssertTrue(saved.folders.spaces[main]?.hasFolders == true)

        // Saved and read back through the store: session.json and the folders file.
        let url = directory.appendingPathComponent("session.json")
        let foldersURL = URL(fileURLWithPath: url.path + ".folders")
        let store = SessionStoreOf<SessionSnapshot2>(fileURL: url)
        try await store.schedule(saved)
        try await store.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: foldersURL.path))
        let loaded = try await XCTUnwrapAsync(try await SessionStoreOf<SessionSnapshot2>(fileURL: url).load())
        XCTAssertEqual(loaded.folders, saved.folders)

        // A relaunch gets the folders back: titles, order, nesting and the folded state.
        let relaunched = SpaceCatalog(library: library)
        held.append(relaunched)
        try relaunched.apply(loaded, library: library)
        let space = try XCTUnwrap(relaunched.space(key))
        XCTAssertEqual(space.outline.folder(work.id)?.title, "Work")
        XCTAssertEqual(space.outline.folder(work.id)?.isFolded, true)
        XCTAssertEqual(space.outline.tabs(in: work.id), [tabs[1].id, tabs[2].id, tabs[3].id])
        XCTAssertEqual(space.outline.parent(ofTab: tabs[3].id), inner.id)

        // A rename alone, with no tab changed, is saved too.
        try relaunched.renameFolder(work.id, to: "Projects")
        let renamed = try relaunched.snapshot()
        XCTAssertNotEqual(renamed, loaded, "a folder-only change makes a new snapshot, so it is saved")
        try await store.schedule(renamed)
        try await store.flush()
        let reread = try await XCTUnwrapAsync(try await SessionStoreOf<SessionSnapshot2>(fileURL: url).load())
        XCTAssertEqual(reread.folders.spaces[main]?.folder(work.id)?.title, "Projects")

        // An older build in between: session.json reads as plain schema 2, every tab flat.
        // It closes a folder tab, opens a new one, and rewrites session.json alone.
        let older = try SessionSnapshot2.decoded(from: Data(contentsOf: url))
        XCTAssertEqual(older.spaces.first?.tabs.count, 6)
        let newcomer = try Session2Tab(id: UUID(), url: URL(string: "https://new.example/")!)
        let olderTabs = older.spaces[0].tabs.filter { $0.id != tabs[2].id } + [newcomer]
        let rewritten = try SessionSnapshot2(windows: older.windows, spaces: [
            Session2SpaceState(space: main, tabs: olderTabs, pinnedTabs: [], selectedTabID: tabs[0].id, splits: []),
        ], essentials: [])
        try rewritten.encodedData().write(to: url)
        let back = try await XCTUnwrapAsync(try await SessionStoreOf<SessionSnapshot2>(fileURL: url).load())
        let returned = SpaceCatalog(library: library)
        held.append(returned)
        try returned.apply(back, library: library)
        let after = try XCTUnwrap(returned.space(key))
        XCTAssertEqual(after.outline.tabs(in: work.id), [tabs[1].id, tabs[3].id], "the folders hold their surviving tabs")
        XCTAssertNil(after.outline.parent(ofTab: newcomer.id), "the older build's new tab is loose")
        XCTAssertEqual(after.tabs.map(\.id).sorted { $0.uuidString < $1.uuidString },
                       olderTabs.map(\.id).sorted { $0.uuidString < $1.uuidString }, "every tab, once")

        // An unreadable folders file, or a newer version's: every tab loose, nothing lost,
        // and a newer file kept aside rather than overwritten.
        try Data("not json".utf8).write(to: foldersURL)
        let unreadable = try await XCTUnwrapAsync(try await SessionStoreOf<SessionSnapshot2>(fileURL: url).load())
        XCTAssertTrue(unreadable.folders.isEmpty)
        let loose = SpaceCatalog(library: library)
        held.append(loose)
        try loose.apply(unreadable, library: library)
        XCTAssertFalse(try XCTUnwrap(loose.space(key)).outline.hasFolders)
        XCTAssertEqual(try XCTUnwrap(loose.space(key)).tabs.count, olderTabs.count)
        try Data(#"{"version": 9, "spaces": []}"#.utf8).write(to: foldersURL)
        let newer = try await XCTUnwrapAsync(try await SessionStoreOf<SessionSnapshot2>(fileURL: url).load())
        XCTAssertTrue(newer.folders.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".folders-newer"))
    }

    func testFolderRowsFoldKeepTheSelectedTabInSightAndClearKeepsTheirTabs() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        await UIReviewSnapshots.pump(4)
        let window = try XCTUnwrap(seeded.controller.window)
        let controller = seeded.controller
        let ids = seeded.normalIDs

        // New Folder with two tabs, named in place.
        let made = try XCTUnwrap(try seeded.workspace.performFolderCommand(.newFolder(holding: [ids[1], ids[2]], inside: nil), from: controller))
        try seeded.workspace.performFolderCommand(.rename(made.id, "Work"), from: controller)
        await UIReviewSnapshots.pump(4)
        window.contentView?.layoutSubtreeIfNeeded()
        let heading = try XCTUnwrap(find("folder.\(made.id.uuidString)", in: window.contentView) as? TabRowView)
        XCTAssertEqual(heading.accessibilityLabel(), "Work, folder, 2 tabs")
        XCTAssertTrue(heading.isAccessibilityExpanded())
        let inside = try XCTUnwrap(find("tab.\(ids[1].uuidString)", in: window.contentView) as? TabRowView)
        XCTAssertEqual(inside.indent, SidebarViewController.folderIndent)
        let loose = try XCTUnwrap(find("tab.\(ids[3].uuidString)", in: window.contentView) as? TabRowView)
        XCTAssertEqual(loose.indent, 0)
        XCTAssertFalse(heading.closeAffordanceVisible)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-folder-open", appearance: .aqua))
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-folder-open-dark", appearance: .darkAqua))

        // Folded with its second tab selected: that tab stays in sight, one level in; the
        // other is hidden; the heading counts both.
        try seeded.workspace.selectTab(ids[2])
        heading.onSelect?()
        await UIReviewSnapshots.pump(6)
        window.contentView?.layoutSubtreeIfNeeded()
        let lines = controller.sidebarModel.folderLines
        XCTAssertTrue(lines.contains(.tab(ids[2], depth: 1)), "\(lines)")
        XCTAssertFalse(lines.contains(.tab(ids[1], depth: 1)))
        XCTAssertFalse(heading.isAccessibilityExpanded())
        XCTAssertEqual(seeded.workspace.catalogForTesting.space(try XCTUnwrap(controller.spaceKey))?.selectedTabID, ids[2], "folding never changes the selection")
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-folder-folded", appearance: .aqua))
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-folder-folded-dark", appearance: .darkAqua))

        // The tab menu offers the folder commands.
        let sidebar = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        let item = try XCTUnwrap(controller.sidebarModel.normal.first { $0.id == ids[3] })
        let titles = sidebar.menu(for: item, section: .normal).items.map(\.title)
        XCTAssertTrue(titles.contains("New Folder with This Tab") && titles.contains("Move to Folder"), "\(titles)")

        // Clear closes loose tabs and keeps the folder's.
        try seeded.workspace.closeUnpinned(in: controller)
        await UIReviewSnapshots.pump(4)
        let key = try XCTUnwrap(controller.spaceKey)
        let left = Set(seeded.workspace.catalogForTesting.space(key)?.tabs.map(\.id) ?? [])
        XCTAssertEqual(left, [ids[1], ids[2]])

        // Deleting the folder keeps its tabs in its place.
        try seeded.workspace.performFolderCommand(.delete(made.id, closingTabs: false), from: controller)
        let space = try XCTUnwrap(seeded.workspace.catalogForTesting.space(key))
        XCTAssertFalse(space.outline.hasFolders)
        XCTAssertEqual(Set(space.tabs.map(\.id)), [ids[1], ids[2]])
        XCTAssertTrue(controller.sidebarModel.folderLines.isEmpty)
    }

    /// Slice 3 (F9–F11): drag to reorder, into, out of and between folders; the keys on
    /// rows and headings; the Tab menu's folder group as the command palette finds it.
    func testDragKeysAndTheTabMenuMoveTabsAndFolders() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        let window = try XCTUnwrap(seeded.controller.window)
        let controller = seeded.controller
        let workspace = seeded.workspace
        let ids = seeded.normalIDs
        let key = try XCTUnwrap(controller.spaceKey)
        let sidebar = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        let backdrop = try XCTUnwrap(sidebar.view as? SidebarBackdrop)
        func space() throws -> SpaceState { try XCTUnwrap(workspace.catalogForTesting.space(key)) }
        func folded(_ id: UUID) -> Bool? { workspace.catalogForTesting.space(key)?.outline.folder(id)?.isFolded }
        func settle() async {
            await UIReviewSnapshots.pump(4)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func row(_ identifier: String) throws -> TabRowView { try XCTUnwrap(find(identifier, in: window.contentView) as? TabRowView) }
        /// A point `down` of the way from a row's top, `x` from its left (else its middle).
        func point(on view: NSView, down: CGFloat, x: CGFloat? = nil) -> NSPoint {
            let y = view.isFlipped ? view.bounds.height * down : view.bounds.height * (1 - down)
            return view.convert(NSPoint(x: x ?? view.bounds.midX, y: y), to: backdrop)
        }
        func drop(_ id: UUID, at point: NSPoint) -> Bool { backdrop.tabOperation?(id, point, true) == true }
        await settle()
        let selected = try space().selectedTabID

        // Reordering a session without folders: the mark shows, and goes with the drop.
        let first = try row("tab.\(ids[0].uuidString)")
        XCTAssertEqual(backdrop.tabOperation?(ids[4], point(on: first, down: 0.2), false), true)
        let mark = try XCTUnwrap(firstView(SidebarDropMark.self, in: window.contentView))
        XCTAssertFalse(mark.isHidden)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-drop-mark", appearance: .aqua))
        XCTAssertTrue(drop(ids[4], at: point(on: first, down: 0.2)))
        XCTAssertTrue(mark.isHidden)
        XCTAssertEqual(try space().tabs.map(\.id), [ids[4], ids[0], ids[1], ids[2], ids[3]])
        XCTAssertFalse(try space().outline.hasFolders, "the loose outline used for the move is dropped")
        XCTAssertFalse(drop(UUID(), at: point(on: first, down: 0.2)), "a tab from elsewhere isn't taken")

        // A split dragged by one member goes whole.
        controller.splitSideBySide(nil)
        let pair = try XCTUnwrap(try space().splits.first?.tabIDs)
        XCTAssertEqual(pair.count, 2)
        XCTAssertTrue(drop(pair[1], at: point(on: try row("tab.\(ids[4].uuidString)"), down: 0.2)))
        let order = try space().tabs.map(\.id)
        XCTAssertEqual(Array(order.prefix(2)), pair, "partners stay together, in order")
        controller.unsplit(nil)
        await settle()
        XCTAssertTrue(drop(ids[4], at: point(on: try row("tab.\(order[0].uuidString)"), down: 0.2)))
        XCTAssertEqual(try space().tabs.map(\.id), [ids[4], ids[0], ids[1], ids[2], ids[3]])

        // Over a folded folder its heading lights, and held there for 0.7 s it opens. Then an
        // open folder takes the tab first.
        let work = try XCTUnwrap(try workspace.performFolderCommand(.newFolder(holding: [ids[1], ids[2]], inside: nil), from: controller))
        try workspace.performFolderCommand(.rename(work.id, "Work"), from: controller)
        try workspace.performFolderCommand(.setFolded(work.id, true), from: controller)
        await settle()
        let heading = try row("folder.\(work.id.uuidString)")
        // As in a real drag, the rows hold their model while it lasts.
        let dragged = try row("tab.\(ids[0].uuidString)")
        dragged.onDragState?(true)
        XCTAssertEqual(backdrop.tabOperation?(ids[0], point(on: heading, down: 0.8), false), true)
        XCTAssertTrue(heading.isDropTarget)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-drop-into-folder", appearance: .darkAqua))
        for _ in 0..<40 where folded(work.id) == true { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(folded(work.id), false, "held over, a folded folder opens")
        XCTAssertTrue(heading.isAccessibilityExpanded(), "its rows show while the drag goes on")
        dragged.onDragState?(false)
        await settle()
        XCTAssertTrue(drop(ids[0], at: point(on: heading, down: 0.8)))
        XCTAssertFalse(heading.isDropTarget)
        XCTAssertEqual(try space().outline.tabs(in: work.id), [ids[0], ids[1], ids[2]])
        XCTAssertEqual(try space().selectedTabID, selected, "a drop never changes the selection")

        // Out of a folder by moving left, under its last row: the mark steps out a level.
        await settle()
        let lastInWork = point(on: try row("tab.\(ids[2].uuidString)"), down: 0.8, x: 2)
        XCTAssertEqual(backdrop.tabOperation?(ids[1], lastInWork, false), true)
        UIReviewSnapshots.assertWritten(try UIReviewSnapshots.render(window: window, name: "sidebar-drop-out-of-folder", appearance: .aqua))
        XCTAssertTrue(drop(ids[1], at: lastInWork))
        XCTAssertNil(try space().outline.parent(ofTab: ids[1]))
        XCTAssertEqual(try space().tabs.map(\.id), [ids[4], ids[0], ids[2], ids[1], ids[3]])

        // A folder by its heading: never into itself; below every row, last at the top.
        let inner = try XCTUnwrap(try workspace.performFolderCommand(.newFolder(holding: [ids[2]], inside: work.id), from: controller))
        await settle()
        XCTAssertEqual(backdrop.folderOperation?(work.id, point(on: try row("folder.\(inner.id.uuidString)"), down: 0.8), false), false)
        XCTAssertTrue(mark.isHidden)
        let newTab = try XCTUnwrap(firstView(NewTabRowView.self, in: window.contentView))
        XCTAssertEqual(backdrop.folderOperation?(inner.id, point(on: newTab, down: 0.5), true), true)
        XCTAssertEqual(try space().outline.depth(of: inner.id), 1)
        XCTAssertEqual(try space().tabs.map(\.id).last, ids[2])

        // Keys: ← folds a focused heading and → opens it; ↓ goes to its first tab and selects
        // it; ← from that tab returns to the heading; Return renames.
        await settle()
        let workRow = try row("folder.\(work.id.uuidString)")
        window.makeFirstResponder(workRow)
        workRow.keyDown(with: try keyEvent(123, window))
        XCTAssertEqual(folded(work.id), true)
        workRow.keyDown(with: try keyEvent(124, window))
        XCTAssertEqual(folded(work.id), false)
        await settle()
        workRow.keyDown(with: try keyEvent(125, window))
        let tabRow = try row("tab.\(ids[0].uuidString)")
        XCTAssertTrue(window.firstResponder === tabRow)
        XCTAssertEqual(try space().selectedTabID, ids[0])
        XCTAssertTrue((tabRow.accessibilityValue() as? String)?.contains("in Work") == true)
        tabRow.keyDown(with: try keyEvent(123, window))
        XCTAssertTrue(window.firstResponder === workRow)
        workRow.keyDown(with: try keyEvent(36, window))
        XCTAssertNotNil(firstView(NSTextField.self, in: workRow) { $0.isEditable }, "Return renames in place")
        window.makeFirstResponder(nil)

        // The Tab menu's folder group, found and run by the command palette.
        let commands = PaletteCommands(menu: NSApp.mainMenu, for: controller, excluding: [])
        let titles = commands.commands.map(\.title)
        XCTAssertTrue(["New Folder", "New Folder with This Tab", "Remove Tab from Folder", "Fold All Folders"].allSatisfy(titles.contains), "\(titles)")
        XCTAssertFalse(titles.contains("Open All Folders"), "nothing is folded")
        XCTAssertTrue(titles.contains("Move Tab to Folder ▸ New Folder"), "the palette fills the folder menu for its own window")
        commands.run(try XCTUnwrap(commands.commands.first { $0.title == "Fold All Folders" }).id)
        XCTAssertTrue(try space().outline.folders.allSatisfy(\.isFolded))
        let into = NSMenu()
        controller.populateMoveToFolderMenu(into)
        XCTAssertEqual(into.items.map { $0.representedObject as? UUID }, [inner.id], "every folder but the tab's own")

        // A private window reorders its tabs too, and takes no folder.
        let suite = "rain.folders.private.\(UUID().uuidString)"
        suites.append(suite)
        let privateWorkspace = BrowserWorkspace(
            mode: .privateBrowsing,
            sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .privateBrowsing), rulesLoader: { _ in [] })
            },
            spaceLibrary: LibrarySpaceCatalog(profiles: [BrowserProfile(id: UUID(), name: "Private Folders")], groups: [], appearances: []),
            sidebarWidths: SidebarWidthStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        )
        workspaces.append(privateWorkspace)
        let privateWindow = try privateWorkspace.newWindow()
        _ = try privateWorkspace.newTab(from: privateWindow)
        let privateKey = try XCTUnwrap(privateWindow.spaceKey)
        let privateTabs = try XCTUnwrap(privateWorkspace.catalogForTesting.space(privateKey)?.tabs.map(\.id))
        XCTAssertEqual(privateTabs.count, 2)
        try privateWorkspace.performFolderCommand(.move(.tab(privateTabs[1]), to: .top(last: false)), from: privateWindow)
        XCTAssertEqual(privateWorkspace.catalogForTesting.space(privateKey)?.tabs.map(\.id), privateTabs.reversed())
        try privateWorkspace.performFolderCommand(.movePicked(privateTabs, to: .top(last: false)), from: privateWindow)
        XCTAssertEqual(privateWorkspace.catalogForTesting.space(privateKey)?.tabs.map(\.id), privateTabs, "picked tabs too")
        XCTAssertThrowsError(try privateWorkspace.performFolderCommand(.newFolder(holding: [], inside: nil), from: privateWindow))
    }

    /// Slice 4: picked tabs (⌘-click) drag together, in their order, and the Tab menu's
    /// folder commands act on all of them.
    func testPickedTabsDragAndFileTogether() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        seed = seeded
        let window = try XCTUnwrap(seeded.controller.window)
        let controller = seeded.controller
        let workspace = seeded.workspace
        let ids = seeded.normalIDs
        let key = try XCTUnwrap(controller.spaceKey)
        let sidebar = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        let backdrop = try XCTUnwrap(sidebar.view as? SidebarBackdrop)
        func space() throws -> SpaceState { try XCTUnwrap(workspace.catalogForTesting.space(key)) }
        func settle() async {
            await UIReviewSnapshots.pump(4)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func row(_ identifier: String) throws -> TabRowView { try XCTUnwrap(find(identifier, in: window.contentView) as? TabRowView) }
        func point(on view: NSView, down: CGFloat) -> NSPoint {
            let y = view.isFlipped ? view.bounds.height * down : view.bounds.height * (1 - down)
            return view.convert(NSPoint(x: view.bounds.midX, y: y), to: backdrop)
        }
        // These call the sidebar's drop handler directly, as AppKit's drag would.
        // Without folders: two picked tabs (⌘-click also picks the current tab, so it's
        // ⌘-clicked off again) dragged before the first go there in their order.
        await settle()
        for id in [ids[2], ids[4], ids[0]] { sidebar.selectRow(id, modifiers: .command) }
        XCTAssertEqual(backdrop.tabOperation?(ids[4], point(on: try row("tab.\(ids[0].uuidString)"), down: 0.2), true), true)
        XCTAssertEqual(try space().tabs.map(\.id), [ids[2], ids[4], ids[0], ids[1], ids[3]])
        XCTAssertFalse(try space().outline.hasFolders)
        sidebar.selectRow(ids[0], modifiers: [])
        XCTAssertTrue(sidebar.selectedTabIDs.isEmpty, "a plain click ends the pick")

        let work = try XCTUnwrap(try workspace.performFolderCommand(.newFolder(holding: [], inside: nil), from: controller))
        await settle()

        // Pick the second and fourth tabs.
        for id in [ids[1], ids[3], ids[0]] { sidebar.selectRow(id, modifiers: .command) }
        XCTAssertEqual(sidebar.selectedTabIDs, [ids[1], ids[3]])
        XCTAssertEqual(try row("tab.\(ids[3].uuidString)").dragCount?(), 2, "the drag image counts them")

        // Over the other picked row nothing moves; onto the folder, both go in, in order.
        XCTAssertEqual(backdrop.tabOperation?(ids[3], point(on: try row("tab.\(ids[1].uuidString)"), down: 0.5), false), false)
        XCTAssertEqual(backdrop.tabOperation?(ids[3], point(on: try row("folder.\(work.id.uuidString)"), down: 0.8), true), true)
        XCTAssertEqual(try space().outline.tabs(in: work.id), [ids[1], ids[3]])
        XCTAssertEqual(try space().selectedTabID, ids[0])

        // Folding the folder unpicks the tabs it hides, so nothing moves unseen.
        try workspace.performFolderCommand(.setFolded(work.id, true), from: controller)
        await settle()
        XCTAssertTrue(sidebar.selectedTabIDs.isEmpty)
        try workspace.performFolderCommand(.setFolded(work.id, false), from: controller)
        await settle()
        for id in [ids[1], ids[3], ids[0]] { sidebar.selectRow(id, modifiers: .command) }
        XCTAssertEqual(controller.folderMenuTabCount, 2)

        // The Tab menu: a new folder with both, then both out of it again.
        let newFolder = NSMenuItem(title: "", action: #selector(BrowserWindowController.newFolderWithTab(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateMenuItem(newFolder))
        XCTAssertEqual(newFolder.title, "New Folder with 2 Tabs")
        controller.newFolderWithTab(newFolder)
        let inner = try XCTUnwrap(try space().outline.parent(ofTab: ids[1]))
        XCTAssertNotEqual(inner, work.id)
        XCTAssertEqual(try space().outline.tabs(in: inner), [ids[1], ids[3]])
        let remove = NSMenuItem(title: "", action: #selector(BrowserWindowController.removeTabFromFolder(_:)), keyEquivalent: "")
        XCTAssertTrue(controller.validateMenuItem(remove))
        XCTAssertEqual(remove.title, "Remove 2 Tabs from Folder")
        controller.removeTabFromFolder(remove)
        XCTAssertEqual(try space().outline.parent(ofTab: ids[1]), work.id, "one level up, into the folder around them")
        XCTAssertEqual(try space().outline.tabs(in: work.id), [ids[1], ids[3]], "in their order")

        // Move 2 Tabs to Folder puts both back, in order; with the pick ended, the titles are
        // singular again.
        let into = NSMenuItem(title: "", action: #selector(BrowserWindowController.moveTabToFolder(_:)), keyEquivalent: "")
        into.representedObject = inner
        XCTAssertTrue(controller.validateMenuItem(into))
        controller.moveTabToFolder(into)
        XCTAssertEqual(try space().outline.tabs(in: inner), [ids[1], ids[3]])
        sidebar.selectRow(ids[0], modifiers: [])
        XCTAssertTrue(controller.validateMenuItem(newFolder))
        XCTAssertEqual(newFolder.title, "New Folder with This Tab")
    }

    private func keyEvent(_ code: UInt16, _ window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
    }

    private func firstView<T: NSView>(_ type: T.Type, in view: NSView?, where test: (T) -> Bool = { _ in true }) -> T? {
        guard let view else { return nil }
        if let match = view as? T, test(match) { return match }
        for child in view.subviews { if let found = firstView(type, in: child, where: test) { return found } }
        return nil
    }

    private func find(_ identifier: String, in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view.identifier?.rawValue == identifier { return view }
        for child in view.subviews { if let found = find(identifier, in: child) { return found } }
        return nil
    }

    private func XCTUnwrapAsync<T>(_ value: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        let resolved = try await value()
        return try XCTUnwrap(resolved, file: file, line: line)
    }
}
