// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Quartz
import XCTest
import WebKit
@testable import RainMac

@MainActor
final class LibraryFlowTests: XCTestCase {
    private var windowWorkspaces: [BrowserWorkspace] = []
    private var windowProfileStores: [UUID] = []
    private var windowRoot: URL?

    override func tearDown() async throws {
        LocalServerFindings.known = [:]
        var closing = windowWorkspaces
        windowWorkspaces = []
        await UIReviewSnapshots.release(&closing, removing: windowProfileStores)
        windowProfileStores = []
        if let windowRoot { try? FileManager.default.removeItem(at: windowRoot) }
        windowRoot = nil
        try await super.tearDown()
    }

    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private final class PreviewPanel: QLPreviewPanel {
        weak var previewController: LibraryViewController?
        override var currentController: Any! { previewController }
    }

    func testMenusAndFooterKeepLibraryInsideItsOriginatingWindow() async throws {
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        try await eventually { app.bridge?.canMutate == true && app.bridge?.workspace.library?.isAvailable == true }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("library-window-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        windowRoot = root
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let profile = try await library.createProfile(name: "Work", symbol: "briefcase", color: "blue")
        windowProfileStores = [profile.id]
        let work = Session2SpaceRef.default(profileID: profile.id)
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let rust = URL(string: "https://rust.example.invalid/guide")!
        let swift = URL(string: "https://swift.example.invalid/guide")!
        let ids = [UUID(), UUID(), UUID()]
        let widths = SidebarWidthStore(defaults: TestHostIsolation.defaults)
        func workspace(_ mode: BrowsingMode = .normal) -> BrowserWorkspace {
            BrowserWorkspace(mode: mode, library: mode == .normal ? library : nil, sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: mode),
                    rulesLoader: { _ in [] }, webViewFactory: { QuietWebView(frame: .zero, configuration: $0) })
            }, sidebarWidths: widths)
        }
        let normal = workspace()
        windowWorkspaces.append(normal)
        try normal.restore(snapshot: SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: work), Session2Window(id: UUID(), frame: nil, space: personal)],
            spaces: [try Session2SpaceState(space: work, tabs: [try Session2Tab(id: ids[0], url: swift), try Session2Tab(id: ids[1], url: rust)], pinnedTabs: [], selectedTabID: ids[1], splits: []),
                     try Session2SpaceState(space: personal, tabs: [try Session2Tab(id: ids[2], url: swift)], pinnedTabs: [], selectedTabID: ids[2], splits: [])], essentials: []))
        let a = try XCTUnwrap(normal.controllers.first { $0.spaceKey == .persisted(work) })
        let b = try XCTUnwrap(normal.controllers.first { $0.spaceKey == .persisted(personal) })
        for controller in normal.controllers { controller.window?.setFrame(NSRect(x: -2000, y: -2000, width: 1000, height: 700), display: false) }
        for (profileID, url) in [(profile.id, rust), (profile.id, swift), (BrowserProfile.personalID, swift)] {
            library.recordCommitted(sessionID: UUID(), navigationID: UUID(), url: url, date: Date(), privacy: .normal, profileID: profileID)
        }
        _ = try await library.history(matching: "", limit: 500, profileID: profile.id)
        let window = try XCTUnwrap(a.window)
        let menu = try XCTUnwrap(NSApp.mainMenu)
        func menuItem(_ action: Selector, in menu: NSMenu, tag: Int? = nil) -> NSMenuItem? {
            for item in menu.items {
                if item.action == action, tag == nil || item.tag == tag { return item }
                if let submenu = item.submenu, let found = menuItem(action, in: submenu, tag: tag) { return found }
            }
            return nil
        }
        func command(_ action: Selector, owner: BrowserWindowController) throws {
            WindowOrdering.makeKeyAndOrderFront(owner.window)
            let item = try XCTUnwrap(menuItem(action, in: menu))
            XCTAssertTrue(app.validateUserInterfaceItem(item))
            if !item.keyEquivalent.isEmpty {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: item.keyEquivalentModifierMask, timestamp: 0, windowNumber: owner.window?.windowNumber ?? 0,
                    context: nil, characters: item.keyEquivalent, charactersIgnoringModifiers: item.keyEquivalent,
                    isARepeat: false, keyCode: action == #selector(AppDelegate.addBookmark(_:)) ? 2 : 16))
                XCTAssertTrue(menu.performKeyEquivalent(with: event))
            } else { XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item)) }
        }
        func footer(_ owner: BrowserWindowController) throws {
            let button = try XCTUnwrap(findIdentifier("sidebar.library", in: owner.window?.contentView) as? NSButton)
            button.performClick(nil)
        }
        let priorTab = a.session.id
        XCTAssertEqual(priorTab, ids[1])
        try command(#selector(AppDelegate.showHistory(_:)), owner: a)
        let history = try XCTUnwrap(a.libraryController)
        await history.waitForRefresh()
        // Opened from the menu, with the pointer nowhere near it, the footer's Library shows as
        // chosen (mac-controls slice 2); closed the same way, it doesn't.
        let libraryButton = try XCTUnwrap(findAccessibility("sidebar.library", in: a.window?.contentView) as? ChromeButton)
        XCTAssertTrue(libraryButton.isWashShown, "the Library's button shows it open")
        XCTAssertEqual(a.libraryState.scope, .profile(profile.id))
        XCTAssertEqual(a.libraryState.section, .history)
        for section in LibrarySection.allCases {
            XCTAssertNotNil(findIdentifier("library.section." + section.rawValue, in: window.contentView))
        }
        XCTAssertTrue(a.libraryPageHostForTesting.isAccessibilityHidden())
        XCTAssertTrue(a.libraryPageHostForTesting.isHidden)
        // The Library covers exactly the page surface (it rides a fold with the page).
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(history.view.isDescendant(of: a.pageSurfaceView))
        XCTAssertEqual(history.view.convert(history.view.bounds, to: nil),
                       a.pageSurfaceView.convert(a.pageSurfaceView.bounds, to: nil))
        try command(#selector(AppDelegate.findInPage(_:)), owner: a)
        XCTAssertNotNil(history.strip.searchField.currentEditor())
        history.setQuery("rust"); await history.waitForRefresh()
        XCTAssertEqual(history.groups.flatMap(\.items).map(\.url), [rust])
        let result = try XCTUnwrap(history.groups.flatMap(\.items).first)
        history.select(ids: [result.id])
        window.contentView?.layoutSubtreeIfNeeded()
        history.collectionView.layoutSubtreeIfNeeded()
        try await eventually {
            history.collectionView.layoutSubtreeIfNeeded()
            return history.collectionView.item(at: IndexPath(item: 0, section: 0)) != nil
        }
        let path = try XCTUnwrap(history.collectionView.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        let point = history.collectionView.convert(NSPoint(x: path.frame.midX, y: path.frame.midY), to: nil)
        let doubleClick = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
        history.collectionView.mouseDown(with: doubleClick)
        try await eventually { a.libraryController == nil && a.session.id != priorTab }
        XCTAssertEqual(a.spaceKey, .persisted(work))
        XCTAssertEqual(a.session.committedURL, rust)
        XCTAssertEqual(a.spaceTabRows.count, 3)
        let selected = a.session.id
        let webView = try XCTUnwrap(a.session.webView)
        let host = a.libraryPageHostForTesting
        try footer(a)
        XCTAssertEqual(a.libraryState.section, .history)
        let reopened = try XCTUnwrap(a.libraryController)
        reopened.collectionView.keyDown(with: try key(53, "\u{1b}", window: window))
        XCTAssertNil(a.libraryController)
        XCTAssertFalse(libraryButton.isWashShown, "closed by Escape, the Library's button lets go")
        XCTAssertEqual(a.session.id, selected)
        XCTAssertEqual(a.spaceTabRows.count, 3)
        XCTAssertTrue(a.session.webView === webView)
        XCTAssertTrue(a.libraryPageHostForTesting === host)
        XCTAssertFalse(host.isAccessibilityHidden())
        XCTAssertFalse(host.isHidden)

        try footer(a)
        let sameSessionLibrary = try XCTUnwrap(a.libraryController)
        a.rebind(a.session, showsCatalogTab: true)
        XCTAssertTrue(a.libraryController === sameSessionLibrary, "A passive same-session refresh keeps Library open")
        let selectedIndex = try XCTUnwrap(a.spaceTabRows.firstIndex { $0.id == selected })
        let selectItem = try XCTUnwrap(menuItem(#selector(AppDelegate.selectTabAtIndex(_:)), in: menu, tag: selectedIndex))
        WindowOrdering.makeKeyAndOrderFront(window)
        XCTAssertTrue(app.validateUserInterfaceItem(selectItem))
        let tabShortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: selectItem.keyEquivalent,
            charactersIgnoringModifiers: selectItem.keyEquivalent, isARepeat: false, keyCode: 20))
        XCTAssertTrue(menu.performKeyEquivalent(with: tabShortcut))
        XCTAssertNil(a.libraryController, "Selecting the current tab through the Tab menu exits Library")
        XCTAssertEqual(a.session.id, selected)
        try footer(a)
        let sidebar = try XCTUnwrap(window.contentViewController?.children.compactMap { $0 as? SidebarViewController }.first)
        sidebar.selectRow(selected, modifiers: [])
        XCTAssertNil(a.libraryController, "Clicking the selected tab exits Library")
        XCTAssertEqual(a.session.id, selected)

        try command(#selector(AppDelegate.showBookmarks(_:)), owner: b)
        let bLibrary = try XCTUnwrap(b.libraryController)
        try footer(a)
        XCTAssertEqual(a.libraryState.section, .history)
        XCTAssertEqual(b.libraryState.section, .bookmarks)
        XCTAssertEqual(b.libraryState.scope, .profile(BrowserProfile.personalID))
        XCTAssertTrue(b.libraryController === bLibrary)
        await a.libraryController?.waitForRefresh()
        // The clear sheet stays bound to A even after B becomes the target browser.
        try command(#selector(AppDelegate.clearHistory(_:)), owner: a)
        WindowOrdering.makeKeyAndOrderFront(b.window)
        try await acceptSheet(on: window) { content in
            let range = try XCTUnwrap(self.findIdentifier("historyClearRange", in: content) as? NSPopUpButton)
            range.selectItem(withTag: BrowserLibraryStore.HistoryClearRange.all.rawValue)
        }
        try await eventually { window.attachedSheet == nil && a.libraryController?.groups.isEmpty == true }
        await a.libraryController?.waitForRefresh()
        let workRows = try await library.history(matching: "", limit: 500, profileID: profile.id)
        let personalRows = try await library.history(matching: "", limit: 500, profileID: BrowserProfile.personalID)
        XCTAssertTrue(workRows.isEmpty); XCTAssertEqual(personalRows.map(\.url), [swift])
        a.dismissLibrary()
        try command(#selector(AppDelegate.addBookmark(_:)), owner: a)
        try await eventually { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual((findIdentifier("bookmarkAddress", in: sheet.contentView) as? NSTextField)?.stringValue, rust.absoluteString)
        XCTAssertEqual((findIdentifier("bookmarkTitle", in: sheet.contentView) as? NSTextField)?.stringValue, a.session.title)
        a.libraryController?.escape()
        try await eventually { window.attachedSheet == nil }
        XCTAssertNotNil(a.libraryController)
        a.focusAddress()
        XCTAssertNil(a.libraryController)
        a.testingSetCommandBarQuery("Reading List")
        try await eventually { a.commandBarRows.contains { $0.id == "commandBar.command.showReadingList" } }
        a.testingChooseCommandBar(id: "commandBar.command.showReadingList", newTab: false)
        try await eventually { a.libraryController != nil && a.libraryState.section == .readingList }
        a.dismissLibrary()
        a.toggleSidebarCollapsed()
        a.showLibrary(.downloads)
        XCTAssertTrue(a.libraryController?.strip.sidebarHidden == true)
        a.libraryController?.strip.onSection(.history)
        XCTAssertEqual(a.libraryState.section, .history)
        a.dismissLibrary()
        XCTAssertTrue(a.sidebarPolicy.isCollapsed)
        a.toggleSidebarCollapsed()
        a.showLibrary(.downloads)
        a.willCommitSpaceSwipe()
        XCTAssertNil(a.libraryController)

        let foreground = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 400, height: 300),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
        foreground.isReleasedWhenClosed = false
        defer { foreground.close() }
        func assertBrowserForward(file: StaticString = #filePath, line: UInt = #line) {
            let key = AppActivation.isSuppressed ? TestHostKeyWindow.current : NSApp.keyWindow
            XCTAssertTrue(key === window || key?.sheetParent === window, "Library must bring its browser forward", file: file, line: line)
        }
        WindowOrdering.makeKeyAndOrderFront(window)
        WindowOrdering.makeKeyAndOrderFront(foreground)
        app.showHistory(nil)
        XCTAssertEqual(a.libraryState.section, .history)
        assertBrowserForward()
        a.dismissLibrary()
        WindowOrdering.makeKeyAndOrderFront(foreground)
        app.clearHistory(nil)
        try await eventually { window.attachedSheet != nil }
        assertBrowserForward()
        a.libraryController?.escape()
        try await eventually { window.attachedSheet == nil }
        a.dismissLibrary()

        try normal.selectTab(ids[0])
        a.splitSideBySide(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        let split = try XCTUnwrap(a.currentSplit)
        XCTAssertEqual(Set(split.tabIDs), Set(ids.prefix(2)))
        let readers = try split.tabIDs.map { id in
            let session = try XCTUnwrap(normal.sessionForTabID(id))
            session.reader.restore(ReaderArticle(url: rust, title: "Reading", byline: "", html: "<p>Library fixture</p>"),
                                   document: session.reader.documentGeneration)
            return try XCTUnwrap(ReaderPresenter.shared.overlayWindow(for: id))
        }
        a.activateSplitPane(ids[1])
        XCTAssertTrue(readers.allSatisfy(\.isVisible))
        try command(#selector(AppDelegate.showHistory(_:)), owner: a)
        XCTAssertTrue(readers.allSatisfy { !$0.isVisible }, "Library covers Readers in every split pane")
        let splitLibrary = try XCTUnwrap(a.libraryController)
        splitLibrary.collectionView.keyDown(with: try key(53, "\u{1b}", window: window))
        XCTAssertNil(a.libraryController, "Covered Readers cannot consume Library's Escape")
        try await eventually { readers.allSatisfy(\.isVisible) }
        XCTAssertEqual(a.currentSplit, split)
        XCTAssertEqual(a.session.id, ids[1])
        a.showLibrary(.history)
        try normal.selectTab(selected)
        await Task.yield()
        XCTAssertTrue(readers.allSatisfy { !$0.isVisible }, "Readers outside the selected split stay covered on exit")
        for id in split.tabIDs { ReaderPresenter.shared.hide(sessionID: id) }

        let privateWorkspace = workspace(.privateBrowsing)
        normal.attachCommandPeer(privateWorkspace)
        windowWorkspaces.append(privateWorkspace)
        let privateBrowser = try privateWorkspace.newWindow()
        try command(#selector(AppDelegate.showHistory(_:)), owner: privateBrowser)
        let privateLibrary = try XCTUnwrap(privateBrowser.libraryController)
        await privateLibrary.waitForRefresh()
        XCTAssertEqual(privateBrowser.libraryState.scope, .privateWindow)
        XCTAssertTrue(privateLibrary.groups.isEmpty)
        XCTAssertFalse(privateLibrary.allows(.clearHistory(.all)))
        app.clearHistory(nil)
        XCTAssertNil(privateBrowser.window?.attachedSheet)
        for selector in [#selector(AppDelegate.showBookmarks(_:)), #selector(AppDelegate.showReadingList(_:))] {
            try command(selector, owner: privateBrowser)
            await privateBrowser.libraryController?.waitForRefresh()
            XCTAssertTrue(privateBrowser.libraryController?.groups.isEmpty == true)
        }
        try command(#selector(AppDelegate.showDownloads(_:)), owner: privateBrowser)
        let downloads = try XCTUnwrap(privateBrowser.libraryController)
        // Exercise the public ownership contract without activating Quick Look in the test host.
        let panel = PreviewPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.previewController = downloads
        WindowOrdering.makeKeyAndOrderFront(panel)
        XCTAssertFalse(app.validateUserInterfaceItem(try XCTUnwrap(menuItem(#selector(AppDelegate.clearHistory(_:)), in: menu))))
        app.clearHistory(nil)
        XCTAssertEqual(privateBrowser.libraryState.section, .history)
        XCTAssertNil(privateBrowser.window?.attachedSheet)
        try command(#selector(AppDelegate.showDownloads(_:)), owner: privateBrowser)
        panel.previewController = privateBrowser.libraryController
        WindowOrdering.makeKeyAndOrderFront(panel)
        app.showBookmarks(nil)
        XCTAssertEqual(privateBrowser.libraryState.section, .bookmarks)
        XCTAssertEqual(privateBrowser.libraryState.scope, .privateWindow)
        XCTAssertTrue(b.libraryController === bLibrary)
        XCTAssertEqual(a.spaceTabRows.count, 3)
        XCTAssertFalse(a.libraryState.isOpen)
    }

    func testLibraryCompletesSectionActionsWithoutLosingItsCapturedProfile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("library-flow-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        XCTAssertTrue(library.isAvailable)
        let work = try await library.createProfile(name: "Work", symbol: "briefcase", color: "blue")
        let personal = BrowserProfile.personalID
        let workSpace = SpaceKey.persisted(.default(profileID: work.id))
        let personalSpace = SpaceKey.persisted(.default(profileID: personal))
        let rust = URL(string: "https://rust.example.invalid/guide")!
        let swift = URL(string: "https://swift.example.invalid/guide")!
        for (profile, url) in [(work.id, rust), (work.id, swift), (personal, rust)] {
            library.recordCommitted(sessionID: UUID(), navigationID: UUID(), url: url, date: Date(), privacy: .normal, profileID: profile)
        }
        _ = try await library.history(matching: "", limit: 500, profileID: work.id)
        let coordinator = DownloadCoordinator()
        coordinator.testing = true
        coordinator.refuse(url: URL(string: "https://files.example.invalid/report.pdf")!, isPrivate: false,
                           originURL: nil, protection: DownloadProtection(), reason: "Fixture")
        let download = try XCTUnwrap(coordinator.list.items.first)
        download.phase = .inProgress; download.expectedBytes = 1000; download.receivedBytes = 100
        let defaults = TestHostIsolation.defaults
        let keys = LibrarySection.allCases.map { "library.layout.\($0.rawValue)" } + ["library.lastSection"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) } } }
        for key in keys { defaults.removeObject(forKey: key) }
        let host = Host()
        var copied = ""
        var interactive = true
        var previewedURLs: [URL] = []
        let state = LibraryState(defaults: defaults)
        // Local Servers probe only these fixtures: a real sweep would list this Mac's servers.
        let vite = try PlaylistFixtureServer()
        defer { vite.stop() }
        vite.setRoutes(["/": "<html><head><title>Rain &amp; Co</title><script type=\"module\" src=\"/@vite/client\"></script></head></html>"])
        let docs = try PlaylistFixtureServer()
        defer { docs.stop() }
        docs.setRoutes(["/": "<html><head><title>API docs</title></head></html>"])
        let servers = LocalServersSource(library: library, ports: [Int(vite.port)], interval: .milliseconds(250))
        let controller = LibraryViewController(state: state, library: library, downloads: DownloadsSource(coordinator: coordinator), servers: servers, host: host, canInteract: { interactive }, presentPreview: { owner in
            // Exercise the real file leases and data source without a key-window Quick Look panel.
            previewedURLs = (0..<owner.numberOfPreviewItems(in: nil)).compactMap {
                owner.previewPanel(nil, previewItemAt: $0)?.previewItemURL
            }
        }, copyAddress: { copied = $0 })
        servers.isShown = { true } // This window sits off screen, where it never counts as visible.
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 900, height: 620), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.orderFront(nil)
        defer { controller.invalidate(); window.contentViewController = nil; window.close() }
        let otherHost = Host()
        let other = LibraryViewController(state: LibraryState(defaults: defaults), library: library, downloads: DownloadsSource(coordinator: coordinator), host: otherHost)
        defer { other.invalidate() }

        func show(_ section: LibrarySection, profile: UUID = work.id) async {
            controller.open(section, originSpace: profile == work.id ? workSpace : personalSpace, scope: .profile(profile))
            await controller.waitForRefresh()
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func rows() -> [RainMac.LibraryItem] { controller.groups.flatMap(\.items) }
        func materializeFirstItem(list: Bool) async throws {
            try await eventually {
                window.contentView?.layoutSubtreeIfNeeded()
                controller.collectionView.layoutSubtreeIfNeeded()
                guard let row = rows().first,
                      let cell = controller.collectionView.item(at: IndexPath(item: 0, section: 0)) as? LibraryCardItem else { return false }
                let title = row.title.isEmpty ? row.url.absoluteString : row.title
                return cell.usesListLayout == list && cell.titleLabel.stringValue == title
            }
        }

        await show(.history)
        XCTAssertEqual(Set(rows().map(\.url)), Set([rust, swift]))
        // Regression: registering before leaving the legacy grid caused a nib lookup for "list".
        try await materializeFirstItem(list: true)
        controller.setLayout(.cards)
        try await materializeFirstItem(list: false)
        controller.setLayout(.list)
        try await materializeFirstItem(list: true)
        controller.setQuery("rust")
        await controller.waitForRefresh()
        XCTAssertEqual(rows().map(\.url), [rust])
        XCTAssertEqual(state.profileName, "Work")
        let historyID = try XCTUnwrap(rows().first?.id)
        controller.select(ids: [historyID])
        await controller.perform(.copyAddress)
        XCTAssertEqual(copied, rust.absoluteString)
        try invoke("Open", in: controller.menuItems())
        try await eventually { host.closes == 1 }
        XCTAssertEqual(host.opens.last, rust)
        XCTAssertFalse(state.isOpen); XCTAssertEqual(host.closes, 1)
        await show(.history)
        controller.select(ids: [historyID])
        // Deliver directly to the responder: this offscreen window need not be key.
        controller.collectionView.keyDown(with: try key(36, "\r", window: window))
        try await eventually { host.closes == 2 }
        XCTAssertEqual(host.opens.last, rust)
        await show(.history)
        other.open(.history, originSpace: personalSpace, scope: .profile(personal))
        await other.waitForRefresh()
        XCTAssertEqual(other.groups.flatMap(\.items).count, 1)
        XCTAssertEqual(state.scope, .profile(work.id))
        controller.confirmClearHistory()
        try await acceptSheet(on: window) { content in
            let range = try XCTUnwrap(self.findIdentifier("historyClearRange", in: content) as? NSPopUpButton)
            range.selectItem(withTag: BrowserLibraryStore.HistoryClearRange.all.rawValue)
        }
        try await eventually { rows().isEmpty && window.attachedSheet == nil }
        let personalHistory = try await library.history(matching: "", limit: 500, profileID: personal)
        let workHistory = try await library.history(matching: "", limit: 500, profileID: work.id)
        XCTAssertEqual(personalHistory.count, 1); XCTAssertTrue(workHistory.isEmpty)

        await show(.bookmarks)
        controller.presentAddBookmark(url: rust, title: "Rust")
        try await acceptSheet(on: window) { content in
            let title = try XCTUnwrap(self.findIdentifier("bookmarkTitle", in: content) as? NSTextField)
            let address = try XCTUnwrap(self.findIdentifier("bookmarkAddress", in: content) as? NSTextField)
            XCTAssertEqual(title.stringValue, "Rust"); XCTAssertEqual(address.stringValue, rust.absoluteString)
        }
        try await eventually { rows().count == 1 && window.attachedSheet == nil }
        controller.presentAddBookmark(url: swift, title: "Swift")
        try await acceptSheet(on: window)
        try await eventually { rows().count == 2 && window.attachedSheet == nil }
        let a = try XCTUnwrap(rows().first { $0.url == rust }?.id)
        let b = try XCTUnwrap(rows().first { $0.url == swift }?.id)
        controller.select(ids: [a])
        try invoke("Rename…", in: controller.menuItems())
        try await acceptSheet(on: window) { content in
            let title = try XCTUnwrap(self.findIdentifier("bookmarkTitle", in: content) as? NSTextField)
            title.stringValue = "Rust Reference"
        }
        try await eventually { rows().first { $0.id == a }?.title == "Rust Reference" && window.attachedSheet == nil }
        XCTAssertEqual(rows().first { $0.id == a }?.title, "Rust Reference")
        await controller.perform(.reorder([b, a]))
        XCTAssertEqual(rows().map(\.id), [b, a])
        try await materializeFirstItem(list: false)
        controller.setLayout(.list)
        try await materializeFirstItem(list: true)
        XCTAssertEqual(state.selection, [a])
        let selectAll = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        controller.collectionView.keyDown(with: selectAll)
        XCTAssertEqual(state.selection, [a, b])
        XCTAssertFalse(controller.allows(.moveUp)); XCTAssertFalse(controller.allows(.moveDown))
        controller.select(ids: [b])
        interactive = false
        await controller.perform(.remove)
        XCTAssertEqual(rows().map(\.id), [b, a])
        interactive = true
        window.makeFirstResponder(controller.collectionView)
        controller.collectionView.keyDown(with: try key(51, "\u{7f}", window: window))
        try await acceptSheet(on: window)
        try await eventually { rows().map(\.id) == [a] && window.attachedSheet == nil }
        XCTAssertEqual(rows().map(\.id), [a])
        let personalBookmarks = try await library.bookmarks(profileID: personal)
        XCTAssertTrue(personalBookmarks.isEmpty)
        controller.close()
        let restored = LibraryState(defaults: defaults)
        restored.open(section: .bookmarks, originSpace: workSpace, scope: .profile(work.id))
        XCTAssertEqual(restored.layout, .list)
        await show(.bookmarks)
        XCTAssertEqual(state.layout, .list)
        try await materializeFirstItem(list: true)
        controller.setLayout(.cards)
        try await materializeFirstItem(list: false)
        XCTAssertEqual(state.selection, [])

        let reading = try await library.addToReadingList(url: rust, title: "Read Rust", privacy: .normal, profileID: work.id)
        _ = try await library.addToReadingList(url: swift, title: "Personal Swift", privacy: .normal, profileID: personal)
        await show(.readingList)
        controller.select(ids: [reading.id]); await controller.perform(.openInNewTab)
        let readBack = try await library.readingList(profileID: work.id)
        XCTAssertEqual(readBack.first?.isRead, true)
        XCTAssertEqual(host.opens.last, rust)
        await show(.readingList)
        controller.strip.onFilter(true); await controller.waitForRefresh()
        XCTAssertTrue(rows().isEmpty)
        controller.strip.onFilter(false); await controller.waitForRefresh()
        controller.select(ids: [reading.id]); await controller.perform(.markRead(false))
        controller.strip.onFilter(true); await controller.waitForRefresh()
        XCTAssertEqual(rows().map(\.id), [reading.id])
        controller.select(ids: [reading.id]); controller.confirmRemove()
        try await eventually { window.attachedSheet != nil }
        controller.collectionView.keyDown(with: try key(53, "\u{1b}", window: window))
        try await eventually { window.attachedSheet == nil }
        XCTAssertTrue(state.isOpen); XCTAssertEqual(rows().map(\.id), [reading.id])
        controller.confirmRemove()
        try await acceptSheet(on: window)
        try await eventually { rows().isEmpty && window.attachedSheet == nil }

        await show(.downloads)
        XCTAssertEqual(rows().first?.progress, 0.1)
        let count = controller.presentationCount
        let progressStarted = ContinuousClock.now
        for index in 1...20 {
            download.receivedBytes = Int64(100 + index * 20)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await eventually { rows().first?.progress == 0.5 }
        let elapsed = progressStarted.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        XCTAssertLessThanOrEqual(controller.presentationCount - count, Int(seconds * 4) + 1, "Progress is coalesced instead of repainting on every byte update")
        XCTAssertEqual(rows().first?.progress, 0.5)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.collectionView.layoutSubtreeIfNeeded()
        if let cell = controller.collectionView.item(at: IndexPath(item: 0, section: 0)) as? LibraryCardItem {
            XCTAssertEqual(cell.progress.doubleValue, 0.5)
        } else { XCTFail("The offscreen Downloads card should be materialized") }
        download.phase = .completed
        download.destination = root.appendingPathComponent("report.txt")
        await controller.refresh()
        controller.select(ids: [download.id])
        XCTAssertFalse(controller.allows(.preview), "Missing files cannot start file access")
        try Data("fixture".utf8).write(to: download.destination!)
        await controller.refresh()
        XCTAssertTrue(controller.allows(.preview))
        window.makeFirstResponder(controller.collectionView)
        controller.collectionView.keyDown(with: try key(49, " ", window: window))
        XCTAssertEqual(previewedURLs, [download.destination!])
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 1)
        controller.collectionView.keyDown(with: try key(53, "\u{1b}", window: window))
        XCTAssertEqual(controller.numberOfPreviewItems(in: nil), 0)
        XCTAssertTrue(state.isOpen)
        await controller.perform(.remove)
        XCTAssertTrue(FileManager.default.fileExists(atPath: download.destination!.path), "Remove only removes the list entry")
        XCTAssertTrue(rows().isEmpty)

        for section in [LibrarySection.history, .bookmarks, .readingList] {
            controller.open(section, originSpace: .ephemeral(UUID()), scope: .privateWindow)
            await controller.waitForRefresh()
            XCTAssertTrue(rows().isEmpty)
            await controller.perform(.clearHistory(.all))
            await controller.perform(.add(swift, "Private"))
            XCTAssertFalse(controller.allows(.remove))
        }
        let privateRequest = LibraryRequest(windowID: state.windowID, originSpace: state.originSpace,
                                            scope: .privateWindow, generation: state.generation,
                                            query: "", unreadOnly: false, sort: .original, isCurrent: { true })
        do {
            _ = try await BookmarksSource(library: library).perform(.add(swift, "Private"), items: [], request: privateRequest)
            XCTFail("The source must reject private writes even without UI validation")
        } catch { XCTAssertEqual(error as? BrowserLibraryStore.LibraryError, .privateBrowsingRejected) }
        let retainedHistory = try await library.history(matching: "", limit: 500, profileID: personal)
        let retainedBookmarks = try await library.bookmarks(profileID: work.id)
        XCTAssertEqual(retainedHistory.count, 1); XCTAssertEqual(retainedBookmarks.map(\.id), [a])
        coordinator.refuse(url: swift, isPrivate: true, originURL: nil, protection: DownloadProtection(), reason: "Fixture")
        controller.open(.downloads, originSpace: .ephemeral(UUID()), scope: .privateWindow)
        await controller.waitForRefresh()
        XCTAssertEqual(rows().count, 1, "Downloads are shared even in a private Library")
        controller.select(ids: Set(rows().map(\.id))); await controller.perform(.remove)
        XCTAssertTrue(rows().isEmpty)
        await show(.bookmarks)
        controller.setQuery("Rust"); await controller.waitForRefresh()
        controller.escape(); await controller.waitForRefresh()
        XCTAssertTrue(state.isOpen); XCTAssertTrue(state.query.isEmpty)
        controller.escape(); XCTAssertFalse(state.isOpen)

        // Local Servers:
        // one server on a swept port, one known only from History, both read over HTTP.
        let docsVisit = URL(string: "http://localhost:\(docs.port)/reference")!
        library.recordCommitted(sessionID: UUID(), navigationID: UUID(), url: docsVisit, date: Date(), privacy: .normal, profileID: work.id)
        try await eventuallyAsync { try await library.history(matching: "localhost", limit: 10, profileID: work.id).map(\.url).contains(docsVisit) }
        await show(.servers)
        let grid = try XCTUnwrap(findAccessibility("serversGrid", in: controller.view), "Local Servers is a tile grid")
        XCTAssertFalse(grid.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(controller.collectionView.enclosingScrollView?.isHidden == true)
        let found = rows().sorted { $0.url.port ?? 0 < $1.url.port ?? 0 }
        XCTAssertEqual(Set(found.map(\.url)), [URL(string: "http://localhost:\(vite.port)/")!, URL(string: "http://localhost:\(docs.port)/")!])
        let viteRow = try XCTUnwrap(found.first { $0.url.port == Int(vite.port) })
        XCTAssertEqual(viteRow.title, "Rain & Co")
        XCTAssertEqual(viteRow.secondary, "localhost:\(vite.port) · Vite")
        XCTAssertEqual(found.first { $0.url.port == Int(docs.port) }?.title, "API docs")
        XCTAssertFalse(controller.allows(.remove), "There is nothing to remove from Local Servers")
        controller.select(ids: [viteRow.id])
        await controller.perform(.copyAddress)
        XCTAssertEqual(copied, "http://localhost:\(vite.port)/")
        // A private window lists servers but never reads the profile's History.
        controller.open(.servers, originSpace: .ephemeral(UUID()), scope: .privateWindow)
        await controller.waitForRefresh()
        XCTAssertEqual(rows().map(\.url), [viteRow.url], "Only the swept server, not the History-only one")
        await show(.servers)
        XCTAssertEqual(rows().count, 2)
        // While the section is shown it refreshes: a server that stops leaves the list.
        controller.select(ids: [viteRow.id])
        docs.stop()
        try await eventually { rows().map(\.url) == [viteRow.url] }
        XCTAssertEqual(state.selection, [viteRow.id], "The selection survives a refresh")
        try invoke("Open", in: controller.menuItems())
        try await eventually { host.opens.last == viteRow.url }
    }

    func testServersButtonShowsWhileServersRunAndOpensThem() async throws {
        let monitor = LocalServersMonitor.shared
        defer { monitor.resetForTesting() }
        let vite = try PlaylistFixtureServer()
        defer { vite.stop() }
        vite.setRoutes(["/": "<html><head><title>Pumpkin</title><script type=\"module\" src=\"/@vite/client\"></script></head></html>"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("servers-button-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        windowRoot = root
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(mode: .normal, library: library, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .normal),
                           rulesLoader: { _ in [] }, webViewFactory: { configuration in
                configuration.websiteDataStore = .nonPersistent()
                return WKWebView(frame: .zero, configuration: configuration)
            })
        }, sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        windowWorkspaces.append(workspace)
        let controller = try workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -2000, y: -2000, width: 1100, height: 640), display: false)
        WindowOrdering.makeKeyAndOrderFront(window)
        await UIReviewSnapshots.pump(10)
        let button = try XCTUnwrap(findAccessibility("sidebar.localServers", in: controller.window?.contentView) as? NSButton)
        XCTAssertTrue(button.isHiddenOrHasHiddenAncestor, "No servers, no button")
        monitor.portsForTesting = [Int(vite.port)]
        monitor.refresh(sweepingAfter: .zero)
        try await eventually { monitor.servers.map(\.port) == [Int(vite.port)] }
        try await eventually { controller.window?.contentView?.layoutSubtreeIfNeeded(); return !button.isHiddenOrHasHiddenAncestor }
        button.performClick(nil)
        XCTAssertEqual(controller.serversPopoverForTesting?.isShown, true)
        let model = controller.serversPopoverModelForTesting
        XCTAssertEqual(model.servers.map(\.title), ["Pumpkin"])
        // A New Tab goes to the server in place.
        let tab = controller.session.id
        model.onOpen(try XCTUnwrap(model.servers.first).id, false)
        try await eventually { controller.session.committedURL == URL(string: "http://localhost:\(vite.port)/") }
        XCTAssertEqual(controller.session.id, tab)
        XCTAssertNotEqual(controller.serversPopoverForTesting?.isShown, true)
        button.performClick(nil)
        model.onShowAll()
        XCTAssertNotNil(controller.libraryController)
        XCTAssertEqual(controller.libraryState.section, .servers)
        controller.dismissLibrary()
        // The button leaves with the last server.
        vite.stop()
        monitor.refresh(sweepingAfter: .seconds(60))
        try await eventually { monitor.servers.isEmpty }
        try await eventually { controller.window?.contentView?.layoutSubtreeIfNeeded(); return button.isHiddenOrHasHiddenAncestor }
    }

    func testRefreshBarrierAndPresentationLifetimeDiscardStaleLoads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("library-lifetime-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("library.sqlite"))
        let url = URL(string: "https://lifetime.example.invalid")!
        try await store.recordVisit(url: url, title: "Lifetime", date: Date(), privacy: .normal)
        var gate: ReadGate?
        var bookmarkGates: [ReadGate] = []
        var bookmarkReads = 0
        let library = BrowserLibraryController(open: {
            BrowserLibraryController.Operations(
                recordVisit: { url, title, date, profile in try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profile) },
                updateTitle: { _, _, _ in },
                history: { query, limit, profile in
                    if let gate { await gate.wait() }
                    return try await store.history(matching: query, limit: limit, profileID: profile)
                },
                clearHistory: { profile in try await store.clearHistory(privacy: .normal, profileID: profile) },
                bookmarks: BrowserLibraryController.BookmarkOperations(
                    list: { profile in
                        bookmarkReads += 1
                        if !bookmarkGates.isEmpty { await bookmarkGates.removeFirst().wait() }
                        return try await store.bookmarks(profileID: profile)
                    },
                    add: { url, title, profile in try await store.addBookmark(url: url, title: title, privacy: .normal, profileID: profile) },
                    rename: { id, title, profile in try await store.renameBookmark(id: id, title: title, privacy: .normal, profileID: profile) },
                    remove: { id, profile in try await store.removeBookmark(id: id, privacy: .normal, profileID: profile) },
                    reorder: { ids, profile in try await store.reorderBookmarks(ids: ids, privacy: .normal, profileID: profile) }
                )
            )
        })
        await library.start()
        let host = Host()
        let downloads = DownloadsSource(list: DownloadList(), cancel: { _ in }, retry: { _ in }, remove: { _ in })
        let defaults = TestHostIsolation.defaults
        let previous = defaults.object(forKey: "library.lastSection")
        defer {
            if let previous { defaults.set(previous, forKey: "library.lastSection") }
            else { defaults.removeObject(forKey: "library.lastSection") }
        }
        var interactive = false
        let controller = LibraryViewController(state: LibraryState(defaults: defaults), library: library, downloads: downloads, host: host, canInteract: { interactive })
        defer { controller.invalidate() }
        let space = SpaceKey.persisted(.default(profileID: BrowserProfile.personalID))
        controller.open(.history, originSpace: space, scope: .profile(BrowserProfile.personalID))
        await controller.waitForRefresh()
        let id = try XCTUnwrap(controller.groups.flatMap(\.items).first?.id)
        controller.select(ids: [id])
        XCTAssertFalse(controller.allows(.open))
        interactive = true
        XCTAssertTrue(controller.allows(.open), "A read completed behind an overlay must remain usable")
        controller.run(.openInNewTab)
        controller.invalidate()
        await Task.yield()
        XCTAssertTrue(host.opens.isEmpty, "A queued action must not open into a closed owner")
        XCTAssertTrue(controller.groups.isEmpty)

        let first = try await library.addBookmark(url: url, title: "First", privacy: .normal)
        let second = try await library.addBookmark(url: URL(string: "https://second.example.invalid")!, title: "Second", privacy: .normal)
        controller.open(.bookmarks, originSpace: space, scope: .profile(BrowserProfile.personalID))
        await controller.waitForRefresh()
        controller.select(ids: [first.id])
        let before = bookmarkReads
        let authoritative = ReadGate(), coalesced = ReadGate()
        bookmarkGates = [authoritative, coalesced]
        defer { authoritative.release(); coalesced.release() }
        var reorderReturned = false
        let reordering = Task {
            await controller.perform(.reorder([second.id, first.id]))
            reorderReturned = true
        }
        await authoritative.waitUntilEntered()
        // A store notification and an explicit refresh arrive while perform awaits its rows.
        _ = try await library.renameBookmark(id: first.id, title: "Updated", privacy: .normal)
        let refreshStarted = expectation(description: "Competing refresh requested")
        let competing = Task {
            refreshStarted.fulfill()
            await controller.refresh()
        }
        await fulfillment(of: [refreshStarted], timeout: 2)
        XCTAssertEqual(bookmarkReads, before + 1, "Concurrent refreshes must coalesce behind the authoritative load")
        authoritative.release()
        await coalesced.waitUntilEntered()
        XCTAssertFalse(reorderReturned, "An observer refresh cannot release perform before the rows are applied")
        coalesced.release()
        await reordering.value
        await competing.value
        XCTAssertEqual(controller.groups.flatMap(\.items).map(\.id), [second.id, first.id])
        XCTAssertEqual(controller.groups.flatMap(\.items).last?.title, "Updated")
        controller.invalidate()

        let closingGate = ReadGate(); gate = closingGate
        controller.open(.history, originSpace: space, scope: .profile(BrowserProfile.personalID))
        let closing = Task { await controller.waitForRefresh() }
        await closingGate.waitUntilEntered()
        controller.invalidate()
        closingGate.release()
        await closing.value
        XCTAssertTrue(controller.groups.isEmpty, "A read cannot repopulate a closed Library")

        let loadingGate = ReadGate(); gate = loadingGate
        controller.open(.history, originSpace: space, scope: .profile(BrowserProfile.personalID))
        let loading = Task { await controller.waitForRefresh() }
        await loadingGate.waitUntilEntered()
        controller.open(.history, originSpace: .ephemeral(UUID()), scope: .privateWindow)
        await controller.waitForRefresh()
        loadingGate.release()
        await loading.value
        XCTAssertEqual(controller.state.scope, .privateWindow)
        XCTAssertTrue(controller.groups.isEmpty, "A superseded profile read cannot populate a private Library")
        controller.invalidate()
    }

    private func eventuallyAsync(_ predicate: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try await !predicate() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), "Timed out waiting for Library UI", file: file, line: line)
    }

    private func acceptSheet(on window: NSWindow, configure: (NSView?) throws -> Void = { _ in }) async throws {
        try await eventually { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try configure(sheet.contentView)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }

    private func findAccessibility(_ identifier: String, in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view.accessibilityIdentifier() == identifier { return view }
        return view.subviews.lazy.compactMap { self.findAccessibility(identifier, in: $0) }.first
    }

    private func findIdentifier(_ identifier: String, in view: NSView?) -> NSView? {
        guard let view else { return nil }
        if view.identifier?.rawValue == identifier { return view }
        return view.subviews.lazy.compactMap { self.findIdentifier(identifier, in: $0) }.first
    }

    private func invoke(_ title: String, in items: [NSMenuItem]) throws {
        let item = try XCTUnwrap(items.first { $0.title == title })
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    private func key(_ code: UInt16, _ characters: String, window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: characters,
                                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private final class ReadGate {
        private var entered = false
        private var released = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var reader: CheckedContinuation<Void, Never>?
        func wait() async {
            entered = true
            let waiters = entryWaiters; entryWaiters = []
            for waiter in waiters { waiter.resume() }
            if released { return }
            await withCheckedContinuation { reader = $0 }
        }
        func waitUntilEntered() async {
            if entered { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }
        func release() { released = true; reader?.resume(); reader = nil }
    }

    private final class Host: LibraryHost {
        var opens: [URL] = []
        var closes = 0
        func open(_ url: URL) { opens.append(url) }
        func close() { closes += 1 }
    }
}
