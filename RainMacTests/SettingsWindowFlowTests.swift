// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// W4: the Settings window, opened through `AppDelegate.showSettings` on the
/// per-run bridge. Pickers persist and notify, Clear Website Data empties the
/// originating window's store, and a rejected interaction reverts the picker.
@MainActor
final class SettingsWindowFlowTests: XCTestCase {
    private var controllers: [NSWindowController] = []
    private var workspaces: [BrowserWorkspace] = []
    private var bridges: [AppSessionController] = []
    private var observers: [NSObjectProtocol] = []
    private var savedEngine: String?
    private var savedAskValue: Bool?
    private var savedAppearance: String?
    private var savedSidebar: String?
    /// Restored after the search flow, which turns the Develop menu on.
    private var savedDevelopMenu: Bool?
    private var folders: [URL] = []

    func testDefaultBrowserSettingsFlowUsesInjectedService() async throws {
        var currentDefault = false
        var schemes: [String] = []
        let settings = BrowserSettingsWindowController(
            websiteData: WebsiteDataController(remove: {}),
            canInteract: { true },
            defaultBrowser: DefaultBrowserService(isDefault: { currentDefault }, setDefault: { scheme in
                schemes.append(scheme)
                if scheme == "https" { currentDefault = true }
            })
        )
        controllers.append(settings)
        XCTAssertEqual(settings.state.defaultBrowserLabel, "Rain is not your default browser.")
        settings.makeDefaultBrowser()
        let finished = await waitUntil(timeout: 2) { !settings.state.settingDefaultBrowser }
        XCTAssertTrue(finished)
        XCTAssertEqual(schemes, ["http", "https"])
        XCTAssertEqual(settings.state.defaultBrowserLabel, "Rain is your default browser.")

        // Regression: the system sets both schemes on the
        // first request and fails a second one. That is a success, and https isn't asked again.
        var both = false
        var asked: [String] = []
        let system = DefaultBrowserService(isDefault: { both }, setDefault: { scheme in
            asked.append(scheme)
            if scheme == "http" { both = true } else { throw CocoaError(.fileReadUnknown) }
        })
        try await system.makeDefault()
        XCTAssertEqual(asked, ["http"])
        // The older order of events: the change lands, then the request still reports a failure.
        both = false
        let late = DefaultBrowserService(isDefault: { both }, setDefault: { _ in both = true; throw CocoaError(.fileReadUnknown) })
        try await late.makeDefault()
        // Declined: Rain is not the default afterwards, so the failure is real.
        let declined = DefaultBrowserService(isDefault: { false }, setDefault: { _ in throw CocoaError(.fileReadUnknown) })
        do { try await declined.makeDefault(); XCTFail("a change that didn't happen is reported") } catch {}
        currentDefault = false
        settings.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: settings.window))
        XCTAssertEqual(settings.state.defaultBrowserLabel, "Rain is not your default browser.")
    }

    override func setUp() async throws {
        let defaults = TestHostIsolation.defaults
        savedEngine = defaults.string(forKey: SearchEngine.defaultsKey)
        savedAskValue = defaults.object(forKey: DownloadSettings.askWhereToSaveKey) as? Bool
        savedAppearance = defaults.string(forKey: BrowserAppearanceSettings.appearanceKey)
        savedSidebar = defaults.string(forKey: BrowserAppearanceSettings.sidebarSideKey)
    }

    override func tearDown() async throws {
        if let savedDevelopMenu { BrowserDevelopSettings.shared.showMenu = savedDevelopMenu }
        savedDevelopMenu = nil
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        let closing = controllers
        controllers = []
        closing.forEach { $0.close() }
        bridges = []
        var held = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&held)
        // Restore every touched setting the hosted run shares.
        let defaults = TestHostIsolation.defaults
        if let savedEngine { defaults.set(savedEngine, forKey: SearchEngine.defaultsKey) } else {
            defaults.removeObject(forKey: SearchEngine.defaultsKey)
        }
        if let savedAskValue { defaults.set(savedAskValue, forKey: DownloadSettings.askWhereToSaveKey) } else {
            defaults.removeObject(forKey: DownloadSettings.askWhereToSaveKey)
        }
        if let savedAppearance { defaults.set(savedAppearance, forKey: BrowserAppearanceSettings.appearanceKey) } else {
            defaults.removeObject(forKey: BrowserAppearanceSettings.appearanceKey)
        }
        if let savedSidebar { defaults.set(savedSidebar, forKey: BrowserAppearanceSettings.sidebarSideKey) } else {
            defaults.removeObject(forKey: BrowserAppearanceSettings.sidebarSideKey)
        }
        BrowserAppearanceSettings.shared.applyAppearance()
        try await super.tearDown()
    }

    func testSettingsWindowFlow() async throws {
        executionTimeAllowance = 120
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let item = NSMenuItem(title: "Settings", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: "")
        let ready = await waitUntil(timeout: 30) { app.validateUserInterfaceItem(item) }
        XCTAssertTrue(ready, "Settings stayed disabled")

        // MARK: The window opens through the app menu path.
        app.showSettings(nil)
        let settings = try XCTUnwrap(app.settingsWindow, "showSettings installed no window")
        controllers.append(settings)
        XCTAssertEqual(settings.window?.isVisible, true)

        // MARK: The search-engine picker persists; showWindow re-reads it.
        settings.select(.startpage)
        XCTAssertEqual(SearchEngine.current, .startpage)
        XCTAssertEqual(settings.state.engine, .startpage)
        settings.showWindow(nil)
        let revisionAfterReopen = settings.state.revision
        XCTAssertEqual(settings.state.engine, .startpage)

        // MARK: Ask where to save persists in the isolated defaults.
        settings.setAskWhereToSave(true)
        XCTAssertEqual(TestHostIsolation.defaults.bool(forKey: DownloadSettings.askWhereToSaveKey), true)
        XCTAssertTrue(settings.state.askWhereToSave)

        // MARK: Appearance Dark then System applies NSApp.appearance and persists.
        settings.setAppearance(.dark)
        XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        XCTAssertEqual(TestHostIsolation.defaults.string(forKey: BrowserAppearanceSettings.appearanceKey), "dark")
        settings.setAppearance(.system)
        XCTAssertNil(NSApp.appearance)
        XCTAssertEqual(BrowserAppearanceSettings().appearance, .system, "system persists as itself")

        // MARK: The sidebar side posts didChange and persists.
        let box = Box()
        observers.append(NotificationCenter.default.addObserver(
            forName: BrowserAppearanceSettings.didChange,
            object: nil,
            queue: nil
        ) { note in
            guard let values = note.object as? BrowserAppearanceSettings.Values else { return }
            MainActor.assumeIsolated { box.sides.append(values.sidebarSide) }
        })
        settings.setSidebarSide(.trailing)
        XCTAssertEqual(box.sides.last, .trailing)
        XCTAssertEqual(TestHostIsolation.defaults.string(forKey: BrowserAppearanceSettings.sidebarSideKey), "trailing")
        settings.setSidebarSide(.leading)

        // MARK: Rain's motion override reaches live chrome and persists.
        do {
            let defaults = TestHostIsolation.defaults
            let previousRaw = defaults.string(forKey: BrowserAppearanceSettings.motionKey)
            let previous = BrowserAppearanceSettings.shared.motion
            defer {
                settings.setMotion(previous)
                if let previousRaw {
                    defaults.set(previousRaw, forKey: BrowserAppearanceSettings.motionKey)
                } else {
                    defaults.removeObject(forKey: BrowserAppearanceSettings.motionKey)
                }
            }
            let playlistMotion = PlaylistMotion()
            settings.setMotion(.full)
            XCTAssertFalse(Motion.reduceMotion)
            XCTAssertFalse(playlistMotion.reduce)
            XCTAssertEqual(BrowserAppearanceSettings(defaults: defaults).motion, .full)
            settings.setMotion(.reduced)
            XCTAssertTrue(Motion.reduceMotion)
            XCTAssertTrue(playlistMotion.reduce)
            XCTAssertEqual(BrowserAppearanceSettings(defaults: defaults).motion, .reduced)
        }

        // MARK: Clear Website Data empties the originating window's store.
        // A Work-profile window first, then a private window, on a fixture bridge
        // bound the same way `showSettings` binds the app's.
        let entered = expectation(description: "both store clears entered")
        entered.expectedFulfillmentCount = 2
        let gate = Gate()
        let recorder = Recorder(entered: entered, gate: gate)
        let controller = WebsiteDataController(remove: {}) { [recorder] store in
            await recorder.record(store)
        }
        let workID = UUID()
        let catalog = LibrarySpaceCatalog(
            profiles: [
                BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
                BrowserProfile(id: workID, name: "Work"),
            ],
            groups: [],
            appearances: []
        )
        let workspace = fixtureWorkspace(spaceLibrary: catalog)
        let privateWorkspace = fixtureWorkspace(mode: .privateBrowsing)
        let bridge = AppSessionController(
            workspace: workspace,
            load: { nil },
            pipeline: SessionSavePipelineOf<SessionSnapshot2>(submit: { _ in }, flush: {}),
            privateWorkspace: privateWorkspace,
            websiteData: controller
        )
        bridges.append(bridge)
        await bridge.start()
        let clearing = BrowserSettingsWindowController(
            websiteData: bridge.websiteData,
            canInteract: { bridge.canMutate },
            clearWebsiteData: { try bridge.clearWebsiteData() }
        )
        controllers.append(clearing)
        clearing.showWindow(nil)
        let settingsWindow = try XCTUnwrap(clearing.window)
        let workWindow = try XCTUnwrap(workspace.controllers.first)
        try workspace.show(space: .persisted(.default(profileID: workID)), in: workWindow)
        let workStore = workWindow.session.browsingContext.websiteDataStore

        // Cancelling the sheet admits nothing.
        clearing.confirmClear()
        try await clickSheetButton(on: settingsWindow, titled: "Cancel")
        XCTAssertFalse(clearing.state.confirmingClear)
        XCTAssertTrue(recorder.stores.isEmpty)

        // The Work window originates when it is the front browser. Refusing a
        // second clear while one runs is the intended behavior, so the first
        // clear finishes before the private window confirms.
        WindowOrdering.makeKeyAndOrderFront(workWindow.window)
        clearing.confirmClear()
        try await clickSheetButton(on: settingsWindow, titled: "Clear Website Data")
        let workEntered = await waitUntil(timeout: 5) { recorder.stores.count == 1 }
        XCTAssertTrue(workEntered, "Work store clear never entered")
        XCTAssertTrue(controller.isClearing, "the gate holds the first clear in flight")
        gate.release()
        let firstFinished = await waitUntil(timeout: 5) {
            controller.completedRevision == 1 && !controller.isClearing
        }
        XCTAssertTrue(firstFinished, "first clear never finished")

        let privateWindow = try XCTUnwrap(privateWorkspace.newWindow())
        WindowOrdering.makeKeyAndOrderFront(privateWindow.window)
        workWindow.window?.orderBack(nil)
        clearing.confirmClear()
        try await clickSheetButton(on: settingsWindow, titled: "Clear Website Data")
        await fulfillment(of: [entered], timeout: 5)
        guard recorder.stores.count == 2 else {
            return XCTFail("expected two recorded stores, got \(recorder.stores.count)")
        }
        XCTAssertTrue(recorder.stores[0] === workStore)
        XCTAssertFalse(recorder.stores[0] === workspace.browsingContext.websiteDataStore)
        let privateStore = privateWindow.session.browsingContext.websiteDataStore
        XCTAssertTrue(recorder.stores[1] === privateStore)
        XCTAssertFalse(privateStore.isPersistent)

        let finishedClearing = await waitUntil(timeout: 10) {
            clearing.state.notice == "Website data cleared. Open pages may create new data."
                && !controller.isClearing
        }
        XCTAssertTrue(finishedClearing, "notice was \(clearing.state.notice ?? "nil")")
        XCTAssertEqual(controller.completedRevision, 2)

        // MARK: canInteract false reverts a setting and bumps the revision.
        let gated = BrowserSettingsWindowController(websiteData: WebsiteDataController(remove: {}), canInteract: { false })
        controllers.append(gated)
        gated.showWindow(nil)
        let baselineRevision = gated.state.revision
        let currentEngine = SearchEngine.current
        gated.select(currentEngine == .bing ? .google : .bing)
        XCTAssertEqual(gated.state.engine, currentEngine)
        XCTAssertEqual(gated.state.revision, baselineRevision + 1)
        XCTAssertEqual(SearchEngine.current, currentEngine)

        settings.close()
        XCTAssertEqual(app.settingsWindow?.window?.isVisible, false)
    }

    /// `mac-settings-redesign` D3, D5, D6: the app's own Settings window. Pages from the sidebar
    /// and the deep links, Back and Forward with their validation, a reopen, ⌘F, the "…" menu,
    /// and a sheet holding the page.
    func testSettingsNavigationAndDeepLinks() async throws {
        executionTimeAllowance = 120
        let app = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        let item = NSMenuItem(title: "Settings", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: "")
        let ready = await waitUntil(timeout: 30) { app.validateUserInterfaceItem(item) }
        XCTAssertTrue(ready, "Settings stayed disabled")
        app.showSettings(nil)
        let settings = try XCTUnwrap(app.settingsWindow)
        controllers.append(settings)
        try checkHistoryAndSidebar(app: app, settings: settings)

        // MARK: Privacy's "…" ▸ Clear Website Data… raises the sheet, which holds the page.
        let window = try XCTUnwrap(settings.window)
        let back = NSMenuItem(title: "Back", action: #selector(BrowserWindowController.goBack(_:)), keyEquivalent: "[")
        settings.select(page: .privacy)
        XCTAssertEqual(settings.moreMenuTitles, ["Clear Website Data…"])
        settings.performMoreAction("Clear Website Data…")
        let sheet = await waitUntil(timeout: 5) { window.attachedSheet != nil }
        XCTAssertTrue(sheet)
        app.showPasswordsSettings(nil)
        settings.goBack(nil)
        XCTAssertEqual(settings.navigation.page, .privacy, "no page change under a sheet")
        XCTAssertFalse(settings.validateMenuItem(back))
        try await clickSheetButton(on: window, titled: "Cancel")
        settings.goBack(nil)
        XCTAssertEqual(settings.navigation.page, .downloads)
        settings.select(page: .general)
        settings.close()
    }

    private func checkHistoryAndSidebar(app: AppDelegate, settings: BrowserSettingsWindowController) throws {
        let window = try XCTUnwrap(settings.window)
        let navigation = settings.navigation
        let back = NSMenuItem(title: "Back", action: #selector(BrowserWindowController.goBack(_:)), keyEquivalent: "[")
        let forward = NSMenuItem(title: "Forward", action: #selector(BrowserWindowController.goForward(_:)), keyEquivalent: "]")
        // View ▸ Back and Forward are nil-targeted: Settings answers the same selectors.
        XCTAssertTrue(settings.responds(to: back.action!) && settings.responds(to: forward.action!))

        // Closing ends the history; a reopen keeps the page with Back disabled.
        settings.select(page: .general)
        window.close()
        app.showSettings(nil)
        XCTAssertTrue(app.settingsWindow === settings)
        XCTAssertEqual(navigation.page, .general)
        XCTAssertEqual(window.title, "General")
        XCTAssertEqual(window.identifier?.rawValue, "Settings")
        XCTAssertFalse(settings.validateMenuItem(back))
        XCTAssertFalse(settings.validateMenuItem(forward))
        // While Settings is key, the menu's nil-targeted Back meets the controller in the window's
        // own responder chain, before the app delegate (the test host never makes it key).
        var responder: NSResponder? = window.firstResponder
        while let current = responder, current !== settings { responder = current.nextResponder }
        XCTAssertTrue(responder === settings, "Settings is in its window's responder chain")

        // The sidebar: a click or an arrow shows a page, across a group's gap; an emptied
        // selection comes back to the page shown.
        let rows = settings.sidebar.rows
        let table = settings.sidebar.table
        let tabsRow = try XCTUnwrap(rows.firstIndex(of: .page(.tabs)))
        table.selectRowIndexes([tabsRow], byExtendingSelection: false)
        XCTAssertEqual(navigation.page, .tabs)
        let down = String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)
        let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                                   timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   characters: down, charactersIgnoringModifiers: down,
                                                   isARepeat: false, keyCode: 125))
        table.keyDown(with: arrow)
        XCTAssertEqual(navigation.page, .downloads, "the arrow crosses into the next group")
        table.deselectAll(nil)
        XCTAssertEqual(table.selectedRow, rows.firstIndex(of: .page(.downloads)))
        settings.goBack(nil)
        settings.goBack(nil)
        XCTAssertEqual(navigation.page, .general)

        // ⌥⌘, and Back / Forward, with a branch clearing Forward.
        app.showPasswordsSettings(nil)
        XCTAssertEqual(navigation.page, .passwords)
        XCTAssertEqual(window.title, "Passwords")
        XCTAssertEqual(settings.moreMenuTitles, ["Move to Rain…"])
        settings.goBack(nil)
        XCTAssertEqual(navigation.page, .general)
        XCTAssertEqual(navigation.forwardList, [.passwords])
        XCTAssertTrue(settings.validateMenuItem(forward))
        settings.goForward(nil)
        XCTAssertEqual(navigation.page, .passwords)
        settings.goBack(nil)
        settings.select(page: .downloads)
        XCTAssertFalse(settings.validateMenuItem(forward), "a new page drops what was ahead")
        XCTAssertEqual(navigation.backList.last, .general)
        XCTAssertEqual(table.selectedRow, rows.firstIndex(of: .page(.downloads)))

        // ⌘F reaches Search Settings before the menu's Find….
        let find = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, characters: "f",
                                                  charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(window.performKeyEquivalent(with: find))
        XCTAssertNotNil(settings.sidebar.searchField.currentEditor(), "⌘F focuses Search Settings")
        // Tab goes from the field to the page list (a window built in code keeps its key-view loop).
        let editor = try XCTUnwrap(settings.sidebar.searchField.currentEditor() as? NSTextView)
        editor.insertTab(nil)
        XCTAssertTrue(window.firstResponder === settings.sidebar.table, "Tab from Search Settings reaches the pages")
    }

    /// `mac-settings-redesign` D4, D7: search keys in the field, every setting the search knows
    /// landing on a visible row of its page (Agents included, on a bridge that never starts), and
    /// the Shortcuts page read again whenever it shows, with a shortcut result clearing the filter.
    func testSettingsSearchLandsOnVisibleRows() async throws {
        executionTimeAllowance = 120
        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("S\(Int.random(in: 100...999))", isDirectory: true)
        folders.append(folder)
        let bridge = AgentBridge(vault: MemoryAgentVault(AgentVaultState(enabled: false, registrations: [])), folder: folder,
                                 log: AgentActivityLog(fileURL: folder.appendingPathComponent("agent-activity.jsonl")))
        let settings = BrowserSettingsWindowController(websiteData: WebsiteDataController(remove: {}), canInteract: { true },
                                                       agents: bridge)
        controllers.append(settings)
        settings.showWindow(nil)
        let navigation = settings.navigation
        XCTAssertEqual(navigation.pages, SettingsPage.allCases)
        try checkSearchKeys(settings)
        let lit = await waitUntil(timeout: 5) { navigation.isAnchorVisible(SettingsEntry.tabSleep.id) }
        XCTAssertTrue(lit, "the opened row isn't on screen")

        for entry in SettingsEntry.all {
            settings.open(SettingsSearchResult(id: entry.id, page: entry.page, title: entry.title,
                                               detail: entry.page.title, isShortcut: false))
            XCTAssertEqual(navigation.page, entry.page)
            let shown = await waitUntil(timeout: 5) { navigation.isAnchorVisible(entry.id) }
            XCTAssertTrue(shown, "\(entry.id) has no visible row on \(entry.page.title)")
        }

        checkShortcutsPage(settings)
        // The page draws before the window closes, as it does for a person.
        try? await Task.sleep(nanoseconds: 300_000_000)
        try reopenShortcutsPage(settings)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let shortcut = try jumpToShortcut(settings)
        let shortcutShown = await waitUntil(timeout: 5) { navigation.isAnchorVisible(shortcut.id) }
        XCTAssertTrue(shortcutShown, "the shortcut's row isn't on screen")

        // Typing in Filter Shortcuts, a key at a time: the page's heading follows the first group
        // shown, and the field keeps the keyboard while the form changes under it.
        let window = try XCTUnwrap(settings.window)
        let filter = try XCTUnwrap(Self.searchField(in: window.contentView, identifier: "settings.shortcuts.filter"))
        XCTAssertTrue(window.makeFirstResponder(filter))
        for (typed, expected) in [("c", "c"), ("m", "cm"), ("d", "cmd"), (" ", "cmd "), ("w", "cmd w")] {
            let editor = try XCTUnwrap(filter.currentEditor() as? NSTextView, "the filter lost the keyboard before \(typed)")
            editor.insertText(typed, replacementRange: editor.selectedRange())
            try? await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(settings.shortcuts.filter, expected)
        }
        XCTAssertNotNil(filter.currentEditor(), "the filter keeps the keyboard")
        XCTAssertTrue(settings.shortcuts.shown.sections.flatMap(\.rows).contains { $0.title == "Close Tab" })
        // ⌘, on the open window leaves the list and its filter alone.
        let revision = settings.shortcuts.revision
        settings.showWindow(nil)
        XCTAssertEqual(settings.shortcuts.filter, "cmd w")
        XCTAssertEqual(settings.shortcuts.revision, revision)
        settings.close()
    }

    /// ↩ opens the first result; ↓ moves the choice without opening; No Results; an input
    /// method's Escape stays its own, and Escape brings the pages back.
    private func checkSearchKeys(_ settings: BrowserSettingsWindowController) throws {
        let navigation = settings.navigation
        let sidebar = try XCTUnwrap(settings.sidebar)
        let field = sidebar.searchField
        settings.select(page: .downloads)
        field.stringValue = "sleep"
        sidebar.updateSearch()
        XCTAssertEqual(sidebar.results.first?.id, SettingsEntry.tabSleep.id)
        XCTAssertTrue(sidebar.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(navigation.page, .tabs)
        XCTAssertEqual(navigation.highlighted, SettingsEntry.tabSleep.id)
        XCTAssertEqual(navigation.backList.last, .downloads, "Back returns from a search result")

        field.stringValue = "dark"
        sidebar.updateSearch()
        XCTAssertGreaterThan(sidebar.results.count, 1)
        XCTAssertTrue(sidebar.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:))))
        XCTAssertEqual(sidebar.table.selectedRow, 1)
        XCTAssertEqual(navigation.page, .tabs, "↓ chooses without opening")
        field.stringValue = "qqzzxq"
        sidebar.updateSearch()
        XCTAssertEqual(sidebar.rows, [.empty])
        let composing = NSTextView()
        composing.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0),
                                replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(sidebar.control(field, textView: composing, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(field.stringValue, "qqzzxq")
        XCTAssertTrue(sidebar.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(sidebar.table.selectedRow, sidebar.rows.firstIndex(of: .page(.tabs)))
    }

    /// The page reads the menus whenever it shows, a reopen included (the Develop menu turned on
    /// meanwhile); the filter matches by key; a shortcut result clears the filter.
    private func checkShortcutsPage(_ settings: BrowserSettingsWindowController) {
        let develop = BrowserDevelopSettings.shared
        savedDevelopMenu = develop.showMenu
        develop.showMenu = false
        settings.select(page: .shortcuts)
        XCTAssertFalse(settings.shortcuts.catalog.sections.contains { $0.title == "Develop" })
        XCTAssertEqual(settings.moreMenuTitles, ["Open Keyboard Settings…"])
    }

    private func reopenShortcutsPage(_ settings: BrowserSettingsWindowController) throws {
        let window = try XCTUnwrap(settings.window)
        window.close()
        BrowserDevelopSettings.shared.showMenu = true
        settings.showWindow(nil)
        XCTAssertEqual(settings.navigation.page, .shortcuts)
        XCTAssertTrue(settings.shortcuts.catalog.sections.contains { $0.title == "Develop" })
    }

    /// The filter matches by key; a shortcut result on the page shown clears the filter.
    private func jumpToShortcut(_ settings: BrowserSettingsWindowController) throws -> SettingsSearchResult {
        settings.shortcuts.filter = "⇧⌘k"
        XCTAssertFalse(settings.shortcuts.shown.sections.isEmpty)
        XCTAssertTrue(settings.shortcuts.shown.sections.allSatisfy { $0.rows.allSatisfy { $0.keys.joined() == "⇧⌘K" } })

        let sidebar = try XCTUnwrap(settings.sidebar)
        sidebar.searchField.stringValue = "keyboard shortcuts"
        sidebar.updateSearch()
        let shortcut = try XCTUnwrap(sidebar.results.first { $0.isShortcut && $0.title == "Keyboard Shortcuts" })
        XCTAssertEqual(shortcut.detail, "Shortcuts · ⌘/")
        settings.shortcuts.filter = "nothing matches this"
        settings.open(shortcut)
        XCTAssertEqual(settings.shortcuts.filter, "")
        XCTAssertEqual(settings.navigation.highlighted, shortcut.id)
        sidebar.clearSearch()
        return shortcut
    }

    // MARK: - Helpers

    private final class Box {
        var sides: [BrowserAppearanceSettings.SidebarSide] = []
    }

    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func park() async {
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }

        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private final class Recorder {
        private(set) var stores: [WKWebsiteDataStore] = []
        private let entered: XCTestExpectation
        private let gate: Gate

        init(entered: XCTestExpectation, gate: Gate) {
            self.entered = entered
            self.gate = gate
        }

        func record(_ store: WKWebsiteDataStore) async {
            stores.append(store)
            entered.fulfill()
            await gate.park()
        }
    }

    private func fixtureWorkspace(
        mode: BrowsingMode = .normal,
        spaceLibrary: LibrarySpaceCatalog? = nil
    ) -> BrowserWorkspace {
        let workspace = BrowserWorkspace(mode: mode, sessionFactory: { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: BrowsingContext(mode: mode),
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }, spaceLibrary: spaceLibrary)
        workspaces.append(workspace)
        return workspace
    }

    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    private func clickSheetButton(on window: NSWindow, titled title: String) async throws {
        let attached = await waitUntil(timeout: 5) { window.attachedSheet != nil }
        guard attached, let sheet = window.attachedSheet else {
            return XCTFail("no sheet on the settings window")
        }
        sheet.contentView?.layoutSubtreeIfNeeded()
        guard let button = firstButton(in: sheet.contentView, titled: title) else {
            return XCTFail("no sheet button titled \(title)")
        }
        button.performClick(nil)
        let dismissed = await waitUntil(timeout: 5) { window.attachedSheet == nil }
        XCTAssertTrue(dismissed, "sheet did not dismiss")
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func firstButton(in view: NSView?, titled title: String) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        for sub in view.subviews {
            if let found = firstButton(in: sub, titled: title) { return found }
        }
        return nil
    }

    private static func searchField(in view: NSView?, identifier: String) -> NSSearchField? {
        guard let view else { return nil }
        if let field = view as? NSSearchField, field.accessibilityIdentifier() == identifier { return field }
        for sub in view.subviews {
            if let found = searchField(in: sub, identifier: identifier) { return found }
        }
        return nil
    }

    private func waitUntil(timeout: TimeInterval = 10, _ body: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !body() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }
}
