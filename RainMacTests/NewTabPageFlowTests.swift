// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI
import XCTest
@testable import RainMac

/// The New Tab page (`mac-new-tab-page`): settings that carry over, and one flow through the
/// page with real keys. `TEST_RUNNER_RAIN_NEWTAB_CAPTURE=1` also renders each state, dark
/// and light, into the test host's `tmp/rain-ui-snapshots`.
@MainActor
final class NewTabPageFlowTests: XCTestCase {
    private var seed: UIReviewSnapshots.Seed?
    private var server: PlaylistFixtureServer?
    private var root: URL?
    private var savedStyle: BrowserAppearanceSettings.NewTabStyle?
    private var installedPlayback = false

    override func tearDown() async throws {
        if let savedStyle { BrowserAppearanceSettings.shared.newTabStyle = savedStyle }
        LocalServersMonitor.shared.resetForTesting()
        if installedPlayback {
            PlaylistPlaybackCenter.service?.stop()
            PlaylistPlaybackCenter.resetForTesting()
        }
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        server?.stop()
        server = nil
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    /// Regression: the earlier store decoded its sections strictly behind `try?`, so a section
    /// this build doesn't know (the Shields Report, after it went) would have thrown the whole
    /// file away: order, hidden sections and the background. The page now has its own file,
    /// reads every value leniently, and never writes the earlier file, so an older Rain after
    /// a rollback still reads its own.
    func testEarlierSettingsCarryOverAndStayUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("newtab-settings-\(UUID().uuidString)")
        self.root = root
        let profile = UUID()
        let store = StartPageSettingsStore(root: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("StartPage"), withIntermediateDirectories: true)
        let earlier = Data("""
        {"sections":["favorites","shieldsReport","readingList","suggestions","recentlyClosed","playlist"],
         "hidden":["readingList","favorites"],"favoritesExpanded":true,"suggestionsExpanded":false,
         "backgroundFileName":"\(profile.uuidString)-background.png","getStartedDismissed":true}
        """.utf8)
        try earlier.write(to: store.legacyURL(profile))

        var settings = store.load(profileID: profile)
        XCTAssertEqual(settings.visibleSections, [.localServers, .playlist], "Reading List stays hidden; Shields is gone")
        XCTAssertTrue(settings.isHidden(.favorites) && settings.isHidden(.frequentlyVisited))
        XCTAssertEqual(settings.size(of: .favorites), .large)
        XCTAssertEqual(settings.backgroundFileName, "\(profile.uuidString)-background.png")
        XCTAssertTrue(settings.getStartedDismissed)
        XCTAssertEqual(settings.layout, .rows)

        settings.layout = .grid
        try store.write(settings, profileID: profile)
        XCTAssertEqual(try Data(contentsOf: store.legacyURL(profile)), earlier, "the earlier file is never written")
        XCTAssertEqual(store.load(profileID: profile).layout, .grid)

        // A later Rain's values: an unknown section, layout and size are dropped or defaulted.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.pageURL(profile))) as? [String: Any])
        var sections = try XCTUnwrap(object["sections"] as? [[String: Any]])
        sections.insert(["id": "futureSection", "size": "huge", "hidden": false], at: 0)
        sections[1]["size"] = "huge"
        object["sections"] = sections
        object["layout"] = "mosaic"
        try JSONSerialization.data(withJSONObject: object).write(to: store.pageURL(profile))
        let later = store.load(profileID: profile)
        XCTAssertEqual(later.layout, .rows)
        XCTAssertEqual(later.entries.count, StartPageSection.allCases.count)
        XCTAssertEqual(later.size(of: later.entries[0].section), .medium)
        XCTAssertEqual(later.backgroundFileName, settings.backgroundFileName)
        XCTAssertTrue(later.isHidden(.favorites), "a file written with today's defaults keeps Favorites as its owner left it")

        // A page file from before Favorites led (`mac-start-page-look`): it comes on, first, once.
        // (as the earlier build wrote it: the page's sections first, Favorites after them)
        object["defaultsRevision"] = nil
        var written = try XCTUnwrap(object["sections"] as? [[String: Any]])
        written.append(written.remove(at: try XCTUnwrap(written.firstIndex { $0["id"] as? String == "favorites" })))
        object["sections"] = written
        try JSONSerialization.data(withJSONObject: object).write(to: store.pageURL(profile))
        var before = store.load(profileID: profile)
        XCTAssertEqual(before.visibleSections.first, .favorites)
        XCTAssertEqual(before.visibleSections.dropFirst(), later.visibleSections[...], "the others keep their order")
        before.entries[0].hidden = true
        try store.write(before, profileID: profile)
        XCTAssertTrue(store.load(profileID: profile).isHidden(.favorites), "removed after that, it stays removed")
        // An earlier build rewrites the file without the revision; the step still doesn't repeat.
        var rolledBack = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.pageURL(profile))) as? [String: Any])
        rolledBack["defaultsRevision"] = nil
        try JSONSerialization.data(withJSONObject: rolledBack).write(to: store.pageURL(profile))
        XCTAssertTrue(store.load(profileID: profile).isHidden(.favorites))
    }

    /// ⌘T docks the field on the page; typing a port lights its tile and leads the suggestions;
    /// Escape clears; ↓ walks into the page and Return opens the server; edits save, undo and
    /// survive a reload of the store.
    func testNewTabPageFlow() async throws {
        let capture = ProcessInfo.processInfo.environment["RAIN_NEWTAB_CAPTURE"] == "1"
        savedStyle = BrowserAppearanceSettings.shared.newTabStyle
        BrowserAppearanceSettings.shared.newTabStyle = .startPage

        let server = try PlaylistFixtureServer()
        self.server = server
        server.setRoutes(["/": "<html><head><title>Pebble Admin</title></head><body>Pebble</body></html>"], cacheable: false)
        let monitor = LocalServersMonitor.shared
        monitor.resetForTesting()
        monitor.portsForTesting = [Int(server.port)]
        monitor.refresh(sweepingAfter: .zero)
        try await waitUntil("the monitor finds the fixture server") { monitor.servers.contains { $0.port == Int(server.port) } }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("newtab-flow-\(UUID().uuidString)")
        self.root = root
        seed = try UIReviewSnapshots.makeSeededBrowser()
        let seeded = try XCTUnwrap(seed)
        let controller = seeded.controller
        let workspace = seeded.workspace
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 1440, height: 900))
        AppActivation.activate()
        WindowOrdering.makeKeyAndOrderFront(window)
        let page = controller.startPageForTesting
        // This flow's own settings file, never the test host's.
        let profile = try XCTUnwrap(page.profileID)
        page.configure(store: StartPageSettingsStore(root: root))
        page.note(isPrivate: false, profileID: UUID())
        page.note(isPrivate: false, profileID: profile)

        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        func type(_ text: String) throws { for character in text { window.sendEvent(try key(String(character), 0)) } }

        // 1. ⌘T: the field docks at the head of the page, focused; nothing floats over it.
        _ = try workspace.newTab(from: controller)
        try await waitUntil("the field docks on the New Tab page") {
            controller.addressPresentation == .docked && controller.commandBarFieldIsFocused
        }
        controller.testingOfferPersonalStartPage(Self.content(port: Int(server.port)))
        try await waitUntil("the page saw the server") { page.settings.hasSeenServers }
        XCTAssertEqual(page.settings.visibleSections.prefix(4), [.favorites, .localServers, .playlist, .readingList])
        if capture { try await render("newtab-lived", window) }

        // 2. Typing a port's digits: the page dims except that server, and it leads the suggestions.
        let digits = String(String(server.port).prefix(3))
        try type(digits)
        try await waitUntil("the page holds the typed text") { page.query == digits }
        XCTAssertTrue(page.dimsPage)
        XCTAssertTrue(page.matches(title: "Pebble Admin", host: "localhost:\(server.port)", port: Int(server.port)))
        try await waitUntil("the server leads the suggestions") {
            controller.commandBarRows.first?.id == "commandBar.server.\(server.port)"
        }
        if capture { try await render("newtab-typing", window) }

        // 3. Escape closes the suggestions, then clears; the field stays docked and focused.
        window.sendEvent(try key("\u{1b}", 53))
        window.sendEvent(try key("\u{1b}", 53))
        try await waitUntil("Escape cleared the field") { controller.toolbarAddress.query.isEmpty && page.query.isEmpty }
        XCTAssertEqual(controller.addressPresentation, .docked)
        XCTAssertTrue(controller.commandBarFieldIsFocused)

        // 4. ↓ walks into the page; Return opens the focused server in this tab.
        window.sendEvent(try key(String(UnicodeScalar(NSDownArrowFunctionKey)!), 125, .function))
        try await waitUntil("the first server takes the focus ring") { page.focused == .server(Int(server.port)) }
        if capture { try await render("newtab-keys", window) }
        window.sendEvent(try key(String(UnicodeScalar(NSRightArrowFunctionKey)!), 124, .function))
        XCTAssertNotEqual(page.focused, .server(Int(server.port)), "the arrows move along the page")
        window.sendEvent(try key(String(UnicodeScalar(NSUpArrowFunctionKey)!), 126, .function))
        XCTAssertEqual(page.focused, .server(Int(server.port)))
        var opened: URL?
        let open = page.onOpenURL
        page.onOpenURL = { url in opened = url; open?(url) }
        window.sendEvent(try key("\r", 36))
        XCTAssertEqual(opened?.port, Int(server.port), "Return opens the focused server")
        XCTAssertEqual(controller.session.addressText, opened?.absoluteString, "in this tab")
        XCTAssertNil(page.focused)

        // 5. Edits save at once, ⌘Z undoes, and a fresh read of the store sees them.
        _ = try workspace.newTab(from: controller)
        try await waitUntil("a new New Tab docks the field") { controller.addressPresentation == .docked }
        let undo = try XCTUnwrap(window.undoManager)
        page.setHidden(.playlist, hidden: true, undo: undo)
        XCTAssertFalse(page.settings.visibleSections.contains(.playlist))
        let onDisk = StartPageSettingsStore(root: root)
        XCTAssertTrue(onDisk.load(profileID: profile).isHidden(.playlist), "the removal is on disk at once")
        page.reset(undo: undo)
        XCTAssertEqual(onDisk.load(profileID: profile).visibleSections, StartPageSettings().visibleSections, "Reset brings the defaults back")
        undo.undo()
        undo.undo()
        XCTAssertTrue(page.settings.visibleSections.contains(.playlist), "⌘Z brings the section back")
        page.setSize(.readingList, size: .large, undo: undo)
        page.add(.sessions, undo: undo)
        page.setLayout(.grid, undo: undo)
        if capture { try await render("newtab-grid", window) }
        page.editing = true
        await UIReviewSnapshots.pump(6)
        XCTAssertTrue(page.focusOrder().isEmpty, "the page gives up the keyboard while the customise panel is open")
        if capture { try await render("newtab-edit", window) }
        page.editing = false
        // 6. Play in place: an item with a stream plays on this New Tab without loading a page;
        //    Escape with the field empty returns to the page, paused (D9).
        page.setLayout(.rows, undo: undo)
        controller.testingOfferPersonalStartPage(Self.content(port: Int(server.port)))
        let video = try XCTUnwrap(page.playlist.first)
        let blank = controller.session
        if PlaylistPlaybackCenter.service == nil {
            let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
            await library.start()
            let queue = try XCTUnwrap(library.databaseQueue)
            PlaylistPlaybackCenter.install(model: PlaylistModel(store: PlaylistStore(queue: queue), flags: { .shipping }))
            installedPlayback = true
        }
        page.play(video)
        do {
            XCTAssertEqual(page.playingItem?.id, video.id)
            XCTAssertEqual(blank.startPagePlayingItem?.id, video.id)
            XCTAssertFalse(blank.showingPage, "no web page loads")
            func rowTitle() -> String? { controller.sidebarModel.normal.first { $0.id == blank.id }?.title }
            XCTAssertEqual(rowTitle(), video.title, "the tab's sidebar row names what plays")
            await UIReviewSnapshots.pump(6)
            XCTAssertTrue(page.focusOrder().isEmpty, "nothing under the player takes the keyboard (D4)")
            if capture { try await render("newtab-play", window) }
            controller.toolbarAddress.focusAddress(text: "", selectAll: false)
            window.sendEvent(try key("\u{1b}", 53))
            try await waitUntil("Escape leaves the player") { page.playingItem == nil }
            XCTAssertNil(blank.startPagePlayingItem)
            XCTAssertEqual(rowTitle(), "New Tab", "back on the page, the row is the New Tab again")
            if let service = PlaylistPlaybackCenter.service, service.current != nil {
                XCTAssertEqual(service.pauseOrigin, "newTabBack", "leaving the player pauses it")
            }
        }
        page.setLayout(.grid, undo: undo)

        let reread = StartPageSettingsStore(root: root).load(profileID: profile)
        XCTAssertEqual(reread.layout, .grid)
        XCTAssertEqual(reread.size(of: .readingList), .large)
        XCTAssertFalse(reread.isHidden(.sessions))
        XCTAssertEqual(reread, page.settings)

        // 7. The overview pictures each New Tab as it shows, at its own size.
        //    Regression: every New Tab card showed one Start Page picture taken at the selected
        //    tab's size, whatever the style, so a split's panes cropped it at both sides.
        BrowserAppearanceSettings.shared.newTabStyle = .addressField
        let left = controller.session
        _ = try workspace.newTab(from: controller)
        let right = controller.session
        controller.onSplitCommand?(.sideBySide, [left.id, right.id])
        window.contentView?.layoutSubtreeIfNeeded()
        let split = try XCTUnwrap(controller.currentSplit)
        XCTAssertEqual(Set(split.tabIDs), [left.id, right.id])
        let paneSizes = controller.splitPaneFrames.mapValues(\.size)
        // The owner's case: the overview opens from a lone New Tab, the split off screen.
        _ = try workspace.newTab(from: controller)
        let lone = controller.session
        XCTAssertNil(controller.currentSplit)
        window.contentView?.layoutSubtreeIfNeeded()
        let pageSize = controller.splitLayoutBounds.size
        let overview = controller.tabOverview
        func splitCard() -> TabOverviewCard? { overview.cards.first { $0.item.map { split.tabIDs.contains($0.id) } == true } }
        /// The pictures the open overview's cards hold: the lone New Tab's, and each pane's of the split.
        func overviewPictures() throws -> (lone: NSImage, lead: UUID, panes: [UUID: NSImage]) {
            let card = try XCTUnwrap(splitCard())
            func panes(_ view: NSView) -> [OverviewPaneView] { (view as? OverviewPaneView).map { [$0] } ?? view.subviews.flatMap(panes) }
            let pictures = Dictionary(uniqueKeysWithValues: panes(card).compactMap { pane in pane.image.map { (pane.id, $0) } })
            let lonePicture = try XCTUnwrap(overview.cards.first { $0.item?.id == lone.id }?.snapshotImage)
            return (lonePicture, try XCTUnwrap(card.item?.id), pictures)
        }
        func keep(_ shown: (lone: NSImage, lead: UUID, panes: [UUID: NSImage]), _ style: String) throws {
            guard capture else { return }
            try Self.write(shown.lone, "newtab-overview-\(style)-lone")
            for (id, picture) in shown.panes { try Self.write(picture, "newtab-overview-\(style)-\(id == shown.lead ? "lead" : "other")-pane") }
        }
        /// Under Address Field: the bare page with the field resting a little above its middle, and nothing else.
        func assertResting(_ picture: NSImage, in size: CGSize, _ message: String) throws {
            let scale = picture.size.width / size.width
            let field = AddressOverlayView.fieldFrame(in: CGRect(origin: .zero, size: size), docked: false, flipped: true)
            let ink = try XCTUnwrap(try Self.inkRows(in: picture), "\(message): the field is drawn")
            XCTAssertTrue(ink.contains(field.midY * scale), "\(message): the field rests where it rests on the tab")
            XCTAssertGreaterThan(ink.lowerBound, field.minY * scale - 10, "\(message): nothing above the field, no start page")
            XCTAssertLessThan(ink.upperBound, field.maxY * scale + 10, "\(message): nothing under the field")
        }
        controller.showTabs(nil)
        try await waitUntil("the overview shows the split's card") { overview.isPresented && splitCard() != nil }
        await UIReviewSnapshots.pump(4)
        var shown = try overviewPictures()
        try keep(shown, "field")
        try assertResting(shown.lone, in: pageSize, "the selected New Tab")
        for id in split.tabIDs {
            let picture = try XCTUnwrap(shown.panes[id], "each New Tab pane has a picture")
            let pane = try XCTUnwrap(paneSizes[id])
            XCTAssertEqual(picture.size.width / picture.size.height, pane.width / pane.height, accuracy: 0.02,
                           "a pane's picture has the pane's shape, not a crop of the whole page")
            if id == shown.lead {
                try assertResting(picture, in: pane, "the pane the card stands for")
            } else {
                XCTAssertNil(try Self.inkRows(in: picture), "another blank pane is bare, as in the window")
            }
        }

        // Start Page, switched while the overview is open: it takes its pictures again, and every
        // New Tab shows the page with its field docked.
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        func docked(_ picture: NSImage, _ size: CGSize) throws -> Bool {
            let first = try Self.inkRows(in: picture)?.lowerBound ?? -100
            return abs(first - NewTabTokens.fieldTop * picture.size.width / size.width) < 10
        }
        try await waitUntil("the open overview took its pictures again") {
            guard let next = try? overviewPictures() else { return false }
            return (try? docked(next.lone, pageSize)) == true
                && split.tabIDs.allSatisfy { id in next.panes[id].map { (try? docked($0, paneSizes[id] ?? .zero)) == true } == true }
        }
        shown = try overviewPictures()
        try keep(shown, "page")
        XCTAssertTrue(try docked(shown.lone, pageSize), "the start page with its field docked at the top")
        for id in split.tabIDs {
            XCTAssertTrue(try docked(try XCTUnwrap(shown.panes[id]), try XCTUnwrap(paneSizes[id])), "each pane shows the start page")
        }
        // Captions: a blank New Tab has no icon and its title stays centred; in a split with a page, only the page's shows.
        func caption(of card: TabOverviewCard) throws -> OverviewCaption {
            func find(_ view: NSView) -> OverviewCaption? { (view as? OverviewCaption) ?? view.subviews.lazy.compactMap(find).first }
            let caption = try XCTUnwrap(find(card))
            caption.layoutSubtreeIfNeeded()
            return caption
        }
        for card in [try XCTUnwrap(overview.cards.first { $0.item?.id == lone.id }), try XCTUnwrap(splitCard())] {
            let shown = try caption(of: card)
            XCTAssertTrue(shown.icons.allSatisfy(\.isHidden), "a New Tab's caption has no icon")
            XCTAssertEqual(shown.title.frame.midX, shown.bounds.midX, accuracy: 1, "its title stays centred")
        }
        overview.dismiss()
        try await waitUntil("the overview closes") { overview.view.superview == nil }
        let loaded = try XCTUnwrap(controller.sidebarModel.normal.first { !$0.isStartPage && !split.tabIDs.contains($0.id) })
        controller.onSplitCommand?(.sideBySide, [loaded.id, lone.id])
        func mixedCard() -> TabOverviewCard? { overview.cards.first { $0.item.map { [loaded.id, lone.id].contains($0.id) } == true } }
        controller.showTabs(nil)
        try await waitUntil("the overview shows the page and New Tab split") { overview.isPresented && mixedCard() != nil }
        await UIReviewSnapshots.pump(4)
        let mixed = try caption(of: try XCTUnwrap(mixedCard()))
        XCTAssertFalse(mixed.icons[0].isHidden, "the page keeps its favicon")
        XCTAssertFalse(mixed.icons[0].host.isEmpty, "the first icon is the page's")
        XCTAssertTrue(mixed.icons[1].isHidden, "the New Tab adds none")
        overview.dismiss()
        try await waitUntil("the overview closes") { overview.view.superview == nil }
    }

    /// A picture into the capture folder (`TEST_RUNNER_RAIN_NEWTAB_CAPTURE=1`).
    private static func write(_ image: NSImage, _ name: String) throws {
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let data = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("rain-ui-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("\(name).png"))
    }

    /// The page's budgets (D17), measured only when asked (`TEST_RUNNER_RAIN_NEWTAB_PERF=1`) on an
    /// unlocked Mac with nothing else running. The test host is a Debug build, so the numbers are
    /// an upper bound on Release.
    func testBudgetsWhenAsked() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_NEWTAB_PERF"] == "1", "a profiling run only")
        savedStyle = BrowserAppearanceSettings.shared.newTabStyle
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("newtab-budget-\(UUID().uuidString)")
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        seed = try UIReviewSnapshots.makeSeededBrowser()
        let seeded = try XCTUnwrap(seed)
        let controller = seeded.controller
        let workspace = seeded.workspace
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 1440, height: 900))
        AppActivation.activate()
        WindowOrdering.makeKeyAndOrderFront(window)
        let page = controller.startPageForTesting
        let profile = try XCTUnwrap(page.profileID)
        page.configure(store: StartPageSettingsStore(root: root))
        page.note(isPrivate: false, profileID: UUID())
        page.note(isPrivate: false, profileID: profile)
        _ = try workspace.newTab(from: controller)
        let undo = UndoManager()
        page.setSize(.playlist, size: .large, undo: undo)
        page.setSize(.readingList, size: .large, undo: undo)

        // Picture memory: the same page with 8 Playlist and 5 Reading List pictures, then without.
        func settle() async throws {
            for _ in 0..<4 { await UIReviewSnapshots.pump(6); try await Task.sleep(for: .milliseconds(250)) }
        }
        // Both made first, so only decoding and drawing fall between the two readings.
        let withPictures = try autoreleasepool { try Self.budgetContent(root: root, pictures: true) }
        controller.testingOfferPersonalStartPage(try Self.budgetContent(root: root, pictures: false))
        try await settle()
        let bare = Self.footprint()
        controller.testingOfferPersonalStartPage(withPictures)
        try await settle()
        let pictures = Self.footprint() - bare
        XCTAssertEqual(page.playlist.count, 8)
        XCTAssertEqual(page.reading.count, 5)

        // ⌘T to the page's first frame: what the menu's New Tab runs (`AppDelegate.makeNewTab`
        // acts on the app's own workspace, not this seeded one), then the window's display pass.
        /// 30 New Tabs, each timed to its first display pass; sorted, with the part spent making the tab.
        func newTabTimes() async throws -> (all: [Double], tab: [Double]) {
            var times: [Double] = []
            var tabs: [Double] = []
            for _ in 0..<30 {
                let previous = controller.session.id
                let start = CACurrentMediaTime()
                _ = try workspace.newTab(from: controller)
                let tab = CACurrentMediaTime()
                window.displayIfNeeded()
                CATransaction.flush()
                times.append((CACurrentMediaTime() - start) * 1_000)
                tabs.append((tab - start) * 1_000)
                XCTAssertNotEqual(controller.session.id, previous)
                XCTAssertTrue(controller.session.isEmptyNewTab)
                let opened = controller.session.id
                await UIReviewSnapshots.pump(4)
                try workspace.closeTab(opened)
                await UIReviewSnapshots.pump(4)
            }
            return (times.sorted(), tabs.sorted())
        }
        // The baseline: the same window with the Address Field style, which draws no page.
        BrowserAppearanceSettings.shared.newTabStyle = .addressField
        await UIReviewSnapshots.pump(4)
        let field = try await newTabTimes()
        BrowserAppearanceSettings.shared.newTabStyle = .startPage
        await UIReviewSnapshots.pump(4)
        let measured = try await newTabTimes()
        let p95 = measured.all[28]
        print(String(format: "RAIN_NEWTAB_BUDGET cmdT_ms p50=%.1f p95=%.1f max=%.1f (making the tab p95=%.1f; Address Field baseline p50=%.1f p95=%.1f) pictures_mb=%.1f",
                     measured.all[14], p95, measured.all[29], measured.tab[28], field.all[14], field.all[28], pictures))
        XCTAssertLessThan(p95, 50, "⌘T to the page's first frame (D17)")
        XCTAssertLessThan(pictures, 30, "picture memory (D17)")
    }

    /// 8 Playlist items with 1280 × 720 artwork files and 5 Reading List items with captured
    /// 480 × 300 pictures, or the same items with none.
    private static func budgetContent(root: URL, pictures: Bool) throws -> StartPageContent {
        let now = Date()
        func jpeg(_ size: NSSize, _ index: Int) -> Data? {
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSGradient(starting: NSColor(hue: CGFloat(index) / 13, saturation: 0.6, brightness: 0.8, alpha: 1),
                       ending: .systemIndigo)?.draw(in: NSRect(origin: .zero, size: size), angle: -30)
            NSGraphicsContext.restoreGraphicsState()
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
        }
        let videos = try (0..<8).map { index -> PlaylistItem in
            var artwork: URL?
            if pictures {
                let file = root.appendingPathComponent("artwork-\(index).jpg")
                try XCTUnwrap(jpeg(NSSize(width: 1280, height: 720), index)).write(to: file)
                artwork = file
            }
            return PlaylistItem(id: UUID(), title: "Video \(index + 1)", subtitle: "example.com",
                                pageURL: URL(string: "https://video\(index).example/watch"), streamURL: nil, streamKind: .file,
                                thumbnailURL: artwork, duration: 1_800, dateAdded: now, order: index, folderID: PlaylistFolder.defaultID,
                                lastPosition: 600, lastPlayed: now, storageState: .none, storageBookmark: nil, storageBytes: 0,
                                browserProfileID: nil)
        }
        let reading = (0..<5).map { index in
            StartPageReadingItem(id: UUID(), url: URL(string: "https://article\(index).example/")!, title: "Article \(index + 1)",
                                 host: "article\(index).example", summary: "A short excerpt of the article.",
                                 thumbnail: pictures ? jpeg(NSSize(width: 480, height: 300), index + 8) : nil,
                                 created: now, words: 1_200)
        }
        return StartPageContent(favorites: [], reading: reading, playlist: videos)
    }

    /// This process's physical footprint, in megabytes.
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// The first and last rows, in points from a picture's top, holding anything but the page's
    /// ground (its bottom-left corner); nil for a bare page.
    private static func inkRows(in image: NSImage) throws -> ClosedRange<CGFloat>? {
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        // Row 0 of the bitmap's memory is the picture's top.
        let ground = Array(pixels[((height - 3) * width + 2) * 4 ..< ((height - 3) * width + 2) * 4 + 3])
        var rows: [Int] = []
        for row in 0..<height {
            let start = row * width * 4
            for x in stride(from: 0, to: width, by: 1) {
                let index = start + x * 4
                if (0..<3).contains(where: { abs(Int(pixels[index + $0]) - Int(ground[$0])) > 10 }) { rows.append(row); break }
            }
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        let perPoint = CGFloat(height) / image.size.height
        return CGFloat(first) / perPoint...CGFloat(last + 1) / perPoint
    }

    /// Adding a page keeps its excerpt, word count and a picture of the page as rendered, with
    /// no request of its own; a page holding password fields gives no picture.
    func testReadingListCaptureFromTheRenderedPage() async throws {
        let server = try PlaylistFixtureServer()
        self.server = server
        let paragraph = String(repeating: "Small teams keep their systems dull and easy to hand over. ", count: 40)
        server.setRoutes(["/article": """
            <html><head><title>Boring infrastructure</title>
            <meta name="description" content="Why dull systems win."></head>
            <body style="margin:0"><article><h1>The case for boring infrastructure</h1>
            <img src="/lead.png" width="640" height="320" style="display:block">
            <p>\(paragraph)</p><p>\(paragraph)</p></article></body></html>
            """], cacheable: false)
        server.servePNG(path: "/lead.png", data: try XCTUnwrap(Self.picture()))
        let base = URL(string: "http://127.0.0.1:\(server.port)/")!
        seed = try UIReviewSnapshots.makeSeededBrowser(fixtureBaseURL: base)
        let seeded = try XCTUnwrap(seed)
        let controller = seeded.controller
        try seeded.workspace.selectTab(seeded.normalIDs[0])
        controller.session.activate()
        let url = base.appendingPathComponent("article")
        controller.session.enqueueLoad(url)
        try await waitUntil("the article loads", timeout: 20) {
            controller.session.webView?.url == url && controller.session.webView?.isLoading == false
        }
        let result = await ReadingListCapture.capture(controller.session, url: url)
        let captured = try XCTUnwrap(result)
        XCTAssertFalse(captured.summary.isEmpty)
        XCTAssertGreaterThan(captured.words ?? 0, 400)
        let picture = try XCTUnwrap(captured.thumbnail.flatMap(NSBitmapImageRep.init(data:)))
        XCTAssertEqual(picture.pixelsWide, 480)
        XCTAssertEqual(picture.pixelsHigh, 300)
        XCTAssertEqual(server.receivedRequestCount(at: "/lead.png"), 1, "the capture fetched nothing itself")

        controller.session.setSensitive(true, for: .password)
        defer { controller.session.setSensitive(false, for: .password) }
        let again = await ReadingListCapture.capture(controller.session, url: url)
        let sensitive = try XCTUnwrap(again)
        XCTAssertNil(sensitive.thumbnail, "no picture of a page holding password fields")
        XCTAssertFalse(sensitive.summary.isEmpty)

        // The word counts live beside the page's settings and leave with the entry or profile.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("newtab-words-\(UUID().uuidString)")
        self.root = root
        let profile = UUID(), kept = UUID(), gone = UUID()
        ReadingListWords.record(1_200, for: kept, profileID: profile, root: root)
        ReadingListWords.record(300, for: gone, profileID: profile, root: root)
        XCTAssertEqual(ReadingListWords.prune(keeping: [kept], profileID: profile, root: root), [kept: 1_200])
        XCTAssertEqual(ReadingListWords.load(profileID: profile, root: root), [kept: 1_200])
        ReadingListWords.removeProfileFiles(profile, root: root)
        XCTAssertTrue(ReadingListWords.load(profileID: profile, root: root).isEmpty)
    }

    // MARK: Helpers

    private static func content(port: Int) -> StartPageContent {
        let now = Date()
        func reading(_ title: String, _ host: String, _ summary: String, words: Int?, days: Double) -> StartPageReadingItem {
            StartPageReadingItem(id: UUID(), url: URL(string: "https://\(host)/\(title.prefix(4).lowercased())")!,
                                 title: title, host: host, summary: summary, thumbnail: picture(),
                                 created: now.addingTimeInterval(-days * 86_400), words: words)
        }
        func video(_ title: String, _ host: String, duration: Double, position: Double) -> PlaylistItem {
            PlaylistItem(id: UUID(), title: title, subtitle: host, pageURL: URL(string: "https://\(host)/watch"),
                         streamURL: URL(string: "http://127.0.0.1:\(port)/video.mp4"), streamKind: .file,
                         thumbnailURL: nil, duration: duration, dateAdded: now, order: 0, folderID: PlaylistFolder.defaultID,
                         lastPosition: position, lastPlayed: position > 0 ? now : nil, storageState: .none,
                         storageBookmark: nil, storageBytes: 0, browserProfileID: nil)
        }
        return StartPageContent(
            favorites: [],
            reading: [
                reading("The case for boring infrastructure", "quietbuild.example",
                        "Most outages start with something clever. How small teams keep their systems dull and easy to hand over.",
                        words: 2_000, days: 1),
                reading("Designing for the second visit", "fieldjournal.example",
                        "The first visit is a demo. The second is where people decide whether it was worth coming back.",
                        words: 1_300, days: 2),
                StartPageReadingItem(id: UUID(), url: URL(string: "https://northwind.example/errors")!,
                                     title: "What a good error message owes you", host: "northwind.example", created: now)
            ],
            playlist: [
                video("Sourdough at altitude, start to finish", "hearthandcrumb.example", duration: 2_530, position: 1_450),
                video("Building a cabin bookshelf", "joineryhour.example", duration: 1_650, position: 1_290),
                video("Watercolour skies in three washes", "brushwork.example", duration: 2_105, position: 780),
                video("A slow ten-kilometre run, narrated", "slowmile.example", duration: 3_860, position: 0)
            ]
        )
    }

    /// A small made-up picture for the Reading List rows.
    private static func picture() -> Data? {
        let image = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { rect in
            NSGradient(starting: .systemTeal, ending: .systemIndigo)?.draw(in: rect, angle: -30)
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private func render(_ name: String, _ window: NSWindow) async throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            await UIReviewSnapshots.pump(6)
            try await Task.sleep(for: .milliseconds(250))
            _ = try UIReviewSnapshots.render(window: window, name: "\(name)-\(appearance == .darkAqua ? "dark" : "light")",
                                             appearance: appearance)
        }
        window.appearance = nil
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
