// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// The Settings window (`mac-settings-redesign`): a stock split view with a sidebar of pages,
/// a toolbar with Back, Forward and "…", and one SwiftUI page at a time. Every setting keeps
/// its action here, so the pages and the hosted flow tests drive the same entry points.
/// Closing this window does not close browser windows or cancel a clear.
@MainActor
final class BrowserSettingsWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate,
    NSMenuDelegate, NSMenuItemValidation {
    static let defaultSize = NSSize(width: 820, height: 600)
    static let minimumSize = NSSize(width: 720, height: 480)

    private let passwords = PasswordsViewModel()
    private let defaultBrowser: DefaultBrowserService
    private let websiteData: WebsiteDataController
    private let canInteract: () -> Bool
    private let clearWebsiteData: () throws -> Task<Void, Never>
    private let appearanceSettings: BrowserAppearanceSettings
    private let openShortcutSettings: () -> Void
    private let agents: AgentBridge?
    private let agentProfiles: () -> [(id: UUID, name: String)]
    /// Panel state. Internal, like the History panel's `state`, so hosted flow
    /// tests read the same values the controls bind to.
    let state: SettingsPanelState
    /// The page, Back and Forward, and the row a search result opened (D3).
    let navigation: SettingsNavigation
    /// The Shortcuts page's list and filter (D7).
    let shortcuts = SettingsShortcutsModel()
    private(set) var sidebar: SettingsSidebarController!
    private var backForward: NSToolbarItemGroup?
    private var moreItem: NSMenuToolbarItem?

    init(
        websiteData: WebsiteDataController,
        canInteract: @escaping () -> Bool,
        clearWebsiteData: (() throws -> Task<Void, Never>)? = nil,
        appearanceSettings: BrowserAppearanceSettings = .shared,
        openShortcutSettings: (() -> Void)? = nil,
        defaultBrowser: DefaultBrowserService? = nil,
        agents: AgentBridge? = nil,
        agentProfiles: @escaping () -> [(id: UUID, name: String)] = { [] }
    ) {
        self.agents = agents
        self.agentProfiles = agentProfiles
        self.defaultBrowser = defaultBrowser ?? .live
        self.websiteData = websiteData
        self.canInteract = canInteract
        self.clearWebsiteData = clearWebsiteData ?? { try websiteData.beginClear() }
        self.appearanceSettings = appearanceSettings
        self.openShortcutSettings = openShortcutSettings ?? {
            NSWorkspace.shared.open(BrowserSettingsWindowController.shortcutSettingsURL)
        }
        self.state = SettingsPanelState(
            engine: SearchEngine.current,
            askWhereToSave: DownloadSettings.askWhereToSave,
            appearance: appearanceSettings.appearance,
            sidebarSide: appearanceSettings.sidebarSide,
            motion: appearanceSettings.motion,
            newTabStyle: appearanceSettings.newTabStyle
        )
        self.navigation = SettingsNavigation(pages: SettingsPage.allCases.filter { $0 != .agents || agents != nil })
        let window = SettingsWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        // Mac settings windows title themselves with the page. The stable identifier keeps
        // `windows["Settings"]` lookups working for accessibility tooling and UI tests.
        window.identifier = NSUserInterfaceItemIdentifier("Settings")
        window.setAccessibilityIdentifier("Settings")
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = Self.minimumSize
        super.init(window: window)
        window.delegate = self
        passwords.attach(to: window)
        refreshDefaultBrowser()
        // A sheet (Clear Website Data, the folder panel, a Passwords sheet) holds the page.
        navigation.isLocked = { [weak window] in window?.attachedSheet != nil }
        navigation.didChangePage = { [weak self] in self?.pageDidChange() }
        window.contentViewController = makeSplit()
        window.setContentSize(Self.defaultSize)
        let toolbar = NSToolbar(identifier: "RainSettings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.initialFirstResponder = sidebar.table
        // A window built in code: AppKit keeps the Tab loop (field, list, page) as views come and go.
        window.autorecalculatesKeyViewLoop = true
        window.onFind = { [weak self] in self?.focusSearch() }
        window.center()
        pageDidChange()
        loadDownloadFolderName()
    }

    private func makeSplit() -> NSSplitViewController {
        let sidebar = SettingsSidebarController(
            navigation: navigation,
            isAvailable: { [weak self] entry in self?.navigation.pages.contains(entry.page) ?? false },
            openResult: { [weak self] result in self?.open(result) }
        )
        self.sidebar = sidebar
        let context = SettingsPageContext(
            state: state,
            callbacks: makeCallbacks(),
            appearanceSettings: appearanceSettings,
            canInteract: canInteract,
            websiteData: websiteData,
            passwords: passwords,
            agents: agents,
            agentProfiles: agentProfiles,
            shortcuts: shortcuts
        )
        let detail = NSHostingController(rootView: SettingsDetailView(navigation: navigation, context: context))
        // The window owns its size and toolbar; the page only fills what it's given.
        detail.sizingOptions = []
        detail.sceneBridgingOptions = []
        let split = NSSplitViewController()
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        // System Settings' sidebar width on macOS 26, measured at the same scale.
        sidebarItem.minimumThickness = 217
        sidebarItem.maximumThickness = 280
        sidebarItem.canCollapse = false
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 440
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(detailItem)
        return split
    }

    private func makeCallbacks() -> SettingsCallbacks {
        SettingsCallbacks(
            onSelect: { [weak self] engine in self?.select(engine) },
            onAskWhereToSave: { [weak self] ask in self?.setAskWhereToSave(ask) },
            onUseDownloadsFolder: { [weak self] in self?.useDownloadsFolder() },
            onChooseDownloadFolder: { [weak self] in self?.chooseDownloadFolder() },
            onClear: { [weak self] in self?.confirmClear() },
            onSelectAppearance: { [weak self] appearance in self?.setAppearance(appearance) },
            onSelectSidebarSide: { [weak self] side in self?.setSidebarSide(side) },
            onSelectMotion: { [weak self] motion in self?.setMotion(motion) },
            onSelectNewTabStyle: { [weak self] style in self?.setNewTabStyle(style) },
            onOpenShortcutSettings: { [weak self] in self?.openShortcutSettings() },
            onMakeDefault: { [weak self] in self?.makeDefaultBrowser() }
        )
    }

    /// The loaded `SettingsWindow`, for the ⌘F hook.
    private var settingsWindow: SettingsWindow? { window as? SettingsWindow }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BrowserSettingsWindowController is created in code")
    }

    // MARK: Navigation (D3)

    /// Shows a page as a click in the sidebar does: Back returns to the one you left.
    func select(page: SettingsPage) {
        if sidebar.isSearching { sidebar.clearSearch() }
        navigation.show(page)
    }

    func selectPasswordsPane() { select(page: .passwords) }

    func selectAgentsPane() { select(page: .agents) }

    /// Opens a search result. A shortcut's row may be filtered out, so the filter clears first.
    func open(_ result: SettingsSearchResult) {
        if result.isShortcut, !shortcuts.filter.isEmpty, !navigation.isLocked() { shortcuts.filter = "" }
        navigation.open(result)
    }

    /// View ▸ Back (⌘[) and the toolbar's Back. The menu item is nil-targeted, so while Settings
    /// is key it reaches here and never a browser window.
    @objc func goBack(_ sender: Any?) { navigation.goBack() }

    /// View ▸ Forward (⌘]) and the toolbar's Forward.
    @objc func goForward(_ sender: Any?) { navigation.goForward() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(goBack(_:)): navigation.canGoBack && !navigation.isLocked()
        case #selector(goForward(_:)): navigation.canGoForward && !navigation.isLocked()
        default: true
        }
    }

    /// ⌘F: the sidebar's search field.
    func focusSearch() {
        window?.makeFirstResponder(sidebar.searchField)
    }

    /// After every page change, before SwiftUI draws the page: the title, Back and Forward,
    /// the sidebar's selection, the "…" item, and a fresh Shortcuts list.
    private func pageDidChange() {
        let page = navigation.page
        window?.title = page.title
        if page == .shortcuts {
            shortcuts.filter = ""
            shortcuts.reload()
        }
        if page != .passwords, passwords.isUnlocked { passwords.lock() }
        sidebar?.syncSelection()
        refreshToolbar()
    }

    private func refreshToolbar() {
        if let backForward, backForward.subitems.count == 2 {
            backForward.subitems[0].isEnabled = navigation.canGoBack
            backForward.subitems[1].isEnabled = navigation.canGoForward
        }
        moreItem?.isHidden = moreActions().isEmpty
    }

    func windowWillClose(_ notification: Notification) {
        navigation.clearHistory()
        shortcuts.sites.discardDrafts()
        refreshToolbar()
    }

    // MARK: Toolbar

    private static let backForwardID = NSToolbarItem.Identifier("settings.backForward")
    private static let moreID = NSToolbarItem.Identifier("settings.more")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, Self.backForwardID, .flexibleSpace, Self.moreID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Self.backForwardID:
            let images = [("chevron.left", "Back"), ("chevron.right", "Forward")].compactMap {
                NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1)
            }
            let group = NSToolbarItemGroup(itemIdentifier: identifier, images: images, selectionMode: .momentary,
                                           labels: ["Back", "Forward"], target: self, action: #selector(backForwardClicked(_:)))
            group.isNavigational = true
            group.autovalidates = false
            group.label = "Back/Forward"
            for (item, tip) in zip(group.subitems, ["Back (⌘[)", "Forward (⌘])"]) {
                item.autovalidates = false
                item.toolTip = tip
            }
            backForward = group
            refreshToolbar()
            return group
        case Self.moreID:
            let item = NSMenuToolbarItem(itemIdentifier: identifier)
            let symbol: String
            if #available(macOS 26.0, *) { symbol = "ellipsis" } else { symbol = "ellipsis.circle" }
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "More")
            item.label = "More"
            item.toolTip = "More"
            item.showsIndicator = false
            let menu = NSMenu(title: "More")
            menu.delegate = self
            item.menu = menu
            moreItem = item
            refreshToolbar()
            return item
        default:
            return nil
        }
    }

    @objc private func backForwardClicked(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { goBack(sender) } else { goForward(sender) }
    }

    // MARK: The "…" menu (D6)

    /// The current page's own actions, sharing their controls' gating.
    private func moreActions() -> [(title: String, enabled: Bool, run: () -> Void)] {
        switch navigation.page {
        case .general:
            guard !state.isDefaultBrowser else { return [] }
            return [("Make Default…", !state.settingDefaultBrowser, { [weak self] in self?.makeDefaultBrowser() })]
        case .downloads:
            return [("Choose Folder…", true, { [weak self] in self?.chooseDownloadFolder() })]
        case .passwords:
            var actions: [(title: String, enabled: Bool, run: () -> Void)] = [
                (SettingsEntry.moveToRain.title, true, { NotificationCenter.default.post(name: .rainShowMoveToRain, object: nil) }),
            ]
            if passwords.isUnlocked {
                actions.append(("Lock Passwords", true, { [weak self] in self?.passwords.lock() }))
            }
            return actions
        case .privacy:
            return [(SettingsEntry.clearWebsiteData.title, !websiteData.isClearing, { [weak self] in self?.confirmClear() })]
        case .shortcuts:
            return [(SettingsEntry.keyboardSettings.title, true, { [weak self] in self?.openShortcutSettings() })]
        case .appearance, .tabs, .agents, .developer:
            return []
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for action in moreActions() {
            let item = ClosureMenuItem(title: action.title, run: action.run)
            item.isEnabled = action.enabled
            menu.addItem(item)
        }
        menu.autoenablesItems = false
    }

    /// The "…" menu's titles as they are now; tests read them.
    var moreMenuTitles: [String]? {
        moreItem?.isHidden == false ? moreActions().map(\.title) : nil
    }

    /// Runs the "…" menu's item with this title, as choosing it does; tests drive it.
    func performMoreAction(_ title: String) {
        moreActions().first { $0.title == title && $0.enabled }?.run()
    }

    // MARK: Settings

    /// The folder name is a security-scoped bookmark. Resolve it off the main thread, without
    /// mounting a volume or showing a prompt, so opening Settings does not stall.
    private func loadDownloadFolderName() {
        let bookmark = DownloadSettings.folderBookmark
        Task { @MainActor [weak self] in
            let name = await Task.detached(priority: .userInitiated) {
                DownloadFolder.displayName(bookmark: bookmark)
            }.value
            guard let self, DownloadSettings.folderBookmark == bookmark else { return }
            guard self.state.downloadFolderName != name else { return }
            self.state.downloadFolderName = name
        }
    }

    func refreshDefaultBrowser() {
        state.isDefaultBrowser = defaultBrowser.isDefault()
        refreshToolbar()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshDefaultBrowser()
    }

    func makeDefaultBrowser() {
        guard canInteract(), !state.settingDefaultBrowser else { return }
        state.settingDefaultBrowser = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.state.settingDefaultBrowser = false
                self.refreshDefaultBrowser()
            }
            do {
                try await self.defaultBrowser.makeDefault()
            } catch {
                let alert = NSAlert()
                alert.messageText = "Rain isn’t your default browser yet."
                // The system's own error text says nothing useful here; say where the choice is.
                alert.informativeText = "You can choose Rain in System Settings ▸ Desktop & Dock ▸ Default web browser."
                // A sheet stays with the page that raised it (D3); from another page, a plain alert.
                if let window = self.window, window.isVisible, self.navigation.page == .general, window.attachedSheet == nil {
                    alert.beginSheetModal(for: window, completionHandler: nil)
                } else {
                    alert.runModal()
                }
            }
        }
    }

    override func showWindow(_ sender: Any?) {
        // A reopen keeps the page; the Shortcuts list is read again as it shows (D7). ⌘, on a
        // window already open leaves the list, its filter and its scroll alone.
        if navigation.page == .shortcuts, window?.isVisible != true {
            shortcuts.filter = ""
            shortcuts.reload()
        }
        refreshDefaultBrowser()
        state.engine = SearchEngine.current
        state.askWhereToSave = DownloadSettings.askWhereToSave
        loadDownloadFolderName()
        state.appearance = appearanceSettings.appearance
        state.sidebarSide = appearanceSettings.sidebarSide
        state.motion = appearanceSettings.motion
        state.newTabStyle = appearanceSettings.newTabStyle
        state.revision += 1
        super.showWindow(sender)
    }

    /// The Search engine picker's action. Internal so hosted flow tests drive
    /// the same entry point the control uses.
    func select(_ engine: SearchEngine) {
        guard canInteract() else {
            state.engine = SearchEngine.current
            state.revision += 1
            return
        }
        SearchEngine.current = engine
        state.engine = engine
    }

    /// The "Ask where to save each file" toggle's action. Internal for the same reason.
    func setAskWhereToSave(_ ask: Bool) {
        guard canInteract() else {
            state.askWhereToSave = DownloadSettings.askWhereToSave
            state.revision += 1
            return
        }
        DownloadSettings.askWhereToSave = ask
        state.askWhereToSave = ask
    }

    /// The Folder popup's Downloads item. Clears a saved folder so files use ~/Downloads.
    func useDownloadsFolder() {
        guard canInteract() else {
            loadDownloadFolderName()
            state.revision += 1
            return
        }
        DownloadSettings.folderBookmark = nil
        state.downloadFolderName = nil
        DownloadCoordinator.shared.refreshFolderNotice()
    }

    /// The Folder popup's Other… item. A directory panel stores a security-scoped bookmark.
    func chooseDownloadFolder() {
        guard canInteract(), let window else {
            state.revision += 1
            return
        }
        state.revision += 1
        let panel = NSOpenPanel()
        panel.title = "Downloads Folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url else {
                self.state.revision += 1
                return
            }
            self.useDownloadFolder(url)
        }
    }

    private func useDownloadFolder(_ url: URL) {
        if DownloadFolder.sameDirectory(url, DownloadFolder.defaultDirectory()) {
            DownloadSettings.folderBookmark = nil
            state.downloadFolderName = nil
        } else if let data = DownloadFolder.bookmarkData(for: url) {
            DownloadSettings.folderBookmark = data
            state.downloadFolderName = url.lastPathComponent
        } else if let window {
            state.revision += 1
            let alert = NSAlert()
            alert.messageText = "That folder couldn't be used."
            alert.beginSheetModal(for: window)
            return
        }
        state.revision += 1
        DownloadCoordinator.shared.refreshFolderNotice()
    }

    /// The Appearance picker's action. Applying the chosen appearance to the app
    /// happens in the model's setter. Internal so hosted flow tests drive the same
    /// entry point the control uses.
    func setAppearance(_ appearance: BrowserAppearanceSettings.Appearance) {
        guard canInteract() else {
            state.appearance = appearanceSettings.appearance
            state.revision += 1
            return
        }
        appearanceSettings.appearance = appearance
        state.appearance = appearanceSettings.appearance
    }

    /// The Sidebar side picker's action. Only persists and notifies; the window
    /// layout observes `BrowserAppearanceSettings.didChange`. Internal so hosted
    /// flow tests drive the same entry point the control uses.
    func setSidebarSide(_ side: BrowserAppearanceSettings.SidebarSide) {
        guard canInteract() else {
            state.sidebarSide = appearanceSettings.sidebarSide
            state.revision += 1
            return
        }
        appearanceSettings.sidebarSide = side
        state.sidebarSide = appearanceSettings.sidebarSide
    }

    /// The New Tab picker's action: app-wide at once (`mac-card-chrome`).
    func setNewTabStyle(_ style: BrowserAppearanceSettings.NewTabStyle) {
        guard canInteract() else {
            state.newTabStyle = appearanceSettings.newTabStyle
            state.revision += 1
            return
        }
        appearanceSettings.newTabStyle = style
        state.newTabStyle = appearanceSettings.newTabStyle
    }

    /// The Motion picker's action, shared with the hosted settings flow.
    func setMotion(_ motion: BrowserAppearanceSettings.MotionPreference) {
        guard canInteract() else {
            state.motion = appearanceSettings.motion
            state.revision += 1
            return
        }
        appearanceSettings.motion = motion
        state.motion = appearanceSettings.motion
    }

    private var canAdmitClear: Bool {
        canInteract() && !websiteData.isSuspended && !websiteData.isClearing
    }

    /// The "Clear Website Data…" button's action. Internal for the hosted flow tests.
    func confirmClear() {
        guard !state.confirmingClear, window?.attachedSheet == nil else { return }
        guard let window else { return }
        guard canAdmitClear else {
            if !websiteData.isClearing {
                state.notice = Self.clearDenied
            }
            return
        }
        state.confirmingClear = true
        let alert = NSAlert()
        alert.messageText = "Clear website data?"
        alert.informativeText = "This removes all website data from normal browsing, including cookies and website storage. You may be signed out of sites. Open pages can create new data. History, bookmarks, and private windows are kept."
        alert.alertStyle = .warning
        // Cancel is the first button so Return and Escape dismiss. Clear stays an explicit click.
        alert.addButton(withTitle: "Cancel")
        let clearButton = alert.addButton(withTitle: "Clear Website Data")
        clearButton.hasDestructiveAction = true
        clearButton.keyEquivalent = ""
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.state.confirmingClear = false
                guard response == .alertSecondButtonReturn else { return }
                guard self.canAdmitClear else {
                    if !self.websiteData.isClearing {
                        self.state.notice = Self.clearDenied
                    }
                    return
                }
                let ticket: Task<Void, Never>
                let failedRevision = self.websiteData.failedRevision
                do {
                    ticket = try self.clearWebsiteData()
                } catch {
                    self.state.notice = Self.clearDenied
                    return
                }
                Task { @MainActor [weak self] in
                    await ticket.value
                    guard let self else { return }
                    self.state.notice = self.websiteData.failedRevision == failedRevision ? Self.cleared : Self.clearDenied
                }
            }
        }
    }

    private static let clearDenied = "Website data could not be cleared."
    private static let cleared = "Website data cleared. Open pages may create new data."

    /// Public System Settings deep link to the Keyboard pane; the notice text
    /// directs the user onward to Keyboard Shortcuts > Mission Control.
    static let shortcutSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
}

/// The Settings window: ⌘F goes to Search Settings before the menu's Find…, which targets a
/// browser window.
final class SettingsWindow: NSWindow {
    var onFind: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if flags == .command, Self.isFindKey(event) {
            onFind?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// F by character on a Latin layout, by the F key's position on any other.
    private static func isFindKey(_ event: NSEvent) -> Bool {
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1, scalar.isASCII {
            return key == "f"
        }
        return event.keyCode == 3
    }
}

/// A menu item that runs a closure: the "…" menu's actions.
private final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(perform(_:)), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("ClosureMenuItem is created in code") }

    @objc private func perform(_ sender: Any?) { run() }
}

@MainActor
@Observable
final class SettingsPanelState {
    var isDefaultBrowser = false
    var settingDefaultBrowser = false
    var defaultBrowserLabel: String {
        isDefaultBrowser ? "Rain is your default browser." : "Rain is not your default browser."
    }
    var engine: SearchEngine
    var askWhereToSave: Bool
    /// Last path component of a custom downloads folder. Nil selects Downloads.
    var downloadFolderName: String?
    var appearance: BrowserAppearanceSettings.Appearance
    var sidebarSide: BrowserAppearanceSettings.SidebarSide
    var motion: BrowserAppearanceSettings.MotionPreference
    var newTabStyle: BrowserAppearanceSettings.NewTabStyle
    /// Bumped when a rejected selection must not remain visible in the picker.
    var revision = 0
    var confirmingClear = false
    /// Outcome from the last finished or refused clear. Hidden while a clear is still running.
    var notice: String?

    init(engine: SearchEngine, askWhereToSave: Bool, appearance: BrowserAppearanceSettings.Appearance,
         sidebarSide: BrowserAppearanceSettings.SidebarSide, motion: BrowserAppearanceSettings.MotionPreference,
         newTabStyle: BrowserAppearanceSettings.NewTabStyle = .addressField) {
        self.engine = engine
        self.askWhereToSave = askWhereToSave
        self.appearance = appearance
        self.sidebarSide = sidebarSide
        self.motion = motion
        self.newTabStyle = newTabStyle
    }
}

/// The pane actions, one hop to the controller so each pane keeps simple values.
struct SettingsCallbacks {
    var onSelect: (SearchEngine) -> Void
    var onAskWhereToSave: (Bool) -> Void
    var onUseDownloadsFolder: () -> Void
    var onChooseDownloadFolder: () -> Void
    var onClear: () -> Void
    var onSelectAppearance: (BrowserAppearanceSettings.Appearance) -> Void
    var onSelectSidebarSide: (BrowserAppearanceSettings.SidebarSide) -> Void
    var onSelectMotion: (BrowserAppearanceSettings.MotionPreference) -> Void
    var onSelectNewTabStyle: (BrowserAppearanceSettings.NewTabStyle) -> Void = { _ in }
    var onOpenShortcutSettings: () -> Void
    var onMakeDefault: () -> Void = {}
}

