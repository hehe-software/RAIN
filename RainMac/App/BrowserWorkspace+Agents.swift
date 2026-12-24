// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit

/// The workspace half of the agent bridge (mac-agent-bridge D5, D7): an agent's own session
/// and its tabs, made and closed without any window changing what it shows.
extension BrowserWorkspace {
    static let agentSessionSymbol = "bolt.fill"
    static let agentSessionColor = "gray"
    /// A page nobody has mounted still lays out at this size.
    static let agentViewport = NSSize(width: 1280, height: 800)

    enum AgentWorkspaceError: Error, Equatable {
        case unavailable
        case profileMissing
        case tabLimit
        case notFound
    }

    /// The registration's session: the remembered one if the catalog still holds it, or a new
    /// named session made the way an import adds one, with no window shown or changed.
    func agentSession(label: String, profileID: UUID, groupID: UUID?) async throws -> (key: SpaceKey, groupID: UUID) {
        try requireCommand()
        guard mode == .normal, let library else { throw AgentWorkspaceError.unavailable }
        guard catalog.profile(id: profileID) != nil else { throw AgentWorkspaceError.profileMissing }
        if let groupID {
            let key = SpaceKey.persisted(.named(profileID: profileID, groupID: groupID))
            if catalog.space(key) != nil { return (key, groupID) }
        }
        try refuseDeleting(.persisted(.default(profileID: profileID)))
        let taken = Set(catalog.orderedSpaces().filter { $0.profileID == profileID }.map { $0.name.lowercased() })
        var name = label
        var suffix = 2
        while taken.contains(name.lowercased()) {
            name = "\(label) \(suffix)"
            suffix += 1
        }
        let group = try await library.createSpace(
            name: name, profileID: profileID, symbol: Self.agentSessionSymbol, color: Self.agentSessionColor
        )
        try requireCommand()
        let appearance = SpaceAppearance(groupID: group.id, symbol: Self.agentSessionSymbol, color: Self.agentSessionColor)
        do {
            try catalog.insertNamedSpace(group, appearance: appearance)
        } catch {
            await library.deleteCreatedSpace(id: group.id, profileID: profileID)
            throw error
        }
        syncAll()
        scheduleTopologyChange()
        return (.persisted(.named(profileID: profileID, groupID: group.id)), group.id)
    }

    func isInAgentSession(_ tabID: UUID) -> Bool {
        guard !agentGroupIDs.isEmpty, case let .persisted(.named(_, groupID))? = spaceKey(containing: tabID) else { return false }
        return agentGroupIDs.contains(groupID)
    }

    /// Whether a window shows the tab: the owner is looking at it, so an agent may read it
    /// but not change it (mac-agent-bridge D7).
    func agentTabIsShown(_ tab: BrowserTab) -> Bool {
        if let window = tab.session.webView?.window, !AgentStage.shared.isStage(window) { return true }
        return controllers.contains { $0.session.id == tab.id }
    }

    /// A tab whose runtime was built for the other role is put to sleep, unless a window
    /// shows it; its next load builds the right one.
    func rebuildForRole(_ session: BrowserSession) {
        guard let runtime = session.runtime, runtime.agentConfigured != session.agentHeld,
              session.webView?.window == nil || AgentStage.shared.isStage(session.webView?.window),
              !controllers.contains(where: { $0.session.id == session.id }) else { return }
        if AgentStage.shared.isStage(session.webView?.window) { session.webView?.removeFromSuperview() }
        session.unload(resumingAt: session.webView?.url ?? session.committedURL)
    }

    /// A removed agent's session becomes the owner's: its tabs get the owner's wiring.
    func releaseAgentSession(groupID: UUID, profileID: UUID) {
        let key = SpaceKey.persisted(.named(profileID: profileID, groupID: groupID))
        for tab in agentTabs(in: key) {
            bind(tab.session)
            rebuildForRole(tab.session)
        }
    }

    /// A loaded tab whose runtime was built for the owner (before a relaunch made it the
    /// agent's, or loaded by the owner) is rebuilt as an agent's tab at the same address.
    func agentRebuild(_ tab: BrowserTab) {
        guard tab.isLoaded, tab.session.runtime?.agentConfigured == false, !agentTabIsShown(tab) else { return }
        tab.session.unload(resumingAt: tab.session.webView?.url ?? tab.session.committedURL)
        agentWake(tab)
    }

    /// The tabs of an agent's session, in order: pinned rows first, as the sidebar shows them.
    func agentTabs(in key: SpaceKey) -> [BrowserTab] {
        guard let space = catalog.space(key) else { return [] }
        return space.pinnedTabs + space.tabs
    }

    /// Opens `url` in the agent's session without selecting it, and loads it at once.
    @discardableResult
    func agentOpenTab(_ url: URL, in key: SpaceKey, limit: Int, after sourceID: UUID? = nil) throws -> BrowserTab {
        try requireCommand()
        guard catalog.space(key) != nil else { throw AgentWorkspaceError.notFound }
        guard agentTabs(in: key).count < limit else { throw AgentWorkspaceError.tabLimit }
        let tab = try catalog.newTab(in: key, url: url, after: sourceID, selects: false)
        tab.session.agentHeld = true
        bindAgent(tab.session)
        tab.session.activate()
        sizeAgentView(tab.session)
        syncAll()
        scheduleTopologyChange()
        return tab
    }

    /// Wakes a sleeping tab of the agent's own session, as an agent tab.
    func agentWake(_ tab: BrowserTab) {
        guard !tab.isLoaded else { return }
        tab.session.agentHeld = true
        bindAgent(tab.session)
        tab.session.activate()
        sizeAgentView(tab.session)
    }

    /// Closes one of the agent's tabs. A window showing it moves on as Close Tab does.
    func agentCloseTab(_ id: UUID) throws {
        try requireCommand()
        if let view = spaceKey(containing: id).flatMap({ key in agentTabs(in: key).first { $0.id == id } })?.session.webView,
           AgentStage.shared.isStage(view.window) {
            view.removeFromSuperview()
        }
        var affected: [(BrowserWindowController, SpaceKey)] = []
        for controller in controllers where controller.session.id == id {
            if let key = controller.spaceKey { affected.append((controller, key)) }
        }
        guard catalog.removeImported(tabIDs: [id]) == 1 else { throw AgentWorkspaceError.notFound }
        library?.forgetSession(id)
        for (controller, key) in affected {
            try? presentSelection(on: controller, spaceKey: key, closedID: id, wasEssential: false)
        }
        syncAll()
        scheduleTopologyChange()
    }

    // MARK: The owner's tabs (mac-agent-bridge D23)

    /// The owner's sessions of a profile that an agent with "my tabs" may reach, in sidebar
    /// order: never an agent's session, a private one, one being deleted, or another profile's.
    func agentOwnerSpaces(profileID: UUID) -> [SpaceState] {
        guard mode == .normal, let profile = catalog.profile(id: profileID) else { return [] }
        return profile.allSpaces.filter { space in
            if case let .persisted(.named(_, groupID)) = space.key, agentGroupIDs.contains(groupID) { return false }
            return !space.isPrivate && !deletingSpaces.contains(space.key) && allowsShowing(space.key)
        }
    }

    /// The profile's essentials, which belong to no session.
    func agentOwnerEssentials(profileID: UUID) -> [BrowserTab] {
        guard mode == .normal else { return [] }
        return catalog.profile(id: profileID)?.essentials ?? []
    }

    /// An owner's tab an agent may reach by its id: in one of those sessions, or an essential,
    /// with a web address.
    func agentOwnerTab(_ id: UUID, profileID: UUID) -> BrowserTab? {
        let tabs = agentOwnerSpaces(profileID: profileID).flatMap { $0.pinnedTabs + $0.tabs } + agentOwnerEssentials(profileID: profileID)
        guard let tab = tabs.first(where: { $0.id == id }), Self.agentReachable(tab) else { return nil }
        return tab
    }

    /// Only web pages: never Rain's own pages, a blank tab or another scheme (D9).
    static func agentReachable(_ tab: BrowserTab) -> Bool {
        let address = tab.session.webView?.url ?? tab.session.committedURL ?? tab.session.restoreURL
        guard let scheme = address?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// An owner's tab loaded in the background but never shown has a web view of no size,
    /// where nothing lays out. It gets the size the owner's page area would give it; the card
    /// sizes it again when the owner shows it. A view in a window is never touched.
    func agentSizeOwnerView(_ tab: BrowserTab) {
        guard let view = tab.session.webView, view.superview == nil, view.window == nil,
              view.frame.width < 1 || view.frame.height < 1 else { return }
        let area = (mostRecentController ?? controllers.first)?.splitLayoutBounds.size ?? .zero
        view.frame = NSRect(origin: .zero, size: area.width >= 320 && area.height >= 200 ? area : Self.agentViewport)
    }

    /// Whether a window shows this session.
    func agentSpaceIsShown(_ key: SpaceKey) -> Bool { controller(showing: key) != nil }

    /// An agent's new tab in one of the owner's sessions (D27): asleep, not selected, at the
    /// end, with the owner's wiring. Nothing is shown or loaded until the owner opens it.
    @discardableResult
    func agentOpenOwnerTab(_ url: URL, in key: SpaceKey) throws -> BrowserTab {
        try requireCommand()
        try refuseDeleting(key)
        guard catalog.space(key) != nil else { throw AgentWorkspaceError.notFound }
        let tab = try catalog.newTab(in: key, url: url, selects: false)
        bind(tab.session)
        syncAll()
        scheduleTopologyChange()
        return tab
    }

    /// A session an agent made for the owner (D27), the way an import adds one: named, its
    /// tabs asleep, no window shown or changed.
    func agentCreateOwnerSession(name: String, urls: [URL], profileID: UUID) async throws -> SpaceKey {
        try requireCommand()
        guard mode == .normal, let library else { throw AgentWorkspaceError.unavailable }
        guard catalog.profile(id: profileID) != nil else { throw AgentWorkspaceError.profileMissing }
        try refuseDeleting(.persisted(.default(profileID: profileID)))
        let taken = Set(catalog.orderedSpaces().filter { $0.profileID == profileID }.map { $0.name.lowercased() })
        var unique = name
        var suffix = 2
        while taken.contains(unique.lowercased()) {
            unique = "\(name) \(suffix)"
            suffix += 1
        }
        let group = try await library.createSpace(
            name: unique, profileID: profileID, symbol: SpacePalette.defaultSymbol, color: SpacePalette.defaultColor
        )
        try requireCommand()
        let key = SpaceKey.persisted(.named(profileID: profileID, groupID: group.id))
        do {
            try catalog.insertNamedSpace(group, appearance: SpaceAppearance(
                groupID: group.id, symbol: SpacePalette.defaultSymbol, color: SpacePalette.defaultColor
            ))
            for url in urls {
                let tab = try catalog.newTab(in: key, url: url, selects: false)
                bind(tab.session)
            }
        } catch {
            catalog.removeNamedSpace(groupID: group.id, profileID: profileID)
            await library.deleteCreatedSpace(id: group.id, profileID: profileID)
            throw error
        }
        syncAll()
        scheduleTopologyChange()
        return key
    }

    /// Where Open Beside put a handed tab.
    enum HandOverPlacement: String {
        /// A pane beside the owner's current tab.
        case split
        /// The selected tab of the owner's session: the window had no room for a pane.
        case tab
        /// A new window: no window showed a session of the tab's profile.
        case window
    }

    /// Open Beside (mac-agent-bridge D20), only ever from the owner's click: the agent's tab
    /// moves, live (the same session and web view, never reloaded), into the owner's
    /// session in the front window of its profile, and becomes the active pane beside the
    /// owner's tab there. From here on it is the owner's tab. Throws only before anything
    /// moved: `notFound` when the tab is gone, anything else for a later try.
    @discardableResult
    func openHandedTab(_ id: UUID) throws -> HandOverPlacement {
        try requireCommand()
        guard mode == .normal, isInAgentSession(id), let sourceKey = spaceKey(containing: id),
              let tab = agentTabs(in: sourceKey).first(where: { $0.id == id }),
              let profileID = sourceKey.profileID else { throw AgentWorkspaceError.notFound }
        try refuseDeleting(sourceKey)
        let isOwners = { [unowned self] (key: SpaceKey) -> Bool in
            guard !key.isPrivate, key.profileID == profileID, !self.deletingSpaces.contains(key), self.allowsShowing(key) else { return false }
            if case let .persisted(.named(_, groupID)) = key, self.agentGroupIDs.contains(groupID) { return false }
            return true
        }
        let candidates = controllers.filter { $0.spaceKey.map(isOwners) ?? false }
        let target = NSApp.orderedWindows.lazy.compactMap { window in candidates.first { $0.window === window } }.first
            ?? candidates.first { $0 === mostRecentController } ?? candidates.first
        let destination: SpaceKey
        if let key = target?.spaceKey {
            destination = key
        } else {
            guard let profile = catalog.profile(id: profileID),
                  let unshown = profile.allSpaces.first(where: { isOwners($0.key) && catalog.windowShowing($0.key) == nil })
            else { throw AgentWorkspaceError.unavailable }
            destination = unshown.key
        }
        try refuseDeleting(destination)

        let session = tab.session
        session.answerAgentDialog(accept: false, text: nil)
        if let view = session.webView { AgentStage.shared.unpark(view) }
        // Same profile, so the catalog keeps the session (and its live page) as it moves.
        try catalog.moveTab(id, to: destination)
        guard let moved = catalog.space(destination), (moved.tabs + moved.pinnedTabs).contains(where: { $0.session === session }) else {
            throw AgentWorkspaceError.notFound
        }
        if let source = self.controller(showing: sourceKey) {
            try? presentSelection(on: source, spaceKey: sourceKey, closedID: id, wasEssential: false)
            sync(source)
        }
        // The owner's wiring and history now; never `rebuildForRole`, which would reload it.
        bind(session)
        session.beginHistoryRecording()
        session.runtime?.handToOwner()

        // Moved: from here on nothing throws, and the hand-over counts as opened.
        var shownIn: BrowserWindowController?
        var placement = HandOverPlacement.tab
        if let target {
            let origin = target.session.id
            if target.canAddPane, self.tab(origin, in: destination) != nil,
               (try? place(id, besides: origin, of: target, in: target.splitLayoutBounds.size)) != nil {
                placement = .split
            }
            try? selectTab(id)
            shownIn = target
        } else {
            try? catalog.selectTab(id, in: destination)
            shownIn = try? openWindow(showing: destination, tab: tab)
            if shownIn != nil { placement = .window }
        }
        scheduleTopologyChange()
        if let shownIn {
            sync(shownIn)
            AppActivation.activate()
            WindowOrdering.makeKeyAndOrderFront(shownIn.window)
        }
        return placement
    }

    /// An agent's wiring: no history, popups become unselected agent tabs in the same
    /// session, nothing opens a window or moves one forward.
    func bindAgent(_ session: BrowserSession) {
        session.enableTabInspection()
        applyIdentity(to: session)
        armProgressReporting(for: session)
        session.suspendHistoryRecording()
        session.onInteractionStateChange = { [weak self] in self?.scheduleTopologyChange() }
        session.onCommittedURLChange = { [weak self, weak session] _ in
            guard let self, let session else { return }
            self.refresh(session.id)
            self.scheduleTopologyChange()
        }
        session.onPopup = { [weak self, weak session] url in
            guard let self, let session else { return }
            self.openAgentPopup(url, from: session)
        }
        session.onScriptPopup = { [weak self, weak session] url, configuration in
            guard let self, let session else { return nil }
            return self.openAgentScriptPopup(url, configuration: configuration, from: session)
        }
        session.onCloseScriptPopup = { [weak self, weak session] in
            guard let self, let session else { return }
            try? self.agentCloseTab(session.id)
        }
        session.pinnedNavigationSite = nil
        session.onOpenOffSite = nil
        session.onHistoryCommit = nil
        session.onHistoryTitle = nil
    }

    private func sizeAgentView(_ session: BrowserSession) {
        guard let view = session.webView, view.superview == nil else { return }
        view.frame = NSRect(origin: .zero, size: Self.agentViewport)
    }

    private func openAgentPopup(_ url: URL, from source: BrowserSession) {
        guard !commandsSuspended, let key = spaceKey(containing: source.id) else { return }
        guard BrowserSession.isWebContent(url) else {
            source.noteAgentEvent("external_blocked: \(url.scheme ?? "")")
            return
        }
        do {
            try agentOpenTab(url, in: key, limit: agentTabLimit, after: source.id)
            source.noteAgentEvent("popup_opened")
        } catch {
            source.noteAgentEvent("popup_blocked")
        }
    }

    private func openAgentScriptPopup(_ url: URL, configuration: WKWebViewConfiguration,
                                      from source: BrowserSession) -> WKWebView? {
        guard !commandsSuspended, let key = spaceKey(containing: source.id),
              let context = catalog.browsingContext(for: key),
              configuration.websiteDataStore === context.websiteDataStore,
              agentTabs(in: key).count < agentTabLimit
        else {
            source.noteAgentEvent("popup_blocked")
            return nil
        }
        let popup = BrowserSession(browsingContext: context, rulesLoader: source.runtime?.rulesLoader)
        popup.agentHeld = true
        let view = popup.adoptPopup(configuration: configuration, opener: source.id, url: url)
        do {
            try catalog.insertExistingTab(popup, after: source.id, in: key, selects: false)
        } catch {
            popup.close()
            source.noteAgentEvent("popup_blocked")
            return nil
        }
        source.trackScriptPopup(popup)
        bindAgent(popup)
        sizeAgentView(popup)
        source.noteAgentEvent("popup_opened")
        syncAll()
        scheduleTopologyChange()
        return view
    }
}
