// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import WebKit
import XCTest
@testable import RainMac

/// Command bar presentation, navigation, and the empty-tab start page.
@MainActor
final class CommandBarFlowTests: XCTestCase {
    private final class VisitLog {
        var urls: [URL] = []
    }

    private final class LoadBox {
        var urls: [URL] = []
        var onLoad: (() -> Void)?
    }

    private final class CallCount {
        var bookmarks = 0
        var history = 0
    }

    @MainActor
    private final class ResumeBox {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var started = false

        func park() async {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
                started = true
            }
        }

        func resumeAll() {
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private var workspaces: [BrowserWorkspace] = []
    private var suites: [String] = []
    private var profileStores: [UUID] = []
    private var savedTabbing = false

    override func setUp() {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    override func tearDown() async throws {
        CommandBarFeatures.resetForTesting()
        for workspace in workspaces {
            for controller in workspace.controllers {
                if let window = controller.window, let sheet = window.attachedSheet {
                    window.endSheet(sheet)
                }
            }
        }
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing)
        for id in profileStores {
            await UIReviewSnapshots.removeWebsiteDataStore(id)
        }
        profileStores = []
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites = []
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        await UIReviewSnapshots.pump(2)
    }

    func testExternalDropsOpenTabsAndSubmitAddressText() async throws {
        let workspace = makeWorkspace()
        let controller = try workspace.newWindow()
        let root = try XCTUnwrap(controller.window?.contentView)
        let sidebar = try XCTUnwrap(find("sidebar", in: root) as? SidebarBackdrop)
        let board = NSPasteboard(name: .init("rain.drop.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        var count = controller.sidebarModel.normal.count
        for (type, text) in [(NSPasteboard.PasteboardType.URL, "https://example.com/image"), (.string, "example.org/path")] {
            board.clearContents()
            board.setString(text, forType: type)
            XCTAssertTrue(sidebar.acceptURLDrop(from: board))
            count += 1
            XCTAssertEqual(controller.sidebarModel.normal.count, count)
        }
        controller.focusAddress()
        await UIReviewSnapshots.pump(3)
        XCTAssertNil(controller.window?.toolbar)
        // The field lives over the page (`mac-card-chrome` D4), not in the strip.
        let field = controller.toolbarAddress.field
        XCTAssertTrue(field.isDescendant(of: controller.libraryPageHostForTesting))
        for text in ["https://example.com/dropped", "rain browser search"] {
            board.clearContents()
            board.setString(text, forType: .string)
            XCTAssertTrue(field.acceptDrop(from: board))
            await UIReviewSnapshots.pump(3)
            XCTAssertEqual(controller.session.addressText, AddressResolver.resolve(text, engine: .current)?.absoluteString)
            XCTAssertEqual(controller.sidebarModel.normal.count, count)
        }
        board.clearContents()
        board.setString("ordinary search terms", forType: .string)
        XCTAssertFalse(sidebar.acceptURLDrop(from: board))
    }

    func testCommandLWhileLibrarySuspendedOpensTheBarAndNavigates() async throws {
        // The field rises over the Start Page (a blank New Tab in the Address Field style keeps it resting).
        let newTabStyle = BrowserAppearanceSettings.shared.newTabStyle
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        defer { BrowserAppearanceSettings.shared.newTabStyle = newTabStyle }
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { _, _, _, _ in throw BrowserLibraryController.Failure.suspended },
                updateTitle: { _, _, _ in throw BrowserLibraryController.Failure.suspended },
                history: { _, _, _ in throw BrowserLibraryController.Failure.suspended },
                clearHistory: { _ in throw BrowserLibraryController.Failure.suspended },
                bookmarks: Self.refusingBookmarks()
            )
        }
        await library.start()
        library.suspend()
        let loads = LoadBox()
        let workspace = makeWorkspace(library: library) { configuration in
            let view = RecordingWebView(frame: .zero, configuration: configuration)
            view.onLoad = { url in
                loads.urls.append(url)
                loads.onLoad?()
            }
            return view
        }
        let controller = try open(workspace)
        XCTAssertFalse(workspace.commandsSuspended)

        controller.focusAddress()
        // Full-gate focus acquisition is asynchronous; await the editor before simulating typing.
        try await waitForAddressEditor(in: controller)
        let field = try XCTUnwrap(find("addressField", in: controller.window?.contentView?.superview) as? NSTextField)
        XCTAssertFalse(controller.isCommandBarPresented)
        field.stringValue = "a"
        field.currentEditor()?.string = "a"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertTrue(controller.isCommandBarPresented)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        // Escape closes the suggestions first and keeps the text; on the New Tab page the next
        // one clears it and the docked field keeps the keyboard (`mac-new-tab-page` D4).
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        XCTAssertFalse(controller.isCommandBarPresented)
        XCTAssertTrue(controller.commandBarFieldIsFocused)
        XCTAssertEqual(field.stringValue, "a")
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        XCTAssertEqual(controller.toolbarAddress.query, "")
        XCTAssertEqual(controller.addressPresentation, .docked)
        XCTAssertNotEqual(controller.addressPresentation, .raised(cover: true))
        // Tabs mode raises the field, focused and empty, with the open tabs listed under it.
        controller.searchTabs(nil)
        XCTAssertTrue(controller.isCommandBarPresented)
        XCTAssertTrue(controller.commandBarFieldIsFocused)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(controller.commandBarRows.count, controller.spaceTabRows.count)
        XCTAssertTrue(controller.commandBarRows.allSatisfy { if case .tab = $0 { return true }; return false })
        // An unmatched Tabs query must never become an address submission, including ⌘Return.
        let toolbarField = try XCTUnwrap(field as? ToolbarAddressField)
        controller.testingSetCommandBarQuery("no-matching-tab.example.invalid")
        let tabsEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertTrue(controller.commandBarRows.isEmpty)
        let originalID = controller.session.id
        let originalURL = controller.session.committedURL
        let originalCount = controller.spaceTabRows.count
        for selector in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))] {
            XCTAssertEqual(field.delegate?.control?(field, textView: tabsEditor, doCommandBy: selector), true)
            await UIReviewSnapshots.pump(3)
            XCTAssertTrue(controller.isCommandBarPresented)
            XCTAssertTrue(controller.commandBarFieldIsFocused)
            XCTAssertEqual(controller.session.id, originalID)
            XCTAssertEqual(controller.session.committedURL, originalURL)
            XCTAssertEqual(controller.spaceTabRows.count, originalCount)
            XCTAssertTrue(loads.urls.isEmpty)
        }
        controller.testingCommandBarClickOutside()

        // Focus alone must expose and select the complete path before any text-change notification.
        let focusedURL = URL(string: "https://focus.example.invalid/path?q=rain#section")!
        controller.session.replaceCommittedURL(focusedURL)
        controller.session.addressText = focusedURL.absoluteString
        controller.window?.makeFirstResponder(nil)
        await UIReviewSnapshots.pump(3)
        // Exercise the real responder entry without sending a text-change notification.
        toolbarField.focusArmed = true
        XCTAssertTrue(controller.window?.makeFirstResponder(field) == true)
        let focusedEditor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        XCTAssertEqual(focusedEditor.string, focusedURL.absoluteString)
        XCTAssertEqual(focusedEditor.selectedRange(), NSRange(location: 0, length: focusedURL.absoluteString.utf16.count))
        let submitted = expectation(description: "focused URL retains path")
        loads.onLoad = { submitted.fulfill() }
        XCTAssertEqual(field.delegate?.control?(field, textView: focusedEditor,
            doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        await fulfillment(of: [submitted], timeout: 2)
        XCTAssertEqual(loads.urls.last, focusedURL)
        loads.onLoad = nil
        loads.urls = []

        let destination = URL(string: "https://open.example.invalid/go")!
        controller.focusAddress()
        XCTAssertFalse(controller.isCommandBarPresented)
        XCTAssertEqual(controller.commandBarQuery, controller.session.addressText)
        controller.testingSetCommandBarQuery(destination.absoluteString)
        XCTAssertEqual(controller.commandBarRows.first?.id, "commandBar.address")

        let loaded = expectation(description: "suspended library still navigates")
        loads.onLoad = { loaded.fulfill() }
        controller.testingActivateCommandBar(newTab: false)
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(loads.urls, [destination])
        XCTAssertFalse(controller.isCommandBarPresented)
        XCTAssertEqual(controller.session.addressText, destination.absoluteString)
    }

    func testClearedHistoryRemovesStartPageSuggestionsWithoutWindowFocus() async throws {
        let url = URL(string: "https://frequent.example/path")!
        var rows = [BrowserLibraryStore.HistoryEntry(id: UUID(), url: url, title: "Frequent", visitCount: 3, lastVisit: Date())]
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { _, _, _, _ in },
                updateTitle: { _, _, _ in },
                history: { _, _, _ in rows },
                clearHistory: { _ in rows = [] },
                frequentHistory: { _, _ in rows }
            )
        }
        await library.start()
        let workspace = makeWorkspace(library: library)
        let window = try open(workspace)
        window.scheduleStartPageReload()
        for _ in 0..<100 {
            if !window.startPageSuggestions.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(window.startPageSuggestions.map(\.url), [url])
        try await library.clearHistory(profileID: try XCTUnwrap(window.spaceKey?.profileID))
        // No focus change or explicit refresh: the library revision must drive this.
        for _ in 0..<100 {
            if window.startPageSuggestions.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(window.startPageSuggestions.isEmpty)
    }

    func testNewTabShowsTheStartPageAndRestoresAsAnEmptyTab() async throws {
        // The Start Page style (Settings ▸ Appearance ▸ New Tab); Address Field is the default.
        let newTabStyle = BrowserAppearanceSettings.shared.newTabStyle
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        defer { BrowserAppearanceSettings.shared.newTabStyle = newTabStyle }
        let visits = VisitLog()
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { url, _, _, _ in visits.urls.append(url) },
                updateTitle: { _, _, _ in },
                history: { _, _, _ in [] },
                clearHistory: { _ in }
            )
        }
        await library.start()
        XCTAssertTrue(library.isAvailable)
        let workspace = makeWorkspace(library: library)
        let controller = try open(workspace)
        let previous = controller.session.id
        let created = try workspace.newTab(from: controller)
        XCTAssertTrue(created === controller)
        XCTAssertNotEqual(created.session.id, previous)
        XCTAssertNil(created.session.committedURL)
        XCTAssertFalse(created.session.showingPage)
        XCTAssertNil(created.session.emitHistoryVisit(for: nil))
        XCTAssertFalse(created.isCommandBarPresented)
        XCTAssertEqual(created.commandBarQuery, "")
        await UIReviewSnapshots.pump(3)
        XCTAssertTrue(created.commandBarFieldIsFocused)

        // ⌘Return on an empty tab duplicates it through the empty-tab path, without about:blank.
        let emptyID = created.session.id
        let beforeDuplicate = created.spaceTabRows.count
        var failures: [Error] = []
        workspace.onFailure = { failures.append($0) }
        created.searchTabs(nil)
        let emptyRow = try XCTUnwrap(created.commandBarRows.first { $0.id == "commandBar.tab.\(emptyID.uuidString)" })
        created.testingChooseCommandBar(id: emptyRow.id, newTab: true)
        await UIReviewSnapshots.pump(5)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertNotEqual(created.session.id, emptyID)
        XCTAssertEqual(created.spaceTabRows.count, beforeDuplicate + 1)
        XCTAssertTrue(created.spaceTabRows.contains { $0.id == emptyID })
        XCTAssertNil(created.session.committedURL)
        XCTAssertEqual(created.session.addressText, "")
        XCTAssertFalse(created.session.showingPage)
        XCTAssertTrue(created.commandBarFieldIsFocused)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(300))
        while clock.now < deadline, visits.urls.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(visits.urls, [])

        let snapshot = try workspace.captureSnapshot()
        let tab = try XCTUnwrap(snapshot.spaces.flatMap(\.tabs).first { $0.id == created.session.id })
        XCTAssertNil(tab.url)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(SessionSnapshot2.self, from: data)
        XCTAssertNil(decoded.spaces.flatMap(\.tabs).first { $0.id == created.session.id }?.url)

        let restored = makeWorkspace()
        try restored.restore(snapshot: decoded)
        let again = try XCTUnwrap(restored.controllers.first { $0.session.id == created.session.id })
        again.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        XCTAssertNil(again.session.committedURL)
        XCTAssertFalse(again.session.showingPage)
        XCTAssertNotNil(find("startPage", in: again.window?.contentView))
        // Restore never opens the bar: run the ordering path, then settle the queues.
        WindowOrdering.makeKeyAndOrderFront(again.window)
        await UIReviewSnapshots.pump(3)
        XCTAssertFalse(again.isCommandBarPresented)
        // Restoring a window must never arm the editable toolbar field.
        let toolbarField = try XCTUnwrap(find("addressField", in: again.window?.contentView?.superview))
        let launchTarget = try XCTUnwrap(again.window?.initialFirstResponder)
        XCTAssertFalse(launchTarget === toolbarField)
        XCTAssertTrue(again.window?.firstResponder !== toolbarField)
        // Launching onto a blank New Tab focuses its docked field, as the resting field does in
        // the Address Field style (`mac-new-tab-page` D2); the window's launch target stays inert.
        XCTAssertTrue(again.commandBarFieldIsFocused)
        XCTAssertEqual(launchTarget.canBecomeKeyView, false)

        // A restored page: once the web view mounts and the page commits, launch focus
        // hands over to it so typing and scrolling reach the page.
        let live = makeWorkspace(webView: { LocalBlankWebView(frame: .zero, configuration: $0) })
        let liveSpace = Session2SpaceRef.default(profileID: SessionSnapshot2.personalProfileID)
        let liveTab = try Session2Tab(id: UUID(), url: URL(string: "https://live.example.invalid/")!)
        let liveSnapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: liveSpace)],
            spaces: [try Session2SpaceState(space: liveSpace, tabs: [liveTab], pinnedTabs: [], selectedTabID: liveTab.id, splits: [])],
            essentials: []
        )
        try live.restore(snapshot: liveSnapshot)
        let liveWindow = try XCTUnwrap(live.controllers.first)
        liveWindow.window?.setFrame(NSRect(x: -4000, y: -3400, width: 1100, height: 720), display: false)
        WindowOrdering.makeKeyAndOrderFront(liveWindow.window)
        let liveClock = ContinuousClock()
        let liveDeadline = liveClock.now.advanced(by: .seconds(5))
        var handedOff = false
        while liveClock.now < liveDeadline {
            if let webView = liveWindow.session.webView, liveWindow.session.showingPage,
               liveWindow.window?.firstResponder === webView {
                handedOff = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(handedOff)
    }

    /// `mac-card-chrome` D4, driven by real key and mouse events: the field rests on a blank
    /// New Tab, keys typed right after ⌘T all land in it, Return loads in that tab whatever
    /// event the app saw last, ⌘L raises it over a loaded page with a cover, Escape closes the
    /// suggestions before it puts the field away, ⌘L again and a click on the cover put it away,
    /// a New Tab keeps its draft across a tab switch, the Start Page style raises the field over
    /// the start page without a cover, ⌘Return opens the typed address in a new pane and
    /// ⌥⌘Return in the floating pane.
    func testAddressFieldRestsOnNewTabsAndRisesOverPagesWithRealKeys() async throws {
        let loads = LoadBox()
        let workspace = makeWorkspace { configuration in
            let view = CommittingWebView(frame: .zero, configuration: configuration)
            view.onLoad = { loads.urls.append($0) }
            return view
        }
        let controller = try open(workspace)
        let window = try XCTUnwrap(controller.window)
        AppActivation.activate()
        WindowOrdering.makeKeyAndOrderFront(window)
        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [],
                 repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: code))
        }
        func type(_ text: String) throws {
            for character in text { window.sendEvent(try key(String(character), character == " " ? 49 : 0)) }
        }
        // ⌘L is the File menu's Open Location. The test host is never the active app, so the
        // menu can't resolve its key window here: find the item by its key equivalent and send
        // its action to this window as the menu would.
        let openLocation = try XCTUnwrap(Self.menuItem(keyEquivalent: "l", modifiers: .command, in: NSApp.mainMenu))
        func commandL() throws {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(openLocation.action), to: controller, from: openLocation))
        }
        let escape = { try key("\u{1b}", 53) }

        // 1. Launching onto a blank New Tab: the field rests on it, focused, with no cover.
        try await waitUntil("the field rests on the New Tab") {
            controller.addressPresentation == .resting && controller.commandBarFieldIsFocused
        }
        XCTAssertNotNil(find("addressFieldPage", in: window.contentView))
        XCTAssertNil(find("startPage", in: window.contentView))

        // 2. ⌘T, then every key before the run loop turns: none is lost.
        let first = controller.session
        _ = try workspace.newTab(from: controller)
        let searched = controller.session
        XCTAssertFalse(first === searched)
        XCTAssertTrue(controller.commandBarFieldIsFocused, "⌘T focuses the field at once")
        try type("weather berlin")
        XCTAssertEqual(controller.toolbarAddress.query, "weather berlin", "no keystroke lost after ⌘T")
        // Regression (2026-11-19 suite flake): Return read ⌘ from `NSApp.currentEvent`, the app's
        // last dequeued event. Any event that arrived with ⌘ held made it open the search in a
        // new tab and leave this one blank. Return must read only its own key.
        try leaveCurrentEvent(.command)
        window.sendEvent(try key("\r", 36))
        try await waitUntil("the search loads in that tab", diagnostics: {
            "loads=\(loads.urls) same tab=\(controller.session === searched) committed=\(String(describing: searched.committedURL)) "
                + "loading=\(searched.isPageLoading) field=\(controller.addressPresentation) focused=\(controller.commandBarFieldIsFocused)"
        }) { searched.showingPage }
        try leaveCurrentEvent([])
        let search = try XCTUnwrap(loads.urls.last)
        let query = URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems?.compactMap(\.value) ?? []
        XCTAssertTrue(query.contains("weather berlin"), "\(search)")
        try await waitUntil("the field leaves with the New Tab") { controller.addressPresentation == .away }

        // 3. ⌘L raises the field over the page with the address selected and a cover.
        try commandL()
        try await waitUntil("⌘L raises the field") {
            controller.addressPresentation == .raised(cover: true) && controller.commandBarFieldIsFocused
        }
        let editor = try XCTUnwrap(controller.toolbarAddress.field.currentEditor())
        XCTAssertGreaterThan(editor.string.count, 0)
        XCTAssertEqual(editor.selectedRange.length, (editor.string as NSString).length, "the address is selected")
        let host = controller.libraryPageHostForTesting
        let field = controller.toolbarAddress.convert(controller.toolbarAddress.bounds, to: host)
        XCTAssertEqual(field.midX, host.bounds.midX, accuracy: 1, "centred over the only pane")
        XCTAssertGreaterThan(field.midY, host.bounds.midY, "lifted above the pane's centre")

        // 4. Escape closes the suggestions first, then puts the field away; the page takes the keys.
        try type("w")
        try await waitUntil("suggestions open under the field") { controller.isCommandBarPresented }
        let panel = try XCTUnwrap(controller.commandBarFrame)
        let fieldOnScreen = window.convertToScreen(controller.toolbarAddress.convert(controller.toolbarAddress.bounds, to: nil))
        XCTAssertEqual(panel.width, fieldOnScreen.width, accuracy: 1)
        XCTAssertLessThan(panel.maxY, fieldOnScreen.minY)
        window.sendEvent(try escape())
        XCTAssertFalse(controller.isCommandBarPresented)
        XCTAssertEqual(controller.addressPresentation, .raised(cover: true), "the first Escape only closes the suggestions")
        window.sendEvent(try escape())
        XCTAssertEqual(controller.addressPresentation, .away)
        XCTAssertTrue(window.firstResponder === searched.webView, "the page takes the keyboard back")
        XCTAssertEqual(loads.urls.last, search, "Escape never navigates")

        // 5. ⌘L again puts it away, a held ⌘L doesn't, and a click on the cover does.
        try commandL()
        XCTAssertEqual(controller.addressPresentation, .raised(cover: true))
        try commandL()
        XCTAssertEqual(controller.addressPresentation, .away, "⌘L again puts the field away")
        try commandL()
        XCTAssertEqual(controller.addressPresentation, .raised(cover: true))
        let coverPoint = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.minY + 40), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: coverPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
        }
        XCTAssertEqual(controller.addressPresentation, .away, "a click on the cover puts the field away")

        // 6. A New Tab keeps its draft across a tab switch; Escape clears it and keeps the field.
        _ = try workspace.newTab(from: controller)
        let drafted = controller.session
        try type("rai")
        try workspace.selectTab(searched.id)
        XCTAssertEqual(controller.addressPresentation, .away)
        try workspace.selectTab(drafted.id)
        try await waitUntil("the New Tab's field returns focused with its draft") {
            controller.addressPresentation == .resting && controller.commandBarFieldIsFocused
                && controller.toolbarAddress.query == "rai"
        }
        if controller.isCommandBarPresented { window.sendEvent(try escape()) }
        window.sendEvent(try escape())
        XCTAssertEqual(controller.toolbarAddress.query, "")
        XCTAssertEqual(controller.addressPresentation, .resting, "Escape never puts a New Tab's field away")

        // 7. A tab opened with an address, before its page commits, is not a New Tab: the field
        //    stays away and the keyboard stays where it was.
        let link = try XCTUnwrap(URL(string: "https://link.example.invalid/article"))
        workspace.openLinkInNewTab(link, from: controller)
        XCTAssertEqual(controller.session.committedURL, link)
        XCTAssertFalse(controller.session.showingPage, "checked before the first commit")
        XCTAssertEqual(controller.addressPresentation, .away)
        XCTAssertFalse(controller.commandBarFieldIsFocused)
        try await waitUntil("the linked page commits") { controller.session.showingPage }
        XCTAssertEqual(controller.addressPresentation, .away)

        // 8. The Start Page style: the New Tab page shows with the field docked at its head
        //    (`mac-new-tab-page` D2). ⌘L focuses it there; Escape never puts it away.
        try workspace.selectTab(drafted.id)
        let style = BrowserAppearanceSettings.shared.newTabStyle
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        defer { BrowserAppearanceSettings.shared.newTabStyle = style }
        try await waitUntil("the field docks on the New Tab page") {
            controller.addressPresentation == .docked && self.find("startPage", in: window.contentView) != nil
        }
        try commandL()
        XCTAssertEqual(controller.addressPresentation, .docked)
        window.sendEvent(try escape())
        XCTAssertEqual(controller.addressPresentation, .docked)

        // 9. ⌘Return typed in the field opens the address in a new pane beside this tab, which
        //    stays blank (mac-panes). It arrives as a key equivalent, before New Pane's menu key:
        //    the window hands it to the field. AppKit sends the field editor no command for
        //    ⌘Return, so it used to only beep.
        try commandL()
        try await waitUntil("⌘L focuses the field over the start page") { controller.commandBarFieldIsFocused }
        try type("rain browser")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36, .command)))
        try await waitUntil("⌘Return opens the search in a new pane", diagnostics: {
            "loads=\(loads.urls) same tab=\(controller.session === drafted) field=\(controller.addressPresentation)"
        }) { controller.session !== drafted && controller.session.showingPage }
        XCTAssertFalse(drafted.showingPage, "⌘Return leaves the tab it was typed in")
        XCTAssertEqual(controller.currentSplit?.tabIDs, [drafted.id, controller.session.id], "the search is a pane beside it")
        let opened = try XCTUnwrap(loads.urls.last)
        XCTAssertTrue(URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems?
            .contains { $0.value == "rain browser" } == true, "\(opened)")

        // 10. ⌥⌘Return opens the typed address in the floating pane over the page; nothing splits.
        let panes = controller.currentSplit?.tabIDs
        try commandL()
        try await waitUntil("⌘L focuses the field over the pane") { controller.commandBarFieldIsFocused }
        try type("floating.example")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36, [.command, .option])))
        XCTAssertNotNil(controller.linkPreview.session, "the floating pane opens")
        try await waitUntil("the floating pane loads the address", diagnostics: { "loads=\(loads.urls)" }) {
            loads.urls.last?.host() == "floating.example"
        }
        XCTAssertEqual(controller.currentSplit?.tabIDs, panes)
        controller.linkPreview.dismiss(animated: false)

        // 11. ⌘Return in an empty, focused field is New Pane, so pressing it again keeps adding
        //     panes: on a fresh New Tab, then in the pane it opened.
        let fresh = try workspace.newTab(from: controller).session
        try await waitUntil("the New Tab's field takes focus") { controller.commandBarFieldIsFocused }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36, .command)))
        XCTAssertEqual(controller.currentSplit?.tabIDs.first, fresh.id)
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 2)
        let second = controller.session
        XCTAssertTrue(second !== fresh, "the new pane is active")
        try await waitUntil("the new pane's field takes focus") { controller.commandBarFieldIsFocused }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36, .command)))
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 3)
        XCTAssertTrue(controller.session !== second)
    }

    /// Makes an undelivered event with `flags` the app's `NSApp.currentEvent`, as any event the
    /// host dequeues does (one that arrives while ⌘ is held, say). A key handed to
    /// `window.sendEvent` never replaces it.
    private func leaveCurrentEvent(_ flags: NSEvent.ModifierFlags) throws {
        let marker = Int.random(in: 1...Int(Int32.max))
        let event = try XCTUnwrap(NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, subtype: 0, data1: marker, data2: 0))
        NSApp.postEvent(event, atStart: true)
        _ = NSApp.nextEvent(matching: .applicationDefined, until: Date(timeIntervalSinceNow: 1), inMode: .default, dequeue: true)
        let current = try XCTUnwrap(NSApp.currentEvent)
        XCTAssertTrue(current.type == .applicationDefined && current.data1 == marker, "the posted event is current")
        XCTAssertEqual(current.modifierFlags.contains(.command), flags.contains(.command))
    }

    private static func menuItem(keyEquivalent: String, modifiers: NSEvent.ModifierFlags, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.keyEquivalent == keyEquivalent, item.keyEquivalentModifierMask == modifiers { return item }
            if let found = menuItem(keyEquivalent: keyEquivalent, modifiers: modifiers, in: item.submenu) { return found }
        }
        return nil
    }

    private func waitUntil(_ condition: String, timeout: Duration = .seconds(5),
                           diagnostics: () -> String = { "" },
                           _ predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !predicate() {
            guard clock.now < deadline else {
                XCTFail("Timed out: \(condition) \(diagnostics())")
                throw NSError(domain: "CommandBarFlowTests", code: 1, userInfo: [NSLocalizedDescriptionKey: condition])
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testChoosingATabInAnotherSpaceBringsThatWindowForward() async throws {
        let groupID = UUID()
        let workspace = makeWorkspace(namedGroup: groupID)
        let owner = try open(workspace)
        let seededID = owner.session.id
        let url = URL(string: "https://rain.example/notes")!
        owner.session.replaceCommittedURL(url)
        owner.session.title = "Notes"
        _ = try workspace.newTab(from: owner)
        let caller = try open(workspace)
        let callerSpace = try XCTUnwrap(caller.spaceKey)
        let ownerSpace = try XCTUnwrap(owner.spaceKey)
        XCTAssertNotEqual(callerSpace, ownerSpace)

        caller.focusAddress()
        caller.testingSetCommandBarQuery("rain")
        let rowID = "commandBar.tab.\(seededID.uuidString)"
        XCTAssertTrue(caller.commandBarRows.contains { $0.id == rowID })
        caller.testingChooseCommandBar(id: rowID, newTab: false)
        await UIReviewSnapshots.pump(4)

        XCTAssertEqual(owner.session.id, seededID)
        XCTAssertEqual(owner.session.committedURL, url)
        XCTAssertEqual(owner.spaceKey, ownerSpace)
        XCTAssertEqual(caller.spaceKey, callerSpace)
        XCTAssertNotEqual(caller.session.id, seededID)
        XCTAssertEqual(NSApp.orderedWindows.first, owner.window)
        if NSApp.isActive {
            XCTAssertTrue(owner.window?.isKeyWindow == true)
        }
    }

    func testPrivateWindowOmitsLibraryRowsAndPersonalStartPage() async throws {
        // The Start Page style (Settings ▸ Appearance ▸ New Tab); Address Field is the default.
        let newTabStyle = BrowserAppearanceSettings.shared.newTabStyle
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        defer { BrowserAppearanceSettings.shared.newTabStyle = newTabStyle }
        let calls = CallCount()
        let favorite = BrowserLibraryStore.Bookmark(
            id: UUID(),
            url: URL(string: "https://mine.example/saved")!,
            title: "Mine saved",
            sortOrder: 0,
            created: Date()
        )
        let history = BrowserLibraryStore.HistoryEntry(
            id: UUID(),
            url: URL(string: "https://mine.example/past")!,
            title: "Mine past",
            visitCount: 4,
            lastVisit: Date()
        )
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { _, _, _, _ in },
                updateTitle: { _, _, _ in },
                history: { _, _, _ in
                    calls.history += 1
                    return [history]
                },
                clearHistory: { _ in },
                bookmarks: Self.listingBookmarks { _ in
                    calls.bookmarks += 1
                    return [favorite]
                }
            )
        }
        await library.start()
        let workspace = makeWorkspace(mode: .privateBrowsing, library: library)
        let other = try open(workspace)
        other.session.replaceCommittedURL(URL(string: "https://mine.example/")!)
        other.session.title = "Mine"
        let window = try open(workspace)
        window.session.replaceCommittedURL(URL(string: "https://mine.other.example/")!)
        window.session.title = "Other"

        window.focusAddress()
        window.testingSetCommandBarQuery("min")
        await UIReviewSnapshots.pump(3)
        let rows = window.commandBarRows
        XCTAssertEqual(rows.first?.id, "commandBar.address")
        XCTAssertFalse(rows.contains { if case .favorite = $0 { return true }; return false })
        XCTAssertFalse(rows.contains { if case .history = $0 { return true }; return false })
        // Neither another private window's tab nor this window's own current tab is offered
        // (the current tab as "Switch to Tab" was a bug).
        XCTAssertFalse(rows.contains { row in
            if case .tab = row { return true }
            return false
        })
        XCTAssertEqual(calls.bookmarks, 0)
        XCTAssertEqual(calls.history, 0)

        XCTAssertTrue(window.startPageIsPrivate)
        window.testingOfferPersonalStartPage(Self.personalContent())
        XCTAssertTrue(window.startPageFavorites.isEmpty)
        XCTAssertTrue(window.startPageReading.isEmpty)
        XCTAssertTrue(window.startPagePlaylist.isEmpty)
        XCTAssertNotNil(find("privateStartPage", in: window.window?.contentView))
        XCTAssertNil(find("startPage.favorites", in: window.window?.contentView))

        // Private chrome has one list, without any profile or space controls.
        let root = try XCTUnwrap(window.window?.contentView)
        XCTAssertTrue(try XCTUnwrap(find("essentialsGrid", in: root)).isHidden)
        let footer = try XCTUnwrap(find("sidebarFooter", in: root))
        XCTAssertFalse(footer.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(try XCTUnwrap(find("sidebar.library", in: footer)).isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(try XCTUnwrap(find("sidebar.create", in: footer)).isHidden)
        XCTAssertTrue(footer.subviews.compactMap { $0 as? SpaceSwitchButton }.isEmpty)
        XCTAssertNil(find("spaceHeader", in: root))
        XCTAssertEqual(try XCTUnwrap(find("privateHeader", in: root)).accessibilityLabel(), "Private")
        XCTAssertTrue(window.sidebarModel.essentials.isEmpty)
        XCTAssertTrue(window.sidebarModel.pinned.isEmpty)
        XCTAssertTrue(window.sidebarModel.spaces.isEmpty)
        XCTAssertEqual(window.sidebarModel.normal.map(\.id), [window.session.id])

        window.searchTabs(nil)
        XCTAssertEqual(window.commandBarRows.compactMap { row -> UUID? in
            if case let .tab(tab) = row { return tab.id }
            return nil
        }, [window.session.id])

        // Exercise the real menu validator and the offers consumed by the dropdown.
        for action in [#selector(BrowserWindowController.newSplit(_:)),
                       #selector(BrowserWindowController.splitGrid(_:)),
                       #selector(BrowserWindowController.splitSideBySide(_:)),
                       #selector(BrowserWindowController.splitStacked(_:))] {
            XCTAssertFalse(window.validateUserInterfaceItem(NSMenuItem(title: "", action: action, keyEquivalent: "")))
        }
        let offers = workspace.commandBarInput(for: window, query: "", favorites: [], history: []).commands
        for kind in [CommandBarCommand.newSpace, .pin, .split] {
            XCTAssertEqual(offers.first { $0.kind == kind }?.enabled, false)
        }
        // Pin Tab replaced the duplicate Add Essential offer. Neither may be enabled privately.
        XCTAssertFalse(offers.contains { [.pin, .addEssential, .unpin, .resetPinned].contains($0.kind) && $0.enabled })
        XCTAssertThrowsError(try workspace.switchSpace(by: 1, from: window))
        XCTAssertThrowsError(try workspace.switchToSpace(at: 0, from: window))

        // Regression: private resize/collapse used to write sidebar.width.<windowID>.
        let suite = try XCTUnwrap(suites.last)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let before = defaults.persistentDomain(forName: suite) as NSDictionary?
        window.resizeSidebar(to: 320)
        window.toggleSidebarCollapsed()
        window.toggleCompactMode(nil)
        XCTAssertEqual(defaults.persistentDomain(forName: suite) as NSDictionary?, before)
        XCTAssertThrowsError(try workspace.captureSnapshot()) { error in
            XCTAssertEqual(error as? WorkspaceError, .privatePersistence)
        }
        let normal = makeWorkspace()
        _ = try open(normal)
        let persisted = String(decoding: try JSONEncoder().encode(normal.captureSnapshot()), as: UTF8.self)
        XCTAssertFalse(persisted.contains("mine.other.example"))
        XCTAssertFalse(persisted.contains("mine.example"))
    }

    func testASheetRefusesTheBarAndAClickOutsideClosesIt() async throws {
        let workspace = makeWorkspace()
        let controller = try open(workspace)
        let window = try XCTUnwrap(controller.window)
        WindowOrdering.makeKeyAndOrderFront(window)
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet, completionHandler: nil)
        XCTAssertTrue(window.attachedSheet === sheet)
        controller.focusAddress()
        XCTAssertFalse(controller.isCommandBarPresented)
        window.endSheet(sheet)
        await UIReviewSnapshots.pump(1)

        controller.focusAddress()
        XCTAssertFalse(controller.isCommandBarPresented)
        controller.testingSetCommandBarQuery("a")
        XCTAssertTrue(controller.isCommandBarPresented)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 1000, y: 30),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        NSApp.sendEvent(event)
        XCTAssertFalse(controller.isCommandBarPresented)
    }

    func testDropdownOpensAtItsAnchorAndResizesFromTheTopInsteadOfFlyingFromTheOrigin() async throws {
        let parent = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 1100, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        let previousMotion = BrowserAppearanceSettings.shared.motion
        let previousPlayback = Motion.playsInTestHost
        Motion.playsInTestHost = true
        defer {
            Motion.playsInTestHost = previousPlayback
            BrowserAppearanceSettings.shared.motion = previousMotion
            parent.close()
        }
        let row = CommandBarRow.address(try XCTUnwrap(CommandBarModel.address(for: "example.invalid", engine: .duckDuckGo)))
        let extra = CommandBarRow.command(CommandBarCommandOffer(kind: .newPrivateWindow,
            title: "New Private Window", enabled: true, tabID: nil))
        for mode in [BrowserAppearanceSettings.MotionPreference.full, .reduced] {
            BrowserAppearanceSettings.shared.motion = mode
            let bar = CommandBarPanelController()
            defer { bar.closeBar() }
            var anchor = NSRect(x: 250, y: 620, width: 560, height: 28)
            bar.anchor = { anchor }
            XCTAssertEqual(bar.window?.contentView?.layer?.opacity, 0,
                           "The child must be transparent before its first ordering")
            bar.onQueryChange = { [weak bar] _ in bar?.setRows([row]) }
            bar.present(in: parent, text: "example.invalid", selectAll: false)
            let panel = try XCTUnwrap(bar.window)
            let layer = try XCTUnwrap(panel.contentView?.layer)
            func assertAnchored(file: StaticString = #filePath, line: UInt = #line) {
                let field = parent.convertToScreen(anchor)
                XCTAssertEqual(panel.frame.minX, field.minX, accuracy: 0.5, file: file, line: line)
                XCTAssertEqual(panel.frame.width, field.width, accuracy: 0.5, file: file, line: line)
                XCTAssertEqual(panel.frame.maxY, field.minY - ChromeTokens.dropdownGap, accuracy: 0.5, file: file, line: line)
            }
            // Check before a run-loop turn: the old child window was still at the screen origin.
            assertAnchored()
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertNotNil(layer.animation(forKey: "opacity"))
            if mode == .full {
                let animation = try XCTUnwrap(layer.animation(forKey: "transform") as? CABasicAnimation)
                let start = try XCTUnwrap(animation.fromValue as? NSValue).caTransform3DValue
                let pivot = layer.bounds.height * (1 - layer.anchorPoint.y) + ChromeTokens.dropdownGap
                XCTAssertLessThan(start.m22, 1)
                XCTAssertEqual(pivot * start.m22 + start.m42, pivot, accuracy: 0.001,
                               "The field's bottom-center stays fixed during scale-in")
            } else {
                XCTAssertNil(layer.animation(forKey: "transform"))
                XCTAssertTrue(CATransform3DIsIdentity(layer.transform))
            }
            let singleRowHeight = panel.frame.height
            bar.setRows([row, extra])
            XCTAssertGreaterThan(panel.frame.height, singleRowHeight)
            assertAnchored()
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(20))
                assertAnchored()
            }
            bar.setRows([row])
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(20))
                assertAnchored()
            }
            XCTAssertEqual(panel.frame.height, singleRowHeight, accuracy: 0.5)
            bar.setRows([], keepsEditingWhenEmpty: true)
            XCTAssertFalse(panel.isVisible)
            anchor.origin.x += 80
            anchor.size.width -= 100
            bar.setRows([row])
            assertAnchored()
            XCTAssertTrue(panel.isVisible)
            let reentry = try XCTUnwrap(layer.animation(forKey: "opacity") as? CABasicAnimation)
            XCTAssertEqual((reentry.fromValue as? NSNumber)?.floatValue, 0)
            try await Task.sleep(for: .milliseconds(150))
            bar.closeBar()
            try await Task.sleep(for: .milliseconds(100))
            bar.present(in: parent, text: "example.invalid", selectAll: false)
            // Regression: the close completion removed the replacement entry fade.
            let reopened = try XCTUnwrap(layer.animation(forKey: "opacity") as? CABasicAnimation)
            XCTAssertEqual(try XCTUnwrap(reopened.fromValue as? NSNumber).floatValue, 0, accuracy: 0.05)
            XCTAssertEqual(try XCTUnwrap(reopened.toValue as? NSNumber).floatValue, 1, accuracy: 0.001)
            try await Task.sleep(for: .milliseconds(60))
            let running = try XCTUnwrap(layer.animation(forKey: "opacity") as? CABasicAnimation)
            XCTAssertEqual(try XCTUnwrap(running.toValue as? NSNumber).floatValue, 1, accuracy: 0.001)
            try await Task.sleep(for: .milliseconds(190))
            XCTAssertTrue(bar.isPresented)
            XCTAssertTrue(panel.isVisible)
            assertAnchored()
            bar.onQueryChange = nil
        }
    }

    func testKeyboardSkipsDisabledRowsAndFeatureFlagsEnableThem() async throws {
        let parent = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 1100, height: 720),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        let bar = CommandBarPanelController()
        defer {
            bar.closeBar()
            parent.close()
        }
        let address = try XCTUnwrap(CommandBarModel.address(for: "shield", engine: .duckDuckGo))
        let shields = CommandBarCommandOffer(kind: .shields, title: "Shields", enabled: false, tabID: nil)
        let privateWindow = CommandBarCommandOffer(kind: .newPrivateWindow, title: "New Private Window", enabled: true, tabID: nil)
        bar.testingDisplay(in: parent, text: "shield", rows: [
            .address(address),
            .command(shields),
            .command(privateWindow),
        ])
        var performed: [(String, Bool)] = []
        bar.onPerform = { row, newTab in performed.append((row.id, newTab)) }
        XCTAssertEqual(bar.selectionIndex, 0)
        bar.testingMoveSelection(by: 1)
        XCTAssertEqual(bar.selectionIndex, 2)
        bar.testingActivate(newTab: true)
        XCTAssertEqual(performed.map(\.0), ["commandBar.command.newPrivateWindow"])
        XCTAssertEqual(performed.map(\.1), [false])
        bar.testingChoose(id: "commandBar.command.shields", newTab: false)
        XCTAssertEqual(performed.count, 1)
        bar.closeBar()
        XCTAssertFalse(bar.isPresented)

        let workspace = makeWorkspace()
        let controller = try open(workspace)
        controller.focusAddress()
        controller.testingSetCommandBarQuery("shield")
        let shieldRow = try XCTUnwrap(controller.commandBarRows.first { $0.id == "commandBar.command.shields" })
        XCTAssertFalse(shieldRow.isEnabled)
        controller.testingSetCommandBarQuery("split")
        XCTAssertEqual(controller.commandBarRows.first { $0.id == "commandBar.command.split" }?.isEnabled, false)
        XCTAssertFalse(controller.commandBarRows.contains { $0.id == "commandBar.command.unsplit" })
        controller.testingSetCommandBarQuery("compact")
        XCTAssertEqual(controller.commandBarRows.first { $0.id == "commandBar.command.compact" }?.isEnabled, false)

        // The row follows the Tab menu item: only a committed web page has Shields.
        controller.session.replaceCommittedURL(URL(string: "https://shell.example/"))
        controller.testingSetCommandBarQuery("shield")
        XCTAssertEqual(controller.commandBarRows.first { $0.id == "commandBar.command.shields" }?.isEnabled, false)
        XCTAssertNil(controller.shieldsPopover)

        var shieldsRan = false
        CommandBarFeatures.shields = {
            shieldsRan = true
            controller.showShieldsForThisSite(nil)
        }
        CommandBarFeatures.compact = {}
        controller.testingSetCommandBarQuery("shield")
        XCTAssertEqual(controller.commandBarRows.first { $0.id == "commandBar.command.shields" }?.isEnabled, true)
        controller.testingChooseCommandBar(id: "commandBar.command.shields", newTab: false)
        await UIReviewSnapshots.pump(2)
        XCTAssertTrue(shieldsRan)
        let presentedPopover = controller.shieldsPopover
        XCTAssertNotNil(presentedPopover)
        presentedPopover?.performClose(nil)
        controller.focusAddress()
        controller.testingSetCommandBarQuery("compact")
        XCTAssertEqual(controller.commandBarRows.first { $0.id == "commandBar.command.compact" }?.isEnabled, true)
    }

    func testPrivateBarDoesNotOfferNormalSpacesAndRejectsAForgedSelection() throws {
        let workspace = makeWorkspace(mode: .privateBrowsing)
        let window = try open(workspace)
        let space = try XCTUnwrap(window.spaceKey)
        let context = window.session.browsingContext
        window.focusAddress()
        window.testingSetCommandBarQuery("Personal")
        XCTAssertFalse(window.commandBarRows.contains { row in
            if case .space = row { return true }
            return false
        })

        let personal = try XCTUnwrap(workspace.orderedSpaces().first { $0.name == "Personal" })
        XCTAssertFalse(personal.key.isPrivate)
        var refused: Error?
        workspace.onFailure = { refused = $0 }
        workspace.performCommandBar(
            .space(CommandBarSpace(
                key: personal.key,
                name: personal.name,
                profileID: personal.profileID,
                profileName: personal.profileName,
                symbol: personal.symbol
            )),
            opensInNewTab: false,
            from: window
        )
        XCTAssertEqual(refused as? WorkspaceError, .crossMode)
        XCTAssertEqual(window.spaceKey, space)
        XCTAssertTrue(window.session.isPrivate)
        XCTAssertTrue(window.session.browsingContext === context)

        let normal = makeWorkspace()
        let normalWindow = try open(normal)
        let normalSpace = normalWindow.spaceKey
        let normalContext = normalWindow.session.browsingContext
        var normalRefusal: Error?
        normal.onFailure = { normalRefusal = $0 }
        normal.performCommandBar(
            .space(CommandBarSpace(
                key: space,
                name: "Private",
                profileID: BrowserProfile.personalID,
                profileName: "Private"
            )),
            opensInNewTab: false,
            from: normalWindow
        )
        XCTAssertEqual(normalRefusal as? WorkspaceError, .crossMode)
        XCTAssertEqual(normalWindow.spaceKey, normalSpace)
        XCTAssertFalse(normalWindow.session.isPrivate)
        XCTAssertTrue(normalWindow.session.browsingContext === normalContext)
    }

    func testSwitchingProfileClearsFavoriteAndHistoryCachesWhileTheNextFetchIsPending() async throws {
        let workID = UUID()
        let personalURL = URL(string: "https://personal.example/saved")!
        let workURL = URL(string: "https://work.example/saved")!
        let personalBookmark = BrowserLibraryStore.Bookmark(
            id: UUID(),
            url: personalURL,
            title: "Personal saved",
            sortOrder: 0,
            created: Date(timeIntervalSince1970: 10)
        )
        let workBookmark = BrowserLibraryStore.Bookmark(
            id: UUID(),
            url: workURL,
            title: "Work saved",
            sortOrder: 0,
            created: Date(timeIntervalSince1970: 20)
        )
        let personalHistory = BrowserLibraryStore.HistoryEntry(
            id: UUID(),
            url: personalURL,
            title: "Personal saved",
            visitCount: 2,
            lastVisit: Date(timeIntervalSince1970: 10)
        )
        let workHistory = BrowserLibraryStore.HistoryEntry(
            id: UUID(),
            url: workURL,
            title: "Work saved",
            visitCount: 1,
            lastVisit: Date(timeIntervalSince1970: 20)
        )
        let gate = ResumeBox()
        defer { gate.resumeAll() }
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { _, _, _, _ in },
                updateTitle: { _, _, _ in },
                history: { _, _, profileID in
                    profileID == workID ? [workHistory] : [personalHistory]
                },
                clearHistory: { _ in },
                bookmarks: Self.listingBookmarks { profileID in
                    guard profileID == workID else { return [personalBookmark] }
                    await gate.park()
                    return [workBookmark]
                }
            )
        }
        await library.start()
        let catalog = LibrarySpaceCatalog(
            profiles: [
                BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
                BrowserProfile(id: workID, name: "Work"),
            ],
            groups: [],
            appearances: []
        )
        let workspace = makeWorkspace(library: library, catalog: catalog)
        let window = try open(workspace)
        window.focusAddress()
        window.testingSetCommandBarQuery("saved")
        let clock = ContinuousClock()
        var deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline, !Self.libraryURLs(in: window.commandBarRows).contains(personalURL.absoluteString) {
            await UIReviewSnapshots.pump(1)
        }
        XCTAssertTrue(Self.libraryURLs(in: window.commandBarRows).contains(personalURL.absoluteString))

        try workspace.show(space: .persisted(.default(profileID: workID)), in: window)
        profileStores.append(workID)
        window.focusAddress()
        window.testingSetCommandBarQuery("saved")
        XCTAssertFalse(Self.libraryURLs(in: window.commandBarRows).contains(personalURL.absoluteString))
        deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline, !gate.started {
            await UIReviewSnapshots.pump(1)
        }
        XCTAssertTrue(gate.started)
        XCTAssertFalse(Self.libraryURLs(in: window.commandBarRows).contains(personalURL.absoluteString))
        XCTAssertFalse(Self.libraryURLs(in: window.commandBarRows).contains(workURL.absoluteString))
        gate.resumeAll()
        deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline, !Self.libraryURLs(in: window.commandBarRows).contains(workURL.absoluteString) {
            await UIReviewSnapshots.pump(1)
        }
        let shown = Self.libraryURLs(in: window.commandBarRows)
        XCTAssertTrue(shown.contains(workURL.absoluteString))
        XCTAssertFalse(shown.contains(personalURL.absoluteString))
    }

    func testPlayingFromTheShelfRevalidatesProfileOwnership() throws {
        let workspace = makeWorkspace()
        let window = try open(workspace)
        XCTAssertEqual(window.spaceKey?.profileID, BrowserProfile.personalID)
        var played: [UUID] = []
        CommandBarFeatures.playPlaylist = { played.append($0.id) }
        let own = Self.shelfItem(title: "Mine", profileID: BrowserProfile.personalID)
        let foreign = Self.shelfItem(title: "Other", profileID: UUID())
        let legacy = Self.shelfItem(title: "Legacy", profileID: nil)
        window.testingPlayStartPage(foreign)
        window.testingPlayStartPage(own)
        window.testingPlayStartPage(legacy)
        XCTAssertEqual(played, [own.id, legacy.id])
    }

    func testCommandTWhileThePrivateBarIsKeyOpensAPrivateTab() async throws {
        let workspace = makeWorkspace(mode: .privateBrowsing)
        let normal = makeWorkspace()
        let window = try open(workspace)
        let space = window.spaceKey
        AppActivation.activate()
        WindowOrdering.makeKeyAndOrderFront(window.window)
        window.focusAddress()
        // Full-gate focus acquisition is asynchronous; three queue turns are not a readiness signal.
        try await waitForAddressEditor(in: window)
        let surface = Self.resolvedKeyWindow()
        XCTAssertFalse(window.isCommandBarPresented)
        XCTAssertTrue(window.commandBarFieldIsFocused)
        XCTAssertTrue(surface === window.window)
        XCTAssertTrue(workspace.keyController === window)
        XCTAssertNil(normal.keyController)
        let before = window.session.id
        _ = try workspace.newTab(from: try XCTUnwrap(workspace.keyController))
        XCTAssertEqual(workspace.controllers.count, 1)
        XCTAssertTrue(normal.controllers.isEmpty)
        XCTAssertNotEqual(window.session.id, before)
        XCTAssertTrue(window.session.isPrivate)
        XCTAssertEqual(window.spaceKey, space)
        XCTAssertNil(window.session.committedURL)
        XCTAssertEqual(window.session.browsingContext.mode, .privateBrowsing)
    }

    func testCommandReturnSubmitsCredentialAndAttachmentAddressesLikeReturn() async throws {
        let loads = LoadBox()
        let workspace = makeWorkspace { configuration in
            let view = RecordingWebView(frame: .zero, configuration: configuration)
            view.onLoad = { url in
                loads.urls.append(url)
                loads.onLoad?()
            }
            return view
        }
        let controller = try open(workspace)
        let credential = "https://user:password@example.com/"
        let attachment = "https://files.example.invalid/report.bin"
        let credentialReturn = try await submit(controller, text: credential, newTab: false, loads: loads)
        let credentialNewTab = try await submit(controller, text: credential, newTab: true, loads: loads)
        XCTAssertEqual(credentialNewTab.loaded, credentialReturn.loaded)
        XCTAssertEqual(credentialNewTab.addressText, credentialReturn.addressText)
        XCTAssertEqual(credentialNewTab.committed, credentialReturn.committed)
        XCTAssertNotEqual(credentialNewTab.sessionID, credentialReturn.sessionID)
        XCTAssertNil(credentialNewTab.committed)
        XCTAssertTrue(credentialNewTab.loaded?.absoluteString.contains("example.com") == true)

        let attachmentReturn = try await submit(controller, text: attachment, newTab: false, loads: loads)
        let attachmentNewTab = try await submit(controller, text: attachment, newTab: true, loads: loads)
        XCTAssertEqual(attachmentNewTab.loaded, attachmentReturn.loaded)
        XCTAssertEqual(attachmentNewTab.addressText, attachmentReturn.addressText)
        XCTAssertEqual(attachmentNewTab.committed, attachmentReturn.committed)
        XCTAssertNotEqual(attachmentNewTab.sessionID, attachmentReturn.sessionID)
        XCTAssertNil(attachmentNewTab.committed)
        XCTAssertEqual(attachmentNewTab.loaded?.absoluteString, attachment)
    }

    func testReadingListCommandIsDisabledWhenTheLibraryIsUnavailable() async throws {
        let library = BrowserLibraryController { throw CancellationError() }
        await library.start()
        XCTAssertFalse(library.isAvailable)
        let workspace = makeWorkspace(library: library)
        let window = try open(workspace)
        window.session.replaceCommittedURL(URL(string: "https://read.example/page")!)
        window.focusAddress()
        window.testingSetCommandBarQuery("reading")
        let row = try XCTUnwrap(window.commandBarRows.first { $0.id == "commandBar.command.readingList" })
        XCTAssertFalse(row.isEnabled)
    }

    func testReadingListWriteFailureIsSurfaced() async throws {
        let library = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { _, _, _, _ in },
                updateTitle: { _, _, _ in },
                history: { _, _, _ in [] },
                clearHistory: { _ in },
                readingList: BrowserLibraryController.ReadingListOperations(
                    list: { _ in [] },
                    add: { _, _, _, _, _ in throw BrowserLibraryController.Failure.unavailable },
                    setRead: { _, _, _ in },
                    remove: { _, _ in }
                )
            )
        }
        await library.start()
        XCTAssertTrue(library.isAvailable)
        let workspace = makeWorkspace(library: library)
        let window = try open(workspace)
        window.session.replaceCommittedURL(URL(string: "https://read.example/page")!)
        window.focusAddress()
        window.testingSetCommandBarQuery("reading")
        let row = try XCTUnwrap(window.commandBarRows.first { $0.id == "commandBar.command.readingList" })
        XCTAssertTrue(row.isEnabled)
        let failed = expectation(description: "reading list write failure")
        workspace.onFailure = { error in
            XCTAssertEqual(error as? BrowserLibraryController.Failure, .unavailable)
            failed.fulfill()
        }
        window.testingChooseCommandBar(id: row.id, newTab: false)
        await fulfillment(of: [failed], timeout: 2)
    }

    func testOpenEssentialsAppearInTabResultsAndSelectThroughSelectEssential() async throws {
        let workspace = makeWorkspace(namedGroup: UUID())
        let owner = try open(workspace)
        let url = URL(string: "https://essential.example/notes")!
        owner.session.replaceCommittedURL(url)
        owner.session.title = "Essential notes"
        let essentialID = owner.session.id
        let ownerSpace = owner.spaceKey
        try workspace.perform(.addEssential, on: essentialID, in: owner)
        let caller = try open(workspace)
        let callerID = caller.session.id
        let callerSpace = caller.spaceKey
        XCTAssertNotEqual(callerSpace, ownerSpace)

        caller.focusAddress()
        caller.testingSetCommandBarQuery("essential")
        let row = try XCTUnwrap(caller.commandBarRows.first { row in
            if case let .tab(tab) = row { return tab.id == essentialID }
            return false
        })
        guard case let .tab(tab) = row else {
            XCTFail("essential row missing")
            return
        }
        XCTAssertTrue(tab.isEssential)
        caller.testingChooseCommandBar(id: row.id, newTab: false)
        await UIReviewSnapshots.pump(4)
        XCTAssertEqual(caller.session.id, callerID)
        XCTAssertEqual(caller.spaceKey, callerSpace)
        XCTAssertEqual(owner.session.id, essentialID)
        XCTAssertEqual(owner.session.committedURL, url)
        XCTAssertEqual(owner.spaceKey, ownerSpace)
    }

    private struct AddressSubmission {
        var sessionID: UUID
        var loaded: URL?
        var addressText: String
        var committed: URL?
    }

    private func submit(
        _ controller: BrowserWindowController,
        text: String,
        newTab: Bool,
        loads: LoadBox
    ) async throws -> AddressSubmission {
        loads.urls = []
        let loaded = expectation(description: "load \(text) newTab \(newTab)")
        loads.onLoad = { loaded.fulfill() }
        controller.focusAddress()
        controller.testingSetCommandBarQuery(text)
        controller.testingActivateCommandBar(newTab: newTab)
        await fulfillment(of: [loaded], timeout: 2)
        return AddressSubmission(
            sessionID: controller.session.id,
            loaded: loads.urls.last,
            addressText: controller.session.addressText,
            committed: controller.session.committedURL
        )
    }

    /// AppKit's key window while the app is active. The inactive test host keeps that nil
    /// and records the last ordered window on `TestHostKeyWindow` instead.
    private static func resolvedKeyWindow() -> NSWindow? {
        if let key = NSApp.keyWindow { return key }
        #if DEBUG
        if AppActivation.isSuppressed, !NSApp.isActive {
            return TestHostKeyWindow.current
        }
        #endif
        return nil
    }

    private static func keyWindowDetail(for window: BrowserWindowController) -> String {
        let key = NSApp.keyWindow
        let surface = resolvedKeyWindow()
        let panel = window.window?.childWindows?.first {
            $0.contentView?.accessibilityIdentifier() == "commandBar"
        }
        let keyKind = key.map { String(describing: type(of: $0)) } ?? "nil"
        let surfaceKind = surface.map { String(describing: type(of: $0)) } ?? "nil"
        let keyController = key?.windowController.map { String(describing: type(of: $0)) } ?? "nil"
        let parentKind = surface?.parent.map { String(describing: type(of: $0)) } ?? "nil"
        let parentController = surface?.parent?.windowController.map { String(describing: type(of: $0)) } ?? "nil"
        let keyed = NSApp.windows.filter(\.isKeyWindow).map { candidate in
            "\(type(of: candidate))#\(candidate.windowNumber)"
        }.joined(separator: ",")
        return "active=\(NSApp.isActive) suppressed=\(AppActivation.isSuppressed) key=\(keyKind)#\(key?.windowNumber ?? -1) surface=\(surfaceKind)#\(surface?.windowNumber ?? -1) keyController=\(keyController) parent=\(parentKind) parentController=\(parentController) panelKey=\(panel?.isKeyWindow == true) panelParentIsBrowser=\(panel?.parent === window.window) browserKey=\(window.window?.isKeyWindow == true) keyed=[\(keyed)]"
    }

    private static func libraryURLs(in rows: [CommandBarRow]) -> [String] {
        rows.compactMap { row in
            switch row {
            case let .favorite(location), let .history(location):
                return location.url.absoluteString
            default:
                return nil
            }
        }
    }

    private static func shelfItem(title: String, profileID: UUID?) -> PlaylistItem {
        PlaylistItem(
            id: UUID(),
            title: title,
            subtitle: "example",
            pageURL: URL(string: "https://example.invalid/\(title)")!,
            streamURL: nil,
            streamKind: nil,
            thumbnailURL: nil,
            duration: nil,
            dateAdded: Date(timeIntervalSince1970: 1_700_000_000),
            order: 0,
            folderID: PlaylistFolder.defaultID,
            lastPosition: 0,
            lastPlayed: nil,
            storageState: .none,
            storageBookmark: nil,
            storageBytes: 0,
            browserProfileID: profileID
        )
    }

    private func open(_ workspace: BrowserWorkspace) throws -> BrowserWindowController {
        let controller = try workspace.newWindow()
        controller.window?.setFrame(NSRect(x: -4000, y: -4000, width: 1100, height: 720), display: false)
        return controller
    }

    private func waitForAddressEditor(in controller: BrowserWindowController) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if controller.commandBarFieldIsFocused,
               controller.toolbarAddress.field.currentEditor() is NSTextView { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Address field did not acquire its editor: \(Self.keyWindowDetail(for: controller))")
    }

    /// `mac-address-suggestions` through real page loads: a history row picked from the
    /// address field whose page now redirects teaches the field where that text leads (the
    /// page the redirect reached) with a typed visit; next time that page outranks one visited
    /// more often. A reload and Back add nothing. Clearing the last hour forgets the pick and
    /// the typed visit.
    func testAddressFieldLearnsPicksAcrossARedirectAndForgetsWhatIsCleared() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("address-suggestions-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        XCTAssertTrue(library.isAvailable)
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes(["/daily": "<title>Fixture daily</title><p>daily</p>",
                          "/go": "<title>Fixture go</title><p>go</p>",
                          "/target": "<title>Fixture target</title><p>target</p>",
                          "/elsewhere": "<title>Elsewhere</title><p>elsewhere</p>",
                          "/": "<title>Fixture home</title><p>home</p>"])
        let base = "http://127.0.0.1:\(server.port)"
        let daily = try XCTUnwrap(URL(string: base + "/daily")), go = try XCTUnwrap(URL(string: base + "/go"))
        let target = try XCTUnwrap(URL(string: base + "/target"))
        // Real loads over loopback, in a throwaway data store.
        let workspace = makeWorkspace(library: library) { configuration in
            configuration.websiteDataStore = .nonPersistent()
            return WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        }
        let controller = try open(workspace)
        func eventually(_ what: String, _ condition: () async throws -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while try await !condition() {
                guard ContinuousClock.now < deadline else { return XCTFail("Timed out: \(what)") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        func entry(_ url: URL) async throws -> BrowserLibraryStore.HistoryEntry? {
            try await library.commandBarHistory(matching: "fixture", limit: 80).first { $0.url == url }
        }
        func visit(_ url: URL) async throws {
            let before = try await entry(url)?.visitCount ?? 0
            controller.session.enqueueLoad(url)
            try await eventually("\(url.path) recorded") { (try await entry(url)?.visitCount ?? 0) > before }
        }
        for _ in 0..<6 { try await visit(daily) }
        try await visit(go)
        try await visit(target)

        // The page behind the "go" row now redirects; picking the row with "fixture" typed
        // records a typed visit and the pick against the page the redirect reached.
        server.redirect("/go", to: "/target")
        controller.focusAddress()
        try await waitForAddressEditor(in: controller)
        controller.testingSetCommandBarQuery("fixture")
        try await eventually("history rows listed") {
            controller.commandBarRows.contains { if case let .history(row) = $0 { return row.url == go }; return false }
        }
        let goRow = try XCTUnwrap(controller.commandBarRows.first { if case let .history(row) = $0 { return row.url == go }; return false })
        let beforePick = try await entry(target)
        controller.testingChooseCommandBar(id: goRow.id, newTab: false)
        try await eventually("the pick lands on the redirect's target") { (try await entry(target)?.pickExact ?? 0) > 0 }
        let pickedEntry = try await entry(target)
        let picked = try XCTUnwrap(pickedEntry)
        XCTAssertEqual(picked.score - (beforePick?.score ?? 0), 3, accuracy: 0.05, "A pick from the address field counts as a typed visit")
        let goEntry = try await entry(go)
        XCTAssertEqual(goEntry?.pickExact ?? 0, 0, "The pick must land on the page the navigation reached, not the row's address")

        // A reload and Back add nothing.
        controller.session.reload()
        try await eventually("the reload recorded") { (try await entry(target)?.visitCount ?? 0) > picked.visitCount }
        let reloaded = try await entry(target)
        XCTAssertEqual(reloaded?.score ?? 0, picked.score, accuracy: 0.05, "A reload must not raise the score")
        // Back to the earlier visit of the same page.
        controller.session.goBack()
        try await eventually("Back recorded") { (try await entry(target)?.visitCount ?? 0) > (reloaded?.visitCount ?? 0) }
        let backed = try await entry(target)
        XCTAssertEqual(backed?.score ?? 0, picked.score, accuracy: 0.05, "Back must not raise the score")

        // Next time, "fixture" puts the picked page above the page visited more often. (The
        // field never offers the page the window shows, so the window moves on first.)
        controller.session.enqueueLoad(try XCTUnwrap(URL(string: base + "/elsewhere")))
        try await eventually("moved on") { controller.session.committedURL?.path == "/elsewhere" }
        controller.focusAddress()
        try await waitForAddressEditor(in: controller)
        controller.testingSetCommandBarQuery("fixture")
        // The field shows its cached rows at once, then the fresh lookup's.
        func places() -> [URL] {
            controller.commandBarRows.compactMap { row -> URL? in
                switch row {
                case let .history(location), let .favorite(location): return location.url
                default: return nil
                }
            }
        }
        try await eventually("the picked page leads, above one visited six times") { places().first == target }
        XCTAssertEqual(Array(places().prefix(2)), [target, daily])
        controller.testingCommandBarClickOutside()

        // Inline completion (D7), typed for real into the field: the host's start completes
        // with the rest selected, Delete takes it away until the next character, and Return
        // opens the site's front page and learns what was typed.
        controller.focusAddress()
        try await waitForAddressEditor(in: controller)
        let field = try XCTUnwrap(find("addressField", in: controller.window?.contentView?.superview) as? NSTextField)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func type(_ text: String) {
            for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        }
        let authority = "127.0.0.1:\(server.port)"
        let rest = NSRange(location: 5, length: (authority as NSString).length - 5)
        editor.selectAll(nil)
        type("127.0")
        try await eventually("the host completes") { editor.string == authority && editor.selectedRange() == rest }
        XCTAssertEqual(controller.commandBarQuery, "127.0", "The query stays what was typed")
        // Escape takes the completion away first and keeps the suggestions.
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))), true)
        XCTAssertEqual(editor.string, "127.0")
        XCTAssertTrue(controller.isCommandBarPresented)
        // Typing on completes again; moving the caret accepts it, so Delete then takes one
        // character and nothing completes back.
        type(".")
        try await eventually("the next character completes again") { editor.string == authority }
        editor.moveToEndOfDocument(nil)
        editor.deleteBackward(nil)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(editor.string, String(authority.dropLast()), "An accepted completion came back after Delete")
        // A paste doesn't complete.
        editor.selectAll(nil)
        editor.insertText("127.0.0.1", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(editor.string, "127.0.0.1", "A paste completed")
        // Delete takes a completion away until the next character; Return then opens the
        // site's front page and learns what was typed.
        editor.selectAll(nil)
        type("127.0")
        try await eventually("completes after typing again") { editor.string == authority && editor.selectedRange() == rest }
        editor.deleteBackward(nil)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(editor.string, "127.0", "Delete takes the completion away")
        type(".")
        try await eventually("the next character completes again") { editor.string == authority }
        XCTAssertEqual(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))), true)
        let home = try XCTUnwrap(URL(string: base + "/"))
        try await eventually("Return opens the completion") { controller.session.committedURL == home }
        try await eventually("the typed text is learned for it") {
            let learned = try await library.commandBarHistory(matching: "127.0.", limit: 80).first { $0.url == home }
            return (learned?.pickExact ?? 0) > 0
        }

        // Clearing the last hour takes every page here, and their picks with them (a page that
        // survives a clear is covered by the store test).
        try await library.clearHistory(range: .lastHour)
        let afterClear = try await library.commandBarHistory(matching: "fixture", limit: 80)
        XCTAssertTrue(afterClear.isEmpty, "Every visit was in the last hour")
    }

    private func makeWorkspace(
        mode: BrowsingMode = .normal,
        library: BrowserLibraryController? = nil,
        namedGroup: UUID? = nil,
        catalog: LibrarySpaceCatalog? = nil,
        webView: @escaping (WKWebViewConfiguration) -> WKWebView = { QuietWebView(frame: .zero, configuration: $0) }
    ) -> BrowserWorkspace {
        let suite = "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").command-bar.tests.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite) ?? UserDefaults(suiteName: "\(suite).fallback")!
        defaults.removePersistentDomain(forName: suite)
        let groups = namedGroup.map {
            [BrowserTabGroup(id: $0, profileID: BrowserProfile.personalID, name: "Reading")]
        } ?? []
        let resolvedCatalog: LibrarySpaceCatalog? = catalog ?? (namedGroup == nil ? nil : LibrarySpaceCatalog(
            profiles: [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")],
            groups: groups,
            appearances: []
        ))
        let workspace = BrowserWorkspace(
            mode: mode,
            library: library,
            sessionFactory: { id, url in
                BrowserSession(
                    id: id,
                    committedURL: url,
                    browsingContext: BrowsingContext(mode: mode),
                    rulesLoader: { _ in [] },
                    webViewFactory: webView
                )
            },
            spaceLibrary: resolvedCatalog,
            sidebarWidths: SidebarWidthStore(defaults: defaults)
        )
        workspaces.append(workspace)
        return workspace
    }

    private static func refusingBookmarks() -> BrowserLibraryController.BookmarkOperations {
        BrowserLibraryController.BookmarkOperations(
            list: { _ in throw BrowserLibraryController.Failure.suspended },
            add: { _, _, _ in throw BrowserLibraryController.Failure.suspended },
            rename: { _, _, _ in throw BrowserLibraryController.Failure.suspended },
            remove: { _, _ in },
            reorder: { _, _ in }
        )
    }

    private static func listingBookmarks(
        _ list: @escaping @MainActor (UUID) async throws -> [BrowserLibraryStore.Bookmark]
    ) -> BrowserLibraryController.BookmarkOperations {
        BrowserLibraryController.BookmarkOperations(
            list: list,
            add: { _, _, _ in throw BrowserLibraryController.Failure.unavailable },
            rename: { _, _, _ in throw BrowserLibraryController.Failure.unavailable },
            remove: { _, _ in },
            reorder: { _, _ in }
        )
    }

    private static func personalContent() -> StartPageContent {
        StartPageContent(
            favorites: [
                StartPageFavorite(
                    id: UUID(),
                    url: URL(string: "https://mine.example/")!,
                    title: "Mine",
                    host: "mine.example",
                    monogram: "M"
                ),
            ],
            reading: [
                StartPageReadingItem(
                    id: UUID(),
                    url: URL(string: "https://mine.example/read")!,
                    title: "Unread",
                    host: "mine.example"
                ),
            ],
            playlist: [
                PlaylistItem(
                    id: UUID(),
                    title: "Evening",
                    subtitle: "mine.example",
                    pageURL: URL(string: "https://mine.example/listen")!,
                    streamURL: nil,
                    streamKind: nil,
                    thumbnailURL: nil,
                    duration: nil,
                    dateAdded: Date(timeIntervalSince1970: 1_700_000_000),
                    order: 0,
                    folderID: PlaylistFolder.defaultID,
                    lastPosition: 0,
                    lastPlayed: nil,
                    storageState: .none,
                    storageBookmark: nil,
                    storageBytes: 0
                ),
            ]
        )
    }

    private func find(_ identifier: String, in root: NSView?) -> NSView? {
        guard let root else { return nil }
        if root.accessibilityIdentifier() == identifier { return root }
        for subview in root.subviews {
            if let found = find(identifier, in: subview) { return found }
        }
        return nil
    }
}

private final class QuietWebView: WKWebView {
    override func load(_ request: URLRequest) -> WKNavigation? { nil }
}

private final class RecordingWebView: WKWebView {
    var onLoad: ((URL) -> Void)?

    override func load(_ request: URLRequest) -> WKNavigation? {
        if let url = request.url { onLoad?(url) }
        return nil
    }
}

/// Records each load and commits a small document at that address, so the tab shows a page.
private final class CommittingWebView: WKWebView {
    var onLoad: ((URL) -> Void)?

    override func load(_ request: URLRequest) -> WKNavigation? {
        guard let url = request.url else { return nil }
        onLoad?(url)
        return loadHTMLString("<html><head><title>Fixture</title></head><body>Fixture</body></html>", baseURL: url)
    }
}
