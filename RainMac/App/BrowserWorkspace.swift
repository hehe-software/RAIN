// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import OSLog
import RaindropImport
import RaindropModels
import WebKit

enum WorkspaceError: Error, Equatable, Sendable {
    case suspended
    case capacity
    case notEmpty
    case invalidSource
    case privatePersistence
    /// A command-bar space row would leave private browsing, or enter it from a normal window.
    case crossMode
    /// The profile catalog could not be read. The session file must stay as it was.
    case catalogUnavailable
    /// The profile is being deleted. Creating, activating, switching, and moving are refused.
    case profileDeleting
}

/// Owns one browsing mode's windows. Each window shows one space. Private windows
/// are ephemeral spaces and are never written into the session file.
@MainActor
final class BrowserWorkspace {
    let mode: BrowsingMode
    private(set) var controllers: [BrowserWindowController] = []
    /// Puts tabs off screen to sleep by themselves (mac-tab-sleep D3). Not started in the
    /// test host, whose tests replace it with one on their own clock and settings.
    var tabSleeper: TabSleeper?
    /// Changes Tab Activity watches beyond what sessions report themselves (mac-tab-activity D7).
    let activityFeed = TabActivityFeed()
    /// Quit and launch write this. A profile deletion holds suspension separately and clears only its own hold.
    private var externalSuspension = false
    /// Non-nil while this workspace is inside `deleteProfile`, or while its peer is.
    private var deletionHold: DeletionLease?
    private weak var commandPeer: BrowserWorkspace?
    var commandsSuspended: Bool {
        get { externalSuspension || deletionHold != nil }
        set {
            externalSuspension = newValue
            applyInteractionFreeze()
        }
    }
    /// Ordered normal history. Private workspaces keep this nil and never capture page metadata.
    let library: BrowserLibraryController?
    var onTopologyChange: (() -> Void)?
    /// The window's displayed space was replaced. Fired synchronously from `show(space:in:)`,
    /// including when that window stays key. Library panels follow this, not only key changes.
    var onDisplayedSpaceChange: ((BrowserWindowController) -> Void)?
    var onFailure: ((Error) -> Void)?
    /// Profiles window progress. The deletion defer is the only caller that passes false for its own run.
    var onProfileDeletionActivity: ((Bool) -> Void)?
    /// Replaces the library's prefetched catalog. Tests use it to restore two named spaces.
    let spaceLibraryOverride: (any SpaceLibraryCatalog)?

    /// Nil after `shutdownForDataStoreRemoval`, so a factory that captured web views
    /// cannot keep them alive once the sessions and windows are gone.
    private var sessionFactory: (@MainActor (UUID, URL?) -> BrowserSession)?
    private let sidebarWidths: SidebarWidthStore
    /// Identify As per session (mac-session-identity).
    let identities: SessionIdentityStore
    private var idlePrivateContext: BrowsingContext
    /// Personal's store, the first time something asks for this workspace's normal context.
    /// A workspace that only shows another profile never opens Personal's store.
    private var normalContextStorage: BrowsingContext?
    private(set) var catalog: SpaceCatalog
    /// The agents' own sessions (mac-agent-bridge D5). A tab in one of them is an agent's tab
    /// wherever it came from: restored after a relaunch, opened by the owner, or dragged in.
    var agentGroupIDs: Set<UUID> = []
    /// The tab each site shortcut opened, per session, in memory (`mac-site-shortcuts` D5).
    var siteShortcutTabs: [UUID: [SpaceKey: SiteShortcutTab]] = [:]
    /// Tabs an agent's session may hold, popups included.
    var agentTabLimit = AgentBridge.maximumTabsPerAgent
    private var registeredKey: BrowserWindowController?
    /// Sessions whose `progress` feed is armed; weak, so closed sessions drop out.
    private var progressArmed = NSHashTable<BrowserSession>.weakObjects()
    #if DEBUG
    /// Set when this workspace is observing test-host ordering. Cleared in `deinit`.
    private var observesTestHostOrdering = false
    #endif
    private var closedRecords: [ClosedRecord] = []
    private var restoring = false
    private var capturing = false
    private var tearingDown = false
    private var topologyQueued = false
    private var topologyDeferred = false
    private var callbackGeneration = 0
    /// Last snapshot handed to `onTopologyChange`, or the document restored on launch.
    /// Compared so a clamped restore does not look like a user edit.
    private var lastNotified: SessionSnapshot2
    /// The one profile deletion this workspace is running. A second request is refused before it snapshots.
    private(set) var deletingSpaces: Set<SpaceKey> = []
    private var activeDeletion: DeletionLease?
    /// True only while this deletion moves its own windows, so that step is not frozen by the suspension it holds.
    private var deletionIsApplying = false
    /// Test seam. Nil runs the production removal retry. A throw restores the profile's sessions.
    var websiteDataRemoval: (@MainActor (UUID) async throws -> Void)?
    private var storeRemovals: [UUID: Task<Void, Never>] = [:]
    /// Test seam for the writable check before the store is removed. Nil asks the library.
    var profileWritableValidation: (@MainActor () async throws -> Void)?
    /// Test seam for the row delete. Nil deletes the profile's rows in one transaction.
    var profileRowDeletion: (@MainActor (UUID) async throws -> Void)?
    private static let deletionLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "profileDeletion")

    /// Identity of one deletion. The operation's defer clears this hold and no other.
    private final class DeletionLease {
        let profileID: UUID
        init(profileID: UUID) { self.profileID = profileID }
    }

    private struct ClosedRecord {
        var space: SpaceKey
        var entry: ClosedTabEntry
        /// The batch it closed with (`mac-tab-selection` D6): Restore consumes these, so ⇧⌘T
        /// never brings a restored tab back twice.
        var batch: UUID? = nil
    }
    /// The last tabs closed together that can still come back whole: kept until the next close
    /// replaces them, a privacy purge, or (in a private window) its toast leaving. A toast that
    /// offers a batch no longer kept leaves with it.
    private(set) var lastClosedBatch: ClosedTabBatch? {
        didSet {
            guard let old = oldValue, old.id != lastClosedBatch?.id else { return }
            controllers.forEach { $0.closedBatchGone(old.id) }
        }
    }

    private struct PreservedWindow {
        var windowID: UUID
        var space: SpaceKey
        var selectedEssentialID: UUID?
    }

    init(
        mode: BrowsingMode = .normal,
        library: BrowserLibraryController? = nil,
        sessionFactory: (@MainActor (UUID, URL?) -> BrowserSession)? = nil,
        spaceLibrary: (any SpaceLibraryCatalog)? = nil,
        sidebarWidths: SidebarWidthStore = .app
    ) {
        self.mode = mode
        self.library = library
        self.sessionFactory = sessionFactory
        self.spaceLibraryOverride = spaceLibrary
        self.sidebarWidths = sidebarWidths
        self.identities = SessionIdentityStore(defaults: sidebarWidths.defaults)
        self.idlePrivateContext = BrowsingContext(mode: .privateBrowsing)
        let initial = spaceLibrary ?? library?.spaceLibrary ?? LibrarySpaceCatalog.personalOnly
        self.catalog = SpaceCatalog(library: initial, sessionFactory: Self.adopt(legacy: sessionFactory, mode: mode))
        self.lastNotified = Self.emptyDocument()
        let sleeper = TabSleeper(workspace: self)
        tabSleeper = sleeper
        if !TestHostIsolation.isXCTestHost { sleeper.start() }
        #if DEBUG
        if AppActivation.isSuppressed {
            observesTestHostOrdering = true
            TestHostKeyWindow.addObserver(self) { [weak self] window in
                self?.noteTestHostOrderedFront(window)
            }
        }
        #endif
    }

    #if DEBUG
    deinit {
        if observesTestHostOrdering {
            TestHostKeyWindow.removeObserver(self)
        }
    }
    #endif

    /// The store sessions in this mode share. Private epochs replace it when the last private window closes.
    var browsingContext: BrowsingContext {
        if mode == .privateBrowsing {
            return catalog.privateEpoch ?? idlePrivateContext
        }
        return normalContext
    }

    private var normalContext: BrowsingContext {
        if let normalContextStorage { return normalContextStorage }
        let created = BrowsingContext(mode: .normal)
        normalContextStorage = created
        return created
    }

    var keyController: BrowserWindowController? {
        if let registeredKey, registeredKey.window?.isKeyWindow == true,
           controllers.contains(where: { $0 === registeredKey }) {
            return registeredKey
        }
        // The command bar is a child panel and becomes key. Menu actions still belong to its browser.
        if let owner = BrowserImportPrivacy.owningController(from: NSApp.keyWindow),
           controllers.contains(where: { $0 === owner }) {
            return owner
        }
        // AppKit never marks a window key while the XCTest host stays inactive.
        // The stand-in may be the command-bar panel; its parent browser is the controller.
        #if DEBUG
        if AppActivation.isSuppressed, !NSApp.isActive,
           let owner = BrowserImportPrivacy.owningController(from: TestHostKeyWindow.current),
           controllers.contains(where: { $0 === owner }) {
            return owner
        }
        #endif
        return nil
    }

    /// The key window, or the last browser window that was key. Settings can be key while this is still the origin.
    var mostRecentController: BrowserWindowController? {
        if let keyController { return keyController }
        guard let registeredKey, controllers.contains(where: { $0 === registeredKey }) else { return nil }
        return registeredKey
    }

    /// True when this workspace's library failed to read profiles or spaces. An override catalog is confirmed data.
    var holdsSessionForCatalog: Bool {
        guard spaceLibraryOverride == nil, let library else { return false }
        return !library.isSpaceCatalogReady
    }

    var canReopenClosedTab: Bool {
        guard mode != .privateBrowsing, !commandsSuspended, !closedRecords.isEmpty || lastClosedBatch != nil else { return false }
        return true
    }

    func newWindow(externalOpen: ExternalBrowserOpen? = nil) throws -> BrowserWindowController {
        try requireCommand()
        if mode == .privateBrowsing {
            let space = catalog.makePrivateSpace()
            do {
                return try openFreshWindow(on: space.key)
            } catch {
                catalog.abandonPrivateSpace(space.key)
                throw error
            }
        }
        let space = try nextUnshownSpace()
        return try openFreshWindow(on: space, externalOpen: externalOpen)
    }

    /// New Window. An unshown space of the active profile opens as `newWindow()` does. When every
    /// space of that profile is already shown, the next "Space N" is created there and opened.
    func newWindowCreatingSpaceIfNeeded() async throws -> BrowserWindowController {
        do {
            return try newWindow()
        } catch WorkspaceError.capacity where mode == .normal {
            return try await createAndOpenSpace()
        }
    }

    func newTab(from controller: BrowserWindowController) throws -> BrowserWindowController {
        guard owns(controller), let space = controller.spaceKey else { throw WorkspaceError.invalidSource }
        try requireCommand()
        try refuseDeleting(space)
        let tab = try catalog.newTab(in: space, url: nil)
        bind(tab.session)
        retireDisplaySession(of: controller)
        // Mount the runtime once; mounting the empty session first schedules a
        // second SwiftUI/WebKit pass immediately after the first presentation.
        try catalog.activateTab(tab.id)
        controller.rebind(tab.session, showsCatalogTab: true)
        sync(controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        controller.presentEmptyCommandBar()
        scheduleTopologyChange()
        return controller
    }


    /// All creation paths terminate here; the catalog owns membership and fractions.
    /// `activating` names the pane that ends up active (the overview's drop and Split View,
    /// `mac-tab-overview`); without it the current tab stays active when it is in the split,
    /// otherwise the first.
    func split(in controller: BrowserWindowController, layout: Session2Split.Layout, tabs: [UUID]? = nil,
               activating: UUID? = nil) throws {
        try requireCommand()
        guard owns(controller), !controller.session.isPrivate, let key = controller.spaceKey else { throw WorkspaceError.invalidSource }
        try refuseDeleting(key)
        if tabs == nil, let current = controller.currentSplit {
            try catalog.setLayout(layout, of: current.id)
        } else {
            let created: Session2Split
            if let tabs {
                guard controller.canSplitTabs(tabs) else { throw WorkspaceError.invalidSource }
                created = try catalog.split(tabs: tabs, layout: layout)
            } else {
                guard controller.canSplitTabs([controller.session.id]) else { throw WorkspaceError.invalidSource }
                created = try catalog.splitWithNext(tab: controller.session.id, layout: layout)
            }
            for id in created.tabIDs {
                if let tab = tab(id, in: key) { bind(tab.session); try catalog.activateTab(id) }
            }
        }
        // A context selection can omit the active tab. Show the newly created group.
        if let tabs, let activating, tabs.contains(activating) { try selectTab(activating) }
        else if let tabs, !tabs.contains(controller.session.id), let first = tabs.first { try selectTab(first) }
        sync(controller)
        scheduleTopologyChange()
    }

    /// A sidebar tab dropped on the page (`mac-sidebar-drag-split` D4): the page under the pointer
    /// splits in two and the dropped tab becomes the active page. A tab from another split of
    /// the session leaves it in the same commit.
    func dropTab(_ tab: UUID, on zone: SplitDropZone, in controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), !controller.session.isPrivate, let key = controller.spaceKey,
              zone.pane == controller.session.id || controller.currentSplit?.tabIDs.contains(zone.pane) == true
        else { throw WorkspaceError.invalidSource }
        try refuseDeleting(key)
        let stored = try catalog.drop(tab: tab, on: zone)
        // Stored: the drop happened. What follows can't undo it, so a failure there is reported
        // and the window still shows the new split.
        do {
            for id in stored.tabIDs {
                if let entry = self.tab(id, in: key) { bind(entry.session); try catalog.activateTab(id) }
            }
            try selectTab(tab)
        } catch {
            onFailure?(error)
        }
        sync(controller)
        scheduleTopologyChange()
    }

    /// A link's Open in Split: a new pane beside an unsplit tab; the link's tab stays active.
    func openInSplit(_ url: URL?, from controller: BrowserWindowController) {
        guard controller.canCreateSplit else { return }
        openInPane(url.map { .committed($0) }, from: controller, activatesNewPane: false)
    }

    enum PaneContent {
        /// A committed web URL (a link, a suggestion row), loaded as is.
        case committed(URL)
        /// A typed address, submitted like Return so credential URLs and download trust
        /// stay on the typed-address path, with how it counts (`mac-address-suggestions` D2).
        case typed(URL, visit: BrowserLibraryStore.HistoryVisitContext?)
    }

    /// New Pane (⌘Return) and the address field's ⌘Return (mac-panes D1): a new tab joins the
    /// active tab's split, or splits with it, in the layout that fits the page area. The new
    /// pane becomes active; an empty one raises its address field.
    @discardableResult
    func openInPane(_ content: PaneContent?, from controller: BrowserWindowController, activatesNewPane: Bool = true) -> Bool {
        if case let .committed(url) = content, !SessionTab.isCommittedWebURL(url) { return false }
        guard owns(controller), controller.canAddPane else { return false }
        var inserted: UUID?
        do {
            try requireCommand()
            guard let key = controller.spaceKey else { throw WorkspaceError.invalidSource }
            try refuseDeleting(key)
            let origin = controller.session.id
            let area = controller.splitLayoutBounds.size
            var url: URL?
            if case let .committed(committed) = content { url = committed }
            let created = try catalog.newTab(in: key, url: url)
            inserted = created.id
            bind(created.session)
            try place(created.id, besides: origin, of: controller, in: area)
            guard activatesNewPane else {
                try catalog.selectTab(origin, in: key)
                try catalog.activateTab(created.id)
                sync(controller)
                scheduleTopologyChange()
                return true
            }
            try selectTab(created.id)
            if case let .typed(address, visit) = content {
                controller.session.addressText = address.absoluteString
                submitAddress(on: controller, visit: visit)
            } else if content == nil {
                controller.presentEmptyCommandBar()
            }
            return true
        } catch {
            if let inserted, let key = controller.spaceKey {
                try? catalog.closeTab(inserted)
                _ = catalog.popClosedTab(in: key)
            }
            onFailure?(error)
            return false
        }
    }

    /// Adds `tab` to the split `origin` is in, or splits the two, in the layout that fits the
    /// page area (`bestFit`). Every pane gets an equal share, as adding to a split always has.
    func place(_ tab: UUID, besides origin: UUID, of controller: BrowserWindowController, in area: CGSize) throws {
        if let current = controller.currentSplit {
            try catalog.add(tab: tab, toSplit: current.id)
            let fit = Session2Split.bestFit(paneCount: current.tabIDs.count + 1, current: current.layout, in: area)
            if fit != current.layout { try catalog.setLayout(fit, of: current.id) }
        } else {
            _ = try catalog.split(tabs: [origin, tab], layout: Session2Split.bestFit(paneCount: 2, current: nil, in: area))
        }
    }

    /// Float Pane (mac-pane-controls D4): the active pane's tab leaves its split and a
    /// neighbouring pane becomes active. Returns the floated tab's session for the window
    /// to float; the tab stays in the space as an ordinary tab.
    func floatPane(from controller: BrowserWindowController) -> BrowserSession? {
        guard owns(controller), let split = controller.currentSplit, !controller.session.isPrivate else { return nil }
        let floated = controller.session
        guard split.tabIDs.contains(floated.id),
              let next = PaneDirection.allCases.lazy.compactMap({ split.neighbors(of: floated.id, toward: $0).first }).first
                ?? split.tabIDs.first(where: { $0 != floated.id }) else { return nil }
        do {
            try requireCommand()
            try catalog.remove(tab: floated.id, fromSplit: split.id)
            try selectTab(next)
            scheduleTopologyChange()
            return floated
        } catch {
            onFailure?(error)
            return nil
        }
    }

    /// The floating pane's Split button for a floated tab: it rejoins the active pane's split.
    func dockFloated(_ floated: BrowserSession, from controller: BrowserWindowController) {
        guard owns(controller), controller.canAddPane, let key = controller.spaceKey,
              tab(floated.id, in: key) != nil else {
            onFailure?(WorkspaceError.invalidSource)
            return
        }
        do {
            try requireCommand()
            try refuseDeleting(key)
            let origin = controller.session.id
            try place(floated.id, besides: origin, of: controller, in: controller.splitLayoutBounds.size)
            try catalog.selectTab(origin, in: key)
            sync(controller)
            scheduleTopologyChange()
        } catch {
            onFailure?(error)
        }
    }

    /// The floating pane's Split button: the preview docks as a pane, into the current split
    /// when there is one, and the page it came from stays active.
    func adoptPreviewInSplit(_ preview: BrowserSession, from controller: BrowserWindowController) {
        guard owns(controller), controller.canAddPane, let key = controller.spaceKey else { preview.close(); return }
        var inserted = false
        do {
            try requireCommand()
            try refuseDeleting(key)
            let origin = controller.session.id
            try catalog.insertExistingTab(preview, after: origin, in: key)
            inserted = true
            bind(preview)
            try place(preview.id, besides: origin, of: controller, in: controller.splitLayoutBounds.size)
            try catalog.selectTab(origin, in: key)
            sync(controller)
            scheduleTopologyChange()
        } catch {
            if inserted { try? catalog.closeTab(preview.id); _ = catalog.popClosedTab(in: key) }
            preview.close()
            onFailure?(error)
        }
    }

    /// Link context menu. A committed link uses the same new-tab path as ⌘Return
    /// on a favorite, history row, or tab. Typed addresses stay on their own path.
    func openLinkInNewTab(_ url: URL, from controller: BrowserWindowController) {
        guard SessionTab.isCommittedWebURL(url) else { return }
        do {
            try openAddressInNewTab(url, from: controller)
        } catch {
            onFailure?(error)
        }
    }

    /// Link context menu. Private windows stay private. A normal window opens an unshown space,
    /// or creates the next one when every space of the profile is already showing.
    func openLinkInNewWindow(_ url: URL) async {
        guard SessionTab.isCommittedWebURL(url) else { return }
        do {
            let controller: BrowserWindowController
            if mode == .privateBrowsing {
                controller = try newWindow()
            } else {
                controller = try await newWindowCreatingSpaceIfNeeded()
            }
            controller.session.enqueueLoad(url)
        } catch {
            onFailure?(error)
        }
    }

    /// Expand. The preview session becomes the next normal tab and keeps the web view it already loaded.
    func adoptPreview(_ session: BrowserSession, from controller: BrowserWindowController) {
        guard owns(controller), let space = controller.spaceKey else {
            session.close()
            return
        }
        do {
            try requireCommand()
            try catalog.insertExistingTab(session, after: controller.session.id, in: space)
            bind(session)
            retireDisplaySession(of: controller)
            controller.rebind(session, showsCatalogTab: true)
            try catalog.activateTab(session.id)
            sync(controller)
            WindowOrdering.makeKeyAndOrderFront(controller.window)
            scheduleTopologyChange()
        } catch {
            session.close()
            onFailure?(error)
        }
    }

    /// Reads the workspace-owned undo stack without consuming it; catalog copies are popped on close.
    func recentlyClosed(in space: SpaceKey, limit: Int = 5) -> [ClosedTabEntry] {
        guard !space.isPrivate else { return [] }
        return Array(closedRecords.reversed().filter { $0.space == space }.map(\.entry).filter { $0.url != nil }.prefix(max(0, limit)))
    }

    /// Puts a closed normal tab back in its origin space, opening that space's window when needed.
    /// The closed-tab record stays until the tab is showing. A partial insert is removed first.
    func reopenClosedTab() throws -> BrowserWindowController? {
        guard mode != .privateBrowsing else { return nil }
        try requireCommand()
        // The last batch comes back whole while it is the newest close (`mac-tab-selection` D6).
        if let batch = lastClosedBatch, closedRecords.last.map({ $0.batch.map(Set(batch.ids).contains) == true }) ?? true {
            let restored = try restore(batch)
            // Shown as a reopened tab is: in the window showing its session, else in the window
            // it closed in, switched to that session, else in a new window.
            guard let first = restored.values.first(where: { spaceKey(containing: $0) != nil }),
                  let key = spaceKey(containing: first) else { return nil }
            var shown = controller(showing: key)
            if shown == nil, let origin = controllers.first(where: { $0.windowID == batch.windowID && $0.spaceKey?.isPrivate == false }) {
                try show(space: key, in: origin)
                shown = origin
            }
            if shown == nil, let tab = tab(batch.currentID.flatMap { restored[$0] } ?? first, in: key) {
                shown = try openWindow(showing: key, tab: tab)
            }
            if let shown { WindowOrdering.makeKeyAndOrderFront(shown.window) }
            return shown
        }
        while let record = closedRecords.last {
            guard catalog.space(record.space) != nil else {
                closedRecords.removeLast()
                continue
            }
            try refuseDeleting(record.space)
            let tab = try catalog.reopen(record.entry, in: record.space)
            bind(tab.session)
            do {
                let shown = try showReopened(tab, record: record)
                closedRecords.removeLast()
                sync(shown)
                WindowOrdering.makeKeyAndOrderFront(shown.window)
                scheduleTopologyChange()
                return shown
            } catch {
                rollbackReopen(tab.id, in: record.space)
                throw error
            }
        }
        return nil
    }

    var onWillDeleteProfile: ((UUID) async throws -> Void)?

    func clearInteractionStates(profileID: UUID) {
        // A closed batch's page state goes with the rest of the profile's (`mac-tab-selection` D6).
        if lastClosedBatch?.tabs.contains(where: { $0.space.profileID == profileID }) == true { lastClosedBatch = nil }
        catalog.forEachSession { session in
            if !session.isPrivate, session.browsingContext.profileID == profileID { session.clearInteractionState() }
        }
    }

    func captureSnapshot() throws -> SessionSnapshot2 {
        guard mode != .privateBrowsing else { throw WorkspaceError.privatePersistence }
        let wasCapturing = capturing
        capturing = true
        defer { capturing = wasCapturing }
        for controller in controllers {
            guard let windowID = controller.windowID, let window = controller.window else { continue }
            guard let frame = Self.frame(of: window) else { continue }
            try catalog.setFrame(frame, for: windowID)
        }
        return try catalog.snapshot()
    }

    var defersRestorePresentation = false

    func restore(snapshot: SessionSnapshot2, reconciling: Bool = true) throws {
        guard mode != .privateBrowsing else { throw WorkspaceError.privatePersistence }
        guard controllers.isEmpty else { throw WorkspaceError.notEmpty }
        restoring = true
        defer { finishRestore() }
        let library = reconciling ? currentLibrary : Self.passthroughLibrary(for: snapshot)
        try catalog.apply(snapshot, library: library)
        // Restored tabs bind only when shown; their spinners observe from here on.
        catalog.forEachSession { [weak self] session in
            self?.armProgressReporting(for: session)
        }
        reconcileVisibleEssentials()
        for state in catalog.windows where !state.space.isPrivate {
            let controller = makeRestoredController(for: state)
            if let frame = state.frame, let window = controller.window {
                clamp(frame, to: window)
            }
            if let tab = visibleTab(in: state) {
                bind(tab.session)
                controller.rebind(tab.session, showsCatalogTab: true)
                try catalog.activateTab(tab.id)
            } else {
                installDisplaySession(on: controller)
            }
            sync(controller)
            controllers.append(controller)
            applyInteractionFreeze(to: controller)
            if !defersRestorePresentation { WindowOrdering.orderFront(controller.window) }
        }
        if !defersRestorePresentation { WindowOrdering.makeKeyAndOrderFront(controllers.first?.window) }
    }

    /// Closes every session this workspace created, including tabs the windows are not showing.
    /// The returned web views are the ones those sessions held. The caller drops the array
    /// and waits until the references are nil before removing a profile's data store.
    func closeEverySession() -> [WKWebView] {
        var views: [WKWebView] = []
        var seen: Set<ObjectIdentifier> = []
        func take(_ session: BrowserSession) {
            if let webView = session.webView {
                let identity = ObjectIdentifier(webView)
                if seen.insert(identity).inserted {
                    views.append(webView)
                }
            }
            session.close()
        }
        catalog.forEachSession(take)
        for controller in controllers {
            take(controller.session)
        }
        return views
    }

    /// Closes every session and window, then drops the session factory.
    /// The returned web views are the ones those sessions held. The caller releases
    /// this workspace and waits until the views are nil before removing a profile's data store.
    /// `closeAll` itself keeps the factory so a later restore still builds scripted sessions.
    func shutdownForDataStoreRemoval() -> [WKWebView] {
        let views = closeEverySession()
        sessionFactory = nil
        closeAll(recordClosedTabs: false)
        return views
    }

    func closeAll(recordClosedTabs: Bool = false) {
        tearingDown = true
        callbackGeneration += 1
        topologyQueued = false
        topologyDeferred = false
        lastClosedBatch = nil
        if recordClosedTabs, mode != .privateBrowsing {
            recordEveryNormalTab()
        } else {
            closedRecords.removeAll()
        }
        let epoch = catalog.privateEpoch
        let doomed = controllers
        controllers = []
        registeredKey = nil
        for controller in doomed {
            if let space = controller.spaceKey, let state = catalog.space(space) {
                for tab in state.tabs + state.pinnedTabs {
                    library?.forgetSession(tab.id)
                }
            }
            controller.sealForTeardown()
        }
        catalog = makeCatalog()
        if mode == .privateBrowsing {
            if let epoch {
                SiteDarkMode.shared.discardPrivateOverlay(for: epoch)
                SiteShields.discardPrivateOverlay(for: epoch)
            }
            idlePrivateContext = BrowsingContext(mode: .privateBrowsing)
        } else if let captured = try? captureSnapshot() {
            lastNotified = captured
        }
        for controller in doomed {
            controller.window?.close()
        }
        tearingDown = false
    }

    func showExistingOrNew() throws {
        try requireCommand()
        if let key = keyController {
            key.window?.deminiaturize(nil)
            WindowOrdering.makeKeyAndOrderFront(key.window)
            return
        }
        if let existing = controllers.first {
            existing.window?.deminiaturize(nil)
            WindowOrdering.makeKeyAndOrderFront(existing.window)
            return
        }
        _ = try newWindow()
    }

    /// One window per space. When another window already shows `space`, that window comes forward.
    func show(space: SpaceKey, in controller: BrowserWindowController) throws {
        guard owns(controller), let windowID = controller.windowID else { throw WorkspaceError.invalidSource }
        try requireCommand()
        try refuseDeleting(space)
        if let holder = catalog.windowShowing(space), holder != windowID,
           let existing = controllers.first(where: { $0.windowID == holder }) {
            existing.window?.deminiaturize(nil)
            WindowOrdering.makeKeyAndOrderFront(existing.window)
            return
        }
        let leavingPrivate = controller.spaceKey?.isPrivate == true && !space.isPrivate
        let epoch = catalog.privateEpoch
        try catalog.show(space: space, in: windowID)
        if leavingPrivate, catalog.privateEpoch == nil, let epoch {
            SiteDarkMode.shared.discardPrivateOverlay(for: epoch)
            SiteShields.discardPrivateOverlay(for: epoch)
            idlePrivateContext = BrowsingContext(mode: .privateBrowsing)
        }
        controller.configure(windowID: windowID, spaceKey: space)
        if let state = catalog.window(id: windowID), let tab = visibleTab(in: state) {
            bind(tab.session)
            retireDisplaySession(of: controller)
            controller.rebind(tab.session, showsCatalogTab: true)
            try catalog.activateTab(tab.id)
        } else {
            installDisplaySession(on: controller)
        }
        sync(controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        scheduleTopologyChange()
        onDisplayedSpaceChange?(controller)
    }

    func closeTab(_ id: UUID) throws {
        try closeTab(id, presenting: true)
    }

    /// `presenting` false mutates the catalog without rebuilding the sidebar.
    /// Bulk closes pass false, then present the window once.
    func closeTab(_ id: UUID, presenting: Bool, preservingSplitSelection: Bool = true) throws {
        try requireCommand()
        guard let spaceKey = spaceKey(containing: id), let space = catalog.space(spaceKey) else {
            throw SpaceCatalogError.tabNotFound
        }
        let wasPin = space.pinnedTabs.contains { $0.id == id }
        let wasEssential = catalog.profiles.contains { profile in
            profile.essentials.contains { $0.id == id }
        }
        if !wasPin && !wasEssential, let tab = space.tabs.first(where: { $0.id == id }) {
            remember(ClosedTabEntry(id: tab.id, url: tab.session.committedURL, title: tab.session.title), in: spaceKey)
            library?.forgetSession(id)
        }
        let activeSplit = controller(showing: spaceKey)?.currentSplit
        try catalog.closeTab(id)
        // A pane close keeps the displayed split selected, including its final survivor.
        if preservingSplitSelection, let activeSplit, activeSplit.tabIDs.contains(id), let survivor = activeSplit.tabIDs.first(where: { $0 != id }) {
            if !activeSplit.tabIDs.contains(space.selectedTabID ?? id) || space.selectedTabID == id {
                try catalog.selectTab(survivor, in: spaceKey)
            }
        }
        if !wasPin && !wasEssential {
            _ = catalog.popClosedTab(in: spaceKey)
        }
        guard presenting else { return }
        guard let controller = controller(showing: spaceKey) ?? controllers.first(where: { $0.session.id == id }) else {
            scheduleTopologyChange()
            return
        }
        try presentSelection(on: controller, spaceKey: spaceKey, closedID: id, wasEssential: wasEssential)
        sync(controller)
        scheduleTopologyChange()
    }

    /// Select outside the complete close set before mutating it. In particular, a
    /// retained pin in the set must never become a later close's replacement page.
    func closeTabs(_ ids: [UUID], in controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), let key = controller.spaceKey, let space = catalog.space(key) else {
            throw WorkspaceError.invalidSource
        }
        let victims = Set(ids)
        let rows = space.pinnedTabs + space.tabs
        guard !victims.isEmpty, victims.isSubset(of: Set(rows.map(\.id))) else { return }
        try refuseDeleting(key)
        let selection = space.selectedTabID.flatMap { victims.contains($0) ? nil : $0 }
            ?? rows.first(where: { !victims.contains($0.id) })?.id
        space.selectedTabID = selection
        for id in rows.map(\.id) where victims.contains(id) {
            try closeTab(id, presenting: false, preservingSplitSelection: false)
        }
        try presentSelection(on: controller, spaceKey: key, closedID: nil, wasEssential: false, syncDisplay: false)
        sync(controller)
        scheduleTopologyChange()
    }

    // MARK: Close with undo (`mac-tab-selection` D6)

    /// Closes these tabs of the window's session as one batch that Restore can bring back: a
    /// split's tab stands for every pane, pinned rows unload as their close does, ids outside
    /// the session are left alone. Nil when no tab was removed (only pinned rows, or none).
    /// `joining` names the batch the window's toast still offers: when it is the last batch, of the
    /// same session, this close joins it, so one Restore brings back every close made meanwhile.
    @discardableResult
    func closeTabsUndoably(_ ids: [UUID], in controller: BrowserWindowController, joining: UUID? = nil) throws -> ClosedTabBatch? {
        try requireCommand()
        guard owns(controller), let key = controller.spaceKey, let space = catalog.space(key) else {
            throw WorkspaceError.invalidSource
        }
        space.syncOutline()
        let rowIDs = Set((space.pinnedTabs + space.tabs).map(\.id))
        var victims: [UUID] = []
        for id in ids where rowIDs.contains(id) {
            let members = space.splits.first { $0.tabIDs.contains(id) }?.tabIDs ?? [id]
            for member in members where rowIDs.contains(member) && !victims.contains(member) { victims.append(member) }
        }
        guard !victims.isEmpty else { return nil }
        let doomed = Set(victims)
        // Captured before anything closes: a closed session is final.
        var budget = ClosedTabBatch.stateBudget
        var tabs: [ClosedTabBatch.Tab] = []
        for (index, tab) in space.tabs.enumerated() where doomed.contains(tab.id) {
            var state = space.isPrivate ? nil : tab.session.captureInteractionState()
            if let captured = state {
                if captured.data.count > budget { state = nil } else { budget -= captured.data.count }
            }
            let place = space.outline.hasFolders ? space.outline.place(ofTab: tab.id) : nil
            tabs.append(ClosedTabBatch.Tab(entry: ClosedTabEntry(id: tab.id, url: tab.session.committedURL, title: tab.session.title),
                                           space: key, index: index, place: place, state: state))
        }
        let splits = space.splits.filter { $0.tabIDs.allSatisfy(doomed.contains) }.map { (space: key, tabIDs: $0.tabIDs, layout: $0.layout) }
        let current = space.selectedTabID.flatMap { id in tabs.contains { $0.entry.id == id } ? id : nil }
        let previous = lastClosedBatch.flatMap { batch in
            batch.id == joining && batch.tabs.first?.space == key ? batch : nil
        }
        try closeTabs(victims, in: controller)
        guard !tabs.isEmpty else { return nil }
        var batch = ClosedTabBatch(tabs: tabs, splits: splits, currentID: current, windowID: controller.windowID,
                                   isPrivate: space.isPrivate)
        if let previous {
            var older = previous
            older.earlier = []
            batch.earlier = previous.earlier + [older]
        }
        let closed = Set(tabs.map(\.entry.id))
        for index in closedRecords.indices where closedRecords[index].batch == nil && closed.contains(closedRecords[index].entry.id) {
            closedRecords[index].batch = batch.id
        }
        lastClosedBatch = batch
        return batch
    }

    /// Puts a batch back: each tab at its index (clamped) in its session, asleep, with its page
    /// state, back in its folder if that remains, whole splits re-formed, and the window's
    /// current tab current again if it closed. A session deleted since drops its part; a tab
    /// already back (⇧⌘T) is skipped. Returns each closed tab's id to its restored one.
    @discardableResult
    func restore(_ batch: ClosedTabBatch) throws -> [UUID: UUID] {
        try requireCommand()
        let ids = Set(batch.ids)
        closedRecords.removeAll { $0.batch.map(ids.contains) == true }
        if lastClosedBatch?.id == batch.id { lastClosedBatch = nil }
        // The newest close first, then each earlier one: every tab comes back where it stood.
        var restored = try restoreOne(batch)
        for older in batch.earlier.reversed() {
            restored.merge(try restoreOne(older)) { new, _ in new }
        }
        controllers.forEach { $0.closedBatchGone(batch.id) }
        scheduleTopologyChange()
        return restored
    }

    /// Restores the window's last batch by its id (the toast's Restore); nil when it is gone.
    @discardableResult
    func restoreClosedBatch(_ id: UUID) throws -> [UUID: UUID]? {
        guard let batch = lastClosedBatch, batch.id == id else { return nil }
        return try restore(batch)
    }

    private func restoreOne(_ batch: ClosedTabBatch) throws -> [UUID: UUID] {
        var restored: [UUID: UUID] = [:]
        var touched: [SpaceKey] = []
        for tab in batch.tabs.sorted(by: { $0.index < $1.index }) {
            guard catalog.space(tab.space) != nil, (try? refuseDeleting(tab.space)) != nil,
                  catalog.commandState(for: tab.entry.id) == nil,
                  let back = try? catalog.restoreTab(tab.entry, in: tab.space, at: tab.index) else { continue }
            bind(back.session)
            back.session.installInteractionState(tab.state)
            restored[tab.entry.id] = back.id
            if !touched.contains(tab.space) { touched.append(tab.space) }
        }
        // Each tab back at its place in the folder outline, in the order they stood, before the
        // outline is brought in step (which would set unknown tabs loose at the top level).
        for key in touched {
            guard let space = catalog.space(key), space.outline.hasFolders else { continue }
            func index(_ place: TabOutline.Place?) -> Int {
                switch place {
                case let .top(at)?: at ?? .max
                case let .inside(_, at)?: at ?? .max
                case nil: .max
                }
            }
            let placed = batch.tabs.filter { $0.space == key && $0.place != nil && restored[$0.entry.id] != nil }
                .sorted { index($0.place) < index($1.place) }
            for tab in placed {
                guard let id = restored[tab.entry.id], let place = tab.place else { continue }
                space.outline.restoreTab(id, at: place)
            }
            space.syncOutline()
        }
        for split in batch.splits {
            let ids = split.tabIDs.compactMap { restored[$0] }
            guard ids.count == split.tabIDs.count else { continue }
            _ = try? catalog.split(tabs: ids, layout: split.layout)
        }
        if let current = batch.currentID, let id = restored[current] {
            try selectTab(id)
        }
        for key in touched {
            if let shown = controller(showing: key) { sync(shown) }
        }
        return restored
    }

    /// A private window's batch lives only while its toast shows.
    func forgetClosedBatch(_ id: UUID) {
        if lastClosedBatch?.id == id, lastClosedBatch?.isPrivate == true { lastClosedBatch = nil }
    }

    /// The page follows the window's selection. Closing a space tab drops a stale
    /// essential override so the highlighted row is the session on screen.
    func presentSelection(
        on controller: BrowserWindowController,
        spaceKey: SpaceKey,
        closedID: UUID?,
        wasEssential: Bool,
        syncDisplay: Bool = true
    ) throws {
        if wasEssential {
            if let state = catalog.window(id: controller.windowID ?? UUID()), let tab = visibleTab(in: state) {
                retireDisplaySession(of: controller)
                bind(tab.session)
                controller.rebind(tab.session, showsCatalogTab: true)
                if tab.id != closedID { try catalog.activateTab(tab.id) }
            } else {
                installDisplaySession(on: controller, syncSidebar: syncDisplay)
            }
            return
        }
        if let windowID = controller.windowID {
            try catalog.selectEssential(nil, for: windowID)
        }
        if let selected = catalog.space(spaceKey)?.selectedTabID, let tab = tab(selected, in: spaceKey) {
            retireDisplaySession(of: controller)
            bind(tab.session)
            controller.rebind(tab.session, showsCatalogTab: true)
            if selected != closedID {
                try catalog.activateTab(selected)
            }
        } else {
            installDisplaySession(on: controller, syncSidebar: syncDisplay)
        }
    }

    func selectTab(_ id: UUID) throws {
        try requireCommand()
        guard let spaceKey = spaceKey(containing: id) else { throw SpaceCatalogError.tabNotFound }
        try refuseDeleting(spaceKey)
        if let tab = tab(id, in: spaceKey) {
            bind(tab.session)
        }
        try catalog.selectTab(id, in: spaceKey)
        try catalog.activateTab(id)
        if let controller = controller(showing: spaceKey), let tab = tab(id, in: spaceKey) {
            retireDisplaySession(of: controller)
            controller.rebind(tab.session, showsCatalogTab: true)
            sync(controller)
        }
        scheduleTopologyChange()
    }

    /// Selects an essential of the window's own space. `selectTab` would resolve an
    /// unselected essential to the profile's default space, not this window.
    func selectEssential(_ id: UUID, from controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), let windowID = controller.windowID, let spaceKey = controller.spaceKey else {
            throw WorkspaceError.invalidSource
        }
        try refuseDeleting(spaceKey)
        if let owner = controllers.first(where: { other in
            guard other !== controller, let otherID = other.windowID else { return false }
            return other.session.id == id && catalog.window(id: otherID)?.selectedEssentialID == id
        }) {
            WindowOrdering.makeKeyAndOrderFront(owner.window)
            return
        }
        guard let profileID = spaceKey.profileID,
              let essential = catalog.profile(id: profileID)?.essentials.first(where: { $0.id == id }) else {
            throw SpaceCatalogError.essentialNotFound
        }
        bind(essential.session)
        try catalog.selectEssential(id, for: windowID)
        try catalog.activateTab(id)
        retireDisplaySession(of: controller)
        controller.rebind(essential.session, showsCatalogTab: true)
        sync(controller)
        scheduleTopologyChange()
    }

    func selectPreviousTab() throws {
        try selectAdjacent(forward: false)
    }

    func selectNextTab() throws {
        try selectAdjacent(forward: true)
    }

    /// Closes every normal tab in the key window's space. Pinned rows and essentials stay.
    func closeUnpinned() throws {
        guard let controller = keyController ?? (controllers.count == 1 ? controllers.first : nil) else {
            throw WorkspaceError.invalidSource
        }
        try closeUnpinned(in: controller)
    }

    /// Closes normal tabs in one window's space, even when that window is not key.
    func closeUnpinned(in controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), let spaceKey = controller.spaceKey, let space = catalog.space(spaceKey) else {
            throw WorkspaceError.invalidSource
        }
        // The tabs in folders are kept, as Arc keeps its folders' tabs (mac-sidebar-folders F3).
        space.syncOutline()
        let kept = space.folderTabIDs
        let ids = space.tabs.map(\.id).filter { !kept.contains($0) }
        guard !ids.isEmpty else { return }
        // One batch, so the window's toast can bring them all back (`mac-tab-selection` D6).
        if let batch = try closeTabsUndoably(ids, in: controller, joining: controller.toastBatchID), batch.count > 1 {
            controller.presentClosedBatch(batch)
        }
    }

    /// Tests replace this with a named board and clear it after use.
    var tabLinkPasteboard: () -> NSPasteboard = { NSPasteboard.general }

    func commandState(for id: UUID) -> TabCommandState? {
        guard var state = catalog.commandState(for: id) else { return nil }
        // Tab sleep (mac-tab-sleep D2, D7).
        state.canSleep = canSleep(id)
        let url = sessionForTabID(id).flatMap(Self.sleepSiteURL(of:))
        state.sleepSite = TabSleepSettings.site(of: url)
        state.siteNeverSleeps = TabSleepSettings.shared.neverSleepSite(covering: url) != nil
        return state
    }

    /// Pin, unpin, reset, replace, or move between the essentials grid and the window's space.
    func perform(_ command: TabCommand, on id: UUID, in controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), let state = commandState(for: id), state.allows(command),
              let session = sessionForTabID(id) else { return }
        switch command {
        case .reload:
            session.reload()
        case .copyLink:
            guard let url = session.committedURL ?? catalog.pinnedNavigationAnchor(for: id) else { return }
            let board = tabLinkPasteboard()
            board.clearContents()
            board.writeObjects([url as NSURL])
            board.setString(url.absoluteString, forType: .string)
        case .duplicate:
            guard let key = spaceKey(containing: id), let url = session.committedURL else { return }
            try refuseDeleting(key)
            let tab = try catalog.newTab(in: key, url: url, after: id)
            bind(tab.session)
            try selectTab(tab.id)
            scheduleTopologyChange()
        case .close:
            try closeTab(id)
        case .closeOthers, .closeBelow:
            guard let key = spaceKey(containing: id), let space = catalog.space(key) else { return }
            let rows = space.tabs.map(\.id)
            let victims: [UUID]
            if command == .closeOthers { victims = rows.filter { $0 != id } }
            else if let index = rows.firstIndex(of: id) { victims = Array(rows.dropFirst(index + 1)) }
            else { victims = rows }
            for victim in victims { try closeTab(victim) }
        case .pin:
            try pinTab(id)
        case .unpin:
            // A pinned row goes back to its session's tabs; a tile to this window's session.
            if catalog.commandState(for: id)?.role == .essential {
                try removeEssential(id, in: controller)
            } else {
                try unpinTab(id)
            }
        case .reset:
            try resetPinnedTab(id)
        case .replace:
            try replacePinnedAddress(id)
        case .addEssential:
            try addTabToEssentials(id, in: controller)
        case .removeEssential:
            try removeEssential(id, in: controller)
        case .sleep:
            sleepTabs([id])
        case .neverSleepSite:
            let settings = TabSleepSettings.shared
            if let listed = settings.neverSleepSite(covering: Self.sleepSiteURL(of: session)) {
                settings.setNeverSleeps(listed, false)
            } else if let site = state.sleepSite {
                settings.setNeverSleeps(site, true)
            }
        }
    }

    func commandBarInput(
        for controller: BrowserWindowController,
        query: String,
        favorites: [CommandBarLocation],
        history: [CommandBarLocation]
    ) -> CommandBarInput {
        CommandBarInput(
            query: query,
            engine: .current,
            isPrivate: controller.session.isPrivate,
            windowID: controller.windowID ?? UUID(),
            tabs: commandBarTabs(for: controller),
            spaces: controller.session.isPrivate ? [] : orderedSpaces().compactMap { listing in
                guard listing.key.isPrivate == commandBarShowsPrivateSpaces(for: controller) else { return nil }
                return CommandBarSpace(
                    key: listing.key,
                    name: listing.name,
                    profileID: listing.profileID,
                    profileName: listing.profileName,
                    symbol: listing.symbol,
                    color: catalog.space(listing.key)?.color
                )
            },
            favorites: favorites,
            history: history,
            commands: commandBarCommands(for: controller)
        )
    }

    private var creatingSessionFromTabs = false

    /// New Session from picked tabs (mac-sessions D3): a new session with the next free colour,
    /// the tabs moved there in order (out of any split; essentials stay), then shown. A
    /// failure mid-move leaves the moved tabs in the new session and reports the error. A
    /// second request while one is in flight does nothing.
    /// False when another New Session is still in flight (this one does nothing).
    @discardableResult
    func newSession(named name: String, moving ids: [UUID], from controller: BrowserWindowController) async throws -> Bool {
        guard !creatingSessionFromTabs else { return false }
        creatingSessionFromTabs = true
        defer { creatingSessionFromTabs = false }
        try requireCommand()
        guard owns(controller), !controller.session.isPrivate, let profileID = controller.spaceKey?.profileID else {
            throw WorkspaceError.invalidSource
        }
        guard library != nil else { throw WorkspaceError.catalogUnavailable }
        // Nothing to move (only essentials picked): no empty session either.
        guard ids.contains(where: { catalog.commandState(for: $0)?.role != .essential }) else {
            throw WorkspaceError.invalidSource
        }
        let used = Set(orderedSpaces().filter { $0.profileID == profileID }.compactMap { catalog.space($0.key)?.color })
        let color = SpacePalette.colors.map(\.name).first { !used.contains($0) } ?? SpacePalette.defaultColor
        let before = Set(orderedSpaces().map(\.key))
        // Created without its first tab: the picked tabs are its tabs.
        try await createSpace(name: name, profileID: profileID, symbol: SpacePalette.defaultSymbol, color: color, in: controller)
        guard let key = orderedSpaces().first(where: { !before.contains($0.key) && $0.profileID == profileID })?.key else {
            throw SpaceCatalogError.spaceNotFound
        }
        try moveTabs(ids, to: key, showingIn: controller)
        return true
    }

    // MARK: Proxy per profile

    /// Session ▸ Proxy…: saved for the profile, set on its data store; its loaded tabs reload.
    func setProxy(_ proxy: ProfileProxy, for profileID: UUID) {
        guard ProfileProxyStore.shared.proxy(for: profileID) != proxy else { return }
        ProfileProxyStore.shared.set(proxy, for: profileID)
        ProfileProxyStore.shared.apply(to: ProfileDataStores.websiteDataStore(for: profileID), profileID: profileID)
        guard let profile = catalog.profile(id: profileID) else { return }
        let tabs = profile.allSpaces.flatMap { $0.pinnedTabs + $0.tabs } + profile.essentials
        for tab in tabs where tab.session.showingPage && tab.session.webView != nil {
            tab.session.reload()
        }
    }

    // MARK: Identity per session

    /// A tab sends its session's identity; a tab outside any session (an essential) Rain's.
    func applyIdentity(to session: BrowserSession) {
        guard catalog.commandState(for: session.id)?.role != .essential else {
            session.userAgentOverride = nil
            return
        }
        session.userAgentOverride = spaceKey(containing: session.id).map { identities.identity(for: $0) }?.userAgent
    }

    func identity(of key: SpaceKey) -> SessionIdentity { identities.identity(for: key) }

    /// Session ▸ Identify As: saved for the session, applied to its tabs; loaded ones reload.
    func setIdentity(_ identity: SessionIdentity, for key: SpaceKey) {
        identities.set(identity, for: key)
        guard let space = catalog.space(key) else { return }
        for tab in space.pinnedTabs + space.tabs {
            let before = tab.session.userAgentOverride
            applyIdentity(to: tab.session)
            if tab.session.userAgentOverride != before, tab.session.showingPage, tab.session.webView != nil {
                tab.session.reload()
            }
        }
    }

    /// Move to Session for selected tabs: in order, then the window shows that session, unless
    /// `switching` is false (Tab Overview stays on its session, `mac-tab-selection` D7). Returns
    /// how many tabs moved.
    @discardableResult
    func moveTabs(_ ids: [UUID], to key: SpaceKey, showingIn controller: BrowserWindowController, switching: Bool = true) throws -> Int {
        try requireCommand()
        // A split's card stands for all its panes; essentials belong to no session and stay.
        var moving: [UUID] = []
        for id in ids {
            guard catalog.commandState(for: id)?.role != .essential else { continue }
            let members = spaceKey(containing: id).flatMap { catalog.space($0)?.splits.first { $0.tabIDs.contains(id) }?.tabIDs } ?? [id]
            for member in members where !moving.contains(member) { moving.append(member) }
        }
        var moved = 0
        for id in moving where spaceKey(containing: id) != nil && spaceKey(containing: id) != key {
            _ = try moveTab(id, to: key)
            moved += 1
        }
        guard switching else { return moved }
        if controller.spaceKey != key { try show(space: key, in: controller) }
        if let first = moving.first(where: { spaceKey(containing: $0) == key }) { try selectTab(first) }
        return moved
    }

    /// The palettes' sessions: the window's profile's sessions in sidebar order (a private
    /// window: its own), each with its pinned and normal tabs (mac-sessions D2).
    func paletteSessions(for controller: BrowserWindowController) -> [PaletteSession] {
        guard owns(controller) else { return [] }
        let windowID = controller.windowID ?? UUID()
        let privateOnly = commandBarShowsPrivateSpaces(for: controller)
        return orderedSpaces().compactMap { listing in
            guard listing.key.isPrivate == privateOnly, let space = catalog.space(listing.key),
                  privateOnly ? listing.key == controller.spaceKey : listing.profileID == controller.spaceKey?.profileID
            else { return nil }
            let shownIn = catalog.windowShowing(listing.key) ?? windowID
            return PaletteSession(
                space: CommandBarSpace(key: listing.key, name: listing.name, profileID: listing.profileID,
                                       profileName: listing.profileName, symbol: listing.symbol, color: space.color),
                isCurrent: listing.key == controller.spaceKey,
                tabs: commandBarTabs(in: space, windowID: shownIn)
            )
        }
    }

    /// ⌘P's Now Playing rows (mac-now-playing D2): the tabs of the palette's own sessions
    /// whose pages hold media, playing or paused, newest start first.
    func paletteNowPlaying(for controller: BrowserWindowController) -> [PaletteNowPlaying] {
        var rows: [(row: PaletteNowPlaying, started: TimeInterval)] = []
        for session in paletteSessions(for: controller) {
            for tab in session.tabs {
                guard let live = sessionForTabID(tab.id), !live.closed, let item = live.sidebarMedia.tabItem else { continue }
                let title = SidebarMediaState.displayTitle(tab: live.title, media: item.title)
                rows.append((PaletteNowPlaying(tab: tab, title: title, session: session.name,
                                               playing: live.sidebarMedia.isPlaying,
                                               audible: live.sidebarMedia.audibleCount > 0), item.started))
            }
        }
        return rows.enumerated().sorted { lhs, rhs in
            lhs.element.started != rhs.element.started ? lhs.element.started > rhs.element.started : lhs.offset < rhs.offset
        }.map(\.element.row)
    }

    /// Play or Pause for a tab's media, as the tile does (D1).
    func toggleMedia(tab id: UUID) {
        guard let session = sessionForTabID(id), !session.closed, let webView = session.webView else { return }
        Task { @MainActor in await session.sidebarMedia.togglePlayback(in: webView) }
    }

    func performCommandBar(_ row: CommandBarRow, opensInNewTab: Bool, from controller: BrowserWindowController) {
        do {
            try performCommandBarThrowing(row, opensInNewTab: opensInNewTab, from: controller)
        } catch {
            onFailure?(error)
        }
    }

    /// Selects a tab, bringing forward the window that already shows its space.
    func reveal(tab id: UUID, from controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller) else { throw WorkspaceError.invalidSource }
        guard let space = spaceKey(containing: id) else { throw SpaceCatalogError.tabNotFound }
        if controller.spaceKey != space {
            try show(space: space, in: controller)
        }
        try selectTab(id)
    }

    private func performCommandBarThrowing(
        _ row: CommandBarRow,
        opensInNewTab: Bool,
        from controller: BrowserWindowController
    ) throws {
        // How this row counts, from what was typed before submitting replaces it (D2).
        let visit = CommandBarModel.visitContext(for: row, typed: controller.commandBarQuery)
        switch row {
        case let .address(address):
            if opensInNewTab {
                try openTypedAddressInNewTab(address.url, from: controller, visit: visit)
            } else {
                navigate(address.url, on: controller, visit: visit)
            }
        case let .tab(tab):
            if opensInNewTab {
                if let url = tab.url {
                    try openAddressInNewTab(url, from: controller)
                } else {
                    _ = try newTab(from: controller)
                }
            } else if tab.isEssential {
                try selectEssential(tab.id, from: controller)
            } else {
                try reveal(tab: tab.id, from: controller)
            }
        case let .space(space):
            guard !controller.session.isPrivate,
                  space.key.isPrivate == commandBarShowsPrivateSpaces(for: controller) else {
                throw WorkspaceError.crossMode
            }
            try show(space: space.key, in: controller)
        case let .favorite(location), let .history(location), let .server(location):
            if opensInNewTab {
                try openAddressInNewTab(location.url, from: controller, visit: visit)
            } else {
                navigate(location.url, on: controller, visit: visit)
            }
        case let .command(offer):
            guard offer.enabled else { return }
            try perform(offer, from: controller)
        }
    }

    private func navigate(_ url: URL, on controller: BrowserWindowController,
                          visit: BrowserLibraryStore.HistoryVisitContext? = nil) {
        guard !commandsSuspended, owns(controller), allowsShowing(controller.spaceKey) else { return }
        controller.session.addressText = url.absoluteString
        submitAddress(on: controller, visit: visit)
    }

    /// ⌘Return on a typed address. An empty tab, then the same submission Return uses,
    /// so credential URLs and download trust stay on the typed-address path.
    private func openTypedAddressInNewTab(_ url: URL, from controller: BrowserWindowController,
                                          visit: BrowserLibraryStore.HistoryVisitContext? = nil) throws {
        try requireCommand()
        guard owns(controller), let space = controller.spaceKey else { throw WorkspaceError.invalidSource }
        try refuseDeleting(space)
        let tab = try catalog.newTab(in: space, url: nil)
        bind(tab.session)
        retireDisplaySession(of: controller)
        controller.rebind(tab.session, showsCatalogTab: true)
        try catalog.activateTab(tab.id)
        sync(controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        scheduleTopologyChange()
        controller.session.addressText = url.absoluteString
        submitAddress(on: controller, visit: visit)
    }

    func openExternal(_ destination: ExternalBrowserOpen) throws {
        guard mode == .normal else { throw WorkspaceError.invalidSource }
        try requireCommand()
        let surviving = controllers.filter { controller in
            guard let key = controller.spaceKey else { return false }
            return !deletingSpaces.contains(key) && allowsShowing(key)
        }
        let front = NSApp.orderedWindows.compactMap { window in
            surviving.first { $0.window === window }
        }.first ?? surviving.first(where: { $0 === mostRecentController }) ?? surviving.first
        guard let front else {
            _ = try newWindow(externalOpen: destination)
            return
        }
        try openInWindow(destination, controller: front)
    }

    /// Explicit user open: retain the supplied window and its normal/private space.
    func openInWindow(_ destination: ExternalBrowserOpen, controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), let space = controller.spaceKey else { throw WorkspaceError.invalidSource }
        try refuseDeleting(space)
        guard allowsShowing(space) else { throw WorkspaceError.invalidSource }
        let tab = try catalog.newTab(in: space, url: nil)
        bind(tab.session)
        loadExternal(destination, in: tab.session)
        retireDisplaySession(of: controller)
        controller.rebind(tab.session, showsCatalogTab: true)
        try catalog.activateTab(tab.id)
        sync(controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        scheduleTopologyChange()
    }

    private func loadExternal(_ destination: ExternalBrowserOpen, in session: BrowserSession) {
        switch destination {
        case .web(let url):
            session.enqueueLoad(url)
            session.showingPage = true
        case .html(let document): session.loadHTMLDocument(document)
        }
    }

    private func openAddressInNewTab(_ url: URL, from controller: BrowserWindowController,
                                     visit: BrowserLibraryStore.HistoryVisitContext? = nil) throws {
        try requireCommand()
        guard owns(controller), let space = controller.spaceKey else { throw WorkspaceError.invalidSource }
        try refuseDeleting(space)
        guard SessionTab.isCommittedWebURL(url) else { throw SpaceCatalogError.invalidURL }
        let tab = try catalog.newTab(in: space, url: url)
        tab.session.firstVisit = visit
        bind(tab.session)
        retireDisplaySession(of: controller)
        controller.rebind(tab.session, showsCatalogTab: true)
        try catalog.activateTab(tab.id)
        sync(controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        scheduleTopologyChange()
    }

    private func perform(_ offer: CommandBarCommandOffer, from controller: BrowserWindowController) throws {
        if controller.session.isPrivate, [.newSpace, .pin, .unpin, .resetPinned, .addEssential, .split, .unsplit].contains(offer.kind) {
            throw WorkspaceError.crossMode
        }
        switch offer.kind {
        case .showDownloads, .showHistory, .showBookmarks, .showReadingList, .showLocalServers, .showTabActivity:
            if let section = offer.kind.librarySection { controller.showLibrary(section) }
        case .newSpace:
            controller.onNewSpace?(controller)
        case .copyAddress:
            guard let url = controller.session.committedURL, SessionTab.isCommittedWebURL(url) else { return }
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(url.absoluteString, forType: .string)
        case .pin:
            guard let id = offer.tabID else { return }
            try perform(.pin, on: id, in: controller)
        case .unpin:
            guard let id = offer.tabID else { return }
            try perform(.unpin, on: id, in: controller)
        case .resetPinned:
            guard let id = offer.tabID else { return }
            try perform(.reset, on: id, in: controller)
        case .addEssential:
            guard let id = offer.tabID else { return }
            try perform(.addEssential, on: id, in: controller)
        case .reader:
            if controller.session.readerAvailability.isShowing {
                controller.session.hideReader()
            } else {
                controller.session.showReader()
            }
        case .shields:
            if let handler = CommandBarFeatures.shields {
                handler()
            } else {
                controller.showShieldsForThisSite(nil)
            }
        case .readingList:
            let profileID = controller.spaceKey?.profileID ?? controller.session.browsingContext.profileID
            guard let addition = ReadingListMenu.addition(
                isPrivate: controller.session.isPrivate,
                url: controller.session.committedURL,
                profileID: profileID,
                libraryAvailable: library?.isAvailable == true
            ) else {
                throw BrowserLibraryController.Failure.unavailable
            }
            let title = controller.session.title
            let library = library
            let session = controller.session
            Task { @MainActor [weak self] in
                do {
                    guard let library, library.isAvailable else {
                        throw BrowserLibraryController.Failure.unavailable
                    }
                    let captured = await ReadingListCapture.capture(session, url: addition.url)
                    let entry = try await library.addToReadingList(
                        url: addition.url,
                        title: title,
                        summary: captured?.summary ?? "",
                        thumbnail: captured?.thumbnail,
                        privacy: .normal,
                        profileID: addition.profileID
                    )
                    if let words = captured?.words { ReadingListWords.record(words, for: entry.id, profileID: addition.profileID) }
                } catch {
                    self?.onFailure?(error)
                }
            }
        case .newPrivateWindow:
            if let open = CommandBarFeatures.newPrivateWindow {
                open()
            } else {
                _ = NSApp.sendAction(#selector(AppDelegate.makeNewPrivateWindow(_:)), to: nil, from: nil)
            }
        case .split:
            controller.splitSideBySide(nil)
        case .unsplit:
            controller.unsplit(nil)
        case .websiteDarkOff:
            BrowserAppearanceSettings.shared.websiteDarkMode = .off
        case .websiteDarkMatch:
            BrowserAppearanceSettings.shared.websiteDarkMode = .matchAppearance
        case .websiteDarkAlways:
            BrowserAppearanceSettings.shared.websiteDarkMode = .always
        case .websiteDarkSite:
            controller.toggleWebsiteDarkModeForSite(nil)
        case .compact:
            CommandBarFeatures.compact?()
        }
    }

    /// Private windows only offer private spaces. Normal windows only offer normal spaces.
    private func commandBarShowsPrivateSpaces(for controller: BrowserWindowController) -> Bool {
        controller.session.isPrivate || controller.spaceKey?.isPrivate == true
    }

    private func commandBarTabs(for controller: BrowserWindowController) -> [CommandBarTab] {
        guard owns(controller) else { return [] }
        let windowID = controller.windowID ?? UUID()
        if commandBarShowsPrivateSpaces(for: controller) {
            guard let key = controller.spaceKey, let space = catalog.space(key) else { return [] }
            return commandBarTabs(in: space, windowID: windowID)
        }
        guard let profileID = controller.spaceKey?.profileID, let profile = catalog.profile(id: profileID) else { return [] }
        let spaceTabs = profile.allSpaces.flatMap { space in
            commandBarTabs(in: space, windowID: catalog.windowShowing(space.key) ?? windowID)
        }
        let essentials = profile.essentials.compactMap { tab in
            commandBarTab(tab, windowID: windowShowingEssential(tab.id) ?? windowID, isEssential: true)
        }
        return spaceTabs + essentials
    }

    private func windowShowingEssential(_ id: UUID) -> UUID? {
        controllers.first { other in
            guard let otherID = other.windowID, let state = catalog.window(id: otherID) else { return false }
            return state.selectedEssentialID == id
        }?.windowID
    }

    private func commandBarTabs(in space: SpaceState, windowID: UUID) -> [CommandBarTab] {
        (space.pinnedTabs + space.tabs).compactMap { commandBarTab($0, windowID: windowID, isEssential: false) }
    }

    private func commandBarTab(_ tab: BrowserTab, windowID: UUID, isEssential: Bool) -> CommandBarTab? {
        guard let url = tab.session.committedURL, SessionTab.isCommittedWebURL(url) else { return nil }
        let host = AddressResolver.hostForDisplay(url)
        let raw = tab.session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (raw.isEmpty || raw == "Rain") ? (host.isEmpty ? url.absoluteString : host) : raw
        return CommandBarTab(
            id: tab.id,
            windowID: windowID,
            title: title,
            host: host,
            url: url,
            isEssential: isEssential
        )
    }

    private func commandBarCommands(for controller: BrowserWindowController) -> [CommandBarCommandOffer] {
        let id = controller.closableTabID
        let state = id.flatMap { commandState(for: $0) }
        let isPrivate = controller.session.isPrivate
        let url = controller.session.committedURL
        let canCopy = url.map(SessionTab.isCommittedWebURL) == true
        let reader = controller.session.readerAvailability
        let addition = ReadingListMenu.addition(
            isPrivate: isPrivate,
            url: url,
            profileID: controller.spaceKey?.profileID ?? controller.session.browsingContext.profileID,
            libraryAvailable: library?.isAvailable == true
        )
        return [
            CommandBarCommandOffer(kind: .newSpace, title: "New Session", enabled: !isPrivate, tabID: nil),
            CommandBarCommandOffer(kind: .copyAddress, title: "Copy Address", enabled: canCopy, tabID: nil),
            state?.canUnpin == true
                ? CommandBarCommandOffer(kind: .unpin, title: TabCommandTitle.unpin, enabled: true, tabID: id)
                : CommandBarCommandOffer(kind: .pin, title: TabCommandTitle.pin, enabled: state?.canPin == true, tabID: id),
            CommandBarCommandOffer(kind: .addEssential, title: TabCommandTitle.addEssential, enabled: state?.canAddEssential == true, tabID: id),
            CommandBarCommandOffer(kind: .resetPinned, title: "Reset Pinned Tab", enabled: state?.canReset == true, tabID: id),
            CommandBarCommandOffer(kind: .reader, title: "Reader", enabled: reader.isReaderable || reader.isShowing, tabID: id),
            // The Shields row follows the Tab menu item: only a committed web page has Shields.
            CommandBarCommandOffer(kind: .shields, title: "Shields", enabled: CommandBarFeatures.shields != nil && canCopy, tabID: nil),
            CommandBarCommandOffer(kind: .readingList, title: "Add to Reading List", enabled: addition != nil, tabID: nil),
            CommandBarCommandOffer(kind: .newPrivateWindow, title: "New Private Window", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .split, title: "Split", enabled: !controller.session.isPrivate && (controller.currentSplit != nil || controller.canSplitTabs([controller.session.id])) && CommandBarFeatures.split != nil, tabID: nil),
            CommandBarCommandOffer(kind: .unsplit, title: "Unsplit", enabled: controller.currentSplit != nil && CommandBarFeatures.unsplit != nil, tabID: nil),
            CommandBarCommandOffer(kind: .websiteDarkOff, title: "Website Dark Mode: Off", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .websiteDarkMatch, title: "Website Dark Mode: Match Appearance", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .websiteDarkAlways, title: "Website Dark Mode: Always", enabled: true, tabID: nil),
            CommandBarCommandOffer(kind: .websiteDarkSite, title: "Website Dark Mode: " + controller.websiteDarkModeSiteTitle, enabled: canCopy && controller.session.runtime?.websiteDarkMode?.state != "native", tabID: nil),
            CommandBarCommandOffer(kind: .compact, title: "Compact Mode", enabled: CommandBarFeatures.compact != nil, tabID: nil),
        ]
    }

    /// Pins the tab in its own session: a pinned row there, never in another session. The tiles (`addTabToEssentials`) are the ones every session shows.
    func pinTab(_ id: UUID) throws {
        try requireCommand()
        guard catalog.commandState(for: id)?.canPin == true else { throw SpaceCatalogError.tabHasNoCommittedURL }
        try catalog.pinTab(id)
        refresh(id)
        scheduleTopologyChange()
    }

    /// A pinned row joins the top of its session's tabs; a tile goes back to a session
    /// (the window's own when one shows it).
    func unpinTab(_ id: UUID) throws {
        try requireCommand()
        if catalog.commandState(for: id)?.role == .essential,
           let controller = controllers.first(where: { $0.session.id == id }) {
            try removeEssential(id, in: controller)
        } else {
            try catalog.unpinTab(id)
            refresh(id)
            scheduleTopologyChange()
        }
    }

    func reorderPinnedTab(_ id: UUID, before target: UUID?) throws {
        try requireCommand()
        try catalog.reorderEssential(id, before: target)
        refresh(id)
        scheduleTopologyChange()
    }

    /// Unloads a pin or an essential back to `pinnedURL`. A visible one loads that address now.
    func resetPinnedTab(_ id: UUID) throws {
        try requireCommand()
        try catalog.resetPinnedTab(id)
        if let controller = controllers.first(where: { $0.session.id == id }) {
            bind(controller.session)
            try catalog.activateTab(id)
            sync(controller)
        } else {
            refresh(id)
        }
        scheduleTopologyChange()
    }

    func replacePinnedAddress(_ id: UUID) throws {
        try requireCommand()
        try catalog.replacePinnedAddress(id)
        refresh(id)
        scheduleTopologyChange()
    }

    /// The tab leaves its space and becomes an essential. A window that was showing it keeps showing it.
    func addTabToEssentials(_ id: UUID, in controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller) else { throw WorkspaceError.invalidSource }
        let showing = controllers.filter { $0.session.id == id }
        let tab = try catalog.addEssential(fromTab: id, selectingIn: Set(showing.compactMap(\.windowID)))
        for source in showing {
            guard let windowID = source.windowID,
                  source.spaceKey?.profileID == catalog.commandState(for: tab.id)?.profileID else { continue }
            bind(tab.session)
            try catalog.selectEssential(tab.id, for: windowID)
            try catalog.activateTab(tab.id)
            retireDisplaySession(of: source)
            source.rebind(tab.session, showsCatalogTab: true)
        }
        refresh(tab.id)
        scheduleTopologyChange()
    }

    /// The essential becomes a normal tab at the top of this window's space.
    func removeEssential(_ id: UUID, in controller: BrowserWindowController) throws {
        try requireCommand()
        guard owns(controller), let spaceKey = controller.spaceKey else { throw WorkspaceError.invalidSource }
        let showing = controllers.filter { $0.session.id == id }
        try catalog.returnEssential(id, to: spaceKey)
        if !showing.contains(where: { $0 === controller }) {
            try presentSelection(on: controller, spaceKey: spaceKey, closedID: nil, wasEssential: false)
        }
        for source in showing {
            guard let sourceSpace = source.spaceKey else { continue }
            try presentSelection(on: source, spaceKey: sourceSpace, closedID: id, wasEssential: true)
        }
        refresh(id)
        scheduleTopologyChange()
    }

    /// A Favorite dropped on a window's essentials grid. The cap refuses before the grid changes.
    @discardableResult
    func addEssential(fromFavorite url: URL, in controller: BrowserWindowController) throws -> BrowserTab {
        try requireCommand()
        guard owns(controller), let profileID = controller.spaceKey?.profileID else {
            throw SpaceCatalogError.profileNotFound
        }
        let tab = try catalog.addEssential(url: url, toProfile: profileID)
        refresh(tab.id)
        scheduleTopologyChange()
        return tab
    }

    func refresh(_ id: UUID) {
        if let profileID = catalog.commandState(for: id)?.profileID {
            for controller in controllers where controller.spaceKey?.profileID == profileID {
                sync(controller)
            }
            return
        }
        if let spaceKey = spaceKey(containing: id), let controller = controller(showing: spaceKey) {
            sync(controller)
        }
    }

    private var currentLibrary: any SpaceLibraryCatalog {
        spaceLibraryOverride ?? library?.spaceLibrary ?? LibrarySpaceCatalog.personalOnly
    }

    private func makeCatalog() -> SpaceCatalog {
        SpaceCatalog(library: currentLibrary, sessionFactory: Self.adopt(legacy: sessionFactory, mode: mode))
    }

    /// A caller-built session keeps its rules loader and web view factory, on the catalog's context.
    private static func adopt(
        legacy: (@MainActor (UUID, URL?) -> BrowserSession)?,
        mode: BrowsingMode
    ) -> SpaceCatalog.SessionFactory {
        { id, url, context in
            guard let legacy else {
                return BrowserSession(id: id, committedURL: url, browsingContext: context)
            }
            let made = legacy(id, url)
            precondition(
                made.id == id && made.runtime == nil && made.browsingContext.mode == mode,
                "the session factory must return an idle session with the requested ID and browsing mode"
            )
            if made.browsingContext === context { return made }
            return made.replacingContext(context)
        }
    }

    private static func emptyDocument() -> SessionSnapshot2 {
        try! SessionSnapshot2(windows: [], spaces: [], essentials: [])
    }

    func requireCommand() throws {
        if commandsSuspended && !deletionIsApplying { throw WorkspaceError.suspended }
    }

    /// The session controller wires the normal and private workspaces so one deletion freezes both.
    func attachCommandPeer(_ peer: BrowserWorkspace) {
        guard peer !== self else { return }
        if commandPeer !== peer { commandPeer = peer }
        if peer.commandPeer !== self { peer.commandPeer = self }
    }

    /// The key window's profile, else the last key window, else Personal. Never some other open profile.
    private func activeProfileID() -> UUID {
        let source = keyController ?? mostRecentController ?? controllers.last
        return source?.spaceKey?.profileID ?? BrowserProfile.personalID
    }

    /// First unshown space of the active profile, in library order (default, then rowid). No other profile.
    private func nextUnshownSpace() throws -> SpaceKey {
        let profileID = activeProfileID()
        guard let profile = catalog.profile(id: profileID) else { throw WorkspaceError.capacity }
        for space in profile.allSpaces where catalog.windowShowing(space.key) == nil && !deletingSpaces.contains(space.key) {
            return space.key
        }
        throw WorkspaceError.capacity
    }

    private func openFreshWindow(on space: SpaceKey, externalOpen: ExternalBrowserOpen? = nil) throws -> BrowserWindowController {
        try refuseDeleting(space)
        let state: WindowState
        do {
            state = try catalog.addWindow(showing: space)
        } catch {
            throw error
        }
        let tab: BrowserTab
        do {
            tab = try catalog.newTab(in: space, url: nil)
        } catch {
            try? catalog.removeWindow(id: state.id)
            throw error
        }
        bind(tab.session)
        if let externalOpen { loadExternal(externalOpen, in: tab.session) }
        let controller = makeController(windowID: state.id, space: space, session: tab.session, showsCatalogTab: true)
        do {
            try catalog.activateTab(tab.id)
        } catch {
            rollbackFreshWindow(controller, tab: tab.id, window: state.id, space: space, adopted: false)
            throw error
        }
        adopt(controller)
        if !space.isPrivate {
            scheduleTopologyChange()
        }
        return controller
    }

    private func rollbackFreshWindow(
        _ controller: BrowserWindowController,
        tab: UUID,
        window: UUID,
        space: SpaceKey,
        adopted: Bool
    ) {
        if adopted {
            controllers.removeAll { $0 === controller }
            if registeredKey === controller { registeredKey = nil }
        }
        controller.sealForTeardown()
        controller.window?.close()
        try? catalog.closeTab(tab)
        _ = catalog.popClosedTab(in: space)
        try? catalog.removeWindow(id: window)
    }

    private func createAndOpenSpace() async throws -> BrowserWindowController {
        guard let library else { throw WorkspaceError.capacity }
        let profileID = activeProfileID()
        try refuseDeleting(.persisted(.default(profileID: profileID)))
        let group: BrowserTabGroup
        do {
            group = try await library.createNextSpace(in: profileID)
        } catch {
            throw WorkspaceError.capacity
        }
        let key = SpaceKey.persisted(.named(profileID: profileID, groupID: group.id))
        do {
            try catalog.insertNamedSpace(group)
            return try openFreshWindow(on: key)
        } catch {
            catalog.removeNamedSpace(groupID: group.id, profileID: profileID)
            await library.deleteCreatedSpace(id: group.id, profileID: profileID)
            throw error
        }
    }

    private func showReopened(_ tab: BrowserTab, record: ClosedRecord) throws -> BrowserWindowController {
        if let existing = controller(showing: record.space) {
            let previous = existing.session
            let wasDisplay = !existing.showsCatalogTab
            retireDisplaySession(of: existing)
            existing.rebind(tab.session, showsCatalogTab: true)
            do {
                try catalog.activateTab(tab.id)
            } catch {
                if wasDisplay {
                    installDisplaySession(on: existing)
                } else {
                    existing.rebind(previous, showsCatalogTab: true)
                }
                throw error
            }
            return existing
        }
        let state: WindowState
        do {
            state = try catalog.addWindow(showing: record.space)
        } catch {
            throw error
        }
        let shown = makeController(windowID: state.id, space: record.space, session: tab.session, showsCatalogTab: true)
        adopt(shown, notify: false)
        do {
            try catalog.activateTab(tab.id)
        } catch {
            controllers.removeAll { $0 === shown }
            if registeredKey === shown { registeredKey = nil }
            shown.sealForTeardown()
            shown.window?.close()
            try? catalog.removeWindow(id: state.id)
            throw error
        }
        return shown
    }

    /// A new window showing `space` with `tab`, already selected there, as its page; nothing
    /// is left behind if it can't be shown.
    func openWindow(showing space: SpaceKey, tab: BrowserTab) throws -> BrowserWindowController {
        try refuseDeleting(space)
        let state = try catalog.addWindow(showing: space)
        let shown = makeController(windowID: state.id, space: space, session: tab.session, showsCatalogTab: true)
        adopt(shown, notify: false)
        do {
            try catalog.activateTab(tab.id)
        } catch {
            controllers.removeAll { $0 === shown }
            if registeredKey === shown { registeredKey = nil }
            shown.sealForTeardown()
            shown.window?.close()
            try? catalog.removeWindow(id: state.id)
            throw error
        }
        return shown
    }

    /// Removes a reopened tab and forgets the catalog's closed-stack copy. The workspace record stays.
    private func rollbackReopen(_ tabID: UUID, in space: SpaceKey) {
        if let shown = controller(showing: space), shown.session.id == tabID {
            controllers.removeAll { $0 === shown }
            if registeredKey === shown { registeredKey = nil }
            shown.sealForTeardown()
            shown.window?.close()
            if let windowID = shown.windowID {
                try? catalog.removeWindow(id: windowID)
            }
        }
        try? catalog.closeTab(tabID)
        _ = catalog.popClosedTab(in: space)
    }

    /// One essential is showing in at most one window. The first window in file order keeps it.
    private func reconcileVisibleEssentials() {
        var seen = Set<UUID>()
        for state in catalog.windows where !state.space.isPrivate {
            guard let essentialID = state.selectedEssentialID else { continue }
            if !seen.insert(essentialID).inserted {
                try? catalog.selectEssential(nil, for: state.id)
            }
        }
    }

    /// Every profile and group the snapshot names, so a missing catalog cannot fold them away.
    private static func passthroughLibrary(for snapshot: SessionSnapshot2) -> LibrarySpaceCatalog {
        var profiles: [UUID: BrowserProfile] = [
            BrowserProfile.personalID: BrowserProfile(id: BrowserProfile.personalID, name: "Personal")
        ]
        var groups: [BrowserTabGroup] = []
        var seenGroups = Set<UUID>()
        func absorb(_ ref: Session2SpaceRef) {
            if profiles[ref.profileID] == nil {
                profiles[ref.profileID] = BrowserProfile(id: ref.profileID, name: "Profile")
            }
            if case let .named(profileID, groupID) = ref, seenGroups.insert(groupID).inserted {
                groups.append(BrowserTabGroup(id: groupID, profileID: profileID, name: "Session", selectedTabID: nil))
            }
        }
        for space in snapshot.spaces { absorb(space.space) }
        for window in snapshot.windows { absorb(window.space) }
        for entry in snapshot.essentials where profiles[entry.profileID] == nil {
            profiles[entry.profileID] = BrowserProfile(id: entry.profileID, name: "Profile")
        }
        return LibrarySpaceCatalog(profiles: Array(profiles.values), groups: groups, appearances: [])
    }

    func owns(_ controller: BrowserWindowController) -> Bool {
        controllers.contains { $0 === controller }
    }

    func controller(showing space: SpaceKey) -> BrowserWindowController? {
        guard let id = catalog.windowShowing(space) else { return nil }
        return controllers.first { $0.windowID == id }
    }

    private func makeController(
        windowID: UUID,
        space: SpaceKey,
        session: BrowserSession,
        showsCatalogTab: Bool
    ) -> BrowserWindowController {
        let controller = BrowserWindowController(
            session: session,
            windowID: windowID,
            spaceKey: space,
            showsCatalogTab: showsCatalogTab,
            sidebarWidths: sidebarWidths
        )
        wire(controller)
        return controller
    }

    private func makeRestoredController(for state: WindowState) -> BrowserWindowController {
        let session = visibleTab(in: state)?.session ?? makeDisplaySession(for: state.space)
        let controller = makeController(
            windowID: state.id,
            space: state.space,
            session: session,
            showsCatalogTab: visibleTab(in: state) != nil
        )
        return controller
    }

    private func wire(_ controller: BrowserWindowController) {
        controller.splitCatalog = catalog
        controller.onSplitCommand = { [weak self, weak controller] layout, ids in
            guard let self, let controller else { return }
            do { try self.split(in: controller, layout: layout, tabs: ids) } catch { self.onFailure?(error) }
        }
        controller.onSplitTabMenuCommand = { [weak self, weak controller] command in
            guard let self, let controller, controller.canPerformSplitTabMenuCommand(command) else { return }
            do {
                try self.requireCommand()
                guard self.owns(controller), let key = controller.spaceKey else { throw WorkspaceError.invalidSource }
                try self.refuseDeleting(key)
                let previousSelection = controller.windowID.flatMap { self.catalog.window(id: $0) }
                    .flatMap { self.visibleTab(in: $0)?.id }
                switch command {
                case let .create(ids, layout):
                    try self.split(in: controller, layout: layout, tabs: ids)
                    return
                case let .layout(id, layout): try self.catalog.setLayout(layout, of: id)
                case let .add(tab, id):
                    try self.catalog.add(tab: tab, toSplit: id)
                    // A context action may address a group other than the foreground one.
                    if let split = self.catalog.space(key)?.splits.first(where: { $0.id == id }) {
                        for paneID in split.tabIDs {
                            if let pane = self.tab(paneID, in: key) { self.bind(pane.session); try self.catalog.activateTab(paneID) }
                        }
                        if !split.tabIDs.contains(controller.session.id), let first = split.tabIDs.first {
                            try self.selectTab(first)
                        }
                    }
                case let .remove(tab, id): try self.catalog.remove(tab: tab, fromSplit: id)
                case let .swap(tab, other, id): try self.catalog.swap(tab: tab, with: other, inSplit: id)
                case let .unsplit(id): try self.catalog.unsplit(splitID: id)
                }
                let selection = controller.windowID.flatMap { self.catalog.window(id: $0) }
                    .flatMap { self.visibleTab(in: $0) }
                if selection?.id != previousSelection {
                    if let selection {
                        self.retireDisplaySession(of: controller)
                        self.bind(selection.session)
                        controller.rebind(selection.session, showsCatalogTab: true)
                        try self.catalog.activateTab(selection.id)
                    } else {
                        self.installDisplaySession(on: controller)
                    }
                }
                self.sync(controller)
                self.scheduleTopologyChange()
            } catch { self.onFailure?(error) }
        }
        controller.onUnsplitCommand = { [weak self, weak controller] in
            guard let self, let controller else { return }
            do {
                try self.requireCommand()
                guard let split = controller.currentSplit else { return }
                try self.catalog.unsplit(splitID: split.id)
                self.sync(controller)
                self.scheduleTopologyChange()
            } catch { self.onFailure?(error) }
        }
        controller.onNewSplit = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.openInPane(nil, from: controller)
        }
        controller.onSiteShortcut = { [weak self, weak controller] shortcut in
            guard let self, let controller else { return }
            if self.openSiteShortcut(shortcut, from: controller) == .refused { NSSound.beep() }
        }
        controller.onDropTab = { [weak self, weak controller] id, zone in
            guard let self, let controller else { return false }
            do {
                try self.dropTab(id, on: zone, in: controller)
                return true
            } catch {
                self.onFailure?(error)
                return false
            }
        }
        controller.onOverviewSplit = { [weak self, weak controller] ids, layout, active in
            guard let self, let controller else { return false }
            do {
                try self.split(in: controller, layout: layout, tabs: ids, activating: active)
                return true
            } catch {
                self.onFailure?(error)
                return false
            }
        }

        controller.onClose = { [weak self] controller in
            self?.handleClose(controller)
        }
        controller.onBecameKey = { [weak self] controller in
            self?.handleBecameKey(controller)
        }
        controller.onShouldClose = { [weak self] _ in
            guard let self else { return false }
            return self.deletionIsApplying || !self.commandsSuspended
        }
        controller.canInteract = { [weak self] in
            self?.commandsSuspended == false
        }
        controller.onFrameChange = { [weak self] in
            self?.scheduleTopologyChange()
        }
        controller.onNewTab = { [weak self] controller in
            guard let self else { return }
            do { _ = try self.newTab(from: controller) } catch { self.onFailure?(error) }
        }
        controller.onSelectTab = { [weak self] id in
            guard let self else { return }
            do { try self.selectTab(id) } catch { self.onFailure?(error) }
        }
        controller.onCloseTab = { [weak self] id in
            guard let self else { return }
            do { try self.closeTab(id) } catch { self.onFailure?(error) }
        }
        controller.onShowSpace = { [weak self] source, key in
            guard let self else { return }
            do { try self.show(space: key, in: source) } catch { self.onFailure?(error) }
        }
        controller.onCloseUnpinned = { [weak self] controller in
            guard let self else { return }
            do { try self.closeUnpinned(in: controller) } catch { self.onFailure?(error) }
        }
        controller.onSleepOtherTabs = { [weak self] controller in
            guard let self else { return }
            do { try self.sleepOtherTabs(in: controller) } catch { self.onFailure?(error) }
        }
        controller.hasOtherAwakeTabs = { [weak self] controller in
            self?.hasOtherAwakeTabs(in: controller) == true
        }
        controller.onFolderCommand = { [weak self] controller, command in
            guard let self else { return nil }
            do { return try self.performFolderCommand(command, from: controller) } catch { self.onFailure?(error); return nil }
        }
        controller.onSelectEssential = { [weak self, weak controller] id in
            guard let self, let controller else { return }
            do { try self.selectEssential(id, from: controller) } catch { self.onFailure?(error) }
        }
        controller.onNewSpace = { [weak self] source in
            self?.beginNewSpace(from: source)
        }
        controller.onCommitNewSpace = { [weak self] source, draft in
            self?.commitNewSpace(draft, from: source)
        }
        controller.onRenameSpace = { [weak self] _, key, name in
            guard let self else { return }
            Task { @MainActor in
                do { try await self.renameSpace(key, to: name) } catch { self.onFailure?(error) }
            }
        }
        controller.onBeginAppearance = { [weak self] source in
            self?.beginSpaceAppearance(from: source)
        }
        controller.onUnloadSpace = { [weak self] source in
            guard let self, let key = source.spaceKey else { return }
            do { try self.unloadSpace(key) } catch { self.onFailure?(error) }
        }
        controller.onDeleteSpace = { [weak self] source in
            guard let self, let key = source.spaceKey else { return }
            Task { @MainActor in
                do { try await self.deleteSpaceWithConfirmation(key, on: source.window) } catch { self.onFailure?(error) }
            }
        }
        controller.onTabCommandState = { [weak self] id in self?.commandState(for: id) }
        controller.onMoveToSpaceMenu = { [weak self, weak controller] id in
            let menu = NSMenu(title: "Move to Session")
            menu.autoenablesItems = false
            guard let self, let controller else { return menu }
            AppDelegate.populateMoveToSpaceMenu(menu, workspace: self, target: controller,
                action: #selector(BrowserWindowController.moveContextTabToSpace(_:)),
                tabID: id, source: self.spaceKey(containing: id))
            return menu
        }
        controller.onMoveTab = { [weak self] _, id, destination in
            guard let self else { return }
            do { _ = try self.moveTab(id, to: destination) } catch { self.onFailure?(error) }
        }
        controller.onOwningSpace = { [weak self] id in
            self?.spaceKey(containing: id)
        }
        controller.onSwipeSpace = { [weak self] source, direction in
            guard let self else { return }
            do { try self.switchSpace(by: direction.delta, from: source) } catch { self.onFailure?(error) }
        }
        controller.onCloseTabs = { [weak self, weak controller] ids in
            guard let self, let controller else { return }
            do {
                // Two or more closed together can come back from the window's toast.
                if let batch = try self.closeTabsUndoably(ids, in: controller, joining: controller.toastBatchID), batch.count > 1 {
                    controller.presentClosedBatch(batch)
                }
            } catch { self.onFailure?(error) }
        }
        controller.onTabCommand = { [weak self, weak controller] command, id in
            guard let self, let controller else { return }
            do { try self.perform(command, on: id, in: controller) } catch { self.onFailure?(error) }
        }
        controller.onReorderPinned = { [weak self] id, target in
            guard let self else { return }
            do { try self.reorderPinnedTab(id, before: target) } catch { self.onFailure?(error) }
        }
        controller.onDropFavorite = { [weak self, weak controller] url in
            guard let self, let controller else { return }
            do { try self.addEssential(fromFavorite: url, in: controller) } catch { self.onFailure?(error) }
        }
        controller.onSubmitAddress = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.submitAddress(on: controller)
        }
        // A Reading List item shown without a preview completes once when its page next loads (D11).
        ReadingListCapture.complete = { [weak self] session, url, profileID in
            guard let library = self?.library, library.isAvailable else { return }
            let title = session.title
            Task { @MainActor in
                // Update only: an item deleted since the page loaded is never re-created.
                guard let entries = try? await library.readingList(profileID: profileID),
                      entries.contains(where: { $0.url == url && !$0.isRead }),
                      let captured = await ReadingListCapture.capture(session, url: url),
                      let entry = try? await library.addToReadingList(url: url, title: title, summary: captured.summary,
                                                                       thumbnail: captured.thumbnail, privacy: .normal,
                                                                       profileID: profileID) else { return }
                if let words = captured.words { ReadingListWords.record(words, for: entry.id, profileID: profileID) }
            }
        }
        controller.commandLibrary = library ?? commandPeer?.library
        controller.paletteSessionsProvider = { [weak self] source in self?.paletteSessions(for: source) ?? [] }
        controller.paletteNowPlayingProvider = { [weak self] source in self?.paletteNowPlaying(for: source) ?? [] }
        controller.paletteMediaToggle = { [weak self] id in self?.toggleMedia(tab: id) }
        controller.commandBarProvider = { [weak self] source, query, favorites, history in
            guard let self else {
                return CommandBarInput(
                    query: query,
                    engine: .current,
                    isPrivate: source.session.isPrivate,
                    windowID: source.windowID ?? UUID(),
                    tabs: [],
                    spaces: [],
                    favorites: [],
                    history: [],
                    commands: []
                )
            }
            return self.commandBarInput(for: source, query: query, favorites: favorites, history: history)
        }
        controller.tabsModeProvider = { [weak self, weak controller] in
            guard let self, let controller, let key = controller.spaceKey,
                  let space = self.catalog.space(key) else { return [] }
            return (space.pinnedTabs + space.tabs).map { tab in
                let url = tab.session.committedURL ?? tab.pinnedURL
                let host = url.map(AddressResolver.hostForDisplay) ?? ""
                let title = tab.session.title
                return CommandBarTab(id: tab.id, windowID: controller.windowID ?? UUID(),
                    title: title.isEmpty || title == "Rain" ? (host.isEmpty ? "New Tab" : host) : title,
                    host: host, url: url)
            }
        }
        controller.commandBarPerformer = { [weak self] source, row, newTab in
            self?.performCommandBar(row, opensInNewTab: newTab, from: source)
        }
        controller.scheduleStartPageReload()
        controller.installLinkRouting(workspace: self)
    }

    private func adopt(_ controller: BrowserWindowController, notify: Bool = false) {
        controllers.append(controller)
        sync(controller)
        applyInteractionFreeze(to: controller)
        WindowOrdering.makeKeyAndOrderFront(controller.window)
        if notify { scheduleTopologyChange() }
    }

    /// Arms one session's progress feed. Every change routes to the windows whose sidebar
    /// shows that tab, so background rows and essentials spin on their own loads.
    func armProgressReporting(for session: BrowserSession) {
        guard !progressArmed.contains(session) else { return }
        progressArmed.add(session)
        withObservationTracking {
            _ = session.progress
        } onChange: { [weak self, weak session] in
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, !session.closed else { return }
                // One-shot tracking: report, then re-arm.
                self.progressArmed.remove(session)
                self.reportProgress(session.progress, of: session.id)
                self.armProgressReporting(for: session)
            }
        }
    }

    /// One tab's progress, to every window whose sidebar shows that tab anywhere.
    private func reportProgress(_ progress: Double, of tabID: UUID) {
        for controller in controllers where controller.sidebarModel.containsTab(tabID) {
            controller.noteSidebarProgress(progress, tabID: tabID)
        }
    }

    /// The session behind a tab id: rows, pins, and also essentials, which belong to
    /// profiles rather than spaces.
    func sessionForTabID(_ id: UUID) -> BrowserSession? {
        for profile in catalog.profiles {
            if let essential = profile.essentials.first(where: { $0.id == id }) {
                return essential.session
            }
        }
        return spaceKey(containing: id).flatMap { tab(id, in: $0)?.session }
    }

    private func handleBecameKey(_ controller: BrowserWindowController) {
        guard owns(controller), controller.window?.isKeyWindow == true else { return }
        registeredKey = controller
    }

    #if DEBUG
    /// Same bookkeeping as `handleBecameKey`, for an inactive test host whose windows
    /// never actually become key. A window this workspace does not own leaves `registeredKey`.
    private func noteTestHostOrderedFront(_ window: NSWindow) {
        guard AppActivation.isSuppressed, !NSApp.isActive else { return }
        guard let controller = controllers.first(where: { $0.window === window }) else { return }
        registeredKey = controller
    }
    #endif

    private func handleClose(_ controller: BrowserWindowController) {
        guard !tearingDown, owns(controller) else { return }
        let epoch = catalog.privateEpoch
        let spaceKey = controller.spaceKey
        let windowID = controller.windowID
        if mode != .privateBrowsing, let spaceKey, let space = catalog.space(spaceKey) {
            let selected = space.selectedTabID
            let normals = space.tabs
            for tab in normals where tab.id != selected {
                remember(ClosedTabEntry(id: tab.id, url: tab.session.committedURL, title: tab.session.title), in: spaceKey)
            }
            if let selected, let tab = normals.first(where: { $0.id == selected }) {
                remember(ClosedTabEntry(id: tab.id, url: tab.session.committedURL, title: tab.session.title), in: spaceKey)
            }
            for tab in normals {
                library?.forgetSession(tab.id)
                try? catalog.closeTab(tab.id)
                _ = catalog.popClosedTab(in: spaceKey)
            }
        } else if let spaceKey, let space = catalog.space(spaceKey) {
            for tab in space.tabs + space.pinnedTabs {
                library?.forgetSession(tab.id)
            }
        }
        if !controller.showsCatalogTab {
            controller.session.close()
        }
        if let windowID {
            try? catalog.removeWindow(id: windowID)
        }
        if mode == .privateBrowsing, catalog.privateEpoch == nil, let epoch {
            SiteDarkMode.shared.discardPrivateOverlay(for: epoch)
            SiteShields.discardPrivateOverlay(for: epoch)
            idlePrivateContext = BrowsingContext(mode: .privateBrowsing)
        }
        controllers.removeAll { $0 === controller }
        if registeredKey === controller { registeredKey = nil }
        scheduleTopologyChange()
    }

    private func submitAddress(on controller: BrowserWindowController, visit: BrowserLibraryStore.HistoryVisitContext? = nil) {
        guard !commandsSuspended, owns(controller) else { return }
        guard allowsShowing(controller.spaceKey) else { return }
        if !controller.showsCatalogTab {
            guard let space = controller.spaceKey else { return }
            let typed = controller.session.addressText
            do {
                let tab = try catalog.newTab(in: space, url: nil)
                bind(tab.session)
                tab.session.addressText = typed
                retireDisplaySession(of: controller)
                controller.rebind(tab.session, showsCatalogTab: true)
                try catalog.activateTab(tab.id)
                sync(controller)
                scheduleTopologyChange()
            } catch {
                onFailure?(error)
                return
            }
        }
        controller.session.submitAddress(visit: visit)
    }

    private func installDisplaySession(on controller: BrowserWindowController, syncSidebar: Bool = true) {
        guard let space = controller.spaceKey else { return }
        let session = makeDisplaySession(for: space)
        bind(session)
        retireDisplaySession(of: controller)
        controller.rebind(session, showsCatalogTab: false)
        session.activate()
        if syncSidebar { sync(controller) }
    }

    private func retireDisplaySession(of controller: BrowserWindowController) {
        guard !controller.showsCatalogTab else { return }
        controller.session.close()
    }

    private func makeDisplaySession(for space: SpaceKey) -> BrowserSession {
        let context = catalog.browsingContext(for: space) ?? browsingContext
        let legacy = sessionFactory
        if let legacy {
            let made = legacy(UUID(), nil)
            if made.browsingContext === context, made.runtime == nil { return made }
            if made.runtime == nil, made.browsingContext.mode == context.mode {
                return made.replacingContext(context)
            }
        }
        return BrowserSession(id: UUID(), committedURL: nil, browsingContext: context)
    }

    private func visibleTab(in state: WindowState) -> BrowserTab? {
        if let essentialID = state.selectedEssentialID,
           let profileID = state.space.profileID,
           let essential = catalog.profile(id: profileID)?.essentials.first(where: { $0.id == essentialID }) {
            return essential
        }
        guard let space = catalog.space(state.space), let selected = space.selectedTabID else { return nil }
        return (space.pinnedTabs + space.tabs).first { $0.id == selected }
    }

    func tab(_ id: UUID, in spaceKey: SpaceKey) -> BrowserTab? {
        guard let space = catalog.space(spaceKey) else { return nil }
        return (space.pinnedTabs + space.tabs).first { $0.id == id }
    }

    func spaceKey(containing id: UUID) -> SpaceKey? {
        for profile in catalog.profiles {
            if profile.essentials.contains(where: { $0.id == id }) {
                if let window = catalog.windows.first(where: { $0.selectedEssentialID == id }) {
                    return window.space
                }
                return profile.defaultSpace.key
            }
            for space in profile.allSpaces {
                if space.tabs.contains(where: { $0.id == id }) || space.pinnedTabs.contains(where: { $0.id == id }) {
                    return space.key
                }
            }
        }
        for state in catalog.windows where state.space.isPrivate {
            guard let space = catalog.space(state.space) else { continue }
            if space.tabs.contains(where: { $0.id == id }) || space.pinnedTabs.contains(where: { $0.id == id }) {
                return state.space
            }
        }
        return nil
    }

    func bind(_ session: BrowserSession) {
        // A tab is an agent's while it is in an agent's session, whoever loaded it
        // (mac-agent-bridge D5). A popup not inserted yet keeps the flag it was made with.
        let inCatalog = spaceKey(containing: session.id) != nil
        session.agentHeld = inCatalog ? isInAgentSession(session.id) : session.agentHeld
        if session.agentHeld {
            bindAgent(session)
        } else {
            bindOwner(session)
        }
    }

    /// The owner's wiring: history, popups into windows, off-site opens.
    func bindOwner(_ session: BrowserSession) {
        session.enableTabInspection()
        applyIdentity(to: session)
        session.sidebarMedia.onChange = { [weak self] in
            guard let self else { return }
            for controller in self.controllers { self.refreshMedia(in: controller) }
            PalettePanelController.shared.refreshNowPlaying()
            self.activityFeed.bump()
        }
        armProgressReporting(for: session)
        session.onInteractionStateChange = { [weak self] in self?.scheduleTopologyChange() }
        session.onCommittedURLChange = { [weak self, weak session] _ in
            guard let self, let session else { return }
            // The reset control appears once the current address leaves the pin.
            self.refresh(session.id)
            self.scheduleTopologyChange()
        }
        session.onPopup = { [weak self, weak session] url in
            guard let self, let session else { return }
            self.openPopup(url, from: session)
        }
        session.onScriptPopup = { [weak self, weak session] url, configuration in
            guard let self, let session else { return nil }
            return self.openScriptPopup(url, configuration: configuration, from: session)
        }
        session.onCloseScriptPopup = { [weak self, weak session] in
            guard let self, let session else { return }
            self.closeScriptPopup(session)
        }
        session.pinnedNavigationSite = { [weak self, weak session] in
            guard let self, let session else { return nil }
            return self.catalog.pinnedNavigationAnchor(for: session.id)
        }
        session.onOpenOffSite = { [weak self, weak session] url in
            guard let self, let session else { return }
            self.openOffSite(url, from: session)
        }
        guard mode == .normal, library != nil else { return }
        session.onHistoryCommit = { [weak self, weak session] navigationID, url, context in
            guard let session else { return }
            // History lands in the tab's profile, like iOS.
            self?.library?.recordCommitted(
                sessionID: session.id,
                navigationID: navigationID,
                url: url,
                date: Date(),
                privacy: .normal,
                profileID: session.browsingContext.profileID,
                context: context
            )
        }
        session.onHistoryTitle = { [weak self, weak session] navigationID, url, title in
            guard let session else { return }
            self?.library?.updateTitle(
                sessionID: session.id,
                navigationID: navigationID,
                url: url,
                title: title,
                privacy: .normal,
                profileID: session.browsingContext.profileID
            )
        }
    }

    /// Where an off-site navigation from a pin or an essential opens.
    /// A visible source uses its window's space. A pin uses its own space. An essential that
    /// stayed loaded after the window moved on uses the key window when that window shows
    /// the same profile, which is the space the user is in.
    private func spaceForOffSite(_ id: UUID) -> SpaceKey? {
        if let showing = controllers.first(where: { $0.session.id == id })?.spaceKey {
            return showing
        }
        guard let located = spaceKey(containing: id) else { return nil }
        guard catalog.commandState(for: id)?.role == .essential else { return located }
        if let key = keyController?.spaceKey, key.profileID == catalog.commandState(for: id)?.profileID {
            return key
        }
        return located
    }

    /// A pinned tab or an essential navigated to another site. The new tab is normal, in the
    /// current space. The pinned page is left where it was: this never loads `url` there.
    private func openOffSite(_ url: URL, from source: BrowserSession) {
        guard !commandsSuspended else { return }
        guard let space = spaceForOffSite(source.id) else { return }
        do {
            let tab = try catalog.newTab(in: space, url: url)
            bind(tab.session)
            if let controller = controller(showing: space) {
                retireDisplaySession(of: controller)
                controller.rebind(tab.session, showsCatalogTab: true)
                try catalog.activateTab(tab.id)
                sync(controller)
                WindowOrdering.makeKeyAndOrderFront(controller.window)
            } else {
                try catalog.activateTab(tab.id)
            }
            scheduleTopologyChange()
        } catch {
            onFailure?(error)
        }
    }

    private func openScriptPopup(_ url: URL, configuration: WKWebViewConfiguration,
                                 from source: BrowserSession) -> WKWebView? {
        guard !commandsSuspended, source.admitsScriptPopup() else { return nil }
        let owner = controllers.first { $0.session.id == source.id }
        let space = owner?.spaceKey ?? spaceKey(containing: source.id)
        guard let space, allowsShowing(space), let context = catalog.browsingContext(for: space) else {
            source.enqueueLoad(url)
            return nil
        }
        guard configuration.websiteDataStore === context.websiteDataStore else {
            openPopup(url, from: source)
            return nil
        }
        assert(configuration.websiteDataStore === context.websiteDataStore)
        let popup = BrowserSession(browsingContext: context, rulesLoader: source.runtime?.rulesLoader)
        let view = popup.adoptPopup(configuration: configuration, opener: source.id, url: url)
        do {
            try catalog.insertExistingTab(popup, after: source.id, in: space)
        } catch {
            popup.close()
            onFailure?(error)
            return nil
        }
        source.trackScriptPopup(popup)
        bind(popup)
        if let controller = owner ?? controller(showing: space) {
            retireDisplaySession(of: controller)
            controller.rebind(popup, showsCatalogTab: true)
            do { try catalog.activateTab(popup.id) } catch { onFailure?(error) }
            sync(controller)
            WindowOrdering.makeKeyAndOrderFront(controller.window)
        } else {
            do { try catalog.activateTab(popup.id) } catch { onFailure?(error) }
        }
        scheduleTopologyChange()
        return view
    }

    private func closeScriptPopup(_ session: BrowserSession) {
        guard let opener = session.openerTabID else { return }
        // Capture the owning window before normal close rebinds it to another tab.
        let owner = controllers.first { $0.session.id == session.id }
        let openerInWindow: Bool
        let essentialOpener: Bool
        if let owner, let space = owner.spaceKey {
            essentialOpener = catalog.profiles.first(where: { $0.id == space.profileID })?
                .essentials.contains(where: { $0.id == opener }) == true
            openerInWindow = tab(opener, in: space) != nil || essentialOpener
        } else { openerInWindow = false; essentialOpener = false }
        do {
            try closeTab(session.id)
            if openerInWindow {
                if essentialOpener, let owner { try selectEssential(opener, from: owner) }
                else { try selectTab(opener) }
            }
        } catch { onFailure?(error) }
    }

    private func openPopup(_ url: URL, from source: BrowserSession) {
        guard !commandsSuspended else { return }
        let space = controllers.first { $0.session.id == source.id }?.spaceKey ?? spaceKey(containing: source.id)
        guard let space, allowsShowing(space) else {
            source.enqueueLoad(url)
            return
        }
        do {
            let tab = try catalog.newTab(in: space, url: url)
            bind(tab.session)
            if let controller = controller(showing: space) {
                retireDisplaySession(of: controller)
                controller.rebind(tab.session, showsCatalogTab: true)
                try catalog.activateTab(tab.id)
                sync(controller)
                WindowOrdering.makeKeyAndOrderFront(controller.window)
            } else {
                try catalog.activateTab(tab.id)
            }
            scheduleTopologyChange()
        } catch SpaceCatalogError.invalidURL {
            source.enqueueLoad(url)
        } catch {
            onFailure?(error)
        }
    }

    func sync(_ controller: BrowserWindowController) {
        tabSleeper?.noteScreenChange()
        activityFeed.bump()
        guard let windowID = controller.windowID,
              let model = SidebarModel.make(catalog: catalog, windowID: windowID) else {
            controller.presentSidebar(.empty)
            return
        }
        if let split = controller.currentSplit, let key = controller.spaceKey {
            for id in split.tabIDs { if let pane = tab(id, in: key) { bind(pane.session) } }
        }
        controller.refreshSplitPresentation()
        controller.presentSidebar(model)
        seedInFlightLoads(of: model, in: controller)
        refreshMedia(in: controller)
    }

    /// The new, or re-shown, sidebar adopts tabs that may already be loading. Seed every
    /// represented session's current progress; live reports alone start on the next tick.
    private func refreshMedia(in controller: BrowserWindowController) {
        controller.refreshTabMedia()
        let model = controller.sidebarModel
        let sessions = (model.pinned + model.normal + model.essentials).compactMap { sessionForTabID($0.id) }
        let candidates = sessions.filter {
            !$0.closed && ($0.sidebarMedia.current?.started ?? 0) > controller.mediaDismissedAt
        }
        // A tab whose followed element is paused while another plays with sound still
        // counts, so the tile can stop it (mac-now-playing D1).
        let active = candidates.filter { $0.sidebarMedia.isPlaying }
        let latest = active.max {
            ($0.sidebarMedia.current?.started ?? 0) < ($1.sidebarMedia.current?.started ?? 0)
        }
        // Selection is a persistent preference, including event-driven updates
        // caused by mute/pause. An unrelated background tab cannot steal controls.
        let selected = candidates.first { $0.id == controller.session.id }
        controller.presentMedia(selected ?? latest)
    }

    private func seedInFlightLoads(of model: SidebarModel, in controller: BrowserWindowController) {
        for item in model.pinned + model.normal + model.essentials {
            guard let session = sessionForTabID(item.id) else { continue }
            let progress = session.progress
            guard progress > 0, progress < 1 else { continue }
            controller.noteSidebarProgress(progress, tabID: item.id)
        }
    }

    private func remember(_ entry: ClosedTabEntry, in space: SpaceKey) {
        guard mode != .privateBrowsing else { return }
        // A newer close: ⇧⌘T now reopens it first, so a toast offering an older batch leaves (the
        // batch stays for ⇧⌘T once the newer ones are back).
        if let batch = lastClosedBatch { controllers.forEach { $0.closedBatchGone(batch.id) } }
        closedRecords.append(ClosedRecord(space: space, entry: entry))
        if closedRecords.count > SpaceCatalog.maximumClosedTabsPerSpace {
            closedRecords.removeFirst(closedRecords.count - SpaceCatalog.maximumClosedTabsPerSpace)
        }
    }

    private func recordEveryNormalTab() {
        for profile in catalog.profiles {
            for space in profile.allSpaces {
                for tab in space.tabs {
                    remember(ClosedTabEntry(id: tab.id, url: tab.session.committedURL, title: tab.session.title), in: space.key)
                }
            }
        }
    }

    private func selectAdjacent(forward: Bool) throws {
        try requireCommand()
        guard let controller = keyController, let spaceKey = controller.spaceKey, let space = catalog.space(spaceKey) else {
            throw WorkspaceError.invalidSource
        }
        let rows = space.pinnedTabs.map(\.id) + space.tabs.map(\.id)
        guard rows.count > 1 else { return }
        let essential = controller.windowID.flatMap { catalog.window(id: $0)?.selectedEssentialID }
        let target: UUID
        if essential != nil {
            target = forward ? rows[0] : rows[rows.count - 1]
        } else if let current = space.selectedTabID, let index = rows.firstIndex(of: current) {
            let next = forward ? (index + 1) % rows.count : (index - 1 + rows.count) % rows.count
            target = rows[next]
        } else {
            target = forward ? rows[0] : rows[rows.count - 1]
        }
        try selectTab(target)
    }

    private func finishRestore() {
        capturing = true
        if let captured = try? captureSnapshot() {
            lastNotified = captured
        }
        capturing = false
        restoring = false
        callbackGeneration += 1
        topologyQueued = false
        topologyDeferred = false
    }

    func scheduleTopologyChange() {
        guard mode != .privateBrowsing else { return }
        guard !capturing, !tearingDown else { return }
        if restoring {
            topologyDeferred = true
            return
        }
        guard !topologyQueued else { return }
        topologyQueued = true
        let generation = callbackGeneration
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.callbackGeneration else { return }
                self.topologyQueued = false
                guard !self.restoring, !self.capturing, !self.tearingDown else {
                    if !self.capturing { self.topologyDeferred = true }
                    return
                }
                self.publishTopologyIfChanged()
            }
        }
    }

    private func publishTopologyIfChanged() {
        guard mode != .privateBrowsing else { return }
        guard !restoring, !capturing, !tearingDown else { return }
        let snapshot: SessionSnapshot2
        do {
            snapshot = try captureSnapshot()
        } catch {
            onFailure?(error)
            return
        }
        guard snapshot != lastNotified else { return }
        lastNotified = snapshot
        onTopologyChange?()
    }

    private func applyInteractionFreeze() {
        for controller in controllers {
            applyInteractionFreeze(to: controller)
        }
    }

    private func applyInteractionFreeze(to controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        window.standardWindowButton(.closeButton)?.isEnabled = !commandsSuspended
        controller.refreshCommandAvailability()
        if deletionHold != nil {
            let host = (keyController ?? mostRecentController)?.window ?? window
            ProfileDeletionSheet.present(on: host)
        } else if let sheet = window.attachedSheet, sheet.identifier == ProfileDeletionSheet.identifier {
            ProfileDeletionSheet.dismiss(from: window)
        }
    }

    // MARK: Spaces and profiles

    struct SpaceListing: Equatable {
        var key: SpaceKey
        var name: String
        var profileID: UUID
        var profileName: String
        var isDefault: Bool
        var symbol: String
    }

    struct SpacePrompt: Equatable {
        var title: String
        var detail: String
    }

    /// True while this workspace's `deleteProfile` has claimed `id` and not yet finished or rolled back.
    func profileIsDeleting(_ id: UUID) -> Bool {
        activeDeletion?.profileID == id
    }

    /// True from the moment a deletion is claimed until its defer resumes commands.
    var isDeletingAProfile: Bool { activeDeletion != nil }

    /// False while commands are suspended, and false when `key` belongs to the profile being deleted.
    func allowsShowing(_ key: SpaceKey?) -> Bool {
        if commandsSuspended && !deletionIsApplying { return false }
        guard let id = key?.profileID else { return true }
        return activeDeletion?.profileID != id
    }

    /// The space ⌥⌘← / ⌥⌘→ would show from `controller`, including the wrap at either end.
    func adjacentSpace(by delta: Int, from controller: BrowserWindowController) -> SpaceKey? {
        guard owns(controller), let current = controller.spaceKey else { return nil }
        let spaces = catalog.orderedSpaces()
        guard let index = spaces.firstIndex(where: { $0.key == current }), !spaces.isEmpty else { return nil }
        let count = spaces.count
        let next = (index + delta % count + count) % count
        return spaces[next].key
    }

    func refuseDeleting(_ key: SpaceKey?) throws {
        guard allowsShowing(key) else { throw WorkspaceError.profileDeleting }
    }

    /// Profile order, then each profile's default space and its named spaces.
    func orderedSpaces() -> [SpaceListing] {
        catalog.profiles.flatMap { profile in
            profile.allSpaces.map { space in
                SpaceListing(
                    key: space.key,
                    name: space.name,
                    profileID: profile.id,
                    profileName: profile.profile.name,
                    isDefault: space.key.isDefaultSpace,
                    symbol: space.symbol
                )
            }
        }
    }

    func profileList() -> [BrowserProfile] {
        catalog.profiles.map(\.profile)
    }

    func suggestedSpaceName(in profileID: UUID) -> String {
        var names = library?.spaceLibrary.tabGroups(profileID: profileID).map(\.name) ?? []
        if let profile = catalog.profile(id: profileID) {
            names.append(contentsOf: profile.namedSpaces.map(\.name))
        }
        return BrowserLibraryController.nextSpaceName(avoiding: names)
    }

    func spaceDeletionPrompt(for key: SpaceKey) -> SpacePrompt? {
        guard !key.isDefaultSpace, let space = catalog.space(key) else { return nil }
        let tabs = space.tabCount == 1 ? "1 tab" : "\(space.tabCount) tabs"
        return SpacePrompt(
            title: "Delete “\(space.name)”?",
            detail: "This session has \(tabs). They will close."
        )
    }

    func profileDeletionDetail(for id: UUID) -> String {
        guard let profile = catalog.profile(id: id) else { return "" }
        return profile.allSpaces.map { space in
            let tabs = space.tabCount == 1 ? "1 tab" : "\(space.tabCount) tabs"
            return "\(space.name) (\(tabs))"
        }.joined(separator: "\n")
    }

    /// The selected space tab, when it can move. Essentials stay in the profile grid.
    func movableTabID(in controller: BrowserWindowController) -> UUID? {
        guard owns(controller), let id = controller.closableTabID, let key = spaceKey(containing: id),
              let space = catalog.space(key) else { return nil }
        let inSpace = space.tabs.contains { $0.id == id } || space.pinnedTabs.contains { $0.id == id }
        return inSpace ? id : nil
    }

    func switchToSpace(at index: Int, from controller: BrowserWindowController) throws {
        guard !controller.session.isPrivate else { throw WorkspaceError.crossMode }
        let spaces = catalog.orderedSpaces()
        guard spaces.indices.contains(index) else { return }
        try show(space: spaces[index].key, in: controller)
    }

    func switchSpace(by delta: Int, from controller: BrowserWindowController) throws {
        guard !controller.session.isPrivate else { throw WorkspaceError.crossMode }
        guard owns(controller), let current = controller.spaceKey else { throw WorkspaceError.invalidSource }
        let spaces = catalog.orderedSpaces()
        guard let index = spaces.firstIndex(where: { $0.key == current }), !spaces.isEmpty else {
            throw WorkspaceError.invalidSource
        }
        let count = spaces.count
        let next = (index + delta % count + count) % count
        if spaces[next].key != current {
            controller.requestSpaceSwitchDirection(delta > 0 ? .next : .previous, destination: spaces[next].key)
        }
        // show may focus another window or throw without changing this sidebar.
        // A successful switch may defer its sidebar model during chrome motion;
        // leave that direction for animateSpaceChange to consume.
        defer {
            if controller.spaceKey == current { controller.requestSpaceSwitchDirection(nil) }
        }
        try show(space: spaces[next].key, in: controller)
    }

    func createSpace(
        name: String,
        profileID: UUID,
        symbol: String,
        color: String,
        in controller: BrowserWindowController,
        withFirstTab: Bool = false
    ) async throws {
        try requireCommand()
        guard owns(controller) else { throw WorkspaceError.invalidSource }
        try refuseDeleting(.persisted(.default(profileID: profileID)))
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let group = try await library.createSpace(name: name, profileID: profileID, symbol: symbol, color: color)
        let appearance = SpaceAppearance(groupID: group.id, symbol: symbol, color: color)
        let key = SpaceKey.persisted(.named(profileID: profileID, groupID: group.id))
        let previous = controller.spaceKey
        do {
            try catalog.insertNamedSpace(group, appearance: appearance)
            // Create the first tab before changing the window's selected space. A
            // capacity failure follows the same persisted-space rollback as insertion.
            if withFirstTab { _ = try catalog.newTab(in: key) }
            syncAll()
            try show(space: key, in: controller)
        } catch {
            if controller.spaceKey == key, let previous {
                try? show(space: previous, in: controller)
            }
            catalog.removeNamedSpace(groupID: group.id, profileID: profileID)
            await library.deleteCreatedSpace(id: group.id, profileID: profileID)
            syncAll()
            throw error
        }
    }

    // MARK: Import From Browser

    /// What an applied import added, for the summary and Remove This Import.
    struct BrowserImportOutcome: Equatable, Sendable {
        let recordID: UUID
        let sessions: Int
        /// Every tab of the new sessions, pinned rows included.
        let tabs: Int
        /// Of `tabs`, the sessions' pinned rows.
        var pinnedRows = 0
        var folders = 0
        let tiles: Int
        let library: BrowserImportLibraryResult
    }

    /// What Remove This Import did.
    struct BrowserImportRemoval: Equatable, Sendable {
        var tabsClosed = 0
        var foldersRemoved = 0
        var sessionsRemoved = 0
        /// Sessions that now hold tabs or folders of the user's own, or are on screen: kept, by name.
        var sessionsKept: [String] = []
        var readingListRemoved = 0
        var bookmarksRemoved = 0
        /// A profile the import created that is now empty: undo offers to delete it, with
        /// its website data, after a second confirmation.
        var emptyCreatedProfile: UUID?
    }

    /// Adds a planned import to `profileID`: its sessions after the existing ones (tabs asleep),
    /// its tiles, its Reading List items and history. Nothing on screen changes. The catalog
    /// insert is checked first, then the library rows and the record are written in one
    /// transaction, then the catalog is changed; a failure there removes the rows again.
    func applyImport(
        _ plan: ImportPlan,
        browserID: String,
        sourceProfile: String,
        profileID: UUID,
        createdProfile: Bool = false
    ) async throws -> BrowserImportOutcome {
        try requireCommand()
        guard mode == .normal else { throw WorkspaceError.privatePersistence }
        try refuseDeleting(.persisted(.default(profileID: profileID)))
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let inserts = try plan.sessions.map { session in
            let pinned = session.pinnedRowIDs
            return SpaceCatalog.ImportedSpaceInsert(
                group: BrowserTabGroup(id: session.id, profileID: profileID, name: session.name, selectedTabID: nil),
                appearance: SpaceAppearance(groupID: session.id, symbol: session.symbol, color: session.color),
                tabs: session.tabs.map { .init(id: $0.id, url: $0.url, title: $0.title, pinned: pinned.contains($0.id)) },
                splits: try session.splits.map { split in
                    let fraction = 1.0 / Double(split.tabIDs.count)
                    return try Session2Split(
                        id: split.id,
                        tabIDs: split.tabIDs,
                        layout: split.sideBySide ? .sideBySide : .stacked,
                        fractions: Array(repeating: fraction, count: split.tabIDs.count)
                    )
                },
                outline: session.outlineNodes
            )
        }
        let tiles = plan.tiles.map { (id: $0.id, url: $0.url, title: $0.title) }
        try catalog.insertImported(inserts, tiles: tiles, profileID: profileID, checkOnly: true)

        let recordID = UUID()
        let request = BrowserImportLibraryWrite(
            recordID: recordID,
            profileID: profileID,
            createdProfile: createdProfile,
            browserID: browserID,
            sourceProfile: sourceProfile,
            started: Date(),
            sessions: plan.sessions.map { .init(id: $0.id, name: $0.name, symbol: $0.symbol, color: $0.color, sourceID: $0.sourceID, emoji: $0.emoji) },
            tabs: plan.sessions.flatMap(\.tabs).map { .init(rainID: $0.id, sourceID: $0.sourceID, folderPath: $0.folderPath) },
            tiles: plan.tiles.map { .init(rainID: $0.id, sourceID: $0.sourceID, folderPath: []) },
            folders: plan.sessions.flatMap(\.folders).map { .init(rainID: $0.id, sourceID: $0.sourceID, folderPath: $0.path) },
            readingList: plan.readingList,
            bookmarks: plan.library?.bookmarks ?? [],
            history: plan.library?.historyByProfile.values.flatMap { $0 } ?? [],
            report: (try? JSONEncoder().encode(plan.notes)) ?? Data()
        )
        let written = try await library.beginBrowserImport(request)
        do {
            try requireCommand()
            try catalog.insertImported(inserts, tiles: tiles, profileID: profileID)
        } catch {
            _ = try? await library.removeBrowserImportLibrary(recordID, sessionIDs: plan.sessions.map(\.id))
            throw error
        }
        syncAll()
        scheduleTopologyChange()
        // The sessions now save with the next topology change. If Rain stops before that,
        // the record says done over empty sessions, and Past imports ▸ Remove takes them back.
        try await library.setBrowserImportState(recordID, .done)
        return BrowserImportOutcome(
            recordID: recordID,
            sessions: plan.sessions.count,
            tabs: plan.sessions.reduce(0) { $0 + $1.tabs.count },
            pinnedRows: plan.sessions.reduce(0) { $0 + $1.pinnedRowIDs.count },
            folders: plan.sessions.reduce(0) { $0 + $1.folders.count },
            tiles: plan.tiles.count,
            library: written
        )
    }

    /// Remove This Import: closes the tabs and tiles it created, wherever they are now,
    /// removes its Reading List items, and deletes its sessions that are empty afterwards
    /// and not on screen. Sessions holding the user's own tabs are kept. History stays.
    func removeImport(_ record: BrowserImportRecord) async throws -> BrowserImportRemoval {
        try requireCommand()
        guard mode == .normal else { throw WorkspaceError.privatePersistence }
        guard let library else { throw WorkspaceError.catalogUnavailable }
        var removal = BrowserImportRemoval()
        let created = Set((record.items[.tab] ?? [:]).keys).union((record.items[.tile] ?? [:]).keys)
        // Windows whose page, split or pinned tab is about to close re-present afterwards,
        // as Close Tab does, so none is left on a closed session.
        var affected: [(controller: BrowserWindowController, key: SpaceKey, shown: UUID?, essential: Bool)] = []
        for controller in controllers {
            guard let key = controller.spaceKey, let windowID = controller.windowID else { continue }
            let essential = catalog.window(id: windowID)?.selectedEssentialID.map(created.contains) ?? false
            let shown = controller.session.id
            let splitTouched = catalog.space(key)?.splits.contains { $0.tabIDs.contains(where: created.contains) } ?? false
            if essential || created.contains(shown) || splitTouched {
                affected.append((controller, key, created.contains(shown) ? shown : nil, essential))
            }
        }
        removal.tabsClosed = catalog.removeImported(tabIDs: created)
        for id in created { library.forgetSession(id) }
        // The folders it made go too, wherever they are now; anything of the user's in one
        // takes its place (mac-sidebar-folders F13).
        for id in (record.items[.folder] ?? [:]).keys where catalog.space(containingFolder: id) != nil {
            if (try? catalog.deleteFolder(id)) != nil { removal.foldersRemoved += 1 }
        }
        for entry in affected {
            try? presentSelection(on: entry.controller, spaceKey: entry.key, closedID: entry.shown, wasEssential: entry.essential)
        }
        var empty: [UUID] = []
        for groupID in (record.items[.session] ?? [:]).keys {
            let key = SpaceKey.persisted(.named(profileID: record.profileID, groupID: groupID))
            guard let space = catalog.space(key) else {
                // The catalog no longer holds it: let the store drop its row too.
                empty.append(groupID)
                continue
            }
            // A folder still there is the user's own (the import's are gone): it keeps the session.
            if space.isEmpty && !space.outline.hasFolders && catalog.windowShowing(key) == nil {
                empty.append(groupID)
            } else {
                removal.sessionsKept.append(space.name)
            }
        }
        let taken = try await library.removeBrowserImportLibrary(record.id, sessionIDs: empty)
        removal.readingListRemoved = taken.readingList
        removal.bookmarksRemoved = taken.bookmarks
        for groupID in empty {
            catalog.removeNamedSpace(groupID: groupID, profileID: record.profileID)
        }
        removal.sessionsRemoved = empty.count
        removal.sessionsKept.sort()
        if let created = record.items[.profile]?.keys.first, let profile = catalog.profile(id: created),
           profile.essentials.isEmpty, profile.namedSpaces.isEmpty, profile.defaultSpace.isEmpty {
            removal.emptyCreatedProfile = created
        }
        syncAll()
        scheduleTopologyChange()
        return removal
    }

    /// For the review: how many tabs and folders could be added now, the profile's free tiles,
    /// its tiles' addresses and its session names.
    func importRoom(profileID: UUID) -> (tabs: Int, folders: Int, tiles: Int, tileURLs: Set<URL>, sessionNames: [String]) {
        let profile = catalog.profile(id: profileID)
        let essentials = profile?.essentials ?? []
        let live = catalog.totalTabCount
        let folders = catalog.profiles.reduce(0) { sum, profile in
            profile.allSpaces.reduce(sum) { $0 + $1.outline.folders.count }
        }
        return (
            tabs: max(0, SessionSnapshot2.maximumTabCount - live),
            folders: max(0, TabOutline.maxFoldersInAll - folders),
            tiles: max(0, SessionSnapshot2.maximumEssentialsPerProfile - essentials.count),
            tileURLs: Set(essentials.compactMap(\.pinnedURL)),
            sessionNames: (profile?.namedSpaces ?? []).map(\.name) + [profile?.defaultSpace.name].compactMap { $0 }
        )
    }

    /// Whether a recorded session still exists, for re-import.
    func importedSessionExists(groupID: UUID, profileID: UUID) -> Bool {
        catalog.space(.persisted(.named(profileID: profileID, groupID: groupID))) != nil
    }

    func renameSpace(_ key: SpaceKey, to name: String) async throws {
        try requireCommand()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard case let .persisted(.named(profileID, groupID)) = key else {
            throw SpaceCatalogError.defaultSpaceProtected
        }
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let group = try await library.renameSpace(id: groupID, profileID: profileID, to: trimmed)
        try catalog.renameDisplayedSpace(key, to: group.name)
        syncAll()
        scheduleTopologyChange()
    }

    func setSpaceMark(_ key: SpaceKey, symbol: String, color: String) async throws {
        try requireCommand()
        if key.isDefaultSpace, let profileID = key.profileID {
            guard let library else { throw WorkspaceError.catalogUnavailable }
            _ = try await library.setProfileAppearance(id: profileID, symbol: symbol, color: color)
        } else if case let .persisted(.named(_, groupID)) = key {
            guard let library else { throw WorkspaceError.catalogUnavailable }
            try await library.setSpaceAppearance(groupID: groupID, symbol: symbol, color: color)
        }
        try catalog.setDisplayedAppearance(key, symbol: symbol, color: color)
        syncAll()
        scheduleTopologyChange()
    }

    func unloadSpace(_ key: SpaceKey) throws {
        try requireCommand()
        try catalog.unloadSpace(key)
        if let controller = controller(showing: key) {
            if let windowID = controller.windowID,
               let essentialID = catalog.window(id: windowID)?.selectedEssentialID,
               let profileID = key.profileID,
               let essential = catalog.profile(id: profileID)?.essentials.first(where: { $0.id == essentialID }) {
                // The essential stays loaded. Rebinding the space's row would show an
                // unloaded tab under a sidebar that still selects the essential.
                controller.rebind(essential.session, showsCatalogTab: true)
            } else if let selected = catalog.space(key)?.selectedTabID,
                      let tab = tab(selected, in: key) {
                controller.rebind(tab.session, showsCatalogTab: true)
            }
            sync(controller)
        }
        scheduleTopologyChange()
    }

    /// Closes the space's tabs, removes both rows, and moves a window that was showing it.
    func deleteSpace(_ key: SpaceKey) async throws {
        try requireCommand()
        guard case let .persisted(.named(profileID, groupID)) = key else {
            throw SpaceCatalogError.defaultSpaceProtected
        }
        guard let library else { throw WorkspaceError.catalogUnavailable }
        guard deletingSpaces.insert(key).inserted else { throw WorkspaceError.suspended }
        defer { deletingSpaces.remove(key) }
        try await library.deleteSpace(id: groupID, profileID: profileID)
        // Its Identify As setting goes with it (mac-session-identity).
        identities.set(.rain, for: key)
        let fallback = SpaceKey.persisted(.default(profileID: profileID))
        if let holder = catalog.windowShowing(key),
           let controller = controllers.first(where: { $0.windowID == holder }) {
            if catalog.windowShowing(fallback) == nil || catalog.windowShowing(fallback) == holder {
                try show(space: fallback, in: controller)
            } else if let other = catalog.windowShowing(fallback),
                      let existing = controllers.first(where: { $0.windowID == other }) {
                WindowOrdering.makeKeyAndOrderFront(existing.window)
                controller.window?.close()
            }
        }
        catalog.removeNamedSpace(groupID: groupID, profileID: profileID)
        purgeClosedRecords(in: key)
        syncAll()
        scheduleTopologyChange()
    }

    func deleteSpaceWithConfirmation(_ key: SpaceKey, on window: NSWindow?) async throws {
        guard let prompt = spaceDeletionPrompt(for: key) else { throw SpaceCatalogError.defaultSpaceProtected }
        guard await confirm(prompt, on: window) else { return }
        try await deleteSpace(key)
    }

    @discardableResult
    func createProfile(name: String, symbol: String, color: String) async throws -> BrowserProfile {
        try requireCommand()
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let profile = try await library.createProfile(name: name, symbol: symbol, color: color)
        catalog.insertProfile(profile)
        syncAll()
        return profile
    }

    func renameProfile(id: UUID, to name: String) async throws {
        try requireCommand()
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let profile = try await library.renameProfile(id: id, to: name)
        try catalog.renameDisplayedProfile(id: id, to: profile.name)
        syncAll()
        scheduleTopologyChange()
    }

    func setProfileMark(id: UUID, symbol: String, color: String) async throws {
        try requireCommand()
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let profile = try await library.setProfileAppearance(id: id, symbol: symbol, color: color)
        let key = SpaceKey.persisted(.default(profileID: id))
        try catalog.setDisplayedAppearance(key, symbol: profile.symbol, color: profile.color)
        syncAll()
        scheduleTopologyChange()
    }

    /// One profile deletion at a time. A second request is refused before it snapshots.
    /// Snapshot, suspend both workspaces, then tear down. Any throw after teardown begins
    /// restores the snapshot and leaves the profile rows in place. This operation's defer
    /// is the only thing that drops the suspension hold it took.
    func deleteProfile(id: UUID) async throws {
        guard activeDeletion == nil else { throw WorkspaceError.profileDeleting }
        try requireCommand()
        guard id != BrowserProfile.personalID else { throw SpaceCatalogError.personalProfileProtected }
        guard let profile = catalog.profile(id: id) else { throw SpaceCatalogError.profileNotFound }
        guard let library else { throw WorkspaceError.catalogUnavailable }
        let sessionKeys = profile.allSpaces.map(\.key)
        // The sessions' identities go once the profile is gone. Its proxy stays saved until
        // its store's removal clears it: a proxied store is held until the proxy is cleared.
        defer {
            if catalog.profile(id: id) == nil {
                CertificateExceptions.forgetProfile(id)
                for key in sessionKeys { identities.set(.rain, for: key) }
            }
        }

        let lease = DeletionLease(profileID: id)
        activeDeletion = lease
        defer {
            if activeDeletion === lease {
                activeDeletion = nil
                resumeCommands(heldBy: lease)
                onProfileDeletionActivity?(false)
            }
        }

        let preservedSpaces = profile.allSpaces.map(preservedSpace)
        let preservedEssentials = profile.essentials.map(preservedTab)
        let preservedWindows = preservedBindings(ofProfile: id)
        suspendCommands(heldBy: lease)
        onProfileDeletionActivity?(true)

        do {
            // Revoke queued snapshots and durably purge them before deletion can succeed.
            clearInteractionStates(profileID: id)
            try await onWillDeleteProfile?(id)
            await releaseProfileRuntimes(id)
            try await validateWritableState(using: library)
            try await deleteProfileRows(id, using: library)
            deletionIsApplying = true
            defer { deletionIsApplying = false }
            try moveWindows(ofProfile: id, to: .persisted(.default(profileID: BrowserProfile.personalID)))
            try catalog.removeProfile(id: id)
            purgeClosedRecords(ofProfile: id)
            ReadingListWords.removeProfileFiles(id)
            syncAll()
            scheduleTopologyChange()
        } catch {
            restoreProfile(id, spaces: preservedSpaces, essentials: preservedEssentials, windows: preservedWindows)
            throw error
        }
        scheduleWebsiteDataRemoval(for: id)
    }

    /// Restored tabs that haven't loaded show their last title from history instead of their
    /// host: the session file keeps only addresses. Only a
    /// session still holding the default title is touched; a load always wins.
    func applyRestoredTitles() async {
        guard let library else { return }
        func untitled(_ tab: BrowserTab) -> Bool {
            let title = tab.session.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return !tab.isLoaded && (title.isEmpty || title == "Rain")
        }
        var changed = false
        for profile in catalog.profiles {
            let tabs = profile.allSpaces.flatMap { $0.pinnedTabs + $0.tabs } + profile.essentials
            let waiting = tabs.filter(untitled)
            let urls = waiting.compactMap { $0.session.committedURL ?? $0.pinnedURL }
            guard !urls.isEmpty else { continue }
            let titles = await library.historyTitles(for: urls, profileID: profile.id)
            for tab in waiting where untitled(tab) {
                guard let url = tab.session.committedURL ?? tab.pinnedURL, let title = titles[url] else { continue }
                tab.session.title = title
                changed = true
            }
        }
        if changed { syncAll() }
    }

    /// The profile is deleted once its rows are gone;
    /// its website data store follows. WebKit can hold a just-closed store past the 10 s
    /// retry window, so an unfinished removal stays pending until the next launch.
    private func scheduleWebsiteDataRemoval(for profileID: UUID) {
        PendingProfileStoreRemovals.add(profileID)
        storeRemovals[profileID] = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.removeWebsiteData(for: profileID)
                PendingProfileStoreRemovals.remove(profileID)
            } catch {
                Self.deletionLog.error("Profile \(profileID.uuidString, privacy: .public) website data stays pending until the next launch: \(error.localizedDescription, privacy: .public)")
            }
            self.storeRemovals[profileID] = nil
        }
    }

    #if DEBUG
    func storeRemovalForTesting(_ profileID: UUID) async { await storeRemovals[profileID]?.value }
    var catalogForTesting: SpaceCatalog { catalog }
    #endif

    /// Same profile keeps the web view. Another profile reloads the address in a new session with the same id.
    @discardableResult
    func moveTab(_ id: UUID, to destination: SpaceKey) throws -> BrowserSession {
        try requireCommand()
        let sourceKey = spaceKey(containing: id)
        try refuseDeleting(sourceKey)
        try refuseDeleting(destination)
        let previous = sourceKey.flatMap { tab(id, in: $0) }?.session
        try catalog.moveTab(id, to: destination)
        guard let movedKey = spaceKey(containing: id), let moved = tab(id, in: movedKey) else {
            throw SpaceCatalogError.tabNotFound
        }
        let session = moved.session
        let replaced = previous !== session
        if replaced {
            bind(session)
        } else if session.agentHeld != isInAgentSession(id) {
            // Into or out of an agent's session: the tab changes hands.
            bind(session)
            rebuildForRole(session)
        } else {
            applyIdentity(to: session)
        }
        if let sourceKey, let source = controller(showing: sourceKey) {
            try presentSelection(on: source, spaceKey: sourceKey, closedID: id, wasEssential: false)
            sync(source)
        }
        if replaced, session.committedURL != nil || session.restoreURL != nil {
            try catalog.activateTab(id)
        }
        if let destinationWindow = controller(showing: destination),
           catalog.space(destination)?.selectedTabID == id {
            retireDisplaySession(of: destinationWindow)
            destinationWindow.rebind(session, showsCatalogTab: true)
            if !replaced {
                try catalog.activateTab(id)
            }
            sync(destinationWindow)
        }
        scheduleTopologyChange()
        return session
    }

    private var appearanceSheet: SpaceAppearanceWindowController?

    private func beginNewSpace(from controller: BrowserWindowController) {
        guard !commandsSuspended, owns(controller), !controller.session.isPrivate else { return }
        let profiles = profileList()
        let current = controller.spaceKey?.profileID ?? profiles.first?.id ?? BrowserProfile.personalID
        controller.presentNewSpace(
            profiles: profiles,
            currentProfileID: current,
            suggestedName: { [weak self] profileID in
                self?.suggestedSpaceName(in: profileID) ?? "Session 1"
            }
        )
    }

    /// The inline page already turned a blank name into "Space N". A new space
    /// opens on the new-tab page with the address field focused.
    private func commitNewSpace(_ draft: NewSpaceDraft, from controller: BrowserWindowController) {
        guard !commandsSuspended, owns(controller) else {
            controller.showNewSpaceError(WorkspaceError.invalidSource)
            return
        }
        Task { @MainActor in
            do {
                try await self.createSpace(
                    name: draft.name,
                    profileID: draft.profileID,
                    symbol: draft.symbol,
                    color: draft.color,
                    in: controller,
                    withFirstTab: true
                )
                controller.dismissNewSpace()
                controller.focusAddress()
            } catch {
                controller.showNewSpaceError(error)
            }
        }
    }

    private func beginSpaceAppearance(from controller: BrowserWindowController) {
        guard !commandsSuspended, owns(controller), let window = controller.window, let key = controller.spaceKey,
              let space = catalog.space(key) else { return }
        let sheet = SpaceAppearanceWindowController(symbol: space.symbol, colorName: space.color)
        sheet.onCancel = { [weak self] in
            self?.appearanceSheet?.endSheet()
            self?.appearanceSheet = nil
        }
        sheet.onApply = { [weak self] symbol, color in
            guard let self else { return }
            self.appearanceSheet?.endSheet()
            self.appearanceSheet = nil
            Task { @MainActor in
                do { try await self.setSpaceMark(key, symbol: symbol, color: color) } catch { self.onFailure?(error) }
            }
        }
        appearanceSheet = sheet
        sheet.beginSheet(on: window)
    }

    private func preservedTab(_ tab: BrowserTab) -> SpaceCatalog.RebuiltTab {
        SpaceCatalog.RebuiltTab(
            id: tab.id,
            pinnedURL: tab.pinnedURL,
            committedURL: tab.session.committedURL,
            resumeURL: tab.session.committedURL ?? tab.pinnedURL
        )
    }

    private func preservedSpace(_ space: SpaceState) -> SpaceCatalog.RebuiltSpace {
        SpaceCatalog.RebuiltSpace(
            key: space.key,
            pinned: space.pinnedTabs.map(preservedTab),
            tabs: space.tabs.map(preservedTab),
            selectedTabID: space.selectedTabID,
            splits: space.splits
        )
    }

    private func preservedBindings(ofProfile id: UUID) -> [PreservedWindow] {
        controllers.compactMap { controller in
            guard let space = controller.spaceKey, space.profileID == id, let windowID = controller.windowID else {
                return nil
            }
            return PreservedWindow(
                windowID: windowID,
                space: space,
                selectedEssentialID: catalog.window(id: windowID)?.selectedEssentialID
            )
        }
    }

    /// Puts the snapshotted rows back as unloaded sessions and points the windows at them without loading.
    private func restoreProfile(
        _ id: UUID,
        spaces: [SpaceCatalog.RebuiltSpace],
        essentials: [SpaceCatalog.RebuiltTab],
        windows: [PreservedWindow]
    ) {
        catalog.rebuildClosedProfile(id, spaces: spaces, essentials: essentials)
        for binding in windows {
            guard let controller = controllers.first(where: { $0.windowID == binding.windowID }) else { continue }
            if !controller.showsCatalogTab {
                controller.session.close()
            }
            if let essentialID = binding.selectedEssentialID {
                try? catalog.selectEssential(essentialID, for: binding.windowID)
            }
            if let state = catalog.window(id: binding.windowID), let tab = visibleTab(in: state) {
                bind(tab.session)
                controller.rebind(tab.session, showsCatalogTab: true)
            }
            sync(controller)
        }
    }

    private func purgeClosedRecords(in space: SpaceKey) {
        closedRecords.removeAll { $0.space == space || catalog.space($0.space) == nil }
        if lastClosedBatch?.tabs.contains(where: { $0.space == space }) == true { lastClosedBatch = nil }
    }

    private func purgeClosedRecords(ofProfile id: UUID) {
        closedRecords.removeAll { $0.space.profileID == id || catalog.space($0.space) == nil }
        if lastClosedBatch?.tabs.contains(where: { $0.space.profileID == id }) == true { lastClosedBatch = nil }
    }

    private func releaseProfileRuntimes(_ id: UUID) async {
        guard let profile = catalog.profile(id: id) else { return }
        for space in profile.allSpaces {
            for tab in space.pinnedTabs + space.tabs {
                library?.forgetSession(tab.id)
                tab.session.close()
            }
        }
        for essential in profile.essentials {
            library?.forgetSession(essential.id)
            essential.session.close()
        }
        let placeholderContext = BrowsingContext(mode: .privateBrowsing)
        for controller in controllers where controller.spaceKey?.profileID == id {
            retireDisplaySession(of: controller)
            let placeholder = BrowserSession(id: UUID(), committedURL: nil, browsingContext: placeholderContext)
            bind(placeholder)
            controller.rebind(placeholder, showsCatalogTab: false)
            sync(controller)
        }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func suspendCommands(heldBy lease: DeletionLease) {
        deletionHold = lease
        applyInteractionFreeze()
        guard let commandPeer, commandPeer !== self else { return }
        commandPeer.deletionHold = lease
        commandPeer.applyInteractionFreeze()
    }

    private func resumeCommands(heldBy lease: DeletionLease) {
        if deletionHold === lease {
            deletionHold = nil
            applyInteractionFreeze()
        }
        guard let commandPeer, commandPeer !== self else { return }
        if commandPeer.deletionHold === lease {
            commandPeer.deletionHold = nil
            commandPeer.applyInteractionFreeze()
        }
    }

    private func validateWritableState(using library: BrowserLibraryController) async throws {
        if let profileWritableValidation {
            try await profileWritableValidation()
            return
        }
        try library.validateWritable()
    }

    private func deleteProfileRows(_ id: UUID, using library: BrowserLibraryController) async throws {
        if let profileRowDeletion {
            try await profileRowDeletion(id)
            return
        }
        try await library.deleteProfile(id: id)
    }

    private func removeWebsiteData(for profileID: UUID) async throws {
        if let websiteDataRemoval {
            try await websiteDataRemoval(profileID)
            return
        }
        var last: Error?
        // Allow 10 seconds for WebKit's network process to release the closed profile's store under load.
        for _ in 0..<200 {
            do {
                try await ProfileDataStores.removeWebsiteDataStore(for: profileID)
                return
            } catch {
                last = error
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        throw last ?? ProfileDataStoreError.personalStoreProtected
    }

    private func moveWindows(ofProfile id: UUID, to destination: SpaceKey) throws {
        let affected = controllers.filter { $0.spaceKey?.profileID == id }
        for controller in affected {
            if catalog.windowShowing(destination) == nil || catalog.windowShowing(destination) == controller.windowID {
                try show(space: destination, in: controller)
            }
        }
        let leftovers = controllers.filter { $0.spaceKey?.profileID == id }
        if let holder = catalog.windowShowing(destination),
           let existing = controllers.first(where: { $0.windowID == holder }) {
            WindowOrdering.makeKeyAndOrderFront(existing.window)
        }
        for extra in leftovers {
            extra.window?.close()
        }
    }

    private func confirm(_ prompt: SpacePrompt, on window: NSWindow?) async -> Bool {
        await withCheckedContinuation { continuation in
            let alert = NSAlert()
            alert.messageText = prompt.title
            alert.informativeText = prompt.detail
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            if let window {
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            } else {
                continuation.resume(returning: alert.runModal() == .alertFirstButtonReturn)
            }
        }
    }

    func syncAll() {
        for controller in controllers {
            sync(controller)
        }
    }

    private static func frame(of window: NSWindow) -> SessionWindowFrame? {
        let rect = window.frame
        return try? SessionWindowFrame(
            x: rect.origin.x,
            y: rect.origin.y,
            width: rect.size.width,
            height: rect.size.height
        )
    }

    private func clamp(_ frame: SessionWindowFrame, to window: NSWindow) {
        var size = NSSize(width: frame.width, height: frame.height)
        var origin = NSPoint(x: frame.x, y: frame.y)
        let target = NSRect(origin: origin, size: size)
        if let visible = (NSScreen.screens.first { $0.visibleFrame.intersects(target) } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let minSize = window.minSize
            size.width = min(max(size.width, min(minSize.width, visible.width)), visible.width)
            size.height = min(max(size.height, min(minSize.height, visible.height)), visible.height)
            origin.x = min(max(origin.x, visible.minX), visible.maxX - size.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
        }
        window.setFrame(NSRect(origin: origin, size: size), display: false)
    }
}
