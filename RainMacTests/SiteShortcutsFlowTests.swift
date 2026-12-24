// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import RainMac

/// `mac-site-shortcuts`: a site shortcut from the Settings editor and its recorder, through the
/// real menu bar's View ▸ Split item, to the split it opens, hides and brings back; refusals,
/// a non-Latin layout, four panes, a relaunch and removal.
@MainActor
final class SiteShortcutsFlowTests: XCTestCase {
    private var workspaces: [BrowserWorkspace] = []
    private var stores: [UUID] = []
    private var suites: [String] = []
    private var windows: [NSWindow] = []
    private var savedTabbing = false
    private var savedSuppress = false

    override func setUp() {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
    }

    override func tearDown() async throws {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing)
        for id in stores { await removeStore(id) }
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        stores = []
        suites = []
        if let split = Self.splitMenu() { SiteShortcutMenu.shared.install(into: split) }
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
    }

    func testSiteShortcutFromSettingsOpensHidesAndReturnsBesideTheTab() async throws {
        let suite = "rain.site-shortcuts.tests.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = SiteShortcutStore(defaults: defaults)
        let split = try XCTUnwrap(Self.splitMenu(), "View ▸ Split")
        SiteShortcutMenu.shared.install(into: split, store: store)
        let editor = SiteShortcutsEditor(store: store)

        // The Settings group with one draft row, its recorder a real AppKit button.
        let host = NSHostingView(rootView: Form { SiteShortcutsSection(editor: editor) }.formStyle(.grouped))
        let settingsWindow = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 620, height: 420),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.contentView = host
        windows.append(settingsWindow)
        let id = editor.addRow()
        await UIReviewSnapshots.pump(4)
        host.layoutSubtreeIfNeeded()
        let recorder = try XCTUnwrap(Self.descendant(ShortcutRecorderButton.self, in: host), "the row's keycap")
        XCTAssertEqual(recorder.title, "Record Shortcut")

        // An address, not a search; nothing is saved without a combination.
        editor.commitAddress("assistant", for: id)
        XCTAssertEqual(editor.rows.first?.notice, SiteShortcutsEditor.addressNotice)
        editor.commitAddress("assistant.example/chat/", for: id)
        XCTAssertNil(editor.rows.first?.notice)
        XCTAssertEqual(editor.rows.first?.address?.absoluteString, "https://assistant.example/chat/")
        XCTAssertTrue(store.shortcuts.isEmpty)

        // While recording, every key is the recorder's (used up, not passed on): ⌘W is refused
        // by name; so are ⌃A, a menu's ⌘K and ⌘O, macOS's ⌥⌘D and the hidden Develop menu's
        // ⌥⇧⌘R. ⌘⌫ isn't Delete. Escape ends it and the refusal's notice goes; ⌥A is kept.
        recorder.startRecording()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.title, "Type Shortcut")
        XCTAssertTrue(recorder.handle(try Self.key("w", 13, .command)))
        XCTAssertTrue(recorder.isRecording, "a refused combination keeps recording")
        XCTAssertEqual(editor.rows.first?.notice, "⌘W is used by Close Tab. Choose another.")
        for (characters, code, flags, notice) in [
            ("a", UInt16(0), NSEvent.ModifierFlags.control, "Add ⌘ or ⌥."),
            ("k", 40, .command, "⌘K is used by Search Tabs. Choose another."),
            ("o", 31, .command, "⌘O is used by Open File. Choose another."),
            ("∂", 2, [.option, .command], "⌥⌘D is used by macOS. Choose another."),
            ("R", 15, [.option, .shift, .command], "⌥⇧⌘R is used by Reload Page Ignoring Cache. Choose another."),
            ("\u{7f}", 51, .command, "⌥⇧⌘R is used by Reload Page Ignoring Cache. Choose another."),
        ] {
            XCTAssertTrue(recorder.handle(try Self.key(characters, code, flags)))
            XCTAssertEqual(editor.rows.first?.notice, notice)
            XCTAssertTrue(recorder.isRecording)
        }
        XCTAssertTrue(recorder.handle(try Self.key("\u{1b}", 53, [])))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(editor.rows.first?.notice, "Escape takes the refusal's notice away")
        XCTAssertTrue(store.shortcuts.isEmpty)
        recorder.startRecording()
        XCTAssertTrue(recorder.handle(try Self.key("å", 0, .option, ignoring: "a")))
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(editor.rows.first?.notice)
        let shortcut = try XCTUnwrap(store.shortcuts.first)
        XCTAssertEqual(shortcut.chord, KeyChord(key: "a", modifiers: .option))
        XCTAssertEqual(shortcut.title, "assistant.example/chat")
        await UIReviewSnapshots.pump(2)
        XCTAssertEqual(recorder.title, "⌥A")
        XCTAssertEqual(recorder.accessibilityValue() as? String, "Option A")

        // The menu bar's item and the ⌘/ panel show it; Settings' own list and search don't.
        let item = try XCTUnwrap(SiteShortcutMenu.shared.items.first)
        XCTAssertTrue(item.menu === split)
        XCTAssertEqual(item.keyEquivalent, "a")
        XCTAssertEqual(item.keyEquivalentModifierMask, .option)
        let panelRows = ShortcutCatalog.make(from: NSApp.mainMenu).sections.flatMap(\.rows)
        XCTAssertTrue(panelRows.contains { $0.title == "assistant.example/chat" && $0.keys == ["⌥", "A"] })
        let settingsCatalog = ShortcutCatalog.forSettings(from: NSApp.mainMenu)
        XCTAssertFalse(settingsCatalog.sections.flatMap(\.rows).contains { $0.title == "assistant.example/chat" })
        let pages = Set(SettingsPage.allCases)
        XCTAssertTrue(SettingsSearch.results(for: "assistant", pages: pages, isAvailable: { _ in true },
                                             shortcuts: settingsCatalog).isEmpty, "saved sites aren't searched")
        XCTAssertEqual(SettingsSearch.results(for: "site shortcut", pages: pages, isAvailable: { _ in true },
                                              shortcuts: settingsCatalog).first?.id, SettingsEntry.siteShortcuts.id)

        // A second row can't take ⌥A; and an address changed to one that isn't a website saves
        // nothing, even with a new combination.
        let second = editor.addRow()
        XCTAssertFalse(editor.record(KeyChord(key: "a", modifiers: .option), for: second))
        XCTAssertEqual(editor.rows.last?.notice, "⌥A already opens assistant.example/chat. Choose another.")
        editor.commitAddress("b.example", for: second)
        editor.commitAddress("nope", for: second)
        XCTAssertTrue(editor.record(KeyChord(key: "b", modifiers: .option), for: second))
        XCTAssertEqual(editor.rows.last?.notice, SiteShortcutsEditor.addressNotice)
        XCTAssertEqual(store.shortcuts, [shortcut])
        // Nor can two rows hold one combination, saved or not.
        let third = editor.addRow()
        XCTAssertFalse(editor.record(KeyChord(key: "b", modifiers: .option), for: third))
        XCTAssertEqual(editor.rows.last?.notice, "⌥B is used by another site shortcut. Choose another.")
        editor.discardDrafts()
        XCTAssertEqual(editor.rows.map(\.id), [shortcut.id], "Settings closing drops the draft")

        // Pressed: the site joins the reading tab as the active pane, in a two-up split.
        let workspace = try makeWorkspace(profileID: UUID())
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        window.setFrame(NSRect(x: -4000, y: -4000, width: 1200, height: 760), display: false)
        window.contentView?.layoutSubtreeIfNeeded()
        let reading = controller.session
        let readingURL = try XCTUnwrap(URL(string: "https://reading.example/"))
        reading.enqueueLoad(readingURL)
        reading.replaceCommittedURL(readingURL)
        let space = try XCTUnwrap(controller.spaceKey)
        XCTAssertTrue(controller.validateMenuItem(item))
        controller.openSiteShortcut(item)
        let site = controller.session
        XCTAssertNotEqual(site.id, reading.id, "the site's pane is active")
        XCTAssertEqual(controller.currentSplit?.tabIDs, [reading.id, site.id])
        XCTAssertEqual(workspace.tab(site.id, in: space)?.session.committedURL, shortcut.address)

        // Pressed again: hidden, its tab kept; the reading tab is active alone.
        controller.openSiteShortcut(item)
        XCTAssertNil(controller.currentSplit)
        XCTAssertEqual(controller.session.id, reading.id)
        XCTAssertNotNil(workspace.tab(site.id, in: space), "the site keeps its tab")

        // Again: the same tab comes back; and a press from the other pane hides it too.
        controller.openSiteShortcut(item)
        XCTAssertEqual(controller.currentSplit?.tabIDs, [reading.id, site.id])
        XCTAssertEqual(controller.session.id, site.id)
        try workspace.selectTab(reading.id)
        controller.openSiteShortcut(item)
        XCTAssertNil(controller.currentSplit)
        XCTAssertEqual(controller.session.id, reading.id)

        // Beside a split with another site, it's one more pane; in a full split its own pane
        // still hides and comes back, and another site beeps.
        let otherURL = try XCTUnwrap(URL(string: "https://other.example/"))
        XCTAssertTrue(workspace.openInPane(.committed(otherURL), from: controller, activatesNewPane: false))
        controller.openSiteShortcut(item)
        let three = try XCTUnwrap(controller.currentSplit?.tabIDs)
        XCTAssertEqual(three.count, 3)
        XCTAssertEqual(three.last, site.id)
        XCTAssertEqual(controller.session.id, site.id)
        controller.openSiteShortcut(item)
        XCTAssertEqual(controller.currentSplit?.tabIDs, [reading.id, three[1]])
        XCTAssertEqual(controller.session.id, reading.id, "hidden from its own pane, the pane it came from is active")
        controller.openSiteShortcut(item)
        XCTAssertEqual(controller.currentSplit?.tabIDs, three)
        XCTAssertTrue(workspace.openInPane(.committed(try XCTUnwrap(URL(string: "https://fourth.example/"))), from: controller))
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 4)
        try workspace.selectTab(reading.id)
        XCTAssertEqual(workspace.openSiteShortcut(shortcut, from: controller), .hidden(site.id))
        XCTAssertEqual(workspace.openSiteShortcut(shortcut, from: controller), .shown(site.id))
        let full = try XCTUnwrap(controller.currentSplit?.tabIDs)
        XCTAssertEqual(full.count, 4)
        let elsewhere = SiteShortcut(id: UUID(), address: try XCTUnwrap(URL(string: "https://elsewhere.example/")),
                                     chord: KeyChord(key: "e", modifiers: .option))
        XCTAssertEqual(workspace.openSiteShortcut(elsewhere, from: controller), .refused, "no fifth pane")
        XCTAssertEqual(controller.currentSplit?.tabIDs, full)
        // After a relaunch nothing is remembered: a pane showing a shortcut's site counts as its tab.
        let other = SiteShortcut(id: UUID(), address: otherURL, chord: KeyChord(key: "o", modifiers: .option))
        XCTAssertEqual(workspace.openSiteShortcut(other, from: controller), .hidden(three[1]))
        XCTAssertEqual(controller.currentSplit?.tabIDs.count, 3)
        controller.unsplit(nil)
        XCTAssertNil(controller.currentSplit)

        // A Russian layout: ⌥ and the A key type "ƒ" on "ф"; the window matches it by the key's
        // position once nothing focused takes it.
        try workspace.selectTab(reading.id)
        window.makeFirstResponder(nil)
        XCTAssertTrue(window.performKeyEquivalent(with: try Self.key("ƒ", 0, .option, ignoring: "ф")))
        XCTAssertEqual(controller.currentSplit?.tabIDs, [reading.id, site.id])
        XCTAssertFalse(window.performKeyEquivalent(with: try Self.key("ƒ", 3, .option, ignoring: "а")),
                       "another key does nothing")
        // AppKit may offer one key twice: it acts once. A held key's repeats do nothing.
        let once = try Self.key("ƒ", 0, .option, ignoring: "ф")
        XCTAssertTrue(window.performKeyEquivalent(with: once))
        XCTAssertNil(controller.currentSplit)
        XCTAssertTrue(window.performKeyEquivalent(with: once))
        XCTAssertNil(controller.currentSplit, "the same key twice hid it once, not again")
        XCTAssertTrue(window.performKeyEquivalent(with: try Self.key("ƒ", 0, .option, ignoring: "ф", repeating: true)))
        XCTAssertNil(controller.currentSplit)

        // After a relaunch nothing is remembered: an ordinary tab showing the site is its tab,
        // so no second copy opens. From a pinned tab, which can't split, that tab is shown.
        let tabCount = try XCTUnwrap(workspace.catalogForTesting.space(space)).tabs.count
        workspace.siteShortcutTabs = [:]
        XCTAssertEqual(workspace.openSiteShortcut(shortcut, from: controller), .shown(site.id))
        XCTAssertEqual(workspace.catalogForTesting.space(space)?.tabs.count, tabCount)
        controller.unsplit(nil)
        workspace.openLinkInNewTab(try XCTUnwrap(URL(string: "https://pinned.example/")), from: controller)
        let pinned = controller.session.id
        try workspace.perform(.pin, on: pinned, in: controller)
        try workspace.selectTab(pinned)
        XCTAssertEqual(workspace.commandState(for: pinned)?.role, .pinned)
        XCTAssertEqual(workspace.openSiteShortcut(shortcut, from: controller), .openedInTab(site.id))
        XCTAssertEqual(controller.session.id, site.id)
        XCTAssertEqual(workspace.openSiteShortcut(shortcut, from: controller), .refused, "on its own unsplit tab it beeps")

        // Changing it: a new combination moves the menu item's key; a new address opens the new
        // site in a new tab and leaves the old site's tab as it was. The footer's ⌥⌘J is free.
        XCTAssertNil(SiteShortcutRules.refusal(for: KeyChord(key: "j", modifiers: [.option, .command]), shortcutID: nil,
                                               shortcuts: store.shortcuts, menu: NSApp.mainMenu), "the footer's example")
        XCTAssertTrue(editor.record(KeyChord(key: "k", modifiers: .option), for: shortcut.id))
        let changedItem = try XCTUnwrap(SiteShortcutMenu.shared.items.first)
        XCTAssertEqual(changedItem.keyEquivalent, "k")
        XCTAssertEqual(SiteShortcutMenu.shared.items.count, 1)
        // A menu command that takes ⌥K later: the item loses its key and the row says why.
        let fileMenu = try XCTUnwrap(NSApp.mainMenu?.items.first { $0.title == "File" }?.submenu)
        let taker = NSMenuItem(title: "Later Command", action: nil, keyEquivalent: "k")
        taker.keyEquivalentModifierMask = .option
        fileMenu.addItem(taker)
        SiteShortcutMenu.shared.rebuild()
        editor.reload()
        XCTAssertEqual(SiteShortcutMenu.shared.items.first?.keyEquivalent, "")
        XCTAssertEqual(editor.rows.first?.notice, "⌥K is used by Later Command. Choose another.")
        fileMenu.removeItem(taker)
        SiteShortcutMenu.shared.rebuild()
        editor.reload()
        XCTAssertEqual(SiteShortcutMenu.shared.items.first?.keyEquivalent, "k")
        XCTAssertNil(editor.rows.first?.notice)
        // An edit that isn't a website is dropped when Settings closes; the shortcut stays.
        editor.commitAddress("nope", for: shortcut.id)
        XCTAssertEqual(editor.rows.first?.notice, SiteShortcutsEditor.addressNotice)
        editor.discardDrafts()
        XCTAssertEqual(editor.rows.first?.addressText, "assistant.example/chat/")
        XCTAssertNil(editor.rows.first?.notice)
        editor.commitAddress("second.example", for: shortcut.id)
        XCTAssertEqual(editor.rows.first?.addressText, "second.example")
        let changed = try XCTUnwrap(store.shortcut(shortcut.id))
        XCTAssertEqual(changed.address.absoluteString, "https://second.example")
        try workspace.selectTab(reading.id)
        controller.openSiteShortcut(changedItem)
        let secondSite = controller.session
        XCTAssertNotEqual(secondSite.id, site.id)
        XCTAssertEqual(controller.currentSplit?.tabIDs, [reading.id, secondSite.id])
        XCTAssertEqual(workspace.tab(secondSite.id, in: space)?.session.committedURL, changed.address)
        XCTAssertEqual(workspace.tab(site.id, in: space)?.session.committedURL, shortcut.address, "the old site's tab stays")
        // Reading the site in a tab the shortcut doesn't remember: the press beeps, and that pane stays.
        workspace.siteShortcutTabs = [:]
        try workspace.selectTab(secondSite.id)
        XCTAssertEqual(workspace.openSiteShortcut(changed, from: controller), .refused)
        XCTAssertEqual(controller.currentSplit?.tabIDs, [reading.id, secondSite.id])

        // Relaunch: a fresh store reads it back. Removed: the item goes, and so does the key.
        XCTAssertEqual(SiteShortcutStore(defaults: defaults).shortcuts, [changed])
        editor.remove(shortcut.id)
        XCTAssertTrue(store.shortcuts.isEmpty)
        XCTAssertTrue(SiteShortcutMenu.shared.items.isEmpty)
        XCTAssertFalse(split.items.contains { $0.title == "Site Shortcuts" })
        window.makeFirstResponder(nil)
        XCTAssertFalse(window.performKeyEquivalent(with: try Self.key("˚", 40, .option, ignoring: "л")))
        XCTAssertTrue(SiteShortcutStore(defaults: defaults).shortcuts.isEmpty)
    }

    // MARK: Helpers

    private static func splitMenu() -> NSMenu? {
        NSApp.mainMenu?.items.first { $0.title == "View" }?.submenu?.items.first { $0.title == "Split" }?.submenu
    }

    /// A key-down with its own timestamp, as each real key has.
    private static func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags,
                            ignoring: String? = nil, repeating: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                       context: nil, characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
                                       isARepeat: repeating, keyCode: code))
    }

    private static func descendant<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
        descendants(type, in: root).first
    }

    private static func descendants<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var found: [T] = []
        if let match = root as? T { found.append(match) }
        for child in root.subviews { found += descendants(type, in: child) }
        return found
    }

    private func makeWorkspace(profileID: UUID) throws -> BrowserWorkspace {
        stores.append(profileID)
        let suite = "rain.site-shortcuts.sidebar.\(UUID().uuidString)"
        suites.append(suite)
        let workspace = BrowserWorkspace(
            mode: .normal,
            sessionFactory: { id, url in
                BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .normal), rulesLoader: { _ in [] },
                               webViewFactory: { InertWebView(frame: .zero, configuration: $0) })
            },
            spaceLibrary: LibrarySpaceCatalog(profiles: [BrowserProfile(id: profileID, name: "Site Shortcut Tests")], groups: [], appearances: []),
            sidebarWidths: SidebarWidthStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        )
        workspace.onFailure = { XCTFail("Site shortcut command failed: \($0)") }
        workspaces.append(workspace)
        let tab = try Session2Tab(id: UUID())
        let ref = Session2SpaceRef.default(profileID: profileID)
        try workspace.restore(snapshot: SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: ref)],
            spaces: [Session2SpaceState(space: ref, tabs: [tab], pinnedTabs: [], selectedTabID: tab.id, splits: [])],
            essentials: []
        ))
        return workspace
    }

    private func removeStore(_ id: UUID) async {
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            let finished = expectation(description: "remove site-shortcut test store \(id)")
            var failed = true
            WKWebsiteDataStore.remove(forIdentifier: id) { error in
                failed = error != nil
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 2)
            if !failed { return }
            try? await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
    }
}

/// Never loads: the flow checks where tabs go, not pages.
private final class InertWebView: WKWebView {
    override func load(_ request: URLRequest) -> WKNavigation? { nil }
    override func reload() -> WKNavigation? { nil }
}
