// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import Quartz
import UniformTypeIdentifiers
import AuthenticationServices

@main
@MainActor
enum RainMacApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        if AppActivation.isSuppressed {
            app.setActivationPolicy(.accessory)
            #if DEBUG
            TestHostActivationGuard.install()
            #endif
            app.deactivate()
        } else {
            app.setActivationPolicy(.regular)
        }
        app.run()
    }

    private static var retainedDelegate: AppDelegate?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSUserInterfaceValidations, NSMenuDelegate {
    /// Internal so hosted flow tests reach the per-run session bridge (profiles,
    /// workspaces) behind `showSettings` and friends. Production writes stay here.
    private(set) var bridge: AppSessionController?
    /// Internal so hosted flow tests drive the real Settings window and close it.
    private(set) var settingsWindow: BrowserSettingsWindowController?
    private var profilesWindow: ProfilesWindowController?
    private var spaceMenuRef: NSMenu?
    private var viewMenuRef: NSMenu?
    private var sidebarMenuItem: NSMenuItem?
    private var developSettingsObserver: NSObjectProtocol?
    private var moveToSpaceMenu: NSMenu?
    private var moveToFolderMenu: NSMenu?
    private var moveToFolderItem: NSMenuItem?
    private var playlistWindow: PlaylistWindowController?
    private var pendingOpenURLs: [URL] = []
    private var isRedirectingToExistingInstance = false
    private var launchTask: Task<Void, Never>?
    private var alertInProgress = false
    private var currentAlert: AlertKind?
    private var pendingAlerts: [AlertKind] = []
    /// Failures observed while a quit flush is in flight. Replayed if that quit is cancelled.
    private var alertsRetainedWhileQuitting: [AlertKind] = []
    private let browserImport = BrowserImportCoordinator()
    private let folderImport = BrowserFolderImportController()
    /// The local MCP server for the owner's coding agents (mac-agent-bridge); off until the
    /// owner turns it on in Settings ▸ Agents. Not made in tests.
    private(set) var agentBridge: AgentBridge?
    private var agentStatusItem: AgentStatusItem?
    private var moveToRainWindow: MoveToRainWindowController?
    private var moveToRainObserver: NSObjectProtocol?
    /// True while Export Bookmarks is reading the profile or showing its save panel.
    private var exportingBookmarks = false
    private var tabMenuRef: NSMenu?
    private var pinMenuItem: NSMenuItem?
    private var essentialMenuItem: NSMenuItem?
    #if RAIN_DIRECT
    private var updateController: UpdateController?
    #endif

    private enum AlertKind: Equatable {
        case startup
        case restore
        case save
        case library
        case capacity
        case essentialsFull
        case addressTooLong
        case sessionTooLarge
        case command
    }

    private static var isRunningTests: Bool {
        TestHostIsolation.isXCTestHost
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        if #available(macOS 26, *), userActivity.activityType == ASCredentialExchangeActivity {
            guard !TestHostIsolation.isXCTestHost, !TestHostIsolation.isUITestLaunch else { return false }
            PasswordSystemIntegration.shared.receive(userActivity)
            restorationHandler([])
            return true
        }
        return false
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if !AppActivation.isSuppressed, !Self.isRunningTests, !TestHostIsolation.isUITestLaunch,
           let bundleIdentifier = Bundle.main.bundleIdentifier,
           let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first(where: {
                !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                    && InstanceGuard.isNativeMacRain($0)
            }) {
            isRedirectingToExistingInstance = true
            guard let bundleURL = existing.bundleURL else {
                NSApp.terminate(nil)
                return
            }
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        BrowserAppearanceSettings.shared.applyAppearance()
        AppIconSettings.shared.start()
        #if RAIN_DIRECT
        updateController = UpdateController()
        #endif
        installMenus()
        moveToRainObserver = NotificationCenter.default.addObserver(
            forName: .rainShowMoveToRain, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showMoveToRain(nil) }
        }
        developSettingsObserver = NotificationCenter.default.addObserver(
            forName: BrowserDevelopSettings.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDevelopMenu() }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isRedirectingToExistingInstance else { return }
        AppActivation.noteLaunchFinished()
        // After launch settles: the toolbar's servers button watches this Mac's dev servers.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { LocalServersMonitor.shared.start() }
        if SiteDarkMode.shared.needsEngine(context: nil) { DarkModeFixes.preload() }
        if !Self.isRunningTests && !TestHostIsolation.isUITestLaunch {
            PasswordSystemIntegration.shared.start()
            // The command bar's Shields command presents the key browser window's popover.
            CommandBarFeatures.shields = { [weak self] in
                self?.activeWorkspace()?.keyController?.showShieldsForThisSite(nil)
            }
        }
        #if DEBUG
        if TestHostIsolation.isXCTestHost || TestHostIsolation.isUITestLaunch {
            // Killed test hosts leak per-run stores, preference plists and filter
            // roots alike; sweep all under the shared flock before session machinery starts.
            Task {
                await TestHostStoreRegistry.sweepStaleStores()
                await TestHostPreferenceSweep.sweepStaleFiles()
                await TestHostPreferenceSweep.sweepStaleTestFolders()
            }
        }
        #endif
        switch supportDirectory() {
        case .success(let directory):
            let sessionURL = directory.appendingPathComponent("session.json", isDirectory: false)
            let libraryURL = directory.appendingPathComponent("library.sqlite", isDirectory: false)
            let library = BrowserLibraryController(fileURL: libraryURL)
            DownloadCoordinator.shared.attach(library: library)
            let workspace = BrowserWorkspace(library: library)
            let store = SessionStoreOf<SessionSnapshot2>(fileURL: sessionURL)
            let bridge = AppSessionController(workspace: workspace, store: store)
            bridge.onRestoreFailure = { [weak self] _ in
                self?.enqueueAlert(.restore)
            }
            bridge.onSaveFailure = { [weak self] error in
                self?.handleSaveFailure(error)
            }
            bridge.onLibraryFailure = { [weak self] _ in
                self?.handleLibraryFailure()
            }
            bridge.onWorkspaceFailure = { [weak self] error in
                self?.enqueueWorkspaceFailure(error)
            }
            self.bridge = bridge
            bridge.openExternalURLs(pendingOpenURLs)
            pendingOpenURLs.removeAll()
            bridge.workspace.onProfileDeletionActivity = { [weak self] running in
                self?.profilesWindow?.setDeletionRunning(running)
            }
            if !Self.isRunningTests {
                Task { @MainActor in
                    await BrowserFilterCoordinator.shared.start()
                }
            }
            launchTask = Task { @MainActor [weak self] in
                await bridge.start()
                guard let self, let bridge = self.bridge, !bridge.isQuitting else { return }
                if !Self.isRunningTests, let queue = bridge.workspace.library?.databaseQueue {
                    PlaylistCenter.install(queue: queue)
                    if let model = PlaylistCenter.model {
                        PlaylistPlaybackCenter.install(model: model)
                    }
                }
                AppActivation.activate()
                if !Self.isRunningTests, !TestHostIsolation.isUITestLaunch {
                    self.startAgentBridge(workspace: bridge.workspace)
                }
                if !Self.isRunningTests, bridge.canMutate, let library = bridge.workspace.library {
                    await self.folderImport.offerInterruptedRemoval(BrowserFolderImportController.Context(
                        workspace: bridge.workspace,
                        library: library,
                        profileID: BrowserProfile.personalID,
                        parent: bridge.workspace.mostRecentController?.window,
                        importFile: {}
                    ))
                }
            }
        case .failure:
            enqueueAlert(.startup)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let bridge { bridge.openExternalURLs(urls) }
        else { pendingOpenURLs.append(contentsOf: urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let bridge, !bridge.isQuitting else { return false }
        bridge.reopenFromDock()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let bridge else { return .terminateNow }
        PlaylistPlaybackCenter.terminate(with: bridge) { shouldTerminate in
            NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        agentBridge?.shutDown()
        TestHostIsolation.cleanUpBeforeTermination()
    }

    @objc func showHistory(_ sender: Any?) { showLibrary(.history) }
    @objc func showDownloads(_ sender: Any?) { showLibrary(.downloads) }

    private func keyLibraryBrowser() -> BrowserWindowController? {
        func owner(of window: NSWindow?) -> BrowserWindowController? {
            if let panel = window as? QLPreviewPanel {
                if let library = panel.currentController as? LibraryViewController {
                    return BrowserImportPrivacy.owningController(from: library.viewIfLoaded?.window)
                }
                if let browser = panel.currentController as? BrowserWindowController { return browser }
            }
            return BrowserImportPrivacy.owningController(from: window)
        }
        if let owner = owner(of: NSApp.keyWindow) { return owner }
        #if DEBUG
        if AppActivation.isSuppressed,
           let owner = owner(of: TestHostKeyWindow.current) { return owner }
        #endif
        return nil
    }

    private func libraryTarget() -> BrowserWindowController? {
        if let owner = keyLibraryBrowser() { return owner }
        return NSApp.orderedWindows.lazy.compactMap {
            $0.windowController as? BrowserWindowController
        }.first { !$0.session.isPrivate }
    }

    private func showLibrary(_ section: LibrarySection) {
        guard let bridge, bridge.canMutate else { return }
        if let owner = libraryTarget() {
            owner.showLibrary(section)
            WindowOrdering.makeKeyAndOrderFront(owner.window)
            return
        }
        Task { @MainActor [weak self] in
            do {
                let owner = try await bridge.workspace.newWindowCreatingSpaceIfNeeded()
                owner.showLibrary(section)
                WindowOrdering.makeKeyAndOrderFront(owner.window)
            } catch { self?.enqueueWorkspaceFailure(error) }
        }
    }

    @objc func showPlaylist(_ sender: Any?) {
        guard let bridge, bridge.canMutate, let playback = PlaylistPlaybackCenter.service else { return }
        let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow)
        if playlistWindow == nil {
            let isPrivate = owner?.session.isPrivate ?? false
            let controller = owner
            let bridge = self.bridge
            playlistWindow = PlaylistWindowController(
                playback: playback,
                canInteract: { [weak self, weak bridge] in
                    self != nil && bridge?.canMutate == true
                },
                onOpenPage: { [weak self, weak controller] url in
                    self?.openLibraryURL(url, isPrivate: isPrivate, origin: controller)
                }
            )
        } else if let owner {
            let isPrivate = owner.session.isPrivate
            let controller = owner
            playlistWindow?.setOpenPageHandler { [weak self, weak controller] url in
                self?.openLibraryURL(url, isPrivate: isPrivate, origin: controller)
            }
        }
        playlistWindow?.showWindow(sender)
        WindowOrdering.makeKeyAndOrderFront(playlistWindow?.window, sender: sender)
        AppActivation.activate()
    }

    private func startAgentBridge(workspace: BrowserWorkspace) {
        guard agentBridge == nil else { return }
        var vault: AgentVault = KeychainAgentVault()
        var presenter: AgentConsentPresenting = AgentConsentPresenter()
        #if DEBUG
        // Development only (the Debug build has no keychain group): RAIN_AGENT_DEV_TOKEN=<26
        // base32 characters> registers a Claude Code agent with that socket name and allows it
        // without asking, so a real agent can be pointed at a Debug build.
        if let token = ProcessInfo.processInfo.environment["RAIN_AGENT_DEV_TOKEN"], token.count == 26 {
            vault = MemoryAgentVault(AgentVaultState(enabled: true, registrations: [AgentRegistration(
                id: UUID(), kind: .claudeCode, label: "Claude Code (dev)", profileID: BrowserProfile.personalID,
                token: token, created: Date(), groupID: nil
            )]))
            presenter = DevAgentConsent()
        }
        #endif
        let agents = AgentBridge(vault: vault, folder: AgentBridge.defaultFolder,
                                 log: AgentActivityLog(fileURL: AgentActivityLog.defaultURL))
        agents.workspace = workspace
        agents.presenter = presenter
        agents.handOverPresenter = AgentConsentPresenter()
        agents.start()
        agentBridge = agents
        agentStatusItem = AgentStatusItem(bridge: agents) { [weak self] in self?.showAgentsSettings(nil) }
    }

    @objc func showAgentsSettings(_ sender: Any?) {
        showSettings(sender)
        settingsWindow?.selectAgentsPane()
    }

    @objc func stopAllAgents(_ sender: Any?) {
        agentBridge?.stopAll()
    }

    @objc func showPasswordsSettings(_ sender: Any?) {
        showSettings(sender)
        settingsWindow?.selectPasswordsPane()
    }

    @objc func showSettings(_ sender: Any?) {
        guard let bridge, bridge.canMutate else { return }
        if settingsWindow == nil {
            settingsWindow = BrowserSettingsWindowController(
                websiteData: bridge.websiteData,
                canInteract: { [weak self, weak bridge] in
                    self != nil && bridge?.canMutate == true
                },
                clearWebsiteData: { [weak bridge] in
                    guard let bridge else { throw WebsiteDataController.Failure.suspended }
                    return try bridge.clearWebsiteData()
                },
                agents: agentBridge,
                agentProfiles: { [weak bridge] in
                    bridge?.workspace.catalog.profiles.map { (id: $0.id, name: $0.defaultSpace.name) } ?? []
                }
            )
        }
        settingsWindow?.showWindow(sender)
        WindowOrdering.makeKeyAndOrderFront(settingsWindow?.window, sender: sender)
        AppActivation.activate()
    }

    @objc func showBookmarks(_ sender: Any?) { showLibrary(.bookmarks) }
    @objc func showReadingList(_ sender: Any?) { showLibrary(.readingList) }
    @objc func showLocalServers(_ sender: Any?) { showLibrary(.servers) }
    @objc func showTabActivity(_ sender: Any?) { showLibrary(.activity) }

    @objc func showMoveToRain(_ sender: Any?) {
        if moveToRainWindow == nil {
            moveToRainWindow = MoveToRainWindowController { [weak self] in self?.importFromBrowser(nil) }
            browserImport.presentSummary = { [weak self] summary in
                self?.moveToRainWindow?.noteLibraryResult(MoveToRainWindowController.fileResult(summary.counts))
                BrowserImportDialogs.summary(summary)
            }
            folderImport.onImported = { [weak self] text in self?.moveToRainWindow?.noteLibraryResult(text) }
        }
        moveToRainWindow?.show()
    }

    /// File ▸ Import From Browser: the browser chooser. Its file route is `importFromFile`.
    @objc func importFromBrowser(_ sender: Any?) {
        guard let bridge, let library = bridge.workspace.library, canImportFromBrowser(), !folderImport.isBusy else { return }
        let parent: NSWindow? = {
            if let key = NSApp.keyWindow, key.isVisible, key !== NSApp.modalWindow { return key }
            return bridge.workspace.mostRecentController?.window
        }()
        folderImport.begin(BrowserFolderImportController.Context(
            workspace: bridge.workspace,
            library: library,
            profileID: importProfileID(),
            parent: parent,
            importFile: { [weak self] in self?.importFromFile(nil) }
        ))
    }

    /// Safari's export ZIP or a bookmarks HTML file.
    @objc func importFromFile(_ sender: Any?) {
        guard let bridge else { return }
        let library = bridge.workspace.library
        browserImport.loadProfiles = {
            guard let library else { throw BrowserLibraryController.Failure.unavailable }
            return try await library.profiles()
        }
        browserImport.importBatch = { batch, profileID, kinds, rejections in
            guard let library else { throw BrowserLibraryController.Failure.unavailable }
            return try await library.importFromBrowser(batch, into: profileID, kinds: kinds, rejections: rejections)
        }
        browserImport.sheetParent = {
            if let key = NSApp.keyWindow, key.isVisible, key !== NSApp.modalWindow { return key }
            return bridge.workspace.mostRecentController?.window
        }
        browserImport.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: importBlockedByPrivateWindow(),
            libraryAvailable: library?.isAvailable == true && bridge.canMutate,
            defaultProfileID: importProfileID()
        ))
    }

    @objc func exportBookmarks(_ sender: Any?) {
        guard canExportBookmarks(), let bridge, let library = bridge.workspace.library else { return }
        guard let profileID = exportProfileID() else { return }
        exportingBookmarks = true
        Task { @MainActor in
            let bookmarks: [BrowserLibraryStore.Bookmark]
            do {
                bookmarks = try await library.bookmarks(profileID: profileID)
            } catch {
                self.exportingBookmarks = false
                self.presentMessage("Bookmarks couldn't be exported.")
                return
            }
            guard self.exportBookmarksAvailable(), self.exportProfileID() == profileID else {
                self.exportingBookmarks = false
                return
            }
            let profiles = (try? await library.profiles()) ?? []
            let profileName = profiles.first { $0.id == profileID }?.name
            let panel = NSSavePanel()
            panel.title = "Export Bookmarks"
            if let message = BookmarkExportProfile.panelMessage(profileName: profileName, profileCount: profiles.count) {
                panel.message = message
            }
            panel.prompt = "Export"
            panel.nameFieldStringValue = BookmarkHTMLExporter.suggestedFilename
            panel.canCreateDirectories = true
            panel.allowedContentTypes = [.html]
            let parent = self.exportSheetParent()
            let complete: (NSApplication.ModalResponse) -> Void = { response in
                self.exportingBookmarks = false
                guard response == .OK, let url = panel.url else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    try BookmarkHTMLExporter.write(bookmarks, to: url)
                } catch {
                    self.presentMessage("Bookmarks couldn't be exported.")
                }
            }
            if let parent {
                panel.beginSheetModal(for: parent, completionHandler: complete)
            } else if !Self.isRunningTests {
                complete(panel.runModal())
            } else {
                self.exportingBookmarks = false
            }
        }
    }

    @objc func addBookmark(_ sender: Any?) {
        guard canAddBookmark(),
              let controller = keyLibraryBrowser(),
              controller.session.isPrivate == false,
              let url = controller.session.committedURL else { return }
        let title = controller.session.title
        controller.showLibrary(.bookmarks)
        controller.libraryController?.presentAddBookmark(url: url, title: title)
    }

    /// ⌘⇧D. Adds the key window's selected page to that tab's profile's Reading List.
    /// A second add of the same URL updates the entry. Disabled for private windows and non-http(s) pages.
    @objc func addToReadingList(_ sender: Any?) {
        guard let addition = readingListAddition(),
              let bridge, let library = bridge.workspace.library,
              let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow),
              owner.session.isPrivate == false else { return }
        let session = owner.session
        let title = Self.readingListTitle(session: session, url: addition.url)
        Task { @MainActor in
            // The New Tab page's preview (`mac-new-tab-page` D11), else the meta description.
            let captured = await ReadingListCapture.capture(session, url: addition.url)
            var summary = captured?.summary ?? ""
            if summary.isEmpty { summary = await self.readingListSummary(for: session, url: addition.url) }
            do {
                let entry = try await library.addToReadingList(
                    url: addition.url,
                    title: title,
                    summary: summary,
                    thumbnail: captured?.thumbnail,
                    privacy: .normal,
                    profileID: addition.profileID
                )
                if let words = captured?.words { ReadingListWords.record(words, for: entry.id, profileID: addition.profileID) }
            } catch {
                self.enqueueAlert(.library)
            }
        }
    }

    /// The page's meta description, like iOS. Empty when the page moved on or has none.
    private func readingListSummary(for session: BrowserSession, url: URL) async -> String {
        guard let webView = session.webView, webView.url == url else { return "" }
        guard let value = try? await webView.evaluateJavaScript(
            "document.querySelector('meta[name=description]')?.content || ''"
        ) as? String, webView.url == url else { return "" }
        return value
    }

    /// The page title, or its host when the tab still shows the placeholder.
    private static func readingListTitle(session: BrowserSession, url: URL) -> String {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != "Rain" { return title }
        return AddressResolver.hostForDisplay(url)
    }

    @objc func makeNewWindow(_ sender: Any?) {
        guard let workspace = normalWorkspace() else { return }
        Task { @MainActor in
            do {
                _ = try await workspace.newWindowCreatingSpaceIfNeeded()
            } catch {
                self.enqueueWorkspaceFailure(error)
            }
        }
    }

    @objc func makeNewPrivateWindow(_ sender: Any?) {
        guard let bridge, bridge.canMutate else { return }
        do {
            _ = try bridge.privateWorkspace.newWindow()
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func makeNewTab(_ sender: Any?) {
        if let workspace = activeWorkspace(), let key = workspace.keyController {
            do {
                _ = try workspace.newTab(from: key)
            } catch {
                enqueueWorkspaceFailure(error)
            }
        } else if let workspace = normalWorkspace() {
            Task { @MainActor in
                do {
                    _ = try await workspace.newWindowCreatingSpaceIfNeeded()
                } catch {
                    self.enqueueWorkspaceFailure(error)
                }
            }
        }
    }

    @objc func reopenClosedTab(_ sender: Any?) {
        guard let workspace = normalReopenWorkspace(), workspace.canReopenClosedTab else { return }
        do {
            _ = try workspace.reopenClosedTab()
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func closeSelectedTab(_ sender: Any?) {
        guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        guard window.windowController is BrowserWindowController else {
            window.performClose(sender)
            return
        }
        guard let workspace = activeWorkspace(), let id = workspace.keyController?.closableTabID else { return }
        do {
            try workspace.closeTab(id)
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func performSelectedTabCommand(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let command = TabCommand(rawValue: raw),
              let (workspace, controller, id, state) = activeTabCommand(for: command), state.allows(command) else { return }
        do { try workspace.perform(command, on: id, in: controller) } catch { enqueueWorkspaceFailure(error) }
    }

    private func pinnedMoveTarget(_ offset: Int) -> (BrowserWorkspace, UUID, UUID?)? {
        guard let workspace = activeWorkspace(), let controller = workspace.keyController else { return nil }
        let pins = controller.sidebarModel.essentials
        guard let index = pins.firstIndex(where: { $0.id == controller.session.id }),
              pins.indices.contains(index + offset) else { return nil }
        let before = offset < 0 ? pins[index - 1].id : (index + 2 < pins.count ? pins[index + 2].id : nil)
        return (workspace, pins[index].id, before)
    }
    private func movePinnedTab(_ offset: Int) {
        guard let (workspace, id, before) = pinnedMoveTarget(offset) else { return }
        do { try workspace.reorderPinnedTab(id, before: before) } catch { enqueueWorkspaceFailure(error) }
    }
    @objc func movePinnedTabLeft(_ sender: Any?) { movePinnedTab(-1) }
    @objc func movePinnedTabRight(_ sender: Any?) { movePinnedTab(1) }

    @objc func togglePin(_ sender: Any?) {
        guard let (workspace, controller, id, state) = activeTabCommand() else { return }
        let command: TabCommand = state.canUnpin ? .unpin : .pin
        do {
            try workspace.perform(command, on: id, in: controller)
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func toggleEssential(_ sender: Any?) {
        guard let (workspace, controller, id, state) = activeTabCommand() else { return }
        guard state.role != .essential else { return }
        let command = TabCommand.addEssential
        do {
            try workspace.perform(command, on: id, in: controller)
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func closeUnpinnedTabs(_ sender: Any?) {
        guard let workspace = activeWorkspace() else { return }
        do {
            try workspace.closeUnpinned()
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func selectPreviousTab(_ sender: Any?) {
        guard let workspace = activeWorkspace(), (workspace.keyController?.spaceTabRows.count ?? 0) > 1 else { return }
        workspace.keyController?.dismissLibrary()
        do {
            try workspace.selectPreviousTab()
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func openFile(_ sender: Any?) {
        guard let bridge, bridge.canMutate,
              !bridge.workspace.commandsSuspended, !bridge.privateWorkspace.commandsSuspended else { return }
        if let workspace = activeWorkspace(), let controller = workspace.keyController {
            presentOpenFileSheet(in: controller, workspace: workspace)
        } else {
            guard NSApp.keyWindow == nil else { return }
            Task { @MainActor in
                do {
                    let controller = try await bridge.workspace.newWindowCreatingSpaceIfNeeded()
                    self.presentOpenFileSheet(in: controller, workspace: bridge.workspace)
                } catch { self.enqueueWorkspaceFailure(error) }
            }
        }
    }

    private func presentOpenFileSheet(in controller: BrowserWindowController, workspace: BrowserWorkspace) {
        guard !workspace.commandsSuspended,
              let window = controller.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html] + ["xhtml", "webloc"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self, weak workspace, weak controller] response in
            guard response == .OK, let url = panel.url,
                  let destination = ExternalBrowserOpen.parse(url),
                  let workspace, let controller else { return }
            do { try workspace.openInWindow(destination, controller: controller) }
            catch { self?.enqueueWorkspaceFailure(error) }
        }
    }

    @objc func pasteAndGo(_ sender: Any?) {
        activeWorkspace()?.keyController?.pasteAndGo(sender)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        guard let workspace = activeWorkspace(), !workspace.commandsSuspended else { return }
        workspace.keyController?.toggleSidebar(sender)
    }

    static func printController(for window: NSWindow?) -> BrowserWindowController? {
        BrowserImportPrivacy.owningController(from: window)
    }


    @objc func savePageAs(_ sender: Any?) {
        Self.printController(for: NSApp.keyWindow)?.savePageAs(sender)
    }

    @objc func exportPagePDF(_ sender: Any?) {
        Self.printController(for: NSApp.keyWindow)?.exportPagePDF(sender)
    }


    @objc func findInPage(_ sender: Any?) {
        if let owner = keyLibraryBrowser(), owner.libraryState.isOpen {
            guard bridge?.canMutate == true else { return }
            owner.presentFind()
            return
        }
        guard let workspace = activeWorkspace(), !workspace.commandsSuspended else { return }
        workspace.keyController?.presentFind()
    }

    @objc func findNext(_ sender: Any?) {
        guard let workspace = activeWorkspace(), !workspace.commandsSuspended else { return }
        workspace.keyController?.findNext()
    }

    @objc func findPrevious(_ sender: Any?) {
        guard let workspace = activeWorkspace(), !workspace.commandsSuspended else { return }
        workspace.keyController?.findPrevious()
    }

    @objc func useSelectionForFind(_ sender: Any?) {
        guard let workspace = activeWorkspace(), !workspace.commandsSuspended else { return }
        workspace.keyController?.useSelectionForFind()
    }

    @objc func resetPinnedAddress(_ sender: Any?) {
        guard let (workspace, controller, id, state) = activeTabCommand(), state.canReset else { return }
        do {
            try workspace.perform(.reset, on: id, in: controller)
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func replacePinnedAddress(_ sender: Any?) {
        guard let (workspace, controller, id, state) = activeTabCommand(), state.canReplace else { return }
        do {
            try workspace.perform(.replace, on: id, in: controller)
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    @objc func selectTabAtIndex(_ sender: Any?) {
        guard bridge?.canMutate == true, let controller = keyLibraryBrowser(),
              controller.canInteract?() != false else { return }
        let rows = controller.spaceTabRows
        guard !rows.isEmpty else { return }
        let tag = (sender as? NSMenuItem)?.tag ?? 0
        let index: Int
        if tag == 8 {
            index = rows.count - 1
        } else if (0..<8).contains(tag), tag < rows.count {
            index = tag
        } else {
            return
        }
        controller.dismissLibrary()
        controller.onSelectTab?(rows[index].id)
    }

    @objc func selectNextTab(_ sender: Any?) {
        guard let workspace = activeWorkspace(), (workspace.keyController?.spaceTabRows.count ?? 0) > 1 else { return }
        workspace.keyController?.dismissLibrary()
        do {
            try workspace.selectNextTab()
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(showRainHelp(_:)) || item.action == #selector(showPrivacyPolicy(_:)) || item.action == #selector(showKeyboardShortcuts(_:)) { return true }
        // Stop works whatever else is suspended.
        if item.action == #selector(stopAllAgents(_:)) {
            return agentBridge.map { !$0.admitted.isEmpty || $0.asking != nil } ?? false
        }
        guard bridge?.canMutate == true else { return false }
        guard bridge?.workspace.commandsSuspended == false,
              bridge?.privateWorkspace.commandsSuspended == false else { return false }
        switch item.action {
        case #selector(editProfileProxy(_:)):
            return activeWorkspace()?.keyController.map { !$0.session.isPrivate && $0.spaceKey != nil } ?? false
        case #selector(setSessionIdentity(_:)), #selector(setCustomSessionIdentity(_:)):
            guard let (workspace, key) = identityTarget() else { return false }
            if let menuItem = item as? NSMenuItem {
                let current = workspace.identity(of: key)
                let raw = menuItem.representedObject as? String
                let matches: Bool
                switch current {
                case .rain: matches = raw == "rain"
                case let .preset(preset): matches = raw == preset.rawValue
                case .custom: matches = item.action == #selector(setCustomSessionIdentity(_:))
                }
                menuItem.state = matches ? .on : .off
            }
            return true
        case #selector(openFile(_:)):
            if NSApp.keyWindow == nil { return true }
            guard let controller = activeWorkspace()?.keyController else { return false }
            return controller.window?.attachedSheet == nil
        case #selector(pasteAndGo(_:)):
            return activeWorkspace()?.keyController?.canPasteAndGo == true
        case #selector(makeNewWindow(_:)), #selector(makeNewPrivateWindow(_:)),
             #selector(showSettings(_:)), #selector(showPasswordsSettings(_:)), #selector(showDownloads(_:)), #selector(showMoveToRain(_:)),
             #selector(showLocalServers(_:)), #selector(showTabActivity(_:)):
            return true
        case #selector(toggleWebInspection(_:)):
            (item as? NSMenuItem)?.state = BrowserDevelopSettings.shared.allowInspection ? .on : .off
            return bridge?.canMutate != false
        case #selector(makeNewTab(_:)):
            guard let workspace = activeWorkspace(), let controller = workspace.keyController else { return true }
            return workspace.allowsShowing(controller.spaceKey)
        case #selector(showPlaylist(_:)):
            return PlaylistPlaybackCenter.service != nil
        case #selector(clearHistory(_:)):
            return bridge?.canMutate == true && libraryTarget()?.session.isPrivate != true
        case #selector(showHistory(_:)), #selector(showBookmarks(_:)), #selector(showReadingList(_:)):
            return bridge?.canMutate == true
        case #selector(addBookmark(_:)):
            return canAddBookmark()
        case #selector(addToReadingList(_:)):
            return readingListAddition() != nil
        case #selector(exportPagePDF(_:)), #selector(savePageAs(_:)):
            return Self.printController(for: NSApp.keyWindow)?.validateUserInterfaceItem(item) == true
        case #selector(importFromBrowser(_:)):
            return canImportFromBrowser()
        case #selector(exportBookmarks(_:)):
            (item as? NSMenuItem)?.title = exportBookmarksMenuTitle()
            return canExportBookmarks()
        case #selector(reopenClosedTab(_:)):
            return normalReopenWorkspace()?.canReopenClosedTab == true
        case #selector(closeSelectedTab(_:)):
            guard let window = NSApp.keyWindow, window.attachedSheet == nil else { return false }
            if window.windowController is BrowserWindowController {
                return activeWorkspace()?.keyController?.closableTabID != nil
            }
            return window.styleMask.contains(.closable)
        case #selector(closeUnpinnedTabs(_:)):
            return activeWorkspace()?.keyController?.spaceTabRows.contains { !$0.isPinned } == true
        case #selector(performSelectedTabCommand(_:)):
            guard let raw = (item as? NSMenuItem)?.representedObject as? String,
                  let command = TabCommand(rawValue: raw) else { return false }
            return activeTabCommand(for: command)?.3.allows(command) == true
        case #selector(movePinnedTabLeft(_:)):
            return pinnedMoveTarget(-1) != nil
        case #selector(movePinnedTabRight(_:)):
            return pinnedMoveTarget(1) != nil
        case #selector(togglePin(_:)):
            guard let state = activeTabState() else { return false }
            return state.canPin || state.canUnpin
        case #selector(toggleEssential(_:)):
            guard let state = activeTabState() else { return false }
            return state.canAddEssential
        case #selector(selectPreviousTab(_:)), #selector(selectNextTab(_:)):
            return (activeWorkspace()?.keyController?.spaceTabRows.count ?? 0) > 1
        case #selector(selectTabAtIndex(_:)):
            guard let controller = keyLibraryBrowser(), controller.canInteract?() != false else { return false }
            let count = controller.spaceTabRows.count
            let tag = (item as? NSMenuItem)?.tag ?? item.tag
            return count > 0 && (tag == 8 || (0..<8).contains(tag) && tag < count)
        case #selector(toggleSidebar(_:)),
             #selector(findInPage(_:)),
             #selector(findNext(_:)),
             #selector(findPrevious(_:)),
             #selector(useSelectionForFind(_:)),
             #selector(resetPinnedAddress(_:)),
             #selector(replacePinnedAddress(_:)),
             #selector(renameCurrentSpace(_:)),
             #selector(makeNewSpace(_:)):
            if item.action == #selector(findInPage(_:)), keyLibraryBrowser()?.libraryState.isOpen == true {
                return bridge?.canMutate == true
            }
            let context = shellContext()
            if item.action == #selector(toggleSidebar(_:)) {
                sidebarMenuItem?.title = ShellMenuRules.sidebarTitle(collapsed: activeWorkspace()?.keyController.map { $0.compactMode.state != .docked } ?? context.sidebarCollapsed)
            }
            let tag = (item as? NSMenuItem)?.tag ?? item.tag
            guard let action = item.action else { return false }
            return ShellMenuRules.allows(action, tag: tag, in: context)
        case #selector(showProfiles(_:)),
             #selector(recolorCurrentSpace(_:)), #selector(unloadCurrentSpace(_:)), #selector(deleteCurrentSpace(_:)),
             #selector(showPreviousSpace(_:)), #selector(showNextSpace(_:)), #selector(showSpaceAtIndex(_:)):
            return spaceCommandIsEnabled(item)
        case #selector(moveSelectedTabToSpace(_:)):
            return moveCommandIsEnabled(item)
        default:
            return false
        }
    }

    private func spaceCommandIsEnabled(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard bridge?.privateWorkspace.keyController == nil,
              let workspace = bridge?.workspace,
              let controller = workspace.keyController,
              let key = controller.spaceKey,
              !key.isPrivate else { return false }
        switch item.action {
        case #selector(renameCurrentSpace(_:)), #selector(deleteCurrentSpace(_:)):
            return !key.isDefaultSpace
        case #selector(showSpaceAtIndex(_:)):
            guard let menuItem = item as? NSMenuItem else { return false }
            let spaces = workspace.orderedSpaces()
            guard spaces.indices.contains(menuItem.tag) else { return false }
            return workspace.allowsShowing(spaces[menuItem.tag].key)
        case #selector(showPreviousSpace(_:)):
            guard let destination = workspace.adjacentSpace(by: -1, from: controller) else { return false }
            return workspace.allowsShowing(destination)
        case #selector(showNextSpace(_:)):
            guard let destination = workspace.adjacentSpace(by: 1, from: controller) else { return false }
            return workspace.allowsShowing(destination)
        case #selector(makeNewSpace(_:)):
            return workspace.allowsShowing(key)
        default:
            return workspace.allowsShowing(key)
        }
    }

    private func moveCommandIsEnabled(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard let workspace = activeWorkspace(), workspace.mode != .privateBrowsing,
              let controller = workspace.keyController,
              workspace.movableTabID(in: controller) != nil,
              let menuItem = item as? NSMenuItem,
              let token = menuItem.representedObject as? SpaceMenuToken else { return false }
        guard workspace.allowsShowing(controller.spaceKey), workspace.allowsShowing(token.space) else { return false }
        return controller.spaceKey != token.space
    }

    private func normalWorkspace() -> BrowserWorkspace? {
        guard let bridge, bridge.canMutate else { return nil }
        return bridge.workspace
    }

    /// Key window's workspace. Private wins when that browser owns the key window.
    private func activeWorkspace() -> BrowserWorkspace? {
        guard let bridge, bridge.canMutate,
              let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow) else { return nil }
        return owner.session.isPrivate ? bridge.privateWorkspace : bridge.workspace
    }

    /// Normal workspace for Reopen Closed Tab. Allowed when a normal browser owns the key window, or when nothing is key.
    /// A private browser, including a window it owns, blocks it. An unowned panel that is key blocks it.
    /// Never returns private metadata.
    private func normalReopenWorkspace() -> BrowserWorkspace? {
        guard let bridge, bridge.canMutate else { return nil }
        if let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow) {
            return owner.session.isPrivate ? nil : bridge.workspace
        }
        guard NSApp.keyWindow == nil else { return nil }
        return bridge.workspace
    }

    /// The key window's selected tab. Nil when no browser is key.
    /// A private window, including a Reader, sheet, or panel it owns, does not pin, unpin, or change essentials.
    private func activeTabCommand() -> (BrowserWorkspace, BrowserWindowController, UUID, TabCommandState)? {
        guard let bridge, bridge.canMutate else { return nil }
        guard let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow),
              owner.session.isPrivate == false else { return nil }
        guard let id = owner.closableTabID,
              let state = bridge.workspace.commandState(for: id) else { return nil }
        return (bridge.workspace, owner, id, state)
    }

    /// Only ordinary page/tab operations may target private tabs.
    private func activeTabCommand(for command: TabCommand) -> (BrowserWorkspace, BrowserWindowController, UUID, TabCommandState)? {
        switch command {
        case .reload, .duplicate, .copyLink, .closeOthers, .closeBelow:
            guard let workspace = activeWorkspace(),
                  let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow),
                  let id = owner.closableTabID,
                  let state = workspace.commandState(for: id) else { return nil }
            return (workspace, owner, id, state)
        default:
            return activeTabCommand()
        }
    }

    private func activeTabState() -> TabCommandState? {
        activeTabCommand()?.3
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === viewMenuRef {
            sidebarMenuItem?.title = ShellMenuRules.sidebarTitle(collapsed: activeWorkspace()?.keyController.map { $0.compactMode.state != .docked } ?? shellContext().sidebarCollapsed)
            return
        }
        if menu === tabMenuRef {
            let browser = PaletteCommands.collecting ?? BrowserImportPrivacy.owningController(from: NSApp.keyWindow)
            moveToFolderItem?.isHidden = browser?.offersFolderMenu != true
            let moving = browser?.folderMenuTabCount ?? 1
            moveToFolderItem?.title = moving > 1 ? "Move \(moving) Tabs to Folder" : "Move Tab to Folder"
            let state = activeTabState()
            pinMenuItem?.title = state?.canUnpin == true ? TabCommandTitle.unpin : TabCommandTitle.pin
            // A tile's Unpin is the item above; the tiles' own item is for the other tabs.
            essentialMenuItem?.isHidden = state?.role == .essential
            return
        }
        if menu === spaceMenuRef {
            let spaces = bridge?.workspace.orderedSpaces() ?? []
            for item in menu.items where item.action == #selector(showSpaceAtIndex(_:)) {
                if spaces.indices.contains(item.tag) {
                    item.title = spaces[item.tag].name
                } else {
                    item.title = "Session \(item.tag == 9 ? 10 : item.tag + 1)"
                }
            }
            return
        }
        if menu === moveToFolderMenu {
            menu.removeAllItems()
            (PaletteCommands.collecting ?? BrowserImportPrivacy.owningController(from: NSApp.keyWindow))?.populateMoveToFolderMenu(menu)
            return
        }
        guard menu === moveToSpaceMenu else { return }
        guard let workspace = bridge?.workspace else { menu.removeAllItems(); return }
        Self.populateMoveToSpaceMenu(menu, workspace: workspace, target: self,
                                     action: #selector(moveSelectedTabToSpace(_:)))
    }

    /// Shared by the Tab menu and sidebar; context entries carry the clicked tab.
    static func populateMoveToSpaceMenu(_ menu: NSMenu, workspace: BrowserWorkspace,
                                       target: AnyObject, action: Selector, tabID: UUID? = nil,
                                       source: SpaceKey? = nil) {
        menu.removeAllItems()
        var lastProfile: UUID?
        for space in workspace.orderedSpaces() {
            if space.profileID != lastProfile {
                if lastProfile != nil { menu.addItem(.separator()) }
                let header = NSMenuItem(title: space.profileName, action: nil, keyEquivalent: "")
                header.isEnabled = false
                menu.addItem(header)
                lastProfile = space.profileID
            }
            let item = NSMenuItem(title: space.name, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = SpaceMenuToken(space.key, tabID: tabID)
            if tabID != nil {
                item.isEnabled = workspace.mode != .privateBrowsing && source != space.key
                    && workspace.allowsShowing(source) && workspace.allowsShowing(space.key)
            }
            menu.addItem(item)
        }
    }

    /// The key window's selected http(s) page, in that tab's profile. Nil for a private window
    /// or a window it owns, and for any page that is not http(s).
    private func readingListAddition() -> ReadingListMenu.Addition? {
        guard let bridge, bridge.canMutate, bridge.workspace.library?.isAvailable == true else { return nil }
        guard let owner = keyLibraryBrowser() else { return nil }
        let session = owner.session
        let profileID = owner.spaceKey?.profileID ?? session.browsingContext.profileID
        return ReadingListMenu.addition(
            isPrivate: session.isPrivate,
            url: session.committedURL,
            profileID: profileID,
            libraryAvailable: bridge.workspace.library?.isAvailable == true
        )
    }

    /// Bookmarks are not available in a private window, so export stays disabled there.
    /// A profile that cannot be identified stays disabled too, rather than writing Personal.
    private func canExportBookmarks() -> Bool {
        exportProfileID() != nil && !exportingBookmarks && exportBookmarksAvailable()
    }

    /// The target browser profile, or the most recent normal browser profile.
    private func exportProfileID() -> UUID? {
        BookmarkExportProfile.profileID(
            followedScope: libraryTarget().map { LibraryPanelScope.of(spaceKey: $0.spaceKey) } ?? .privateWindow,
            mostRecentProfileID: bridge?.workspace.mostRecentController?.spaceKey?.profileID
        )
    }

    private func exportBookmarksMenuTitle() -> String {
        let profiles = bridge?.workspace.profileList() ?? []
        let name = profiles.first { $0.id == exportProfileID() }?.name
        return BookmarkExportProfile.menuTitle(profileName: name, profileCount: profiles.count)
    }

    private func exportBookmarksAvailable() -> Bool {
        guard let bridge, bridge.canMutate else { return false }
        guard !importBlockedByPrivateWindow() else { return false }
        return bridge.workspace.library?.isAvailable == true
    }

    private func exportSheetParent() -> NSWindow? {
        if let key = NSApp.keyWindow, key.isVisible, key !== NSApp.modalWindow { return key }
        return bridge?.workspace.mostRecentController?.window
    }

    /// Import is a library write. A private window, or a Reader, sheet, or panel it owns, cannot start one.
    private func canImportFromBrowser() -> Bool {
        guard let bridge, bridge.canMutate else { return false }
        return browserImport.canStart(
            privateWindowIsKey: importBlockedByPrivateWindow(),
            libraryAvailable: bridge.workspace.library?.isAvailable == true
        )
    }

    private func importBlockedByPrivateWindow() -> Bool {
        guard let bridge else { return true }
        if BrowserImportPrivacy.blocksImport(from: NSApp.keyWindow) { return true }
        return bridge.privateWorkspace.keyController != nil
    }

    private func importProfileID() -> UUID {
        guard let bridge else { return BrowserProfile.personalID }
        if let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow), !owner.session.isPrivate {
            return owner.spaceKey?.profileID ?? BrowserProfile.personalID
        }
        return bridge.workspace.keyController?.spaceKey?.profileID ?? BrowserProfile.personalID
    }

    /// Add Bookmark only from the normal browser that owns the key window, using its committed web URL.
    private func canAddBookmark() -> Bool {
        guard let bridge, bridge.canMutate, bridge.workspace.library?.isAvailable == true else { return false }
        guard let owner = keyLibraryBrowser(),
              owner.session.isPrivate == false,
              let url = owner.session.committedURL,
              SessionTab.isCommittedWebURL(url) else { return false }
        return true
    }

    private func openLibraryURL(_ url: URL, isPrivate: Bool, origin: BrowserWindowController?) {
        guard let bridge, bridge.canMutate else { return }
        let workspace = isPrivate ? bridge.privateWorkspace : bridge.workspace
        do {
            if let origin, workspace.controllers.contains(where: { $0 === origin }) {
                let created = try workspace.newTab(from: origin)
                created.session.enqueueLoad(url)
                WindowOrdering.makeKeyAndOrderFront(created.window)
                AppActivation.activate()
            } else if isPrivate {
                let created = try workspace.newWindow()
                created.session.enqueueLoad(url)
                WindowOrdering.makeKeyAndOrderFront(created.window)
                AppActivation.activate()
            } else {
                Task { @MainActor in
                    do {
                        let created = try await workspace.newWindowCreatingSpaceIfNeeded()
                        created.session.enqueueLoad(url)
                        WindowOrdering.makeKeyAndOrderFront(created.window)
                        AppActivation.activate()
                    } catch {
                        self.enqueueWorkspaceFailure(error)
                    }
                }
            }
        } catch {
            enqueueWorkspaceFailure(error)
        }
    }

    func supportDirectory() -> Result<URL, Error> {
        guard let directory = StorageLayout.supportDirectory else {
            return .failure(SessionStorageUnavailable())
        }
        return .success(directory)
    }

    private func enqueueWorkspaceFailure(_ error: Error) {
        if let described = error as? TabGroupError, let message = described.errorDescription {
            presentMessage(message)
            return
        }
        if let catalogError = error as? SpaceCatalogError {
            switch catalogError {
            case .tooManyEssentials:
                enqueueAlert(.essentialsFull)
                return
            case .addressTooLong:
                enqueueAlert(.addressTooLong)
                return
            case .sessionTooLarge:
                enqueueAlert(.sessionTooLarge)
                return
            default:
                break
            }
        }
        if isSnapshotCapacity(error) {
            enqueueAlert(.capacity)
            return
        }
        guard let workspaceError = error as? WorkspaceError else {
            let message = error.localizedDescription
            if Self.describesAConcreteFailure(message) {
                presentMessage(message)
            } else {
                enqueueAlert(.command)
            }
            return
        }
        switch workspaceError {
        case .suspended:
            break
        case .capacity:
            enqueueAlert(.capacity)
        case .catalogUnavailable:
            break
        case .profileDeleting:
            presentMessage("That profile is being deleted.")
        case .notEmpty, .invalidSource, .privatePersistence, .crossMode:
            enqueueAlert(.command)
        }
    }

    /// Swift enum errors surface as "The operation couldn't be completed". A WebKit
    /// removal failure has a sentence of its own, and that is the one to show.
    private static func describesAConcreteFailure(_ message: String) -> Bool {
        !message.isEmpty && !message.hasPrefix("The operation couldn")
    }

    /// Save failed and any in-flight quit was cancelled. Surface that failure, then anything held during the flush.
    private func handleSaveFailure(_ error: Error) {
        let kind: AlertKind = isSnapshotCapacity(error) ? .capacity : .save
        replayFailureAlerts(kind)
    }

    /// Library drain failed and quit was cancelled. Same replay as a session save failure, with its own copy.
    private func handleLibraryFailure() {
        replayFailureAlerts(.library)
    }

    private func replayFailureAlerts(_ kind: AlertKind) {
        var batch: [AlertKind] = []
        func append(_ queued: AlertKind) {
            if !batch.contains(queued) {
                batch.append(queued)
            }
        }
        append(kind)
        for queued in alertsRetainedWhileQuitting {
            append(queued)
        }
        alertsRetainedWhileQuitting.removeAll()
        for queued in pendingAlerts {
            append(queued)
        }
        pendingAlerts.removeAll()
        for queued in batch {
            enqueueAlert(queued)
        }
    }

    private func isSnapshotCapacity(_ error: Error) -> Bool {
        if let storeError = error as? SessionStoreError {
            switch storeError {
            case .invalidSnapshot(.tooManyGroups), .invalidSnapshot(.tooManyTabs),
                 .invalidSnapshot2(.tooManyWindows), .invalidSnapshot2(.tooManyTabs), .invalidSnapshot2(.tooManyEssentials):
                return true
            default:
                break
            }
        }
        if let catalogError = error as? SpaceCatalogError {
            switch catalogError {
            case .tooManyWindows, .tooManyTabs, .tooManyEssentials:
                return true
            default:
                break
            }
        }
        return (error as? WorkspaceError) == .capacity
    }

    private func quitFlushBlocksAlerts() -> Bool {
        bridge?.isQuitting == true
    }

    private func retainAlertWhileQuitting(_ kind: AlertKind) {
        if alertsRetainedWhileQuitting.contains(kind) { return }
        alertsRetainedWhileQuitting.append(kind)
    }

    private func enqueueAlert(_ kind: AlertKind) {
        if quitFlushBlocksAlerts() {
            retainAlertWhileQuitting(kind)
            return
        }
        if alertInProgress {
            if currentAlert == kind || pendingAlerts.contains(kind) { return }
            pendingAlerts.append(kind)
            return
        }
        presentAlert(kind)
    }

    private func presentAlert(_ kind: AlertKind) {
        if quitFlushBlocksAlerts() {
            retainAlertWhileQuitting(kind)
            return
        }
        alertInProgress = true
        currentAlert = kind
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch kind {
        case .startup:
            alert.messageText = "Rain could not start"
            alert.informativeText = "Rain could not prepare a place to keep your session, so it did not open a browser window."
            alert.addButton(withTitle: "Quit")
        case .restore:
            alert.messageText = "Your previous session could not be restored"
            alert.informativeText = "Rain kept your previous session as it was. Browsing now is temporary and will not be restored next time."
            alert.addButton(withTitle: "Browse Temporarily")
            alert.addButton(withTitle: "Quit")
        case .save:
            alert.messageText = "Your session could not be saved"
            alert.informativeText = "Rain kept your windows open. If you were quitting, choose Quit again to retry."
            alert.addButton(withTitle: "OK")
        case .library:
            alert.messageText = "Browsing data could not be updated"
            alert.informativeText = "Rain kept your windows open. Check History or Bookmarks and try the failed action again."
            alert.addButton(withTitle: "OK")
        case .capacity:
            alert.messageText = "Too many windows or tabs"
            alert.informativeText = "Rain cannot open or save this many windows, tabs, or pinned tabs. Close some, then try again."
            alert.addButton(withTitle: "OK")
        case .essentialsFull:
            alert.messageText = "Pinned tabs are full"
            alert.informativeText = SpaceCatalog.essentialsFullMessage
            alert.addButton(withTitle: "OK")
        case .addressTooLong:
            alert.messageText = "That address is too long"
            alert.informativeText = SpaceCatalog.addressTooLongMessage
            alert.addButton(withTitle: "OK")
        case .sessionTooLarge:
            alert.messageText = "That address does not fit"
            alert.informativeText = SpaceCatalog.sessionTooLargeMessage
            alert.addButton(withTitle: "OK")
        case .command:
            alert.messageText = "Rain could not complete that command"
            alert.informativeText = "Try the command again."
            alert.addButton(withTitle: "OK")
        }
        let response = alert.runModal()
        // runModal can reenter (Quit starts the async flush, or a failure callback nests). Drop this presentation before either path.
        alertInProgress = false
        currentAlert = nil
        switch kind {
        case .startup:
            NSApp.terminate(nil)
        case .restore:
            if response == .alertFirstButtonReturn {
                bridge?.continueWithoutRestoring()
            } else {
                NSApp.terminate(nil)
            }
        case .save, .library, .capacity, .essentialsFull, .addressTooLong, .sessionTooLarge, .command:
            break
        }
        drainPendingAlerts()
    }

    private func drainPendingAlerts() {
        if quitFlushBlocksAlerts() {
            for kind in pendingAlerts {
                retainAlertWhileQuitting(kind)
            }
            pendingAlerts.removeAll()
            return
        }
        guard !pendingAlerts.isEmpty else { return }
        let next = pendingAlerts.removeFirst()
        presentAlert(next)
    }

    private func installMenus() {
        let main = NSMenu()
        main.addItem(menuItem("Rain", submenu: appMenu()))
        main.addItem(menuItem("File", submenu: fileMenu()))
        main.addItem(menuItem("Edit", submenu: editMenu()))
        main.addItem(menuItem("View", submenu: viewMenu()))
        main.addItem(menuItem("Tab", submenu: makeTabMenu()))
        main.addItem(menuItem("History", submenu: historyMenu()))
        main.addItem(menuItem("Bookmarks", submenu: bookmarksMenu()))
        let spaces = spaceMenu()
        spaceMenuRef = spaces
        main.addItem(menuItem("Session", submenu: spaces))
        let windowItem = menuItem("Window", submenu: windowMenu())
        main.addItem(windowItem)
        ReadingListMenu.install(
            into: main,
            target: self,
            addAction: #selector(addToReadingList(_:)),
            showAction: #selector(showReadingList(_:))
        )
        let help = helpMenu()
        main.addItem(menuItem("Help", submenu: help))
        NSApp.helpMenu = help
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowItem.submenu
        updateDevelopMenu()
        // Checked against the whole menu bar, now that it is installed (`mac-site-shortcuts` D4).
        SiteShortcutMenu.shared.rebuild()
    }

    private func updateDevelopMenu() {
        guard let main = NSApp.mainMenu else { return }
        let existing = main.items.first { $0.identifier?.rawValue == "developMenu" }
        guard BrowserDevelopSettings.shared.showMenu else {
            if let existing { main.removeItem(existing) }
            return
        }
        if existing != nil { return }
        let menu = NSMenu(title: "Develop")
        menu.addItem(targetedItem("Allow Web Inspection", #selector(toggleWebInspection(_:)), ""))
        menu.addItem(item("Reload Page Ignoring Cache", #selector(BrowserWindowController.reloadPageIgnoringCache(_:)), "r", [.option, .shift, .command]))
        let entry = menuItem("Develop", submenu: menu)
        entry.identifier = NSUserInterfaceItemIdentifier("developMenu")
        let index = main.items.firstIndex { $0.submenu === NSApp.windowsMenu } ?? main.items.count
        main.insertItem(entry, at: index)
    }

    @objc func toggleWebInspection(_ sender: Any?) {
        guard bridge?.canMutate != false else { return }
        BrowserDevelopSettings.shared.allowInspection.toggle()
    }

    private func appMenu() -> NSMenu {
        let menu = NSMenu(title: "Rain")
        menu.addItem(withTitle: "About Rain", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        #if RAIN_DIRECT
        if let updater = updateController?.updaterController {
            let item = menu.addItem(withTitle: "Check for Updates…", action: #selector(updater.checkForUpdates(_:)), keyEquivalent: "")
            item.target = updater
        }
        #endif
        menu.addItem(targetedItem("Settings…", #selector(showSettings(_:)), ","))
        menu.addItem(targetedItem("Passwords…", #selector(showPasswordsSettings(_:)), ",", [.command, .option]))
        menu.addItem(targetedItem("Move to Rain…", #selector(showMoveToRain(_:)), ""))
        menu.addItem(.separator())
        let services = NSMenu(title: "Services")
        let servicesItem = menuItem("Services", submenu: services)
        menu.addItem(servicesItem)
        NSApp.servicesMenu = services
        menu.addItem(.separator())
        menu.addItem(item("Hide Rain", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(item("Quit Rain", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    private func fileMenu() -> NSMenu {
        let menu = NSMenu(title: "File")
        menu.addItem(targetedItem("New Window", #selector(makeNewWindow(_:)), "n"))
        menu.addItem(targetedItem("New Private Window", #selector(makeNewPrivateWindow(_:)), "n", [.command, .shift]))
        menu.addItem(targetedItem("New Tab", #selector(makeNewTab(_:)), "t"))
        menu.addItem(targetedItem("Close Tab", #selector(closeSelectedTab(_:)), "w"))
        menu.addItem(targetedItem("Close Unpinned Tabs", #selector(closeUnpinnedTabs(_:)), "k", [.command, .shift]))
        menu.addItem(item("Close Window", #selector(NSWindow.performClose(_:)), "w", [.command, .shift]))
        menu.addItem(targetedItem("Reopen Closed Tab", #selector(reopenClosedTab(_:)), "t", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Open Location", #selector(BrowserWindowController.focusAddress(_:)), "l"))
        menu.addItem(targetedItem("Open File…", #selector(openFile(_:)), "o"))
        menu.addItem(item("Share…", #selector(BrowserWindowController.sharePage(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(targetedItem("Export as PDF…", #selector(exportPagePDF(_:)), ""))
        menu.addItem(targetedItem("Save As…", #selector(savePageAs(_:)), "s", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(targetedItem("Import From Browser…", #selector(importFromBrowser(_:)), ""))
        menu.addItem(targetedItem("Export Bookmarks…", #selector(exportBookmarks(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(targetedItem("Stop All Agents", #selector(stopAllAgents(_:)), ".", [.command, .option, .control]))
        PlaylistMenu.install(into: menu)
        return menu
    }

    private func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(item("Undo", Selector(("undo:")), "z"))
        menu.addItem(item("Redo", Selector(("redo:")), "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Cut", #selector(NSText.cut(_:)), "x"))
        menu.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        menu.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        menu.addItem(targetedItem("Paste and Go", #selector(pasteAndGo(_:)), ""))
        menu.addItem(item("Delete", #selector(NSText.delete(_:)), ""))
        menu.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
        menu.addItem(.separator())
        menu.addItem(findItem("Find…", #selector(findInPage(_:)), "f", .command, "edit.find"))
        menu.addItem(findItem("Find Next", #selector(findNext(_:)), "g", .command, "edit.findNext"))
        menu.addItem(findItem("Find Previous", #selector(findPrevious(_:)), "g", [.command, .shift], "edit.findPrevious"))
        menu.addItem(item("Hide Find Banner", #selector(BrowserWindowController.hideFindBanner(_:)), "f", [.command, .shift]))
        menu.addItem(findItem("Use Selection for Find", #selector(useSelectionForFind(_:)), "e", .command, "edit.useSelection"))
        menu.addItem(.separator())
        // Not named AutoFill: macOS adds its own AutoFill submenu to this menu, whose
        // Passwords… opens Apple's panel, and two with one name hid it.
        let autofill = NSMenu(title: "Rain Passwords")
        autofill.addItem(item("Passwords…", #selector(BrowserWindowController.autofillPasswords(_:)), "a", [.option, .command]))
        autofill.addItem(.separator())
        autofill.addItem(item("Save or Update Password…", #selector(BrowserWindowController.showPasswordPrompt(_:)), ""))
        autofill.addItem(item("Use Strong Password", #selector(BrowserWindowController.useStrongPassword(_:)), ""))
        menu.addItem(menuItem("Rain Passwords", submenu: autofill))
        menu.addItem(menuItem("Spelling and Grammar", submenu: spellingAndGrammarMenu()))
        menu.addItem(menuItem("Substitutions", submenu: substitutionsMenu()))
        menu.addItem(menuItem("Transformations", submenu: transformationsMenu()))
        menu.addItem(menuItem("Speech", submenu: speechMenu()))
        return menu
    }

    /// Standard text commands. No target, so NSTextView and the address field's editor receive them.
    private func spellingAndGrammarMenu() -> NSMenu {
        let menu = NSMenu(title: "Spelling and Grammar")
        menu.addItem(item("Show Spelling and Grammar", #selector(NSTextView.showGuessPanel(_:)), ":"))
        menu.addItem(item("Check Document Now", #selector(NSTextView.checkSpelling(_:)), ";"))
        menu.addItem(.separator())
        menu.addItem(item("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:)), ""))
        menu.addItem(item("Check Grammar With Spelling", #selector(NSTextView.toggleGrammarChecking(_:)), ""))
        menu.addItem(item("Correct Spelling Automatically", #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)), ""))
        return menu
    }

    private func substitutionsMenu() -> NSMenu {
        let menu = NSMenu(title: "Substitutions")
        menu.addItem(item("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(item("Smart Copy/Paste", #selector(NSTextView.toggleSmartInsertDelete(_:)), ""))
        menu.addItem(item("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)), ""))
        menu.addItem(item("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:)), ""))
        menu.addItem(item("Smart Links", #selector(NSTextView.toggleAutomaticLinkDetection(_:)), ""))
        menu.addItem(item("Data Detectors", #selector(NSTextView.toggleAutomaticDataDetection(_:)), ""))
        menu.addItem(item("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:)), ""))
        return menu
    }

    private func transformationsMenu() -> NSMenu {
        let menu = NSMenu(title: "Transformations")
        menu.addItem(item("Make Upper Case", #selector(NSTextView.uppercaseWord(_:)), ""))
        menu.addItem(item("Make Lower Case", #selector(NSTextView.lowercaseWord(_:)), ""))
        menu.addItem(item("Capitalize", #selector(NSTextView.capitalizeWord(_:)), ""))
        return menu
    }

    private func speechMenu() -> NSMenu {
        let menu = NSMenu(title: "Speech")
        menu.addItem(item("Start Speaking", #selector(NSTextView.startSpeaking(_:)), ""))
        menu.addItem(item("Stop Speaking", #selector(NSTextView.stopSpeaking(_:)), ""))
        return menu
    }

    private func viewMenu() -> NSMenu {
        CommandBarFeatures.compact = {
            NSApp.sendAction(#selector(BrowserWindowController.toggleCompactMode(_:)), to: nil, from: nil)
        }
        CommandBarFeatures.split = { NSApp.sendAction(#selector(BrowserWindowController.splitSideBySide(_:)), to: nil, from: nil) }
        CommandBarFeatures.unsplit = { NSApp.sendAction(#selector(BrowserWindowController.unsplit(_:)), to: nil, from: nil) }
        let menu = NSMenu(title: "View")
        menu.delegate = self
        viewMenuRef = menu
        // ⌘S (mac-keyboard keymap default); the browser window takes it before the page.
        let sidebarItem = targetedItem("Hide Sidebar", #selector(toggleSidebar(_:)), "s")
        sidebarItem.identifier = NSUserInterfaceItemIdentifier("view.sidebar")
        sidebarItem.tag = -1
        sidebarMenuItem = sidebarItem
        menu.addItem(sidebarItem)
        menu.addItem(item("Find Session or Tab…", #selector(BrowserWindowController.showSessionsPalette(_:)), "p"))
        menu.addItem(item("Command Palette…", #selector(BrowserWindowController.showCommandPalette(_:)), "p", [.command, .shift]))
        menu.addItem(item("Customize New Tab Page…", #selector(BrowserWindowController.editNewTabPage(_:)), ""))
        let darkMode = NSMenu(title: "Website Dark Mode")
        for mode in BrowserAppearanceSettings.WebsiteDarkMode.allCases {
            let entry = item(mode.displayName, #selector(BrowserWindowController.setWebsiteDarkMode(_:)), "")
            entry.representedObject = mode.rawValue
            darkMode.addItem(entry)
        }
        darkMode.addItem(.separator())
        darkMode.addItem(item("Turn On for This Site", #selector(BrowserWindowController.toggleWebsiteDarkModeForSite(_:)), ""))
        menu.addItem(menuItem("Website Dark Mode", submenu: darkMode))
        let splits = NSMenu(title: "Split")
        splits.addItem(item("Grid", #selector(BrowserWindowController.splitGrid(_:)), "g", [.control, .command]))
        splits.addItem(item("Side by Side", #selector(BrowserWindowController.splitSideBySide(_:)), "v", [.control, .command]))
        splits.addItem(item("Stacked", #selector(BrowserWindowController.splitStacked(_:)), "h", [.control, .command]))
        splits.addItem(item("Unsplit", #selector(BrowserWindowController.unsplit(_:)), "u", [.control, .command]))
        splits.addItem(item("New Pane", #selector(BrowserWindowController.newSplit(_:)), "\r"))
        splits.addItem(item("Balance Panes", #selector(BrowserWindowController.balancePanes(_:)), "=", [.control, .command]))
        splits.addItem(.separator())
        splits.addItem(item("Zoom Pane", #selector(BrowserWindowController.toggleZoomPane(_:)), "\r", [.shift, .command]))
        splits.addItem(item("Float Pane", #selector(BrowserWindowController.floatPane(_:)), ""))
        splits.addItem(.separator())
        splits.addItem(item("Next Pane", #selector(BrowserWindowController.activateNextPane(_:)), "]", [.control, .command]))
        splits.addItem(item("Previous Pane", #selector(BrowserWindowController.activatePreviousPane(_:)), "[", [.control, .command]))
        let arrow = { (key: Int) in String(UnicodeScalar(UInt16(key))!) }
        splits.addItem(item("Focus Pane Left", #selector(BrowserWindowController.focusPaneLeft(_:)), arrow(NSLeftArrowFunctionKey), [.control, .command]))
        splits.addItem(item("Focus Pane Right", #selector(BrowserWindowController.focusPaneRight(_:)), arrow(NSRightArrowFunctionKey), [.control, .command]))
        splits.addItem(item("Focus Pane Up", #selector(BrowserWindowController.focusPaneUp(_:)), arrow(NSUpArrowFunctionKey), [.control, .command]))
        splits.addItem(item("Focus Pane Down", #selector(BrowserWindowController.focusPaneDown(_:)), arrow(NSDownArrowFunctionKey), [.control, .command]))
        SiteShortcutMenu.shared.install(into: splits)
        menu.addItem(menuItem("Split", submenu: splits))
        menu.addItem(item("Compact Mode", #selector(BrowserWindowController.toggleCompactMode(_:)), "s", [.control, .command]))
        menu.addItem(.separator())
        menu.addItem(item("Stop", #selector(BrowserWindowController.stopLoading(_:)), "."))
        menu.addItem(item("Reload Page", #selector(BrowserWindowController.reloadPage(_:)), "r"))
        menu.addItem(.separator())
        menu.addItem(item("Back", #selector(BrowserWindowController.goBack(_:)), "["))
        menu.addItem(item("Forward", #selector(BrowserWindowController.goForward(_:)), "]"))
        menu.addItem(.separator())
        ReaderMenu.shared.install(into: menu)
        menu.addItem(item("Search Tabs", #selector(BrowserWindowController.searchTabs(_:)), "k"))
        menu.addItem(item("Show All Tabs", #selector(BrowserWindowController.showTabs(_:)), "\\", [.command, .shift]))
        menu.addItem(menuItem("Now Playing", submenu: SidebarMediaMenu.makeMenu(target: SidebarMediaMenu.shared)))
        FloatingVideoMenu.shared.install(into: menu)
        menu.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        return menu
    }

    private func makeTabMenu() -> NSMenu {
        let menu = NSMenu(title: "Tab")
        menu.delegate = self
        let pin = targetedItem(TabCommandTitle.pin, #selector(togglePin(_:)), "p", [.command, .control])
        pin.identifier = NSUserInterfaceItemIdentifier("pinTab")
        pin.setAccessibilityIdentifier("pinTab")
        menu.addItem(pin)
        let everywhere = targetedItem(TabCommandTitle.addEssential, #selector(toggleEssential(_:)), "")
        everywhere.identifier = NSUserInterfaceItemIdentifier(TabCommand.addEssential.rawValue)
        menu.addItem(everywhere)
        for (title, command) in [("Reload Tab", TabCommand.reload), ("Duplicate Tab", .duplicate),
                                  ("Copy Link", .copyLink), ("Close Other Tabs", .closeOthers),
                                  ("Close Tabs Below", .closeBelow)] {
            let entry = targetedItem(title, #selector(performSelectedTabCommand(_:)), "")
            entry.representedObject = command.rawValue
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let reset = targetedItem(TabCommandTitle.reset, #selector(resetPinnedAddress(_:)), "")
        reset.identifier = NSUserInterfaceItemIdentifier(TabCommand.reset.rawValue)
        reset.tag = -1
        let replace = targetedItem(TabCommandTitle.replace, #selector(replacePinnedAddress(_:)), "")
        replace.identifier = NSUserInterfaceItemIdentifier(TabCommand.replace.rawValue)
        replace.tag = -1
        menu.addItem(reset)
        menu.addItem(replace)
        menu.addItem(targetedItem("Move Pinned Tab Left", #selector(movePinnedTabLeft(_:)), ""))
        menu.addItem(targetedItem("Move Pinned Tab Right", #selector(movePinnedTabRight(_:)), ""))
        // Tab sleep (mac-tab-sleep D2): the tabs of this session that aren't on screen.
        menu.addItem(item("Sleep Other Tabs", #selector(BrowserWindowController.sleepOtherTabs(_:)), ""))
        menu.addItem(.separator())
        let shields = item("Shields for This Site…", #selector(BrowserWindowController.showShieldsForThisSite(_:)), "")
        shields.identifier = NSUserInterfaceItemIdentifier("shieldsForThisSite")
        menu.addItem(shields)
        pinMenuItem = pin
        essentialMenuItem = everywhere
        tabMenuRef = menu
        menu.addItem(.separator())
        let move = NSMenuItem(title: "Move to Session", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Move to Session")
        submenu.delegate = self
        move.submenu = submenu
        moveToSpaceMenu = submenu
        menu.addItem(move)
        // Folders (mac-sidebar-folders F11): here, so the command palette finds them.
        menu.addItem(.separator())
        menu.addItem(item("New Folder", #selector(BrowserWindowController.newFolderFromMenu(_:)), ""))
        menu.addItem(item("New Folder with This Tab", #selector(BrowserWindowController.newFolderWithTab(_:)), ""))
        let into = NSMenuItem(title: "Move Tab to Folder", action: nil, keyEquivalent: "")
        let folders = NSMenu(title: "Move Tab to Folder")
        folders.delegate = self
        into.submenu = folders
        moveToFolderMenu = folders
        moveToFolderItem = into
        menu.addItem(into)
        menu.addItem(item("Remove Tab from Folder", #selector(BrowserWindowController.removeTabFromFolder(_:)), ""))
        menu.addItem(item("Fold All Folders", #selector(BrowserWindowController.foldAllFolders(_:)), ""))
        menu.addItem(item("Open All Folders", #selector(BrowserWindowController.openAllFolders(_:)), ""))
        return menu
    }

    private func helpMenu() -> NSMenu {
        let menu = NSMenu(title: "Help")
        menu.addItem(targetedItem("Rain Help", #selector(showRainHelp(_:)), ""))
        menu.addItem(targetedItem("Keyboard Shortcuts", #selector(showKeyboardShortcuts(_:)), "/"))
        menu.addItem(.separator())
        menu.addItem(targetedItem("Rain Privacy Policy", #selector(showPrivacyPolicy(_:)), ""))
        return menu
    }

    /// ⌘/: the Keyboard Shortcuts panel over the front browser window (mac-panes), or closes it.
    @objc func showKeyboardShortcuts(_ sender: Any?) {
        if ShortcutsPanelController.shared.isShown { ShortcutsPanelController.shared.close(); return }
        let front = NSApp.orderedWindows.lazy.compactMap { $0.windowController as? BrowserWindowController }.first
        guard let window = front?.window else { return }
        ShortcutsPanelController.shared.show(over: window, menu: NSApp.mainMenu)
    }

    @objc func showRainHelp(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://www.hehe.software/rain/")!)
    }

    @objc func showPrivacyPolicy(_ sender: Any?) {
        NSWorkspace.shared.open(RainConfiguration.privacyPolicyURL)
    }

    @objc func clearHistory(_ sender: Any?) {
        guard let bridge, bridge.canMutate else { return }
        if let owner = libraryTarget() {
            owner.showLibrary(.history)
            WindowOrdering.makeKeyAndOrderFront(owner.window)
            owner.libraryController?.confirmClearHistory()
        } else {
            Task { @MainActor [weak self] in
                do {
                    let owner = try await bridge.workspace.newWindowCreatingSpaceIfNeeded()
                    owner.showLibrary(.history)
                    WindowOrdering.makeKeyAndOrderFront(owner.window)
                    owner.libraryController?.confirmClearHistory()
                } catch { self?.enqueueWorkspaceFailure(error) }
            }
        }
    }

    private func historyMenu() -> NSMenu {
        let menu = NSMenu(title: "History")
        menu.addItem(targetedItem("Show All History", #selector(showHistory(_:)), "y"))
        menu.addItem(targetedItem("Clear History…", #selector(clearHistory(_:)), ""))
        return menu
    }

    private func bookmarksMenu() -> NSMenu {
        let menu = NSMenu(title: "Bookmarks")
        menu.addItem(targetedItem("Add Bookmark…", #selector(addBookmark(_:)), "d"))
        menu.addItem(targetedItem("Show All Bookmarks", #selector(showBookmarks(_:)), "b", [.command, .option]))
        return menu
    }

    private func spaceMenu() -> NSMenu {
        let menu = NSMenu(title: "Session")
        menu.delegate = self
        menu.addItem(targetedItem("New Session", #selector(makeNewSpace(_:)), "n", [.command, .control]))
        menu.addItem(targetedItem("Profiles…", #selector(showProfiles(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(targetedItem("Rename Session", #selector(renameCurrentSpace(_:)), ""))
        menu.addItem(targetedItem("Color and Symbol…", #selector(recolorCurrentSpace(_:)), ""))
        menu.addItem(targetedItem("Sleep Session", #selector(unloadCurrentSpace(_:)), ""))
        menu.addItem(targetedItem("Delete Session", #selector(deleteCurrentSpace(_:)), ""))
        menu.addItem(.separator())
        // Identify As (mac-session-identity): the user agent this session's tabs send.
        let identify = NSMenu(title: "Identify As")
        let rain = targetedItem("Rain", #selector(setSessionIdentity(_:)), "")
        rain.representedObject = "rain"
        identify.addItem(rain)
        identify.addItem(.separator())
        for preset in SessionIdentity.Preset.allCases {
            let entry = targetedItem(preset.title, #selector(setSessionIdentity(_:)), "")
            entry.representedObject = preset.rawValue
            identify.addItem(entry)
        }
        identify.addItem(.separator())
        identify.addItem(targetedItem("Custom…", #selector(setCustomSessionIdentity(_:)), ""))
        let note = NSMenuItem(title: "Changes the User-Agent only", action: nil, keyEquivalent: "")
        note.isEnabled = false
        identify.addItem(note)
        for entry in identify.items { entry.tag = -1 }
        menu.addItem(menuItem("Identify As", submenu: identify))
        menu.addItem(targetedItem("Proxy…", #selector(editProfileProxy(_:)), ""))
        menu.addItem(.separator())
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        menu.addItem(targetedItem("Previous Session", #selector(showPreviousSpace(_:)), left, [.command, .option]))
        menu.addItem(targetedItem("Next Session", #selector(showNextSpace(_:)), right, [.command, .option]))
        menu.addItem(.separator())
        for index in 0..<10 {
            let key = index == 9 ? "0" : "\(index + 1)"
            let item = targetedItem("Session \(index + 1)", #selector(showSpaceAtIndex(_:)), key, .control)
            item.tag = index
            item.identifier = NSUserInterfaceItemIdentifier("space.switch.\(index)")
            menu.addItem(item)
        }
        // Menu items default to tag 0, which is also ⌃1. Anything else stays off that range.
        for item in menu.items where item.action != #selector(showSpaceAtIndex(_:)) {
            item.tag = -1
        }
        return menu
    }

    /// The key browser window's session and its workspace, for Identify As.
    private func identityTarget() -> (BrowserWorkspace, SpaceKey)? {
        guard let workspace = activeWorkspace(), let key = workspace.keyController?.spaceKey else { return nil }
        return (workspace, key)
    }

    @objc func setSessionIdentity(_ sender: NSMenuItem) {
        guard let (workspace, key) = identityTarget(), let raw = sender.representedObject as? String else { return }
        let identity: SessionIdentity = raw == "rain" ? .rain : SessionIdentity.Preset(rawValue: raw).map { .preset($0) } ?? .rain
        workspace.setIdentity(identity, for: key)
    }

    @objc func setCustomSessionIdentity(_ sender: Any?) {
        guard let (workspace, key) = identityTarget(), let window = NSApp.keyWindow else { return }
        let alert = NSAlert()
        alert.messageText = "Custom User-Agent"
        alert.informativeText = "Every tab of this session sends this instead of Rain's own. Pages see it in the User-Agent header and navigator.userAgent only."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.stringValue = workspace.identity(of: key).userAgent ?? ""
        field.placeholderString = "Mozilla/5.0 …"
        alert.accessoryView = field
        alert.addButton(withTitle: "Use")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            guard let identity = SessionIdentity.custom(validating: field.stringValue) else { NSSound.beep(); return }
            workspace.setIdentity(identity, for: key)
        }
    }

    /// Session ▸ Proxy… (mac-proxy): the proxy for every session of this profile.
    @objc func editProfileProxy(_ sender: Any?) {
        guard let workspace = activeWorkspace(), let controller = workspace.keyController, !controller.session.isPrivate,
              let profileID = controller.spaceKey?.profileID, let window = NSApp.keyWindow else { return }
        presentProxySheet(ProfileProxyStore.shared.proxy(for: profileID), error: nil, profileID: profileID,
                          workspace: workspace, window: window)
    }

    /// The proxy sheet; an invalid entry brings it back with what was typed and why.
    private func presentProxySheet(_ current: ProfileProxy, error: String?, profileID: UUID,
                                   workspace: BrowserWorkspace, window: NSWindow) {
        let kind = NSPopUpButton(frame: .zero, pullsDown: false)
        kind.addItems(withTitles: ProfileProxy.Kind.allCases.map(\.title))
        kind.selectItem(at: ProfileProxy.Kind.allCases.firstIndex(of: current.kind) ?? 0)
        let host = NSTextField(string: current.host)
        host.placeholderString = "proxy.example or 127.0.0.1"
        let port = NSTextField(string: current.port > 0 ? String(current.port) : "")
        port.placeholderString = "1080"
        let bypass = NSTextField(string: current.bypass.joined(separator: ", "))
        bypass.placeholderString = "localhost, *.internal"
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Type:"), kind],
            [NSTextField(labelWithString: "Host:"), host],
            [NSTextField(labelWithString: "Port:"), port],
            [NSTextField(labelWithString: "Bypass:"), bypass],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.frame = NSRect(x: 0, y: 0, width: 380, height: 120)
        for field in [host, port, bypass] { field.widthAnchor.constraint(equalToConstant: 280).isActive = true }
        let alert = NSAlert()
        alert.messageText = "Proxy for This Profile"
        alert.informativeText = error ?? "The pages of every session of this profile connect through it. Private windows don't, and neither do the icons Rain fetches for the sidebar."
        alert.accessoryView = grid
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let proxy = ProfileProxy(kind: ProfileProxy.Kind.allCases[max(0, kind.indexOfSelectedItem)],
                                     host: host.stringValue.trimmingCharacters(in: .whitespaces),
                                     port: Int(port.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0,
                                     bypass: bypass.stringValue.split(separator: ",").map { String($0) })
            guard proxy.isValid else {
                NSSound.beep()
                DispatchQueue.main.async { [weak self] in
                    self?.presentProxySheet(proxy, error: "Enter a host without a scheme, path or port, and a port from 1 to 65535.",
                                            profileID: profileID, workspace: workspace, window: window)
                }
                return
            }
            workspace.setProxy(proxy, for: profileID)
        }
    }

    @objc func makeNewSpace(_ sender: Any?) {
        guard let workspace = normalWorkspace(), let controller = workspace.keyController else { return }
        controller.onNewSpace?(controller)
    }

    @objc func showProfiles(_ sender: Any?) {
        guard let workspace = normalWorkspace() else { return }
        if profilesWindow == nil {
            let window = ProfilesWindowController(profiles: workspace.profileList())
            window.deletionSummary = { [weak workspace] id in
                workspace?.profileDeletionDetail(for: id) ?? ""
            }
            window.onCreate = { [weak self] name, symbol, color in
                self?.performProfile { workspace in
                    _ = try await workspace.createProfile(name: name, symbol: symbol, color: color)
                }
            }
            window.onRename = { [weak self] id, name in
                self?.performProfile { try await $0.renameProfile(id: id, to: name) }
            }
            window.onAppearance = { [weak self] id, symbol, color in
                self?.performProfile { try await $0.setProfileMark(id: id, symbol: symbol, color: color) }
            }
            window.onDelete = { [weak self] id in
                self?.performProfile { try await $0.deleteProfile(id: id) }
            }
            profilesWindow = window
        }
        profilesWindow?.setDeletionRunning(workspace.isDeletingAProfile)
        profilesWindow?.replace(workspace.profileList())
        profilesWindow?.showWindow(nil)
    }

    @objc func renameCurrentSpace(_ sender: Any?) {
        normalWorkspace()?.keyController?.beginSpaceRename()
    }

    @objc func recolorCurrentSpace(_ sender: Any?) {
        guard let controller = normalWorkspace()?.keyController else { return }
        controller.onBeginAppearance?(controller)
    }

    @objc func unloadCurrentSpace(_ sender: Any?) {
        guard let controller = normalWorkspace()?.keyController else { return }
        controller.onUnloadSpace?(controller)
    }

    @objc func deleteCurrentSpace(_ sender: Any?) {
        guard let controller = normalWorkspace()?.keyController else { return }
        controller.onDeleteSpace?(controller)
    }

    @objc func showPreviousSpace(_ sender: Any?) {
        guard let workspace = normalWorkspace(), let controller = workspace.keyController else { return }
        do { try workspace.switchSpace(by: -1, from: controller) } catch { enqueueWorkspaceFailure(error) }
    }

    @objc func showNextSpace(_ sender: Any?) {
        guard let workspace = normalWorkspace(), let controller = workspace.keyController else { return }
        do { try workspace.switchSpace(by: 1, from: controller) } catch { enqueueWorkspaceFailure(error) }
    }

    @objc func showSpaceAtIndex(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              let workspace = normalWorkspace(),
              let controller = workspace.keyController else { return }
        do { try workspace.switchToSpace(at: item.tag, from: controller) } catch { enqueueWorkspaceFailure(error) }
    }

    @objc func moveSelectedTabToSpace(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? SpaceMenuToken,
              let workspace = activeWorkspace(),
              let controller = workspace.keyController,
              let id = workspace.movableTabID(in: controller) else { return }
        do { _ = try workspace.moveTab(id, to: token.space) } catch { enqueueWorkspaceFailure(error) }
    }

    private func performProfile(_ work: @escaping (BrowserWorkspace) async throws -> Void) {
        guard let workspace = normalWorkspace() else { return }
        Task { @MainActor in
            do {
                try await work(workspace)
                self.profilesWindow?.replace(workspace.profileList())
            } catch {
                self.enqueueWorkspaceFailure(error)
            }
        }
    }

    private func presentMessage(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .warning
        if let window = NSApp.keyWindow ?? normalWorkspace()?.keyController?.window {
            alert.beginSheetModal(for: window)
        } else if !Self.isRunningTests {
            alert.runModal()
        }
    }

    private func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:)), ""))
        menu.addItem(.separator())
        menu.addItem(targetedItem("Show Previous Tab", #selector(selectPreviousTab(_:)), "\t", [.control, .shift]))
        menu.addItem(targetedItem("Show Next Tab", #selector(selectNextTab(_:)), "\t", [.control]))
        menu.addItem(.separator())
        for index in 0..<9 {
            let item = targetedItem(
                "Select Tab \(index + 1)",
                #selector(selectTabAtIndex(_:)),
                "\(index + 1)"
            )
            item.tag = index
            item.identifier = NSUserInterfaceItemIdentifier("window.selectTab.\(index + 1)")
            menu.addItem(item)
        }
        menu.addItem(.separator())
        DownloadsMenu.install(into: menu, target: self)
        let servers = targetedItem("Local Servers", #selector(showLocalServers(_:)), "")
        servers.identifier = NSUserInterfaceItemIdentifier("window.localServers")
        menu.addItem(servers)
        let activity = targetedItem("Tab Activity", #selector(showTabActivity(_:)), "a", [.control, .command])
        activity.identifier = NSUserInterfaceItemIdentifier("window.tabActivity")
        menu.addItem(activity)
        PlaylistMenu.installWindowItem(into: menu, target: self)
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), ""))
        return menu
    }

    private func menuItem(_ title: String, submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private func item(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }

    private func shellContext() -> ShellMenuRules.Context {
        let normalSuspended = bridge?.workspace.commandsSuspended != false
        let privateSuspended = bridge?.privateWorkspace.commandsSuspended != false
        let suspended = bridge?.canMutate != true || normalSuspended || privateSuspended
        guard let workspace = activeWorkspace(), let controller = workspace.keyController else {
            return ShellMenuRules.Context(suspended: suspended)
        }
        let isPrivate = controller.session.isPrivate
        let key = controller.spaceKey
        let allowed = workspace.allowsShowing(key)
        var canReset = false
        var canReplace = false
        if !isPrivate, let id = controller.closableTabID, let state = workspace.commandState(for: id) {
            canReset = state.canReset
            canReplace = state.canReplace
        }
        return ShellMenuRules.Context(
            hasBrowser: true,
            isPrivate: isPrivate,
            suspended: suspended,
            sidebarCollapsed: controller.sidebarPolicy.isCollapsed,
            canFind: controller.session.webView != nil && controller.session.showingPage,
            canReset: canReset,
            canReplace: canReplace,
            tabCount: controller.spaceTabRows.count,
            canRenameSpace: !isPrivate && allowed && key?.isDefaultSpace == false,
            canMakeSpace: !isPrivate && allowed
        )
    }

    private func findItem(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags,
        _ identifier: String
    ) -> NSMenuItem {
        let item = targetedItem(title, action, key, modifiers)
        item.identifier = NSUserInterfaceItemIdentifier(identifier)
        item.tag = -1
        return item
    }

    private func targetedItem(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = item(title, action, key, modifiers)
        item.target = self
        return item
    }
}

private struct SessionStorageUnavailable: Error {}

#if DEBUG
/// `RAIN_AGENT_DEV_TOKEN` only: allows the dev agent's own session without a panel.
@MainActor
private final class DevAgentConsent: AgentConsentPresenting {
    func ask(_ request: AgentConsentRequest, answer: @escaping @MainActor (AgentConsentAnswer?) -> Void) -> () -> Void {
        DispatchQueue.main.async { answer(AgentConsentAnswer(scope: .ownSession, remember: false)) }
        return {}
    }
}
#endif
