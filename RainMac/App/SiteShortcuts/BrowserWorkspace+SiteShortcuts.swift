// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The tab a site shortcut opened in one session, for the address it had then, and the pane
/// the owner was on.
struct SiteShortcutTab: Equatable {
    var tab: UUID
    var address: URL
    var returnTo: UUID?
}

/// A site shortcut's press (`mac-site-shortcuts` D5): the site joins the
/// current tab's split as the active pane, and a press while it's there hides it again,
/// keeping its tab. A tab is never taken from another split or window.
extension BrowserWorkspace {
    enum SiteShortcutResult: Equatable {
        /// Its tab is a pane beside the current tab, and active.
        case shown(UUID)
        /// Its pane left the split; the tab stays.
        case hidden(UUID)
        /// The current tab can't split (private, pinned, a tile): a new tab.
        case openedInTab(UUID)
        /// Nothing changed: four panes already, or the site's own tab is the current one.
        case refused
    }

    @discardableResult
    func openSiteShortcut(_ shortcut: SiteShortcut, from controller: BrowserWindowController) -> SiteShortcutResult {
        let url = shortcut.address
        guard owns(controller), SessionTab.isCommittedWebURL(url) else { return .refused }
        let current = controller.session.id
        let key = controller.spaceKey
        let tracked = key.flatMap { key in siteShortcutTab(of: shortcut, in: key, besides: controller.currentSplit, current: current) }
        // Already reading the site, in a tab the shortcut didn't open: nothing to show or hide.
        if tracked == nil, shortcut.covers(controller.session.committedURL) { return .refused }
        guard !controller.session.isPrivate, let key, commandState(for: current)?.role == .normal else {
            return openSiteInTab(shortcut, tracked: tracked, from: controller)
        }
        do {
            if let split = controller.currentSplit, let pane = tracked?.tab, split.tabIDs.contains(pane) {
                try requireCommand()
                try refuseDeleting(key)
                let remaining = split.tabIDs.filter { $0 != pane }
                let next: UUID
                if current != pane {
                    next = current
                } else if let back = tracked?.returnTo, remaining.contains(back) {
                    next = back
                } else {
                    next = PaneDirection.allCases.lazy.compactMap { split.neighbors(of: pane, toward: $0).first }.first
                        ?? remaining[0]
                }
                try catalog.remove(tab: pane, fromSplit: split.id)
                try selectTab(next)
                siteShortcutTabs[shortcut.id, default: [:]][key] = SiteShortcutTab(tab: pane, address: url, returnTo: nil)
                scheduleTopologyChange()
                return .hidden(pane)
            }
            guard controller.canAddPane else { return .refused }
            if let tracked, tracked.tab != current, catalog.space(key)?.tabs.contains(where: { $0.id == tracked.tab }) == true,
               catalog.space(key)?.splits.contains(where: { $0.tabIDs.contains(tracked.tab) }) == false {
                try requireCommand()
                try refuseDeleting(key)
                try place(tracked.tab, besides: current, of: controller, in: controller.splitLayoutBounds.size)
                try selectTab(tracked.tab)
                siteShortcutTabs[shortcut.id, default: [:]][key] = SiteShortcutTab(tab: tracked.tab, address: url, returnTo: current)
                return .shown(tracked.tab)
            }
            if tracked?.tab == current { return .refused }
            guard openInPane(.committed(url), from: controller, activatesNewPane: true), controller.session.id != current else {
                return .refused
            }
            siteShortcutTabs[shortcut.id, default: [:]][key] = SiteShortcutTab(tab: controller.session.id, address: url, returnTo: current)
            return .shown(controller.session.id)
        } catch {
            onFailure?(error)
            return .refused
        }
    }

    /// The shortcut's tab in this session: the one it opened, while it's still there and the
    /// shortcut still names the same site (an edited address starts afresh; the old tab stays).
    /// When it remembers none (before its first press, or after a relaunch), a tab already
    /// showing its site counts: a pane of the current split first, else an ordinary tab in no
    /// split, so the site never opens twice (D5).
    /// The tab being read is never adopted: a press while it shows the site beeps instead.
    private func siteShortcutTab(of shortcut: SiteShortcut, in key: SpaceKey, besides split: Session2Split?,
                                 current: UUID) -> SiteShortcutTab? {
        if let remembered = siteShortcutTabs[shortcut.id]?[key] {
            if remembered.address == shortcut.address, tab(remembered.tab, in: key) != nil { return remembered }
            siteShortcutTabs[shortcut.id]?[key] = nil
        }
        guard let space = catalog.space(key) else { return nil }
        let showing = { (id: UUID) in shortcut.covers(self.tab(id, in: key)?.session.committedURL) }
        guard !showing(current) else { return nil }
        let found = split?.tabIDs.first(where: showing)
            ?? space.tabs.map(\.id).first { id in showing(id) && !space.splits.contains { $0.tabIDs.contains(id) } }
        guard let found else { return nil }
        let adopted = SiteShortcutTab(tab: found, address: shortcut.address, returnTo: nil)
        siteShortcutTabs[shortcut.id, default: [:]][key] = adopted
        return adopted
    }

    /// Where the current tab can't split (a private window, a pinned row, a tile): the
    /// shortcut's own ordinary tab when it has one, else the site in a new tab. A private
    /// window's tab is remembered in memory while that window's session lasts.
    private func openSiteInTab(_ shortcut: SiteShortcut, tracked: SiteShortcutTab?,
                               from controller: BrowserWindowController) -> SiteShortcutResult {
        let current = controller.session.id
        if let tracked, tracked.tab != current, let key = controller.spaceKey,
           catalog.space(key)?.tabs.contains(where: { $0.id == tracked.tab }) == true {
            do { try selectTab(tracked.tab) } catch { onFailure?(error); return .refused }
            return .openedInTab(tracked.tab)
        }
        if tracked?.tab == current { return .refused }
        openLinkInNewTab(shortcut.address, from: controller)
        guard controller.session.id != current else { return .refused }
        if let key = controller.spaceKey {
            siteShortcutTabs[shortcut.id, default: [:]][key] = SiteShortcutTab(tab: controller.session.id, address: shortcut.address, returnTo: nil)
        }
        return .openedInTab(controller.session.id)
    }
}
