// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// Real WindowServer captures are performed by an external RAINCAP listener.
/// This test supplies state and window IDs; it never renders or writes screenshots.
@MainActor
final class UICaptureTourTests: XCTestCase {
    private var seed: UIReviewSnapshots.Seed?
    private var additionalWorkspaces: [BrowserWorkspace] = []
    private var profileStores: [UUID] = []
    private var panels: [NSWindowController] = []
    private var playback: PlaybackService?
    private var library: BrowserLibraryController?
    private var directory: URL?
    private var server: PlaylistFixtureServer?
    private var download: DownloadCoordinator?
    private var mediaServer: RangeMediaServer?

    override func tearDown() async throws {
        panels.forEach { $0.close() }
        panels.removeAll()
        playback?.stop()
        playback = nil
        do {
            let readinessTimeout = DownloadShieldGate.readinessTimeout
            defer { DownloadShieldGate.readinessTimeout = readinessTimeout }
            download?.resetForTesting()
            download = nil
        }
        let prepared = UIReviewSnapshots.prepareClose(&seed)
        await UIReviewSnapshots.finishClose(prepared)
        var closing = additionalWorkspaces
        additionalWorkspaces.removeAll()
        let stores = profileStores
        profileStores.removeAll()
        await UIReviewSnapshots.release(&closing, removing: stores)
        library = nil
        server?.stop()
        server = nil
        mediaServer?.stop()
        mediaServer = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        try await super.tearDown()
    }

    func testCaptureTour() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_UI_CAPTURE"] == "1",
                          "Opt in with TEST_RUNNER_RAIN_UI_CAPTURE=1")
        executionTimeAllowance = 1800
        let settings = BrowserAppearanceSettings.shared
        let defaults = TestHostIsolation.defaults
        let keys = [BrowserAppearanceSettings.appearanceKey, BrowserAppearanceSettings.websiteDarkModeKey,
                    BrowserAppearanceSettings.sidebarSideKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        let originalAppearance = NSApp.appearance
        let originalTabbing = NSWindow.allowsAutomaticWindowTabbing
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
            settings.applyAppearance()
            NSApp.appearance = originalAppearance
            NotificationCenter.default.post(name: BrowserAppearanceSettings.didChange, object: settings.values)
            NSWindow.allowsAutomaticWindowTabbing = originalTabbing
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        settings.sidebarSide = .leading
        settings.websiteDarkMode = .off

        let server = try PlaylistFixtureServer()
        self.server = server
        let base = URL(string: "http://127.0.0.1:\(server.port)/")!
        func url(_ path: String) -> URL { base.appendingPathComponent(path) }
        server.setRoutes(Self.pages, cacheable: false)
        server.servePNG(path: "/icon.png", data: try Self.icon())
        server.serveRoute(path: "/notes.txt", body: "Rain capture tour — local fixture notes.\n",
                          contentType: "text/plain", headers: ["Content-Disposition": "attachment; filename=notes.txt"])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rain-uicap-\(UUID())")
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = BrowserLibraryController(fileURL: directory.appendingPathComponent("library.sqlite"))
        self.library = library
        await library.start()
        _ = try await library.addBookmark(url: url("one"), title: "A slower morning", privacy: .normal)
        _ = try await library.addToReadingList(url: url("one"), title: "A slower morning",
                                             summary: "Small rituals for a quieter day.", privacy: .normal)
        seed = try UIReviewSnapshots.makeSeededBrowser(fixtureBaseURL: base, libraryController: library)
        try await tour(base: base, server: server, library: library)
    }

    private func tour(base: URL, server: PlaylistFixtureServer, library: BrowserLibraryController) async throws {
        let seeded = try XCTUnwrap(seed)
        let controller = seeded.controller
        let workspace = seeded.workspace
        let window = try XCTUnwrap(controller.window)
        position(window, browser: true)
        controller.resizeSidebar(to: 280)
        func url(_ path: String) -> URL { base.appendingPathComponent(path) }
        // Populate every seeded row from loopback, including a deliberately long title.
        for id in seeded.normalIDs + [seeded.pinnedID] + seeded.essentialIDs {
            if let session = workspace.sessionForTabID(id) {
                session.activate()
            }
        }
        try workspace.selectTab(seeded.normalIDs[0])
        _ = await loaded(controller.session, at: url("one"))
        await pair("01-main-article", window, ready: {
            controller.session.webView?.isLoading == false && controller.session.failedLoad == nil
                && controller.session.webView?.url == url("one")
        })
        await navigate("02-dark-page", to: url("dark"), controller: controller)
        await navigate("02-theme-color", to: url("theme"), controller: controller)
        await navigate("02-long-title", to: url("long"), controller: controller)

        // A held response expires after eight seconds in this server. Start a fresh
        // hold per appearance and ask the listener to capture promptly after RAINCAP.
        for appearance in [BrowserAppearanceSettings.Appearance.light, .dark] {
            BrowserAppearanceSettings.shared.appearance = appearance
            server.holdResponse(at: "/loading")
            controller.session.enqueueLoad(url("loading"))
            let ready = await until { server.hasHeldRequest && controller.session.webView?.isLoading == true }
            let name = "03-mid-load-\(appearance.rawValue)"
            if ready {
                await capture(name, roots: [window], ready: { controller.session.webView?.isLoading == true && controller.session.progress < 1 })
            } else { skip(name, "held navigation did not start") }
            server.releaseResponse()
            _ = await loaded(controller.session, at: url("loading"))
        }
        await load(url("one"), in: controller)
        controller.toggleSidebarCollapsed()
        await pair("04-sidebar-collapsed", window, ready: { controller.sidebarPolicy.isCollapsed })
        controller.toggleSidebarCollapsed()
        controller.toggleCompactMode(nil)
        await pair("05-sidebar-hidden", window, ready: { controller.compactMode.state == .hidden })
        controller.peekSidebarForTest()
        await pair("06-compact-revealed", window, ready: { controller.compactMode.state == .peeking })
        controller.endPeekForTest()

        controller.focusAddress(nil)
        controller.toolbarAddress.setQuery("127.0.0.1")
        controller.toolbarAddress.onQueryChange?("127.0.0.1")
        _ = await until { controller.isCommandBarPresented && !controller.commandBarRows.isEmpty }
        await pair("07-address-suggestions", window, ready: {
            controller.commandBarFieldIsFocused && controller.isCommandBarPresented && !controller.commandBarRows.isEmpty
        })
        controller.testingCommandBarClickOutside()
        // ⌘T: the workspace creates the start-page tab and opens the bar through
        // `presentEmptyCommandBar`. An empty query has no dropdown, so type the first
        // character the way the toolbar field does to reveal the suggestions panel.
        _ = try workspace.newTab(from: controller)
        _ = await until { controller.commandBarFieldIsFocused }
        typeAddress("one", in: controller)
        let commandBarReady = await until { controller.isCommandBarPresented && !controller.commandBarRows.isEmpty }
        if commandBarReady, let panel = controller.commandBarWindow {
            await pair("08-command-bar", window, roots: [window, panel], ready: {
                controller.isCommandBarPresented && controller.commandBarFieldIsFocused
                    && !controller.commandBarRows.isEmpty
            })
        } else {
            skipPair("08-command-bar", "command-bar panel did not present")
        }
        controller.testingCommandBarClickOutside()
        controller.toolbarAddress.endEditing()
        await pair("09-start-page", window, ready: { controller.session.committedURL == nil })
        controller.showTabs(nil)
        await pair("10-tab-overview", window, ready: { controller.tabOverview.isPresented })
        controller.showTabs(nil)
        try workspace.selectTab(seeded.normalIDs[0])
        controller.splitSideBySide(nil)
        await pair("11-split-side-by-side", window, ready: { controller.currentSplit?.tabIDs.count == 2 })
        controller.unsplit(nil)
        let split = NSMenuItem(title: "Split 3 Tabs", action: #selector(BrowserWindowController.splitSelectedTabs(_:)), keyEquivalent: "")
        split.representedObject = Array(seeded.normalIDs.prefix(3))
        controller.splitSelectedTabs(split)
        controller.activateNextPane(nil)
        await pair("12-split-grid", window, ready: { controller.currentSplit?.tabIDs.count == 3 })
        controller.unsplit(nil)
        try workspace.selectTab(seeded.normalIDs[0])
        controller.openLinkPreview(url("theme"))
        _ = await until { controller.linkPreview.session?.webView?.isLoading == false }
        await pair("13-link-preview", window, ready: { controller.linkPreview.session != nil })
        controller.linkPreview.dismiss(animated: false)

        // Application-defined popover behavior permits display in the inactive host.
        let oldBehavior = controller.shieldsPopoverBehaviorForTesting
        defer { controller.shieldsPopoverBehaviorForTesting = oldBehavior }
        controller.shieldsPopoverBehaviorForTesting = .applicationDefined
        controller.showShieldsForThisSite(nil)
        await pair("14-shields", window, ready: { controller.shieldsPopover?.isShown == true })
        controller.shieldsPopover?.performClose(nil)
        controller.presentFind()
        if let bar = view(FindInPageBar.self, in: window.contentView),
           let field = view(NSSearchField.self, in: bar) {
            field.stringValue = "morning"
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            _ = await until { controller.session.pageFind.countLabel.contains("of") }
            await pair("15-find-matches", window, ready: { controller.session.pageFind.query == "morning" && controller.session.pageFind.matchCount > 0 })
        } else { skipPair("15-find-matches", "find field unavailable in host") }
        controller.hideFindBanner(nil)
        try await captureDownload(base: base, controller: controller)

        // Rain's persistent footer is the space switcher. A native menu additionally
        // requires menu tracking/focus; no synthetic mouse/hover events are used.
        await pair("17-space-switcher", window)
        controller.presentNewSpace(profiles: workspace.profileList(), currentProfileID: BrowserProfile.personalID,
                                   suggestedName: { workspace.suggestedSpaceName(in: $0) })
        await pair("17-new-space", window, ready: {
            self.view(SidebarNewSpacePage.self, in: window.contentView)?.isHidden == false
        })
        controller.dismissNewSpace()
        try await capturePrivate(base: base)
        try await capturePanels(library: library)
        await captureMedia(base: base, controller: controller)
        // Port zero never becomes an HTTP request, so the runtime reports no failure.
        // Reserve a real loopback port, release it, then load that closed endpoint.
        let closed = try PlaylistFixtureServer()
        let closedPort = closed.port
        closed.stop()
        let failed = URL(string: "http://127.0.0.1:\(closedPort)/unavailable")!
        controller.session.enqueueLoad(failed)
        let failureShown = await until { controller.session.failedLoad?.url == failed }
        if failureShown {
            await pair("22-error-page", window, ready: { controller.session.failedLoad?.url == failed })
        } else {
            skipPair("22-error-page", "load failure did not reach the page model")
        }
        let articleURL = url("one")
        await load(articleURL, in: controller)
        // Show Reader only after the document settled and the probe reported it.
        let readerReady = await until {
            controller.session.readerAvailability.isReaderable
                && !controller.session.readerAvailability.isShowing
                && controller.session.webView?.isLoading == false
                && controller.session.webView?.url == articleURL
        }
        if readerReady {
            // Use the View menu's action, with its existing inactive-host session seam.
            let menu = NSMenu()
            ReaderMenu.shared.install(into: menu)
            let previousSession = ReaderMenu.sessionForTesting
            ReaderMenu.sessionForTesting = controller.session
            menu.performActionForItem(at: 0)
            ReaderMenu.sessionForTesting = previousSession
            let readerShown = await until {
                controller.session.readerAvailability.isShowing
                    && ReaderPresenter.shared.overlayWindow(for: controller.session.id)?.isVisible == true
                    && ReaderPresenter.shared.readerWebView(for: controller.session.id)?.isLoading == false
            }
            if readerShown, let overlay = ReaderPresenter.shared.overlayWindow(for: controller.session.id) {
                await pair("23-reader", window, roots: [window, overlay], ready: {
                    controller.session.readerAvailability.isShowing
                        && ReaderPresenter.shared.readerWebView(for: controller.session.id)?.isLoading == false
                })
            } else {
                skipPair("23-reader", "reader overlay did not present")
            }
        } else {
            skipPair("23-reader", "article fixture did not report Reader availability")
        }
        controller.session.hideReader()
        if let sidebar = child(SidebarViewController.self, in: window.contentViewController) {
            try workspace.selectTab(seeded.normalIDs[0])
            sidebar.selectRow(seeded.normalIDs[1], modifiers: .command)
            sidebar.selectRow(seeded.normalIDs[2], modifiers: .command)
            await pair("24-multiselected-tabs", window, ready: { sidebar.selectedTabIDs.count == 3 })
            sidebar.selectRow(seeded.normalIDs[0], modifiers: [])
        } else { skipPair("24-multiselected-tabs", "sidebar controller unavailable") }
        BrowserAppearanceSettings.shared.websiteDarkMode = .always
        await load(url("one"), in: controller)
        await pair("25-website-dark-always", window)
        try await captureFirstRun(library: library)
        // Move to Rain used to raise inside its init (a constraint before its view joined the
        // stack), which aborted this async host with "freed pointer was not the last
        // allocation". Fixed 2026-11-12; it still runs last.
        await captureMoveToRain()
    }

    private func captureMedia(base: URL, controller: BrowserWindowController) async {
        do {
            // Reuse the suite's generated six-second clip and range-capable server.
            // No synthetic media reports or external video URLs enter the app.
            let clip = try await ClipFixture.mp4()
            let media = try RangeMediaServer(body: Data(contentsOf: clip))
            mediaServer = media
            server?.serveRoute(path: "/playing", body: """
                <!doctype html><title>A moment of calm</title>
                <style>body{background:#e5eeea;color:#254840;font:20px system-ui;padding:60px}video{width:70%;border-radius:16px}</style>
                <h1>A moment of calm</h1><p>A short local film from the field notes journal.</p>
                <video controls muted loop playsinline src="http://127.0.0.1:\(media.port)/clip.mp4"></video>
                """, contentType: "text/html; charset=utf-8")
            await load(base.appendingPathComponent("playing"), in: controller)
            if let webView = controller.session.webView {
                _ = try await webView.evaluateJavaScript("document.querySelector('video').play().catch(() => {}); void 0;")
            }
            _ = await until { controller.session.sidebarMedia.current?.playing == true }
            if let window = controller.window {
                await pair("21-sidebar-media", window, ready: {
                    controller.session.sidebarMedia.current?.playing == true && !controller.sidebarMediaControl.isHidden
                })
            }
        } catch { skipPair("21-sidebar-media", "local clip could not be generated or played: \(error.localizedDescription)") }
    }

    private func captureDownload(base: URL, controller: BrowserWindowController) async throws {
        guard let directory, let webView = controller.session.webView else {
            skipPair("16-downloads", "fixture web view unavailable")
            return
        }
        // An independent coordinator avoids replacing the application's download list.
        let coordinator = DownloadCoordinator()
        download = coordinator
        coordinator.testing = true
        coordinator.destinationDirectoryOverride = directory
        coordinator.chooseDestination = { name, _ in directory.appendingPathComponent(name) }
        coordinator.confirmDownload = { _ in true }
        coordinator.downloadLinkedFile(base.appendingPathComponent("notes.txt"), in: webView,
                                       isPrivate: false, originURL: controller.session.committedURL,
                                       protection: DownloadProtection(blockingEnabled: false))
        let completed = await until {
            coordinator.list.items.contains { if case .completed = $0.phase { return true }; return false }
        }
        guard completed else {
            skipPair("16-downloads", "local WKDownload did not finish in the host")
            return
        }
        controller.libraryDownloadsForTesting = coordinator
        controller.showLibrary(.downloads)
        await controller.libraryController?.waitForRefresh()
        if let window = controller.window { await pair("16-downloads", window) }
        controller.dismissLibrary()
        controller.libraryDownloadsForTesting = nil
    }

    private func capturePrivate(base: URL) async throws {
        let workspace = BrowserWorkspace(mode: .privateBrowsing, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url,
                           browsingContext: BrowsingContext(mode: .privateBrowsing), rulesLoader: { _ in [] })
        }, sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        additionalWorkspaces.append(workspace)
        let controller = try workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        position(window, browser: true)
        await load(base.appendingPathComponent("one"), in: controller)
        await pair("18-private-window", window)
        window.orderOut(nil)
    }

    private func captureFirstRun(library: BrowserLibraryController) async throws {
        // A new profile in the tour's isolated database has no library rows or settings.
        let profile = try await library.createProfile(name: "Fresh", symbol: "person.crop.circle", color: "blue")
        profileStores.append(profile.id)
        let workspace = BrowserWorkspace(library: library, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url,
                           browsingContext: BrowsingContext(mode: .normal), rulesLoader: { _ in [] })
        }, sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        additionalWorkspaces.append(workspace)
        let space = Session2SpaceRef.default(profileID: profile.id)
        let tabID = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [Session2Window(id: UUID(), frame: nil, space: space)],
            spaces: [try Session2SpaceState(space: space, tabs: [try Session2Tab(id: tabID, url: nil)],
                                           pinnedTabs: [], selectedTabID: tabID, splits: [])],
            essentials: []
        )
        try workspace.restore(snapshot: snapshot)
        let controller = try XCTUnwrap(workspace.controllers.first)
        let window = try XCTUnwrap(controller.window)
        position(window, browser: true)
        controller.resizeSidebar(to: 280)
        await pair("26-first-run", window, ready: {
            controller.spaceKey?.profileID == profile.id && !controller.startPageIsPrivate
                && controller.session.committedURL == nil
                && controller.startPageFavorites.isEmpty && controller.startPageReading.isEmpty
                && controller.startPageSuggestions.isEmpty && controller.startPagePlaylist.isEmpty
        })
        window.orderOut(nil)
    }

    private func capturePanels(library: BrowserLibraryController) async throws {
        let settings = BrowserSettingsWindowController(websiteData: WebsiteDataController(remove: {}), canInteract: { true })
        panels.append(settings)
        settings.showWindow(nil)
        let window = try XCTUnwrap(settings.window)
        position(window)
        for (name, page) in [("19-settings-general", SettingsPage.general), ("19-settings-passwords", .passwords),
                             ("19-settings-privacy", .privacy), ("19-settings-shortcuts", .shortcuts)] {
            settings.select(page: page)
            await pair(name, window)
        }
        settings.close()
        let browser = try XCTUnwrap(seed?.controller)
        for (name, section) in [("20-history", LibrarySection.history), ("20-bookmarks", .bookmarks), ("20-reading-list", .readingList)] {
            browser.showLibrary(section)
            await browser.libraryController?.waitForRefresh()
            if let window = browser.window { await pair(name, window) }
            else { skipPair(name, "library browser unavailable") }
            browser.dismissLibrary()
        }
        if let queue = library.databaseQueue {
            let model = PlaylistModel(store: PlaylistStore(queue: queue), flags: { .shipping })
            let service = PlaybackService(playlist: model, flags: { .shipping }, defaults: TestHostIsolation.defaults)
            playback = service
            let panel = PlaylistWindowController(playback: service, canInteract: { true }, onOpenPage: { _ in })
            panels.append(panel)
            panel.showWindow(nil)
            if let window = panel.window { position(window); await pair("20-playlist", window) }
            panel.close()
        } else { skipPair("20-playlist", "isolated library queue unavailable") }
    }

    private func captureMoveToRain() async {
        let moveToRain = MoveToRainWindowController(importLibrary: {})
        panels.append(moveToRain)
        moveToRain.show()
        if let window = moveToRain.window {
            position(window)
            await pair("19-settings-move-to-rain", window)
        } else { skipPair("19-settings-move-to-rain", "Move to Rain window unavailable") }
        moveToRain.close()
    }

    private func position(_ window: NSWindow, browser: Bool = false) {
        if browser { window.setContentSize(NSSize(width: 1440, height: 900)) }
        window.setFrameOrigin(NSPoint(x: 60, y: 80))
        WindowOrdering.orderFront(window)
    }

    private func navigate(_ name: String, to url: URL, controller: BrowserWindowController) async {
        await load(url, in: controller)
        if let window = controller.window {
            await pair(name, window, ready: { controller.session.webView?.isLoading == false && controller.session.failedLoad == nil && controller.session.committedURL == url })
        }
    }

    private func load(_ url: URL, in controller: BrowserWindowController) async {
        controller.session.enqueueLoad(url)
        _ = await loaded(controller.session, at: url)
    }

    private func loaded(_ session: BrowserSession, at url: URL) async -> Bool {
        await until { session.committedURL == url && session.webView?.isLoading == false && session.failedLoad == nil && session.webView?.url == url }
    }

    private func until(timeout: TimeInterval = 8, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    private func pair(_ name: String, _ window: NSWindow, roots: [NSWindow]? = nil,
                      ready: () -> Bool = { true }) async {
        for appearance in [BrowserAppearanceSettings.Appearance.light, .dark] {
            BrowserAppearanceSettings.shared.appearance = appearance
            await capture("\(name)-\(appearance.rawValue)", roots: roots ?? [window], ready: ready)
        }
    }

    /// Types through the bound toolbar field like a person, so the delegate drives
    /// the same query path the command bar uses. Falls back to the programmatic hook
    /// when the host cannot acquire the field editor.
    private func typeAddress(_ text: String, in controller: BrowserWindowController) {
        let address = controller.toolbarAddress
        let field = address.field
        if let editor = field.currentEditor() as? NSTextView {
            field.stringValue = text
            editor.string = text
            field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        } else {
            address.setQuery(text)
            address.onQueryChange?(text)
        }
    }

    private func capture(_ name: String, roots: [NSWindow], ready: () -> Bool) async {
        // Include separate popover, sheet and command-panel windows, even when
        // AppKit has not attached them as children. Exclude pre-existing host windows.
        let initial = Set(roots.map(ObjectIdentifier.init))
        let main = seed?.controller.window
        var windows = roots
        func append(_ window: NSWindow) {
            if !windows.contains(where: { $0 === window }) { windows.append(window) }
            for child in window.childWindows ?? [] { append(child) }
            if let sheet = window.attachedSheet { append(sheet) }
        }
        for root in roots { append(root) }
        if roots.contains(where: { $0 === main }) {
            for window in NSApp.windows where window.isVisible && window is NSPanel {
                if !panels.contains(where: { $0.window === window }) { append(window) }
            }
            if let popoverWindow = seed?.controller.shieldsPopover?.contentViewController?.view.window {
                append(popoverWindow)
            }
        }
        let alpha = windows.map(\.alphaValue)
        defer { for (window, value) in zip(windows, alpha) { window.alphaValue = value } }
        for window in windows {
            window.alphaValue = 1
            window.contentView?.layoutSubtreeIfNeeded()
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard ready(), roots.allSatisfy({ $0.isVisible }), !initial.isEmpty else {
            skip(name, "state unavailable after layout settled")
            return
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rain-capture-ack", isDirectory: true)
        let ack = folder.appendingPathComponent("\(UUID().uuidString)-\(name).ack")
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { skip(name, "could not create acknowledgement directory"); return }
        defer { try? FileManager.default.removeItem(at: ack) }
        let numbers = windows.map { String($0.windowNumber) }.joined(separator: ",")
        NSLog("RAINCAP %@ %@ %@", name, numbers, ack.path)
        if !(await until(timeout: 15, { FileManager.default.fileExists(atPath: ack.path) })) {
            NSLog("RAINCAP-MISS %@", name)
        }
    }

    /// The Settings review (`mac-settings-redesign`): every page, a search and a jump, light and
    /// dark. Like the controls tour, the listener captures each logged window by number while the
    /// shot holds for `RAIN_CONTROLS_HOLD` seconds (default 1). It needs an unlocked screen.
    func testSettingsTour() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_SETTINGS_TOUR"] == "1",
                          "Opt in with TEST_RUNNER_RAIN_SETTINGS_TOUR=1")
        executionTimeAllowance = 600
        let appearance = BrowserAppearanceSettings.shared
        let savedAppearance = appearance.appearance
        defer { appearance.appearance = savedAppearance }
        let settings = BrowserSettingsWindowController(websiteData: WebsiteDataController(remove: {}), canInteract: { true })
        defer { settings.close() }
        settings.showWindow(nil)
        let window = try XCTUnwrap(settings.window)
        window.setFrameOrigin(NSPoint(x: 60, y: 80))
        WindowOrdering.orderFront(window)
        // The test host keeps its windows faint; a capture needs the window as a person sees it.
        let alpha = window.alphaValue
        window.alphaValue = 1
        defer { window.alphaValue = alpha }
        let hold = Double(ProcessInfo.processInfo.environment["RAIN_CONTROLS_HOLD"] ?? "") ?? 1
        /// `prepare` runs before each appearance's shot (the jump highlight lasts 1.5 s).
        func shoot(_ name: String, prepare: () -> Void = {}) async {
            for look in [BrowserAppearanceSettings.Appearance.light, .dark] {
                appearance.appearance = look
                prepare()
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(nanoseconds: 500_000_000)
                let image = "settings-\(name)-\(look.rawValue)"
                NSLog("RAINCAP %@ %@ none", image, String(window.windowNumber))
                NSLog("RAINCAP-PAD %@", String(repeating: ".", count: 32_000))
                try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            }
        }
        for page in settings.navigation.pages {
            settings.select(page: page)
            await shoot(page.rawValue)
        }
        settings.sidebar.searchField.stringValue = "dark"
        settings.sidebar.updateSearch()
        await shoot("search")
        await shoot("jump") { settings.sidebar.openSelected() }
        settings.sidebar.searchField.stringValue = "app icon"
        settings.sidebar.updateSearch()
        await shoot("app-icon") { settings.sidebar.openSelected() }
        settings.sidebar.clearSearch()
        settings.select(page: .shortcuts)
        settings.shortcuts.filter = "⇧⌘"
        await shoot("shortcuts-filter")
    }

    /// The controls review (`mac-controls`): the picked-tabs bar, the search fields, the
    /// palette and the find bar, light and dark, for before and after captures. The listener
    /// captures each logged window by number; there is no acknowledgement, so each shot holds
    /// for `RAIN_CONTROLS_HOLD` seconds (default 2.5).
    func testControlsTour() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_CONTROLS_TOUR"] == "1",
                          "Opt in with TEST_RUNNER_RAIN_CONTROLS_TOUR=1")
        executionTimeAllowance = 900
        let settings = BrowserAppearanceSettings.shared
        let defaults = TestHostIsolation.defaults
        let keys = [BrowserAppearanceSettings.appearanceKey, BrowserAppearanceSettings.websiteDarkModeKey,
                    BrowserAppearanceSettings.sidebarSideKey]
        let saved = keys.map { defaults.object(forKey: $0) }
        let originalAppearance = NSApp.appearance
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            settings.applyAppearance()
            NSApp.appearance = originalAppearance
            NotificationCenter.default.post(name: BrowserAppearanceSettings.didChange, object: settings.values)
        }
        settings.sidebarSide = .leading
        settings.websiteDarkMode = .off
        let server = try PlaylistFixtureServer()
        self.server = server
        let base = URL(string: "http://127.0.0.1:\(server.port)/")!
        server.setRoutes(Self.pages, cacheable: false)
        server.servePNG(path: "/icon.png", data: try Self.icon())
        seed = try UIReviewSnapshots.makeSeededBrowser(fixtureBaseURL: base)
        let seeded = try XCTUnwrap(seed)
        let controller = seeded.controller
        let workspace = seeded.workspace
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: 1200, height: 760))
        WindowOrdering.orderFront(window)
        for id in seeded.normalIDs { workspace.sessionForTabID(id)?.activate() }
        try workspace.selectTab(seeded.normalIDs[0])
        _ = await loaded(controller.session, at: base.appendingPathComponent("one"))

        func shots(_ name: String, _ windows: () -> [NSWindow]) async {
            for appearance in [BrowserAppearanceSettings.Appearance.light, .dark] {
                settings.appearance = appearance
                try? await Task.sleep(nanoseconds: 500_000_000)
                let shown = windows()
                let alpha = shown.map(\.alphaValue)
                defer { for (shownWindow, value) in zip(shown, alpha) { shownWindow.alphaValue = value } }
                for shownWindow in shown {
                    shownWindow.alphaValue = 1
                    shownWindow.contentView?.layoutSubtreeIfNeeded()
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
                let numbers = shown.map { String($0.windowNumber) }.joined(separator: ",")
                NSLog("RAINCAP %@ %@ none", "\(name)-\(appearance.rawValue)", numbers)
                // The runner relays output in blocks: pad so the line reaches the listener now.
                NSLog("RAINCAP-PAD %@", String(repeating: ".", count: 32_000))
                let hold = Double(ProcessInfo.processInfo.environment["RAIN_CONTROLS_HOLD"] ?? "") ?? 2.5
                try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            }
        }

        // mac-tab-selection: the sidebar's current row at rest.
        await shots("t1-sidebar-current") { [window] }
        // The tab overview with four selected tabs, then naming a new session.
        controller.showTabs(nil)
        _ = await until { controller.tabOverview.isPresented }
        for id in seeded.normalIDs.prefix(4) { controller.tabOverview.clickCard(id, modifiers: .command) }
        await shots("c1-pick-bar") { [window] }
        controller.tabOverview.actionBar.beginNaming()
        await shots("c2-pick-bar-naming") { [window] }
        controller.tabOverview.actionBar.endNaming()
        controller.tabOverview.clearSelection()
        window.makeFirstResponder(controller.tabOverview.search)
        await shots("c3-search-tabs") { [window] }
        // mac-tab-selection: one card selected; a search's "Select N Matches"; a close's toast
        // above the bar, then at the page's bottom once Tab Overview has closed.
        controller.tabOverview.clickCard(seeded.normalIDs[1])
        await shots("t2-overview-one") { [window] }
        controller.tabOverview.clearSelection()
        controller.tabOverview.setQuery("1")
        await shots("t3-overview-matches") { [window] }
        controller.tabOverview.setQuery("")
        controller.tabOverview.clickCard(seeded.normalIDs[2])
        controller.tabOverview.clickCard(seeded.normalIDs[3], modifiers: .command)
        controller.tabOverview.closeSelection()
        await shots("t4-toast-overview") { [window] }
        controller.showTabs(nil)
        _ = await until { !controller.tabOverview.isPresented }
        if let batch = workspace.lastClosedBatch { controller.presentClosedBatch(batch) }
        await shots("t5-toast-page") { [window] }
        controller.toast.performAction()
        controller.showTabs(nil)
        _ = await until { controller.tabOverview.isPresented }
        controller.showTabs(nil)
        _ = await until { !controller.tabOverview.isPresented }

        // ⌘P: a key child panel of the host's hidden windows captures blank (with or without a
        // behind-window material, attached or not), so it is rendered offscreen and its PNG goes
        // to the listener through the log, in short lines (longer ones are cut).
        controller.showSessionsPalette(nil)
        let palette = PalettePanelController.shared
        _ = await until { palette.searchField?.window != nil }
        /// Renders `view` offscreen, light and dark, and logs the PNGs for the listener.
        func renders(_ name: String, prepare: () async -> Void = {}, _ view: () -> NSView?) async {
            for appearance in [BrowserAppearanceSettings.Appearance.light, .dark] {
                settings.appearance = appearance
                try? await Task.sleep(nanoseconds: 500_000_000)
                await prepare()
                guard let content = view() else { continue }
                content.layoutSubtreeIfNeeded()
                guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
                content.cacheDisplay(in: content.bounds, to: rep)
                let png = rep.representation(using: .png, properties: [:])?.base64EncodedString() ?? ""
                let image = "\(name)-\(appearance.rawValue)"
                var start = png.startIndex, index = 0
                while start < png.endIndex {
                    let end = png.index(start, offsetBy: 800, limitedBy: png.endIndex) ?? png.endIndex
                    NSLog("RAINIMG %@ %d %@", image, index, String(png[start..<end]))
                    start = end
                    index += 1
                }
                NSLog("RAINIMG-END %@", image)
                NSLog("RAINCAP-PAD %@", String(repeating: ".", count: 32_000))
            }
        }
        await renders("c4-palette") { palette.searchField?.window?.contentView }
        palette.close(refocus: false)

        // ⌘T: the raised address field on a new tab.
        _ = try workspace.newTab(from: controller)
        _ = await until { controller.commandBarFieldIsFocused }
        await shots("c5-address") { [window] + [controller.commandBarWindow].compactMap { $0 } }
        // The suggestions list under it (`mac-controls` slice 3), a child panel too, so rendered.
        // Opened again in each appearance: over the New Tab start page the list keeps the
        // appearance it opened in (a follow-up; over a page it follows).
        await renders("c9-suggestions", prepare: {
            controller.testingCommandBarClickOutside()
            controller.toolbarAddress.endEditing()
            _ = try? workspace.newTab(from: controller)
            _ = await until { controller.commandBarFieldIsFocused }
            typeAddress("morning", in: controller)
            _ = await until { controller.isCommandBarPresented && controller.commandBarRows.count > 1 }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }) { controller.commandBarWindow?.contentView }
        controller.testingCommandBarClickOutside()
        controller.toolbarAddress.endEditing()

        // Find in page.
        try workspace.selectTab(seeded.normalIDs[0])
        controller.presentFind()
        if let bar = view(FindInPageBar.self, in: window.contentView),
           let field = view(NSSearchField.self, in: bar) {
            field.stringValue = "morning"
            bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            _ = await until { controller.session.pageFind.matchCount > 0 }
        }
        await shots("c6-find") { [window] }
        controller.hideFindBanner(nil)

        // Icon buttons under the pointer (mac-controls slice 2): a band door, the Library, Shields.
        if let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 0, pressure: 0) {
            func button(_ id: String, in root: NSView?) -> ChromeButton? {
                guard let root else { return nil }
                if let found = root as? ChromeButton, found.accessibilityIdentifier() == id { return found }
                return root.subviews.lazy.compactMap { button(id, in: $0) }.first
            }
            button("toolbar.reload", in: controller.sidebarWindowControls)?.mouseEntered(with: event)
            button("sidebar.library", in: window.contentView)?.mouseEntered(with: event)
        }
        await shots("c7-icon-hover") { [window] }
        // On the card's surface: Find's Next arrow under the pointer (the raised address field
        // over a page is its own window, so its Shields isn't in this capture).
        try workspace.selectTab(seeded.normalIDs[0])
        controller.presentFind()
        if let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 0, pressure: 0),
           let bar = view(FindInPageBar.self, in: window.contentView) {
            func next(in root: NSView) -> ChromeButton? {
                if let found = root as? ChromeButton, found.identifier?.rawValue == "findBar.next" { return found }
                return root.subviews.lazy.compactMap(next(in:)).first
            }
            next(in: bar)?.mouseEntered(with: event)
        }
        await shots("c8-find-arrow-hover") { [window] }
        controller.hideFindBanner(nil)

        // Pane controls (slice 4): a split, the pointer in the second pane's top band.
        try workspace.selectTab(seeded.normalIDs[0])
        controller.splitSideBySide(nil)
        _ = await until { controller.currentSplit?.tabIDs.count == 2 }
        if let second = controller.currentSplit?.tabIDs.last, let frame = controller.splitPaneFrames[second] {
            let controls = controller.movePanePointer(to: CGPoint(x: frame.midX, y: frame.minY + 10))
            _ = await until { !controls.isHidden && controls.alphaValue > 0.99 }
        }
        await shots("c10-pane-controls") { [window] }
        // The same with the pointer on Zoom: the wash nests in the capsule.
        func shownPaneControls(in root: NSView) -> PaneControlsView? {
            if let found = root as? PaneControlsView, !found.isHidden, found.alphaValue > 0.99 { return found }
            return root.subviews.lazy.compactMap(shownPaneControls(in:)).first
        }
        if let content = window.contentView, let paneControls = shownPaneControls(in: content),
           let zoom = paneControls.contentView.subviews.lazy.flatMap(\.subviews).compactMap({ $0 as? ChromeButton })
               .first(where: { $0.toolTip?.hasPrefix("Zoom") == true }),
           let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 0, pressure: 0) {
            zoom.mouseEntered(with: event)
            await shots("c10b-pane-zoom-hover") { [window] }
            zoom.mouseExited(with: event)
        } else {
            skip("c10b-pane-zoom-hover", "no Zoom control")
        }
        controller.unsplit(nil)
        // The link preview's strip.
        try workspace.selectTab(seeded.normalIDs[0])
        controller.openLinkPreview(base.appendingPathComponent("three"))
        _ = await until { controller.linkPreview.session?.webView?.isLoading == false }
        await shots("c11-link-preview") { [window] }
        controller.linkPreview.dismiss(animated: false)
        // Reader's strip, Appearance and Done.
        try workspace.selectTab(seeded.normalIDs[0])
        let reading = controller.session
        _ = await until { reading.readerAvailability.isReaderable && reading.webView?.isLoading == false }
        reading.showReader()
        if await until({ reading.readerAvailability.isShowing }) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            await shots("c12-reader") { [window] }
            reading.hideReader()
        } else {
            skip("c12-reader", "Reader didn't show")
        }
        // The Keyboard Shortcuts panel (slice 5): a child panel too, so rendered. Its search is
        // set on the model and, where the field is AppKit's, on the field.
        let shortcuts = ShortcutsPanelController.shared
        func shortcutsContent() -> NSView? { window.childWindows?.compactMap { $0 as? ShortcutsPanel }.first?.contentView }
        for (name, query) in [("c13-shortcuts", ""), ("c13b-shortcuts-search", "tab")] {
            await renders(name, prepare: {
                shortcuts.show(over: window, menu: NSApp.mainMenu)
                shortcuts.model.query = query
                if let field = view(NSSearchField.self, in: shortcutsContent()) { field.stringValue = query }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }) { shortcutsContent() }
        }
        shortcuts.close()
        // The sidebar's fields (slice 6): the session name, a new folder's name, the New Session page.
        func textView(_ identifier: String, in root: NSView?) -> NSTextField? {
            guard let root else { return nil }
            if let field = root as? NSTextField, field.identifier?.rawValue == identifier { return field }
            return root.subviews.lazy.compactMap { textView(identifier, in: $0) }.first
        }
        func escapeEditing() {
            (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        }
        try workspace.selectTab(seeded.normalIDs[0])
        controller.beginSpaceRename()
        _ = await until { textView("spaceHeader.rename", in: window.contentView)?.isHidden == false }
        await shots("c14-session-rename") { [window] }
        escapeEditing()
        let newFolder = NSMenuItem(title: "New Folder", action: #selector(BrowserWindowController.newFolderFromMenu(_:)),
                                   keyEquivalent: "")
        controller.newFolderFromMenu(newFolder)
        _ = await until { window.firstResponder is NSTextView }
        await shots("c15-folder-rename") { [window] }
        escapeEditing()
        controller.presentNewSpace(profiles: workspace.profileList(), currentProfileID: BrowserProfile.personalID,
                                   suggestedName: { workspace.suggestedSpaceName(in: $0) })
        _ = await until { self.view(SidebarNewSpacePage.self, in: window.contentView)?.isHidden == false }
        await shots("c16-new-session") { [window] }
        controller.resizeSidebar(to: SidebarWidthPolicy.minimumExpanded)
        await shots("c16b-new-session-narrowest") { [window] }
        controller.dismissNewSpace()

        // Slice 7. (The start page isn't pictured: the seeded profile shows no tiles or Get Started.)
        // A hovered overview card, with the pointer on its close.
        try workspace.selectTab(seeded.normalIDs[0])
        controller.showTabs(nil)
        _ = await until { controller.tabOverview.isPresented }
        if let card = controller.tabOverview.cards.first(where: { !$0.closeControl.isHidden }),
           let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 0, pressure: 0) {
            // Motion plays here, so the hover's lift and shadow are pictured (`mac-tab-overview`).
            let motion = Motion.playsInTestHost
            Motion.playsInTestHost = true
            card.mouseEntered(with: event)
            card.closeControl.mouseEntered(with: event)
            await shots("c18-card-close") { [window] }
            card.closeControl.mouseExited(with: event)
            card.mouseExited(with: event)
            Motion.playsInTestHost = motion
        } else {
            skip("c18-card-close", "no closable card")
        }
        controller.showTabs(nil)
        _ = await until { !controller.tabOverview.isPresented }
        // mac-tab-overview: a picked card, the keyboard's focus, a card dragged over another's
        // right half (cards it can't split with dimmed), then a split's one card.
        for id in seeded.normalIDs.prefix(3) { try workspace.selectTab(id) }
        try workspace.selectTab(seeded.normalIDs[0])
        controller.showTabs(nil)
        _ = await until { controller.tabOverview.isPresented }
        let overview = controller.tabOverview
        overview.clickCard(seeded.normalIDs[2], modifiers: .command)
        overview.moveSelection(by: 1)
        await shots("c22-overview-states") { [window] }
        overview.clearSelection()
        let shown = overview.cards.filter { card in card.item.map { seeded.normalIDs.contains($0.id) } ?? false }
        if shown.count >= 3 {
            let motion = Motion.playsInTestHost
            Motion.playsInTestHost = true
            defer { Motion.playsInTestHost = motion }
            shown[1].dragRole = .source
            for other in shown.dropFirst(3) { other.dragRole = .other }
            shown[2].dragRole = .target
            shown[2].dropSide = false
            await shots("c23-overview-drop") { [window] }
            for card in shown { card.dragRole = .none }
        } else {
            skip("c23-overview-drop", "fewer than three cards")
        }
        controller.showTabs(nil)
        _ = await until { !controller.tabOverview.isPresented }
        try workspace.split(in: controller, layout: .sideBySide, tabs: [seeded.normalIDs[1], seeded.normalIDs[2]])
        controller.showTabs(nil)
        _ = await until { controller.tabOverview.isPresented }
        await shots("c24-overview-split-card") { [window] }
        controller.showTabs(nil)
        _ = await until { !controller.tabOverview.isPresented }
        controller.unsplit(nil)
        try workspace.selectTab(seeded.normalIDs[0])
        // A small window: cards stay small, two abreast, above the bar.
        let roomy = window.contentLayoutRect.size
        window.setContentSize(NSSize(width: 800, height: 500))
        _ = try workspace.newTab(from: controller)
        controller.showTabs(nil)
        _ = await until { controller.tabOverview.isPresented }
        await shots("c25-overview-small-window") { [window] }
        controller.showTabs(nil)
        _ = await until { !controller.tabOverview.isPresented }
        window.setContentSize(roomy)
        try workspace.selectTab(seeded.normalIDs[0])
        // A sidebar tab dragged onto the page (`mac-sidebar-drag-split`): the outline where it
        // lands over one page and over one page of a split, then a full split's note.
        do {
            let host = controller.libraryPageHostForTesting
            let canvas = try XCTUnwrap(host.subviews.first)
            func hold(_ tab: UUID, at x: CGFloat, of pane: UUID?) -> HeldTabDrag {
                let frame = pane.flatMap { controller.splitPaneFrames[$0] } ?? canvas.bounds
                let drag = HeldTabDrag(tab: tab, window: window)
                drag.location = canvas.convert(NSPoint(x: frame.minX + frame.width * x, y: frame.midY), to: nil)
                _ = host.draggingEntered(drag)
                return drag
            }
            func release(_ drag: HeldTabDrag) {
                host.draggingExited(drag)
                drag.release()
            }
            var drag = hold(seeded.normalIDs[1], at: 0.75, of: nil)
            await shots("c26-drop-outline-page") { [window] }
            release(drag)
            try workspace.split(in: controller, layout: .sideBySide, tabs: [seeded.normalIDs[0], seeded.normalIDs[1]])
            try workspace.selectTab(seeded.normalIDs[0])
            window.contentView?.layoutSubtreeIfNeeded()
            drag = hold(seeded.normalIDs[2], at: 0.25, of: seeded.normalIDs[1])
            await shots("c26b-drop-outline-split") { [window] }
            release(drag)
            controller.unsplit(nil)
            try workspace.split(in: controller, layout: .grid, tabs: Array(seeded.normalIDs.prefix(4)))
            try workspace.selectTab(seeded.normalIDs[0])
            window.contentView?.layoutSubtreeIfNeeded()
            drag = hold(seeded.normalIDs[4], at: 0.5, of: seeded.normalIDs[0])
            await shots("c26c-drop-full-note") { [window] }
            release(drag)
            controller.unsplit(nil)
            try workspace.selectTab(seeded.normalIDs[0])
        }
        // The password suggestions under a field, the first login chosen with ↓. A small panel of
        // its own captures blank too, so it is rendered offscreen, from a panel for its appearance.
        let passwords = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        passwords.isOpaque = false
        passwords.backgroundColor = .clear
        passwords.isReleasedWhenClosed = false
        await renders("c19-password-list") {
            let list = PasswordPagePresentation.suggestionListForCapture(
                titles: ["fixture-user", "second-user — accounts.example", "Use Strong Password", "Passwords…"],
                note: "Xk3q-vRt8-Lm2p", chosen: 0)
            // Sized first: a content view takes the panel's size when it's set.
            passwords.setContentSize(list.frame.size)
            passwords.contentView = list
            return list
        }
        // The save prompt's content (`mac-controls` D6i), rendered the same way: the popover's own
        // chrome and arrow aren't pictured.
        await renders("c22-save-prompt") {
            let prompt = PasswordPagePresentation.promptForCapture()
            passwords.setContentSize(prompt.frame.size)
            passwords.contentView = prompt
            return prompt
        }
        // Clean-up: the New Session symbol picker's chosen cell, rendered on its own.
        await renders("c21-symbol-picker") {
            SpaceSymbolGrid(selected: SpacePalette.symbols[min(3, SpacePalette.symbols.count - 1)].name, tintName: "blue")
        }
        // The runner's output reaches the listener in chunks; keep the windows up until it catches up.
        try? await Task.sleep(nanoseconds: 15_000_000_000)
    }

    private func skip(_ name: String, _ reason: String) { NSLog("RAINCAP-SKIP %@ %@", name, reason) }
    private func skipPair(_ name: String, _ reason: String) {
        for suffix in ["light", "dark"] { skip("\(name)-\(suffix)", reason) }
    }

    private func view<T: NSView>(_ type: T.Type, in root: NSView?) -> T? {
        guard let root else { return nil }
        if let found = root as? T { return found }
        return root.subviews.lazy.compactMap { self.view(type, in: $0) }.first
    }

    private func child<T: NSViewController>(_ type: T.Type, in root: NSViewController?) -> T? {
        guard let root else { return nil }
        if let found = root as? T { return found }
        return root.children.lazy.compactMap { self.child(type, in: $0) }.first
    }

    private static func icon() throws -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for y in 0..<32 { for x in 0..<32 {
            rep.setColor(x > 9 && x < 22 && y > 5 && y < 27 ? .white : .systemTeal, atX: x, y: y)
        } }
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private static var pages: [String: String] {
        func page(_ title: String, dark: Bool = false, theme: String = "", extra: String = "") -> String {
            let paragraphs = (0..<14).map { index in
                "<p>\(index == 0 ? "A quiet morning begins with a little room to think." : "The morning light moves slowly across the table.") Walking outside, reading a few pages, and taking time over breakfast can give the day a gentler rhythm. These small rituals create space for noticing the world around us and making thoughtful choices.</p>"
            }.joined()
            return """
            <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title>
            <link rel="icon" type="image/png" sizes="32x32" href="/icon.png">
            \(theme.isEmpty ? "" : "<meta name=\"theme-color\" content=\"\(theme)\">")
            <style>body{margin:0;background:\(dark ? "#151c25" : "#faf8f3");color:\(dark ? "#e9edf2" : "#26343c");font:18px/1.75 Georgia,serif}nav{padding:24px 6%;border-bottom:1px solid #8b959533;font:14px system-ui}main{max-width:740px;margin:60px auto;padding:0 28px}h1{font:600 46px/1.15 system-ui}small{font:13px system-ui;color:#82908d}a{color:#438f91}video{width:100%}</style></head>
            <body><nav>FIELD NOTES &nbsp; / &nbsp; JOURNAL &nbsp; / &nbsp; ABOUT</nav><main><article>
            <small>EVERYDAY LIFE · OCTOBER 21</small><h1>\(title)</h1><p><em>Small rituals for a quieter day.</em></p>
            \(extra)\(paragraphs)<a href="/theme">Read the next story</a></article></main></body></html>
            """
        }
        let article = page("A slower morning")
        return ["/one": article, "/two": page("Notes from the coast", dark: true),
                "/three": page("Making room for ideas", theme: "#397d78"),
                "/four": page("The surprisingly useful art of taking a little more time to notice the everyday details around us"),
                "/five": page("The weekend journal"), "/docs": page("Design notebook"),
                "/mail": page("Letters from friends"), "/cal": page("This week's plans"),
                "/dark": page("After the city sleeps", dark: true),
                "/theme": page("Making room for ideas", theme: "#397d78"),
                "/long": page("The surprisingly useful art of taking a little more time to notice the everyday details around us"),
                "/loading": article, "/video": page("A moment of calm", extra: "<video controls muted loop src='/clip.mp4'></video>")]
    }
}
