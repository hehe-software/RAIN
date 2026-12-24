// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// One window per space. Loads stay inside a `WKWebView` subclass so `.invalid` fixtures never hit the network.
@MainActor
final class BrowserWorkspaceTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private final class ScriptedWebView: WKWebView {
        var scriptedURL: URL?
        var scriptedTitle: String?
        override var url: URL? { scriptedURL ?? super.url }
        override var title: String? { scriptedTitle ?? super.title }
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private final class ScriptedViews {
        var byID: [UUID: ScriptedWebView] = [:]
    }

    private final class IDList {
        var ids: [UUID] = []
    }

    private final class LoadLog {
        var urls: [UUID: [URL]] = [:]
    }

    private final class RecordingWebView: WKWebView {
        var scriptedURL: URL?
        var scriptedTitle: String?
        var onLoad: ((URL) -> Void)?
        override var url: URL? { scriptedURL ?? super.url }
        override var title: String? { scriptedTitle ?? super.title }
        override func load(_ request: URLRequest) -> WKNavigation? {
            if let url = request.url { onLoad?(url) }
            return nil
        }
    }

    private var shellSeed: UIReviewSnapshots.Seed?
    private var workspace: BrowserWorkspace?
    private var extras: [BrowserWorkspace] = []
    private var stores: [UUID] = []
    private var savedTabbing = false
    private var roots: [URL] = []
    /// Non-personal profiles a test made real website data stores for.
    private var createdStores: [UUID] = []

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        workspace = makeWorkspace()
    }

    override func tearDown() async throws {
        let prepared = UIReviewSnapshots.prepareClose(&shellSeed)
        await UIReviewSnapshots.finishClose(prepared)
        var closing: [BrowserWorkspace] = []
        if let workspace {
            closing.append(workspace)
        }
        closing.append(contentsOf: extras)
        extras = []
        self.workspace = nil
        let named = stores
        stores = []
        let created = createdStores
        createdStores = []
        await UIReviewSnapshots.release(&closing, removing: named + created)
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        for root in roots {
            try? FileManager.default.removeItem(at: root)
        }
        roots = []
    }

    /// Everyday menu flow: order, retained pins, reopen, isolated pasteboard and tab-only inspection.
    func testEverydayTabMenusKeepOrderAndRetainPins() async throws {
        executionTimeAllowance = 30
        let ws = try owned()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let pin = UUID()
        let ids = (0..<4).map { _ in UUID() }
        let urls = (0..<4).map { fixture($0) }
        try ws.restore(snapshot: try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [try spaceState(space: personal, tabs: Array(zip(ids, urls)),
                                    pinned: [(pin, fixture(4), fixture(4))], selected: ids[1])],
            essentials: []
        ))
        let controller = try XCTUnwrap(ws.controllers.first)
        let settings = BrowserDevelopSettings.shared
        let priorInspection = settings.allowInspection
        let priorDevelopMenu = settings.showMenu
        defer {
            settings.allowInspection = priorInspection
            settings.showMenu = priorDevelopMenu
        }
        settings.showMenu = true
        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        XCTAssertNotNil(mainMenu.items.first { $0.identifier?.rawValue == "developMenu" })
        var shortcuts: [String: String] = [:]
        var conflicts: [String] = []
        func walk(_ menu: NSMenu) {
            for item in menu.items {
                if !item.keyEquivalent.isEmpty {
                    let modifiers = item.keyEquivalentModifierMask.intersection([.command, .option, .shift, .control])
                    let key = "\(item.keyEquivalent.lowercased()):\(modifiers.rawValue)"
                    if let previous = shortcuts.updateValue(item.title, forKey: key) {
                        conflicts.append("\(previous) / \(item.title)")
                    }
                }
                if let submenu = item.submenu { walk(submenu) }
            }
        }
        walk(mainMenu)
        XCTAssertTrue(conflicts.isEmpty, "Duplicate menu shortcuts: \(conflicts)")
        let spelling = try XCTUnwrap(
            mainMenu.item(withTitle: "Edit")?.submenu?.item(withTitle: "Spelling and Grammar")?.submenu
        )
        XCTAssertNotNil(spelling.items.first { $0.action == #selector(NSTextView.checkSpelling(_:)) })
        settings.allowInspection = false
        let originalView = try XCTUnwrap(controller.session.webView)
        XCTAssertFalse(originalView.isInspectable)
        // An unadopted BrowserSession is the same ownership boundary as a link preview.
        let preview = BrowserSession(browsingContext: BrowsingContext(mode: .privateBrowsing),
                                     rulesLoader: { _ in [] },
                                     webViewFactory: { QuietWebView(frame: .zero, configuration: $0) })
        preview.activate()
        defer { preview.close() }
        settings.allowInspection = true
        XCTAssertTrue(originalView.isInspectable)
        XCTAssertFalse(try XCTUnwrap(preview.webView).isInspectable)

        try ws.perform(.duplicate, on: ids[1], in: controller)
        let duplicateID = controller.session.id
        XCTAssertFalse(ids.contains(duplicateID))
        XCTAssertEqual(controller.session.committedURL, urls[1])
        XCTAssertEqual(try ws.captureSnapshot().spaces.first?.tabs.map(\.id),
                       [ids[0], ids[1], duplicateID, ids[2], ids[3]])
        let duplicateView = try XCTUnwrap(controller.session.webView)
        XCTAssertTrue(duplicateView.isInspectable)
        settings.allowInspection = false
        XCTAssertFalse(originalView.isInspectable)
        XCTAssertFalse(duplicateView.isInspectable)

        let board = NSPasteboard(name: NSPasteboard.Name("RainEverydayMenus-\(UUID().uuidString)"))
        ws.tabLinkPasteboard = { board }
        defer { board.clearContents() }
        try ws.perform(.copyLink, on: duplicateID, in: controller)
        XCTAssertEqual(board.string(forType: .string), urls[1].absoluteString)
        XCTAssertEqual(board.string(forType: .URL), urls[1].absoluteString)

        try ws.perform(.closeBelow, on: ids[0], in: controller)
        var snapshot = try ws.captureSnapshot()
        XCTAssertEqual(snapshot.spaces.first?.tabs.map(\.id), [ids[0]])
        XCTAssertEqual(snapshot.spaces.first?.pinnedTabs.map(\.id), [pin])
        _ = try ws.reopenClosedTab()
        XCTAssertEqual(controller.session.committedURL, urls[3])
        let reopened = controller.session.id
        try ws.perform(.closeOthers, on: ids[0], in: controller)
        snapshot = try ws.captureSnapshot()
        XCTAssertEqual(snapshot.spaces.first?.tabs.map(\.id), [ids[0]])
        XCTAssertEqual(snapshot.spaces.first?.pinnedTabs.map(\.id), [pin])
        XCTAssertNil(ws.sessionForTabID(reopened))
        _ = try ws.reopenClosedTab()
        XCTAssertEqual(controller.session.committedURL, urls[3])

        // Regression: closing P first used to reactivate it when N closed next.
        let normalToClose = controller.session.id
        try ws.selectTab(pin)
        let pinSession = try XCTUnwrap(ws.sessionForTabID(pin))
        XCTAssertNotNil(pinSession.runtime)
        try ws.selectTab(normalToClose)
        try ws.closeTab(pin)
        let presentations = controller.sidebarPresentationCount
        let closeSelection = NSMenuItem(title: "Close Tab",
                                        action: #selector(BrowserWindowController.performTabCommand(_:)),
                                        keyEquivalent: "")
        closeSelection.identifier = NSUserInterfaceItemIdentifier(TabCommand.close.rawValue)
        closeSelection.representedObject = [normalToClose]
        controller.performTabCommand(closeSelection)
        XCTAssertNil(pinSession.runtime)
        XCTAssertNil(ws.sessionForTabID(normalToClose))
        XCTAssertEqual(controller.session.id, ids[0])
        XCTAssertEqual(controller.sidebarPresentationCount, presentations + 1)
        XCTAssertEqual(try ws.captureSnapshot().spaces.first?.selectedTabID, ids[0])

        let privateWorkspace = track(makeWorkspace(mode: .privateBrowsing, forcedURL: fixture(6)))
        let privateWindow = try privateWorkspace.newWindow()
        let privateSource = privateWindow.session
        let privateStore = try XCTUnwrap(privateSource.webView).configuration.websiteDataStore
        try privateWorkspace.perform(.duplicate, on: privateSource.id, in: privateWindow)
        XCTAssertNotEqual(privateWindow.session.id, privateSource.id)
        XCTAssertTrue(privateWindow.session.isPrivate)
        XCTAssertTrue(privateWindow.session.browsingContext === privateSource.browsingContext)
        XCTAssertTrue(try XCTUnwrap(privateWindow.session.webView).configuration.websiteDataStore === privateStore)
        XCTAssertFalse(privateStore.isPersistent)

        // Restore dormant tabs to reach capacity without constructing 256 web views.
        let cappedWorkspace = track(makeWorkspace())
        let filled = try manyTabs(SessionSnapshot2.maximumTabCount, selectedURL: fixture(7))
        try cappedWorkspace.restore(snapshot: try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [try spaceState(space: personal, tabs: filled.tabs, selected: filled.selected)],
            essentials: []
        ))
        let cappedWindow = try XCTUnwrap(cappedWorkspace.controllers.first)
        let beforeRefusal = try cappedWorkspace.captureSnapshot()
        XCTAssertThrowsError(try cappedWorkspace.perform(.duplicate, on: filled.selected, in: cappedWindow)) {
            XCTAssertEqual($0 as? SpaceCatalogError, .tooManyTabs)
        }
        XCTAssertEqual(cappedWindow.session.id, filled.selected)
        XCTAssertEqual(try cappedWorkspace.captureSnapshot(), beforeRefusal)
    }

    func testRestoreActivatesOnlyTheSelectedTab() async throws {
        let readingID = UUID()
        let laterID = UUID()
        let essentialID = UUID()
        let hiddenEssentialID = UUID()
        let spaceSelectedID = UUID()
        let unselectedID = UUID()
        let pinID = UUID()
        let readingSelectedID = UUID()
        let readingOtherID = UUID()
        let unshownTabID = UUID()
        let built = IDList()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let reading = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: readingID)
        let later = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: laterID)
        // Restored, unloaded tabs take their last title from history.
        let titles = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { _, _, _, _ in },
                updateTitle: { _, _, _ in },
                history: { _, _, _ in [] },
                clearHistory: { _ in },
                historyTitles: { urls, _ in Dictionary(urls.map { ($0, "Remembered \($0.path)") }, uniquingKeysWith: { first, _ in first }) }
            )
        }
        await titles.start()
        workspace?.closeAll(recordClosedTabs: false)
        workspace = makeWorkspace(
            groups: [
                BrowserTabGroup(id: readingID, profileID: BrowserProfile.personalID, name: "Reading"),
                BrowserTabGroup(id: laterID, profileID: BrowserProfile.personalID, name: "Later"),
            ],
            libraryController: titles,
            constructed: { built.ids.append($0) }
        )
        let ws = try owned()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: personal, selectedEssentialID: essentialID),
                Session2Window(id: UUID(), frame: nil, space: reading),
            ],
            spaces: [
                try spaceState(
                    space: personal,
                    tabs: [(spaceSelectedID, fixture(0)), (unselectedID, fixture(1))],
                    pinned: [(pinID, fixture(2), fixture(3))],
                    selected: spaceSelectedID
                ),
                try spaceState(
                    space: reading,
                    tabs: [(readingSelectedID, fixture(4)), (readingOtherID, fixture(5))],
                    selected: readingSelectedID
                ),
                try spaceState(space: later, tabs: [(unshownTabID, fixture(6))], selected: unshownTabID),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: BrowserProfile.personalID,
                    essentials: [
                        try Session2Essential(id: essentialID, pinnedURL: fixture(7), url: fixture(8)),
                        try Session2Essential(id: hiddenEssentialID, pinnedURL: fixture(9), url: fixture(10)),
                    ]
                ),
            ]
        )
        try ws.restore(snapshot: snapshot)
        let constructed = built.ids
        XCTAssertEqual(ws.controllers.count, 2)
        XCTAssertEqual(constructed, [essentialID, readingSelectedID])
        let skipped = [spaceSelectedID, unselectedID, pinID, readingOtherID, unshownTabID, hiddenEssentialID]
        XCTAssertTrue(skipped.allSatisfy { !constructed.contains($0) })
        await pump(6)
        XCTAssertEqual(built.ids, constructed)
        await ws.applyRestoredTitles()
        let personalRows = try XCTUnwrap(ws.controllers.first { $0.spaceKey == .persisted(personal) }).sidebarModel.normal
        XCTAssertEqual(personalRows.first { $0.id == unselectedID }?.title.hasPrefix("Remembered /"), true)
        XCTAssertEqual(built.ids, constructed, "titles must not load any tab")
    }

    func testReopenClosedTabReturnsToItsOriginSpace() async throws {
        let groupID = UUID()
        replaceWorkspace(namedGroup: groupID)
        let ws = try owned()
        let origin = try ws.newWindow()
        let other = try ws.newWindow()
        let originSpace = try XCTUnwrap(origin.spaceKey)
        let otherSpace = try XCTUnwrap(other.spaceKey)
        XCTAssertNotEqual(originSpace, otherSpace)
        let keptID = origin.session.id
        let reopened = try ws.newTab(from: origin)
        XCTAssertTrue(reopened === origin)
        let closedID = origin.session.id
        XCTAssertNotEqual(closedID, keptID)

        origin.session.replaceCommittedURL(URL(string: "https://closed.example/path"))
        try ws.closeTab(closedID)
        let recent = ws.recentlyClosed(in: originSpace)
        XCTAssertEqual(recent.map(\.id), [closedID])
        XCTAssertEqual(ws.recentlyClosed(in: originSpace), recent)
        XCTAssertTrue(ws.recentlyClosed(in: otherSpace).isEmpty)
        XCTAssertEqual(ws.controllers.count, 2)
        XCTAssertEqual(origin.session.id, keptID)
        XCTAssertEqual(origin.spaceKey, originSpace)
        XCTAssertTrue(ws.canReopenClosedTab)
        let revived = try XCTUnwrap(try ws.reopenClosedTab())
        XCTAssertTrue(revived === origin)
        XCTAssertEqual(revived.session.id, closedID)
        XCTAssertEqual(revived.spaceKey, originSpace)
        XCTAssertTrue(ws.recentlyClosed(in: originSpace).isEmpty)
        XCTAssertEqual(other.spaceKey, otherSpace)

        origin.window?.performClose(nil)
        await pump(4)
        XCTAssertEqual(ws.controllers.count, 1)
        XCTAssertTrue(ws.controllers.first === other)
        XCTAssertTrue(ws.canReopenClosedTab)
        let returned = try XCTUnwrap(try ws.reopenClosedTab())
        XCTAssertFalse(returned === other)
        XCTAssertEqual(returned.session.id, closedID)
        XCTAssertEqual(returned.spaceKey, originSpace)
        XCTAssertEqual(other.spaceKey, otherSpace)
        XCTAssertEqual(ws.controllers.count, 2)

        try ws.closeTab(closedID)
        XCTAssertEqual(returned.spaceKey, originSpace)
        XCTAssertFalse(returned.showsCatalogTab)
        XCTAssertTrue(returned.spaceTabRows.isEmpty)
        XCTAssertNotNil(returned.session.runtime)
        let empty = try ws.captureSnapshot()
        let ref = try XCTUnwrap(empty.windows.first { $0.id == returned.windowID }?.space)
        XCTAssertFalse(empty.spaces.contains { $0.space == ref })
        XCTAssertEqual(try ws.reopenClosedTab()?.session.id, closedID)

        do {

        let ws = track(makeWorkspace())
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let originalURL = URL(string: "https://closed.example.invalid/page")!
        let filled = try manyTabs(SessionSnapshot2.maximumTabCount, selectedURL: originalURL)
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [try spaceState(space: personal, tabs: filled.tabs, selected: filled.selected)],
            essentials: []
        )
        try ws.restore(snapshot: snapshot)
        let window = try XCTUnwrap(ws.controllers.first)
        try ws.closeTab(filled.selected)
        XCTAssertTrue(ws.canReopenClosedTab)
        let filler = try ws.newTab(from: window)
        var capped: SpaceCatalogError?
        do {
            _ = try ws.reopenClosedTab()
        } catch let error as SpaceCatalogError {
            capped = error
        }
        XCTAssertEqual(capped, .tooManyTabs)
        XCTAssertTrue(ws.canReopenClosedTab)
        XCTAssertFalse(window.spaceTabRows.contains { $0.id == filled.selected })
        XCTAssertEqual(window.session.id, filler.session.id)

        let groups = (0..<32).map { index in
            BrowserTabGroup(id: UUID(), profileID: BrowserProfile.personalID, name: "G\(index)")
        }
        let originGroup = try XCTUnwrap(groups.last)
        let built = track(makeWorkspace(groups: groups))
        var windows: [Session2Window] = []
        var spaces: [Session2SpaceState] = []
        var originTab = UUID()
        var originURL = fixture(0)
        for group in groups {
            let tab = UUID()
            let url = fixture(spaces.count)
            let ref = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: group.id)
            windows.append(Session2Window(id: UUID(), frame: nil, space: ref))
            spaces.append(try spaceState(space: ref, tabs: [(tab, url)], selected: tab))
            if group.id == originGroup.id {
                originTab = tab
                originURL = url
            }
        }
        try built.restore(snapshot: try SessionSnapshot2(windows: windows, spaces: spaces, essentials: []))
        XCTAssertEqual(built.controllers.count, 32)
        let origin = try XCTUnwrap(
            built.controllers.first { $0.spaceKey == .persisted(.named(profileID: BrowserProfile.personalID, groupID: originGroup.id)) }
        )
        XCTAssertEqual(origin.session.id, originTab)
        try built.closeTab(originTab)
        try built.show(space: .persisted(.default(profileID: BrowserProfile.personalID)), in: origin)
        XCTAssertEqual(built.controllers.count, 32)
        var refused: SpaceCatalogError?
        do {
            _ = try built.reopenClosedTab()
        } catch let error as SpaceCatalogError {
            refused = error
        }
        XCTAssertEqual(refused, .tooManyWindows)
        XCTAssertTrue(built.canReopenClosedTab)
        let during = try built.captureSnapshot()
        XCTAssertFalse(during.spaces.flatMap { $0.tabs.map(\.id) }.contains(originTab))
        origin.window?.performClose(nil)
        await pump(4)
        XCTAssertEqual(built.controllers.count, 31)
        let recovered = try XCTUnwrap(try built.reopenClosedTab())
        XCTAssertEqual(recovered.session.id, originTab)
        XCTAssertEqual(recovered.session.committedURL, originURL)
        XCTAssertEqual(recovered.spaceKey, .persisted(.named(profileID: BrowserProfile.personalID, groupID: originGroup.id)))
        XCTAssertFalse(built.canReopenClosedTab)

        }

        do {
            let seeded = try UIReviewSnapshots.makeSeededBrowser()
            shellSeed = seeded
            await UIReviewSnapshots.pump(2)
            let window = try XCTUnwrap(seeded.controller.window)
            window.layoutIfNeeded()
            let before = try seeded.workspace.captureSnapshot()
            let pin = try XCTUnwrap(viewWithIdentifier("essential.\(seeded.pinnedID.uuidString)", in: window.contentView))
            let kept = try XCTUnwrap(viewWithIdentifier("tab.\(seeded.normalIDs[0].uuidString)", in: window.contentView))
            try seeded.workspace.selectEssential(seeded.essentialIDs[0], from: seeded.controller)
            try seeded.workspace.closeTab(seeded.normalIDs[4])
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(viewWithIdentifier("essential.\(seeded.pinnedID.uuidString)", in: window.contentView) === pin)
            XCTAssertTrue(viewWithIdentifier("tab.\(seeded.normalIDs[0].uuidString)", in: window.contentView) === kept)
            XCTAssertFalse(seeded.controller.sidebarModel.essentials.contains(where: \.isSelected))
            try seeded.workspace.selectEssential(seeded.essentialIDs[0], from: seeded.controller)
            try seeded.workspace.closeUnpinned(in: seeded.controller)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertFalse(seeded.controller.showsCatalogTab)
            XCTAssertFalse(seeded.controller.sidebarModel.essentials.contains(where: \.isSelected))
            XCTAssertTrue(viewWithIdentifier("essential.\(seeded.pinnedID.uuidString)", in: window.contentView) === pin)
            XCTAssertNil(viewWithIdentifier("tab.\(seeded.normalIDs[0].uuidString)", in: window.contentView))
            let after = try seeded.workspace.captureSnapshot()
            XCTAssertEqual(after.essentials, before.essentials)
            XCTAssertFalse(after.spaces.contains { $0.space == .named(profileID: BrowserProfile.personalID, groupID: seeded.readingGroup) })
            XCTAssertTrue(after.essentials.flatMap(\.essentials).contains { $0.id == seeded.pinnedID })
            WindowOrdering.makeKeyAndOrderFront(seeded.controller.window)
            try seeded.workspace.closeUnpinned()
            XCTAssertEqual(try seeded.workspace.captureSnapshot(), after)
        }

        do {

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reopen-space-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let database = root.appendingPathComponent("library.sqlite")
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        let workspace = track(BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] },
                               webViewFactory: { QuietWebView(frame: .zero, configuration: $0) })
            },
            sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults)
        ))
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        try await workspace.createSpace(name: "Alpha", profileID: personal, symbol: "book.fill", color: "orange", in: window)
        let alpha = try XCTUnwrap(window.spaceKey)
        let older = try workspace.newTab(from: window).session.id
        try workspace.closeTab(older)
        try await workspace.createSpace(name: "Beta", profileID: personal, symbol: "tray.fill", color: "green", in: window)
        let beta = try XCTUnwrap(window.spaceKey)
        let newer = try workspace.newTab(from: window).session.id
        try workspace.closeTab(newer)
        try await workspace.deleteSpace(beta)
        let reopened = try XCTUnwrap(try workspace.reopenClosedTab())
        XCTAssertEqual(reopened.session.id, older)

        try await workspace.createSpace(name: "Gamma", profileID: personal, symbol: "folder.fill", color: "blue", in: window)
        let gamma = try XCTUnwrap(window.spaceKey)
        let only = try workspace.newTab(from: window).session.id
        try workspace.closeTab(only)
        XCTAssertTrue(workspace.canReopenClosedTab)
        try await workspace.deleteSpace(gamma)
        XCTAssertNil(try workspace.reopenClosedTab())
        XCTAssertFalse(workspace.canReopenClosedTab)
        XCTAssertEqual(workspace.orderedSpaces().first { $0.key == alpha }?.name, "Alpha")

        }

    }

    func testChoosingASpaceShownElsewhereBringsThatWindowForward() async throws {
        let groupID = UUID()
        replaceWorkspace(namedGroup: groupID)
        let ws = try owned()
        let owner = try ws.newWindow()
        let caller = try ws.newWindow()
        let ownerSpace = try XCTUnwrap(owner.spaceKey)
        let callerSpace = try XCTUnwrap(caller.spaceKey)
        XCTAssertNotEqual(ownerSpace, callerSpace)
        owner.window?.miniaturize(nil)
        try ws.show(space: ownerSpace, in: caller)
        XCTAssertEqual(caller.spaceKey, callerSpace)
        XCTAssertEqual(owner.spaceKey, ownerSpace)
        XCTAssertEqual(owner.window?.isMiniaturized, false)
        XCTAssertEqual(ws.controllers.count, 2)
        let third = WorkspaceError.capacity
        var opened: WorkspaceError?
        do {
            _ = try ws.newWindow()
        } catch let error as WorkspaceError {
            opened = error
        }
        XCTAssertEqual(opened, third)

        do {

        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        shellSeed = seeded
        try seeded.workspace.selectEssential(seeded.essentialIDs[0], from: seeded.controller)
        XCTAssertEqual(seeded.controller.session.id, seeded.essentialIDs[0])
        let ownerView = seeded.controller.session.webView
        let second = try seeded.workspace.newWindow()
        AppActivation.activate()
        WindowOrdering.makeKeyAndOrderFront(second.window)
        try seeded.workspace.selectEssential(seeded.essentialIDs[0], from: second)
        let owner = try XCTUnwrap(seeded.controller.window)
        XCTAssertTrue(NSApp.orderedWindows.first === owner)
        if NSApp.isActive {
            XCTAssertTrue(owner.isKeyWindow)
        }
        XCTAssertNotEqual(second.session.id, seeded.essentialIDs[0])
        XCTAssertNotNil(ownerView)
        XCTAssertNotNil(second.session.webView)
        XCTAssertFalse(second.session.webView === ownerView)
        XCTAssertEqual((second.sidebarModel.essentials + second.sidebarModel.pinned + second.sidebarModel.normal).filter(\.isSelected).map(\.id), [second.session.id])

        }

    }

    func testRestoreGivesDuplicateEssentialToTheFirstWindowOnly() async throws {
        let readingID = UUID()
        let essentialID = UUID()
        let firstSelectedID = UUID()
        let secondSelectedID = UUID()
        let built = IDList()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let reading = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: readingID)
        replaceWorkspace(
            groups: [BrowserTabGroup(id: readingID, profileID: BrowserProfile.personalID, name: "Reading")],
            constructed: { built.ids.append($0) }
        )
        let ws = try owned()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: personal, selectedEssentialID: essentialID),
                Session2Window(id: UUID(), frame: nil, space: reading, selectedEssentialID: essentialID),
            ],
            spaces: [
                try spaceState(space: personal, tabs: [(firstSelectedID, fixture(0))], selected: firstSelectedID),
                try spaceState(space: reading, tabs: [(secondSelectedID, fixture(1))], selected: secondSelectedID),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: BrowserProfile.personalID,
                    essentials: [try Session2Essential(id: essentialID, pinnedURL: fixture(2), url: fixture(3))]
                ),
            ]
        )
        try ws.restore(snapshot: snapshot)
        let first = try XCTUnwrap(ws.controllers.first { $0.spaceKey == .persisted(personal) })
        let second = try XCTUnwrap(ws.controllers.first { $0.spaceKey == .persisted(reading) })
        XCTAssertEqual(first.session.id, essentialID)
        XCTAssertEqual(second.session.id, secondSelectedID)
        XCTAssertFalse(first.session.webView === second.session.webView)
        XCTAssertEqual(built.ids.filter { $0 == essentialID }.count, 1)
        XCTAssertFalse(built.ids.contains(firstSelectedID))
        XCTAssertTrue(built.ids.contains(secondSelectedID))
    }

    func testCloseTabClosesASelectedEssential() async throws {
        let essentialID = UUID()
        let tabID = UUID()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let ws = try owned()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: personal, selectedEssentialID: essentialID),
            ],
            spaces: [
                try spaceState(space: personal, tabs: [(tabID, fixture(0))], selected: tabID),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: BrowserProfile.personalID,
                    essentials: [try Session2Essential(id: essentialID, pinnedURL: fixture(1), url: fixture(2))]
                ),
            ]
        )
        try ws.restore(snapshot: snapshot)
        let window = try XCTUnwrap(ws.controllers.first)
        XCTAssertTrue(window.spaceTabRows.allSatisfy { !$0.isSelected })
        XCTAssertEqual(window.closableTabID, essentialID)
        try ws.closeTab(try XCTUnwrap(window.closableTabID))
        XCTAssertEqual(window.session.id, tabID)
        XCTAssertEqual(window.closableTabID, tabID)
    }

    /// Closing the only pin unloads that row back to its pinned address and leaves the
    /// start page selected nowhere. `unload(resumingAt:)` itself keeps the committed page.
    func testClosingTheOnlyPinShowsTheStartPageAndUnloadKeepsTheCommittedPage() async throws {
        let pinned = URL(string: "https://pinned.example/home")!
        let away = URL(string: "https://away.example/elsewhere")!
        let pinID = UUID()
        let views = ScriptedViews()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let ws = track(BrowserWorkspace { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    let view = ScriptedWebView(frame: .zero, configuration: configuration)
                    views.byID[id] = view
                    return view
                }
            )
        })
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [
                try spaceState(
                    space: personal,
                    tabs: [],
                    pinned: [(pinID, pinned, pinned)],
                    selected: pinID
                ),
            ],
            essentials: []
        )
        try ws.restore(snapshot: snapshot)
        let window = try XCTUnwrap(ws.controllers.first)
        let view = try XCTUnwrap(views.byID[pinID])
        view.scriptedURL = away
        view.scriptedTitle = "Away Title"
        window.session.noteCommitted()
        await pump(3)
        XCTAssertEqual(window.session.committedURL, away)
        XCTAssertEqual(window.session.title, "Away Title")
        XCTAssertEqual(window.session.addressText, away.absoluteString)
        try ws.closeTab(pinID)
        await pump(3)
        let row = try XCTUnwrap(window.sidebarModel.pinned.first { $0.id == pinID })
        XCTAssertEqual(row.title, "pinned.example")
        XCTAssertFalse(row.isSelected)
        XCTAssertFalse(window.showsCatalogTab)
        XCTAssertNotEqual(window.session.id, pinID)
        XCTAssertEqual(window.session.addressText, "")
        XCTAssertNil(window.session.committedURL)
        XCTAssertEqual(window.session.title, "Rain")
        let saved = try ws.captureSnapshot()
        XCTAssertNil(saved.spaces.first?.selectedTabID)
        XCTAssertEqual(saved.spaces.first?.pinnedTabs, [try Session2PinnedTab(id: pinID, url: nil, pinnedURL: pinned)])

        let kept = BrowserSession(
            committedURL: away,
            browsingContext: BrowsingContext(mode: .normal),
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                QuietWebView(frame: .zero, configuration: configuration)
            }
        )
        kept.title = "Away Title"
        kept.addressText = away.absoluteString
        kept.unload(resumingAt: pinned)
        XCTAssertEqual(kept.committedURL, away)
        XCTAssertEqual(kept.title, "Away Title")
        XCTAssertEqual(kept.addressText, away.absoluteString)
        XCTAssertEqual(kept.restoreURL, pinned)
    }

    func testFailedNewWindowRollsBackTheInsertedWindowAndPrivateEpoch() async throws {
        let readingID = UUID()
        replaceWorkspace(namedGroup: readingID)
        let ws = try owned()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let filled = try manyTabs(SessionSnapshot2.maximumTabCount)
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [try spaceState(space: personal, tabs: filled.tabs, selected: filled.selected)],
            essentials: []
        )
        try ws.restore(snapshot: snapshot)
        var normalFailure: SpaceCatalogError?
        do {
            _ = try ws.newWindow()
        } catch let error as SpaceCatalogError {
            normalFailure = error
        }
        XCTAssertEqual(normalFailure, .tooManyTabs)
        XCTAssertEqual(ws.controllers.count, 1)
        let after = try ws.captureSnapshot()
        XCTAssertEqual(after.windows.map(\.space), [personal])
        XCTAssertEqual(after.spaces.map(\.space), [personal])
        XCTAssertEqual(after.spaces.first?.tabs.count, SessionSnapshot2.maximumTabCount)

        let privateWorkspace = track(makeWorkspace(mode: .privateBrowsing))
        let visible = try privateWorkspace.newWindow()
        let store = visible.session.browsingContext.websiteDataStore
        for _ in 1..<SessionSnapshot2.maximumTabCount {
            _ = try privateWorkspace.newTab(from: visible)
        }
        var privateFailure: SpaceCatalogError?
        do {
            _ = try privateWorkspace.newWindow()
        } catch let error as SpaceCatalogError {
            privateFailure = error
        }
        XCTAssertEqual(privateFailure, .tooManyTabs)
        XCTAssertEqual(privateWorkspace.controllers.count, 1)
        XCTAssertTrue(privateWorkspace.browsingContext.websiteDataStore === store)
        visible.window?.performClose(nil)
        await pump(4)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        let next = try privateWorkspace.newWindow()
        XCTAssertFalse(next.session.browsingContext.websiteDataStore === store)
        XCTAssertFalse(next.session.browsingContext.websiteDataStore.isPersistent)
    }

    func testNewWindowOpensTheFirstUnshownSpaceOfTheActiveProfile() async throws {
        let workID = UUID()
        stores.append(workID)
        let readingID = UUID()
        let ws = track(makeWorkspace(
            profiles: [
                BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
                BrowserProfile(id: workID, name: "Work"),
            ],
            groups: [BrowserTabGroup(id: readingID, profileID: workID, name: "Reading")]
        ))
        let first = try ws.newWindow()
        XCTAssertEqual(first.spaceKey, .persisted(.default(profileID: BrowserProfile.personalID)))
        try ws.show(space: .persisted(.default(profileID: workID)), in: first)
        let second = try await ws.newWindowCreatingSpaceIfNeeded()
        XCTAssertEqual(second.spaceKey, .persisted(.named(profileID: workID, groupID: readingID)))
        XCTAssertEqual(ws.controllers.count, 2)
        XCTAssertEqual(second.spaceKey?.profileID, workID)
    }

    func testNewWindowCreatesTheNextSpaceInTheActiveProfile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-n-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        roots.append(directory)
        let database = directory.appendingPathComponent("library.sqlite")
        let workID: UUID
        let existingGroupID: UUID
        do {
            let store = try await BrowserLibraryStore.open(at: database)
            let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
            let group = try await store.createTabGroup(name: "space 2", profileID: work.id)
            workID = work.id
            existingGroupID = group.id
            stores.append(workID)
        }
        let library = BrowserLibraryController(fileURL: database)
        await library.start()
        XCTAssertTrue(library.isSpaceCatalogReady)
        XCTAssertEqual(library.spaceLibrary.tabGroups(profileID: workID).map(\.name), ["space 2"])
        let ws = track(makeWorkspace(libraryController: library))
        let workDefault = Session2SpaceRef.default(profileID: workID)
        let named = Session2SpaceRef.named(profileID: workID, groupID: existingGroupID)
        let workTab = UUID()
        let namedTab = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: workDefault),
                Session2Window(id: UUID(), frame: nil, space: named),
            ],
            spaces: [
                try spaceState(space: workDefault, tabs: [(workTab, fixture(0))], selected: workTab),
                try spaceState(space: named, tabs: [(namedTab, fixture(1))], selected: namedTab),
            ],
            essentials: []
        )
        try ws.restore(snapshot: snapshot)
        let opened = try await ws.newWindowCreatingSpaceIfNeeded()
        guard case let .persisted(.named(profileID, groupID)) = opened.spaceKey else {
            XCTFail("opened \(String(describing: opened.spaceKey))")
            return
        }
        XCTAssertEqual(profileID, workID)
        XCTAssertNotEqual(groupID, existingGroupID)
        let created = try XCTUnwrap(library.spaceLibrary.tabGroups(profileID: workID).first { $0.id == groupID })
        XCTAssertEqual(created.name, "Session 1")
        XCTAssertTrue(library.spaceLibrary.tabGroups(profileID: workID).contains { $0.name == "space 2" })
        XCTAssertTrue(library.spaceLibrary.tabGroups(profileID: BrowserProfile.personalID).isEmpty)
        XCTAssertEqual(ws.controllers.count, 3)
    }

    /// Pin at /a, browse to /b, then ⌘W. The runtime is released, the row stays pinned on /a,
    /// another tab is selected, and selecting the pin again loads /a exactly once.
    func testClosePinnedTabAfterBrowsingReleasesTheRuntimeAndReloadsThePinOnce() async throws {
        let home = URL(string: "https://site.example/a")!
        let away = URL(string: "https://site.example/b")!
        let pinID = UUID()
        let neighborID = UUID()
        let log = LoadLog()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let ws = recordingWorkspace(log: log)
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [
                try spaceState(
                    space: personal,
                    tabs: [(neighborID, fixture(0))],
                    pinned: [(pinID, home, home)],
                    selected: pinID
                ),
            ],
            essentials: []
        )
        try ws.restore(snapshot: snapshot)
        let window = try XCTUnwrap(ws.controllers.first)
        let pinSession = window.session
        XCTAssertEqual(pinSession.id, pinID)
        let opened = await waitForLoads(log, id: pinID, count: 1)
        XCTAssertEqual(opened, [home])
        do {
            let view = try XCTUnwrap(pinSession.webView as? RecordingWebView)
            view.scriptedURL = away
            view.scriptedTitle = "Browsed"
            pinSession.noteCommitted()
        }
        XCTAssertEqual(pinSession.committedURL, away)
        XCTAssertEqual(pinSession.title, "Browsed")
        let pinnedRow = try XCTUnwrap(window.sidebarModel.pinned.first { $0.id == pinID })
        XCTAssertTrue(pinnedRow.offersPinReset)
        XCTAssertTrue(ws.commandState(for: pinID)?.allows(.reset) == true)
        XCTAssertNotNil(viewWithIdentifier("tab.\(pinID.uuidString)", in: window.window?.contentView))

        weak let releasedRuntime = pinSession.runtime
        try ws.closeTab(pinID)
        XCTAssertNil(pinSession.runtime)
        XCTAssertNil(pinSession.webView)
        XCTAssertNil(pinSession.committedURL)
        XCTAssertEqual(pinSession.restoreURL, home)
        await pump(2)
        XCTAssertNil(releasedRuntime)
        XCTAssertEqual(window.session.id, neighborID)
        let closedRow = try XCTUnwrap(window.sidebarModel.pinned.first { $0.id == pinID })
        XCTAssertTrue(window.sidebarModel.essentials.isEmpty)
        XCTAssertFalse(closedRow.isSelected)
        XCTAssertEqual(closedRow.title, "site.example")
        XCTAssertEqual(window.sidebarModel.pinned.map(\.id), [pinID])
        XCTAssertFalse(window.sidebarModel.pinned[0].offersPinReset)
        let saved = try ws.captureSnapshot()
        XCTAssertEqual(saved.spaces.first?.pinnedTabs, [try Session2PinnedTab(id: pinID, url: nil, pinnedURL: home)])
        XCTAssertEqual(saved.spaces.first?.selectedTabID, neighborID)

        let before = log.urls[pinID] ?? []
        try ws.selectTab(pinID)
        let reloaded = await waitForLoads(log, id: pinID, count: before.count + 1)
        XCTAssertEqual(reloaded, before + [home])
        XCTAssertEqual(window.session.id, pinID)
        try ws.selectTab(neighborID)
        try ws.selectTab(pinID)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.urls[pinID], before + [home])
    }

    /// Pin Tab keeps the tab as a pinned row of its own
    /// session through a switch, a save and a launch (3.39 made it a tile every session
    /// showed, and moved older pinned rows into the tiles at launch). Pin to All Sessions
    /// still makes that shared tile, the same live session everywhere; Unpin brings either
    /// back as a tab.
    func testPinTabStaysInItsSessionAndPinToAllSessionsSharesATile() async throws {
        let seeded = try UIReviewSnapshots.makeSeededBrowser()
        shellSeed = seeded
        let ws = seeded.workspace
        let controller = seeded.controller
        let personalDefault = SpaceKey.persisted(.default(profileID: BrowserProfile.personalID))
        let readingRef = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: seeded.readingGroup)
        let id = seeded.normalIDs[1]
        try ws.selectTab(id)
        let session = try XCTUnwrap(ws.sessionForTabID(id))

        try ws.perform(.pin, on: id, in: controller)
        XCTAssertEqual(controller.sidebarModel.pinned.map(\.id), [id])
        XCTAssertFalse(controller.sidebarModel.normal.contains { $0.id == id })
        XCTAssertFalse(controller.sidebarModel.essentials.contains { $0.id == id })
        XCTAssertTrue(controller.session === session)
        // Drawn as a row above the session's other tabs.
        await UIReviewSnapshots.pump(2)
        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let pinnedRow = try XCTUnwrap(viewWithIdentifier("tab.\(id.uuidString)", in: window.contentView))
        let firstTab = try XCTUnwrap(viewWithIdentifier("tab.\(seeded.normalIDs[0].uuidString)", in: window.contentView))
        XCTAssertGreaterThan(pinnedRow.convert(pinnedRow.bounds, to: nil).midY, firstTab.convert(firstTab.bounds, to: nil).midY)
        XCTAssertNil(viewWithIdentifier("essential.\(id.uuidString)", in: window.contentView))
        // ↑ from the first tab crosses the line to the pinned row.
        try ws.selectTab(seeded.normalIDs[0])
        let up = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 126))
        firstTab.keyDown(with: up)
        XCTAssertEqual(controller.session.id, id)

        // Another session shows it neither as a row nor as a tile.
        try ws.show(space: personalDefault, in: controller)
        XCTAssertFalse(controller.sidebarModel.containsTab(id))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNil(viewWithIdentifier("essential.\(id.uuidString)", in: window.contentView))

        // A save and a launch keep it pinned in its own session.
        let saved = try ws.captureSnapshot()
        XCTAssertEqual(saved.spaces.first { $0.space == readingRef }?.pinnedTabs.map(\.id), [id])
        XCTAssertFalse(saved.essentials.flatMap(\.essentials).contains { $0.id == id })
        let library = LibrarySpaceCatalog(
            profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
            groups: [BrowserTabGroup(id: seeded.readingGroup, profileID: BrowserProfile.personalID, name: "Reading")],
            appearances: []
        )
        let launched = SpaceCatalog(library: library)
        try launched.apply(saved, library: library)
        XCTAssertEqual(launched.space(seeded.reading)?.pinnedTabs.map(\.id), [id])
        XCTAssertEqual(launched.space(seeded.reading)?.pinnedTabs.first?.pinnedURL, session.committedURL)
        XCTAssertFalse(launched.profile(id: BrowserProfile.personalID)?.essentials.contains { $0.id == id } ?? true)
        XCTAssertEqual(try launched.snapshot().spaces.first { $0.space == readingRef }?.pinnedTabs.map(\.id), [id])
        for profile in launched.profiles { for space in profile.allSpaces { for tab in space.tabs + space.pinnedTabs { tab.session.close() } } }

        // Back in its session, Unpin puts it at the top of the tabs, the same session.
        try ws.show(space: seeded.reading, in: controller)
        XCTAssertEqual(controller.sidebarModel.pinned.map(\.id), [id])
        try ws.perform(.unpin, on: id, in: controller)
        XCTAssertTrue(controller.sidebarModel.pinned.isEmpty)
        XCTAssertEqual(controller.sidebarModel.normal.first?.id, id)
        XCTAssertTrue(ws.sessionForTabID(id) === session)

        // Pinning a pane of the window's split takes it out of the split: the window, the
        // model and the sidebar agree, and the pinned row stays on screen.
        try ws.split(in: controller, layout: .sideBySide, tabs: [seeded.normalIDs[2], seeded.normalIDs[3]])
        XCTAssertEqual(controller.currentSplit?.tabIDs, [seeded.normalIDs[2], seeded.normalIDs[3]])
        try ws.perform(.pin, on: seeded.normalIDs[2], in: controller)
        XCTAssertNil(controller.currentSplit)
        XCTAssertTrue(controller.sidebarModel.splits.isEmpty)
        XCTAssertEqual(controller.sidebarModel.pinned.map(\.id), [seeded.normalIDs[2]])
        XCTAssertEqual(controller.session.id, seeded.normalIDs[2])
        XCTAssertTrue(try ws.captureSnapshot().spaces.first { $0.space == readingRef }?.splits.isEmpty ?? false)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertNotNil(viewWithIdentifier("tab.\(seeded.normalIDs[2].uuidString)", in: window.contentView))
        try ws.perform(.unpin, on: seeded.normalIDs[2], in: controller)

        // Pin to All Sessions: one tile, one live session, in every session.
        try ws.selectTab(id)
        try ws.perform(.addEssential, on: id, in: controller)
        XCTAssertTrue(controller.sidebarModel.essentials.contains { $0.id == id })
        XCTAssertFalse(controller.sidebarModel.normal.contains { $0.id == id })
        try ws.show(space: personalDefault, in: controller)
        XCTAssertTrue(controller.sidebarModel.essentials.contains { $0.id == id })
        try ws.selectEssential(id, from: controller)
        XCTAssertTrue(controller.session === session)
        XCTAssertEqual(controller.sidebarModel.essentials.filter(\.isSelected).map(\.id), [id])
        try ws.reorderPinnedTab(id, before: seeded.essentialIDs[0])
        XCTAssertEqual(controller.sidebarModel.essentials.first?.id, id)
        let pinnedAddress = session.committedURL
        try ws.perform(.close, on: id, in: controller)
        XCTAssertNil(session.webView)
        XCTAssertTrue(controller.sidebarModel.essentials.contains { $0.id == id })
        let board = NSPasteboard(name: .init("rain.pin-copy.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        ws.tabLinkPasteboard = { board }
        try ws.perform(.copyLink, on: id, in: controller)
        XCTAssertEqual(board.string(forType: .string), pinnedAddress?.absoluteString)
        // A tile's Unpin brings it into the window's session as a tab.
        try ws.perform(.unpin, on: id, in: controller)
        XCTAssertFalse(controller.sidebarModel.essentials.contains { $0.id == id })
        XCTAssertTrue(controller.sidebarModel.normal.contains { $0.id == id })
        XCTAssertTrue(ws.sessionForTabID(id) === session)
    }

    /// A restored pin keeps the address it had browsed to. Reset loads `pinnedURL` and keeps that pin.
    func testRelaunchKeepsAPinsCurrentAddressUntilReset() async throws {
        let home = URL(string: "https://pinned.example/home")!
        let away = URL(string: "https://pinned.example/away")!
        let pinID = UUID()
        let neighborID = UUID()
        let log = LoadLog()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let ws = recordingWorkspace(log: log)
        try ws.restore(snapshot: try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [
                try spaceState(
                    space: personal,
                    tabs: [(neighborID, fixture(0))],
                    pinned: [(pinID, away, home)],
                    selected: pinID
                ),
            ],
            essentials: []
        ))
        let window = try XCTUnwrap(ws.controllers.first)
        XCTAssertEqual(window.session.committedURL, away)
        let restoredLoads = await waitForLoads(log, id: pinID, count: 1)
        XCTAssertEqual(restoredLoads, [away])
        let restored = try ws.captureSnapshot()
        XCTAssertEqual(restored.spaces.first?.pinnedTabs.first?.url, away)
        XCTAssertEqual(restored.spaces.first?.pinnedTabs.first?.pinnedURL, home)

        try ws.resetPinnedTab(pinID)
        XCTAssertNil(window.session.committedURL)
        XCTAssertEqual(window.session.restoreURL, home)
        let resetLoads = await waitForLoads(log, id: pinID, count: 2)
        XCTAssertEqual(resetLoads, [away, home])
        XCTAssertEqual(window.session.id, pinID)
        let reset = try ws.captureSnapshot()
        XCTAssertEqual(reset.spaces.first?.pinnedTabs.first?.pinnedURL, home)
        XCTAssertEqual(reset.spaces.first?.pinnedTabs.first?.url, home)
    }

    /// ⌘W on a selected essential unloads it back to its pin and the highlight follows the space tab.
    /// Leaving the essential does not unload it.
    func testCloseEssentialUnloadsResetsAndSelectsTheSpaceTab() async throws {
        let essentialID = UUID()
        let tabID = UUID()
        let pinned = URL(string: "https://essential.example/home")!
        let away = URL(string: "https://essential.example/away")!
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let ws = try owned()
        try ws.restore(snapshot: try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: personal, selectedEssentialID: essentialID),
            ],
            spaces: [
                try spaceState(space: personal, tabs: [(tabID, fixture(0))], selected: tabID),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: BrowserProfile.personalID,
                    essentials: [try Session2Essential(id: essentialID, pinnedURL: pinned, url: away)]
                ),
            ]
        ))
        let window = try XCTUnwrap(ws.controllers.first)
        XCTAssertEqual(window.session.id, essentialID)
        let essentialSession = window.session
        XCTAssertNotNil(essentialSession.runtime)
        try ws.selectTab(tabID)
        XCTAssertEqual(window.session.id, tabID)
        XCTAssertNotNil(essentialSession.runtime)
        XCTAssertEqual(essentialSession.committedURL, away)
        try ws.selectEssential(essentialID, from: window)
        try ws.closeTab(essentialID)
        XCTAssertNil(essentialSession.runtime)
        XCTAssertNil(essentialSession.webView)
        XCTAssertNil(essentialSession.committedURL)
        XCTAssertEqual(essentialSession.restoreURL, pinned)
        XCTAssertEqual(window.session.id, tabID)
        XCTAssertEqual(window.closableTabID, window.session.id)
        XCTAssertEqual(window.spaceTabRows.filter(\.isSelected).map(\.id), [tabID])
        XCTAssertFalse(window.sidebarModel.essentials.contains { $0.isSelected })
        let saved = try ws.captureSnapshot()
        let essential = try XCTUnwrap(saved.essentials.first?.essentials.first { $0.id == essentialID })
        XCTAssertEqual(essential.pinnedURL, pinned)
        XCTAssertEqual(essential.url, pinned)

        // Regression: a selected Essential has showsCatalogTab set, but must
        // still be closed when its owning workspace tears down.
        try ws.selectEssential(essentialID, from: window)
        XCTAssertTrue(window.session === essentialSession)
        XCTAssertNotNil(essentialSession.runtime)
        ws.closeAll(recordClosedTabs: false)
        XCTAssertTrue(essentialSession.closed)
        XCTAssertNil(essentialSession.runtime)
    }

    /// A Favorite dropped on a window becomes an essential of that window's profile.
    /// The 13th add is refused and neither profile's grid changes.
    func testFavoriteDropCreatesAnEssentialInThatWindowsProfile() async throws {
        let work = UUID()
        createdStores.append(work)
        let favorite = URL(string: "https://favorite.example/saved")!
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("rain.favorite.test.\(UUID().uuidString)"))
        FavoriteDrag.write(favorite, to: pasteboard)
        XCTAssertEqual(FavoriteDrag.url(from: pasteboard), favorite)
        XCTAssertNil(FavoriteDrag.url(from: Data("notaurl".utf8)))
        pasteboard.releaseGlobally()
        let provider = FavoriteDrag.itemProvider(for: favorite)
        let decoded = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: FavoriteDrag.pasteboardType.rawValue) { data, _ in
                continuation.resume(returning: data.flatMap { FavoriteDrag.url(from: $0) })
            }
        }
        XCTAssertEqual(decoded, favorite)

        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let workRef = Session2SpaceRef.default(profileID: work)
        let personalTab = UUID()
        let workTab = UUID()
        let ws = track(makeWorkspace(profiles: [
            BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
            BrowserProfile(id: work, name: "Work"),
        ]))
        try ws.restore(snapshot: try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: personal),
                Session2Window(id: UUID(), frame: nil, space: workRef),
            ],
            spaces: [
                try spaceState(space: personal, tabs: [(personalTab, fixture(0))], selected: personalTab),
                try spaceState(space: workRef, tabs: [(workTab, fixture(1))], selected: workTab),
            ],
            essentials: []
        ))
        let workWindow = try XCTUnwrap(ws.controllers.first { $0.spaceKey == .persisted(workRef) })
        let personalWindow = try XCTUnwrap(ws.controllers.first { $0.spaceKey == .persisted(personal) })
        AppActivation.activate()
        WindowOrdering.makeKeyAndOrderFront(workWindow.window)
        let created = try ws.addEssential(fromFavorite: favorite, in: workWindow)
        XCTAssertNil(created.session.runtime)
        XCTAssertNil(created.session.webView)
        XCTAssertEqual(created.pinnedURL, favorite)
        XCTAssertEqual(workWindow.sidebarModel.essentials.map(\.id), [created.id])
        XCTAssertTrue(personalWindow.sidebarModel.essentials.isEmpty)

        for index in 1..<SessionSnapshot2.maximumEssentialsPerProfile {
            try ws.addEssential(fromFavorite: URL(string: "https://fav-\(index).example/")!, in: workWindow)
        }
        XCTAssertEqual(workWindow.sidebarModel.essentials.count, SessionSnapshot2.maximumEssentialsPerProfile)
        let full = try ws.captureSnapshot()
        XCTAssertEqual(full.essentials.first { $0.profileID == work }?.essentials.count, SessionSnapshot2.maximumEssentialsPerProfile)
        XCTAssertFalse(full.essentials.contains { $0.profileID == BrowserProfile.personalID })
        XCTAssertThrowsError(
            try ws.addEssential(fromFavorite: URL(string: "https://fav-13.example/")!, in: workWindow)
        ) { error in
            XCTAssertEqual(error as? SpaceCatalogError, .tooManyEssentials)
        }
        let after = try ws.captureSnapshot()
        XCTAssertEqual(after.essentials, full.essentials)
        XCTAssertEqual(workWindow.sidebarModel.essentials.count, SessionSnapshot2.maximumEssentialsPerProfile)
        XCTAssertTrue(personalWindow.sidebarModel.essentials.isEmpty)
    }

    /// Removing an essential into an empty space shows that tab in B, retires B's start-page
    /// session, and both windows highlight the session they are showing.
    func testRemovingAnEssentialIntoAnEmptySpacePresentsBothWindows() throws {
        let groupID = UUID()
        let essentialID = UUID()
        let tabID = UUID()
        let pinned = URL(string: "https://essential.example/home")!
        let away = URL(string: "https://essential.example/away")!
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let named = Session2SpaceRef.named(profileID: BrowserProfile.personalID, groupID: groupID)
        let ws = track(makeWorkspace(namedGroup: groupID))
        let windowA = UUID()
        let windowB = UUID()
        try ws.restore(snapshot: try SessionSnapshot2(
            windows: [
                Session2Window(id: windowA, frame: nil, space: personal, selectedEssentialID: essentialID),
                Session2Window(id: windowB, frame: nil, space: named),
            ],
            spaces: [
                try spaceState(space: personal, tabs: [(tabID, fixture(0))], selected: tabID),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: BrowserProfile.personalID,
                    essentials: [try Session2Essential(id: essentialID, pinnedURL: pinned, url: away)]
                ),
            ]
        ))
        let a = try XCTUnwrap(ws.controllers.first { $0.windowID == windowA })
        let b = try XCTUnwrap(ws.controllers.first { $0.windowID == windowB })
        XCTAssertEqual(a.session.id, essentialID)
        XCTAssertEqual(b.spaceKey, .persisted(named))
        XCTAssertFalse(b.showsCatalogTab)
        let display = b.session
        weak let releasedRuntime = display.runtime
        XCTAssertNotNil(display.runtime)

        try ws.removeEssential(essentialID, in: b)

        XCTAssertNil(display.runtime)
        XCTAssertNil(display.webView)
        display.activate()
        XCTAssertNil(display.runtime)
        XCTAssertNil(display.webView)
        XCTAssertNil(releasedRuntime)
        XCTAssertEqual(b.session.id, essentialID)
        XCTAssertTrue(b.showsCatalogTab)
        XCTAssertEqual(a.session.id, tabID)
        XCTAssertEqual(a.sidebarModel.closableID, a.session.id)
        XCTAssertEqual(b.sidebarModel.closableID, b.session.id)
        XCTAssertEqual(a.spaceTabRows.filter(\.isSelected).map(\.id), [tabID])
        XCTAssertEqual(b.spaceTabRows.filter(\.isSelected).map(\.id), [essentialID])
        XCTAssertFalse(a.sidebarModel.essentials.contains { $0.id == essentialID })
        XCTAssertFalse(b.sidebarModel.essentials.contains { $0.isSelected })
    }

    /// A 1,100 KiB favorite is refused before the grid changes.

    /// A private window refuses a favorite on enter, update, and drop. A normal window accepts it.
    func testPrivateWindowRefusesEssentialDrops() throws {
        let favorite = URL(string: "https://favorite.example/saved")!
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("rain.favorite.private.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        FavoriteDrag.write(favorite, to: pasteboard)

        let settings = BrowserAppearanceSettings.shared
        let oldMotion = settings.motion
        defer { settings.motion = oldMotion }
        for motion in [BrowserAppearanceSettings.MotionPreference.full, .reduced] {
            settings.motion = motion
            // One window per space: each Motion pass gets its own normal workspace.
            let normal = try track(makeWorkspace(mode: .normal)).newWindow()
            layout(normal)
            let normalBackdrop = try XCTUnwrap(backdrop(in: normal))
            let normalPoint = try XCTUnwrap(normalBackdrop.favoriteDropLocationInWindow())
            var normalDrops = 0
            normal.onDropFavorite = { _ in normalDrops += 1 }
            let normalDrag = FavoriteDragStub(pasteboard: pasteboard, location: normalPoint, window: normal.window)
            XCTAssertEqual(normalBackdrop.draggingEntered(normalDrag), .copy)
            XCTAssertEqual(normalBackdrop.draggingUpdated(normalDrag), .copy)
            XCTAssertTrue(normalBackdrop.performDragOperation(normalDrag))
            XCTAssertEqual(normalDrops, 1)

            let privateWorkspace = track(makeWorkspace(mode: .privateBrowsing))
            let privateWindow = try privateWorkspace.newWindow()
            layout(privateWindow)
            let privateBackdrop = try XCTUnwrap(backdrop(in: privateWindow))
            XCTAssertFalse(privateBackdrop.acceptsFavorites)
            let privatePoint = try XCTUnwrap(privateBackdrop.favoriteDropLocationInWindow())
            var privateDrops = 0
            privateWindow.onDropFavorite = { _ in privateDrops += 1 }
            let privateDrag = FavoriteDragStub(pasteboard: pasteboard, location: privatePoint, window: privateWindow.window)
            XCTAssertEqual(privateBackdrop.draggingEntered(privateDrag), [])
            XCTAssertEqual(privateBackdrop.draggingUpdated(privateDrag), [])
            XCTAssertFalse(privateBackdrop.performDragOperation(privateDrag))
            XCTAssertEqual(privateDrops, 0)
            XCTAssertTrue(privateWindow.sidebarModel.essentials.isEmpty)
        }
    }

    /// Closing the only pin leaves the start page with nothing selected. Relaunch keeps that,
    /// and choosing the pin again loads `pinnedURL` and highlights it.
    func testClosingTheOnlyPinClearsSelectionAndRelaunchKeepsIt() async throws {
        let home = URL(string: "https://only.example/home")!
        let pinID = UUID()
        let log = LoadLog()
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let ws = recordingWorkspace(log: log)
        try ws.restore(snapshot: try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [
                try spaceState(
                    space: personal,
                    tabs: [],
                    pinned: [(pinID, home, home)],
                    selected: pinID
                ),
            ],
            essentials: []
        ))
        let window = try XCTUnwrap(ws.controllers.first)
        XCTAssertEqual(window.session.id, pinID)
        let opened = await waitForLoads(log, id: pinID, count: 1)
        XCTAssertEqual(opened, [home])

        try ws.closeTab(pinID)
        XCTAssertFalse(window.showsCatalogTab)
        XCTAssertNotEqual(window.session.id, pinID)
        XCTAssertNil(window.sidebarModel.closableID)
        XCTAssertTrue(window.spaceTabRows.allSatisfy { !$0.isSelected })
        XCTAssertFalse(window.sidebarModel.pinned.contains { $0.isSelected })
        let saved = try ws.captureSnapshot()
        XCTAssertNil(saved.spaces.first?.selectedTabID)
        XCTAssertEqual(saved.spaces.first?.pinnedTabs.map(\.id), [pinID])
        let encoded = try saved.encodedData()
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("selectedTabID"))
        let roundTrip = try SessionSnapshot2.decoded(from: encoded)
        XCTAssertNil(roundTrip.spaces.first?.selectedTabID)

        ws.closeAll(recordClosedTabs: false)
        await pump(2)
        let relaunch = recordingWorkspace(log: log)
        try relaunch.restore(snapshot: roundTrip)
        let again = try XCTUnwrap(relaunch.controllers.first)
        XCTAssertNotEqual(again.session.id, pinID)
        XCTAssertFalse(again.showsCatalogTab)
        XCTAssertNil(again.sidebarModel.closableID)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.urls[pinID], [home])

        try relaunch.selectTab(pinID)
        let reloaded = await waitForLoads(log, id: pinID, count: 2)
        XCTAssertEqual(reloaded, [home, home])
        XCTAssertEqual(again.session.id, pinID)
        XCTAssertEqual(again.sidebarModel.closableID, again.session.id)
        XCTAssertEqual(again.sidebarModel.pinned.filter(\.isSelected).map(\.id), [pinID])
    }

    private func spaceState(
        space: Session2SpaceRef,
        tabs: [(UUID, URL)],
        pinned: [(UUID, URL, URL)] = [],
        selected: UUID
    ) throws -> Session2SpaceState {
        try Session2SpaceState(
            space: space,
            tabs: try tabs.map { try Session2Tab(id: $0.0, url: $0.1) },
            pinnedTabs: try pinned.map { try Session2PinnedTab(id: $0.0, url: $0.1, pinnedURL: $0.2) },
            selectedTabID: selected,
            splits: []
        )
    }

    /// `selected` is the first tab. `selectedURL` replaces that tab's address.
    private func manyTabs(_ count: Int, selectedURL: URL? = nil) throws -> (tabs: [(UUID, URL)], selected: UUID) {
        let selected = UUID()
        var tabs: [(UUID, URL)] = [(selected, selectedURL ?? fixture(0))]
        if count > 1 {
            for index in 1..<count {
                tabs.append((UUID(), fixture(index)))
            }
        }
        return (tabs, selected)
    }

    private func fixture(_ index: Int) -> URL {
        URL(string: "https://space-\(index).example.invalid/\(UUID().uuidString)")!
    }

    private func replaceWorkspace(namedGroup: UUID) {
        workspace?.closeAll(recordClosedTabs: false)
        workspace = makeWorkspace(namedGroup: namedGroup)
    }

    private func replaceWorkspace(
        groups: [BrowserTabGroup],
        constructed: (@MainActor (UUID) -> Void)? = nil
    ) {
        workspace?.closeAll(recordClosedTabs: false)
        workspace = makeWorkspace(groups: groups, constructed: constructed)
    }

    private func owned() throws -> BrowserWorkspace {
        try XCTUnwrap(workspace)
    }

    private func track(_ workspace: BrowserWorkspace) -> BrowserWorkspace {
        extras.append(workspace)
        return workspace
    }

    private func recordingWorkspace(log: LoadLog) -> BrowserWorkspace {
        track(BrowserWorkspace { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: .normal),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    let view = RecordingWebView(frame: .zero, configuration: configuration)
                    view.onLoad = { loaded in
                        log.urls[id, default: []].append(loaded)
                    }
                    return view
                }
            )
        })
    }

    private func viewWithIdentifier(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.identifier?.rawValue == identifier { return root }
        for subview in root.subviews {
            if let found = viewWithIdentifier(identifier, in: subview) { return found }
        }
        return nil
    }

    private func layout(_ controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        window.setFrame(NSRect(x: 0, y: 0, width: 1100, height: 720), display: true)
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func backdrop(in controller: BrowserWindowController) -> SidebarBackdrop? {
        guard let root = controller.window?.contentView else { return nil }
        return findBackdrop(in: root)
    }

    private func findBackdrop(in root: NSView) -> SidebarBackdrop? {
        if let backdrop = root as? SidebarBackdrop { return backdrop }
        for subview in root.subviews {
            if let found = findBackdrop(in: subview) { return found }
        }
        return nil
    }

    private func makeWorkspace(
        namedGroup: UUID? = nil,
        mode: BrowsingMode = .normal,
        forcedURL: URL? = nil,
        profiles: [BrowserProfile]? = nil,
        groups: [BrowserTabGroup]? = nil,
        libraryController: BrowserLibraryController? = nil,
        constructed: (@MainActor (UUID) -> Void)? = nil
    ) -> BrowserWorkspace {
        let resolvedGroups: [BrowserTabGroup]
        if let groups {
            resolvedGroups = groups
        } else if let namedGroup {
            resolvedGroups = [BrowserTabGroup(id: namedGroup, profileID: BrowserProfile.personalID, name: "Reading")]
        } else {
            resolvedGroups = []
        }
        let resolvedProfiles = profiles ?? [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")]
        let override: LibrarySpaceCatalog? = (groups != nil || namedGroup != nil || profiles != nil)
            ? LibrarySpaceCatalog(profiles: resolvedProfiles, groups: resolvedGroups, appearances: [])
            : nil
        return BrowserWorkspace(mode: mode, library: libraryController, sessionFactory: { id, url in
            BrowserSession(
                id: id,
                committedURL: url ?? forcedURL,
                browsingContext: BrowsingContext(mode: mode),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    constructed?(id)
                    return QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }, spaceLibrary: override)
    }

    private func pump(_ turns: Int) async {
        for _ in 0..<turns {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    /// Rules install on a later turn, and only then does the runtime call `load`.
    private func waitForLoads(_ log: LoadLog, id: UUID, count: Int) async -> [URL] {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if (log.urls[id]?.count ?? 0) >= count {
                return log.urls[id] ?? []
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return log.urls[id] ?? []
    }
}

/// Enough of `NSDraggingInfo` to hit the essentials drop path.
@MainActor
private final class FavoriteDragStub: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .copy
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
