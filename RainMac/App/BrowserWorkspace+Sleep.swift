// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Tab sleep (mac-tab-sleep): a sleeping tab's web view is closed and its title, address,
/// history and scroll position are kept; selecting it loads the page again.
extension BrowserWorkspace {
    /// The page a tab is on, for its site: the web view's address when it's a web page
    /// (a failed or blank load isn't), else the address the tab last committed.
    static func sleepSiteURL(of session: BrowserSession) -> URL? {
        if let current = session.webView?.url, SessionTab.isCommittedWebURL(current) { return current }
        return session.committedURL
    }

    /// Tabs on screen in any window: each window's front tab and the panes of its split, and
    /// every tab whose video floats (mac-floating-videos), so no sleep path picks one.
    var tabsOnScreen: Set<UUID> {
        var shown = Set<UUID>()
        for controller in controllers {
            shown.insert(controller.session.id)
            if let split = controller.currentSplit { shown.formUnion(split.tabIDs) }
        }
        for entry in FloatingVideos.shared.entries {
            if let session = entry.session, sessionForTabID(session.id) === session { shown.insert(session.id) }
        }
        return shown
    }

    /// Every awake tab and tile of this workspace.
    var awakeTabs: [BrowserTab] {
        var tabs: [BrowserTab] = []
        for profile in catalog.profiles {
            tabs += profile.essentials
            for space in profile.allSpaces { tabs += space.pinnedTabs + space.tabs }
        }
        for space in catalog.privateSpaces.values { tabs += space.pinnedTabs + space.tabs }
        return tabs.filter(\.isLoaded)
    }

    /// Awake, off screen and resumable: Sleep Tab is on (D2). A private tab keeps no history
    /// or scroll position when its page closes, and a page with no web address to come back
    /// to (an opened HTML document, a first load that failed) would wake blank, so neither
    /// sleeps.
    func canSleep(_ id: UUID) -> Bool {
        guard let session = sessionForTabID(id), session.runtime != nil, !tabsOnScreen.contains(id) else { return false }
        return Self.resumes(session, pinnedURL: tab(id)?.pinnedURL)
    }

    static func resumes(_ session: BrowserSession, pinnedURL: URL?) -> Bool {
        !session.isPrivate && session.openHTMLDocument == nil && (sleepSiteURL(of: session) ?? pinnedURL) != nil
    }

    /// The tab or tile with `id`, wherever it is.
    private func tab(_ id: UUID) -> BrowserTab? {
        for profile in catalog.profiles {
            if let essential = profile.essentials.first(where: { $0.id == id }) { return essential }
        }
        return spaceKey(containing: id).flatMap { tab(id, in: $0) }
    }

    /// Puts tabs to sleep, in the order given, by hand or by the sleeper. Tabs on screen,
    /// asleep already or with nothing to resume are left as they are. Returns the ones that
    /// went to sleep.
    @discardableResult
    func sleepTabs(_ ids: some Sequence<UUID>, cause: TabSleepCause = .byHand) -> [UUID] {
        guard !commandsSuspended else { return [] }
        let awake = Dictionary(awakeTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = tabsOnScreen
        var slept: [UUID] = []
        for id in ids where !slept.contains(id) && !shown.contains(id) {
            guard let tab = awake[id], Self.resumes(tab.session, pinnedURL: tab.pinnedURL) else { continue }
            let session = tab.session
            session.unload(resumingAt: Self.sleepSiteURL(of: session) ?? tab.pinnedURL)
            session.noteSlept(TabSleepRecord(at: tabSleeper?.currentTime() ?? Date(), cause: cause))
            slept.append(tab.id)
        }
        guard !slept.isEmpty else { return [] }
        syncAll()
        scheduleTopologyChange()
        return slept
    }

    /// Sleep Other Tabs: every awake tab of the window's session that isn't on screen.
    @discardableResult
    func sleepOtherTabs(in controller: BrowserWindowController) throws -> [UUID] {
        try requireCommand()
        guard owns(controller), let key = controller.spaceKey, let space = catalog.space(key) else {
            throw WorkspaceError.invalidSource
        }
        return sleepTabs((space.pinnedTabs + space.tabs).map(\.id))
    }

    /// Whether the window's session has an awake tab off screen, for Sleep Other Tabs.
    func hasOtherAwakeTabs(in controller: BrowserWindowController) -> Bool {
        guard let key = controller.spaceKey, let space = catalog.space(key) else { return false }
        let shown = tabsOnScreen
        return (space.pinnedTabs + space.tabs).contains { $0.isLoaded && !shown.contains($0.id) }
    }
}
