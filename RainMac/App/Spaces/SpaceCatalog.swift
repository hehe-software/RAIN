// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// The library read model the catalog needs: profiles, each profile's tab groups, and each
/// group's Mac-only appearance. Synchronous; the real adapter prefetches from
/// `BrowserLibraryStore`, and tests use a fake.
protocol SpaceLibraryCatalog {
    /// Personal first, then in library order.
    func profiles() -> [BrowserProfile]
    /// One profile's named spaces in library (rowid) order.
    func tabGroups(profileID: UUID) -> [BrowserTabGroup]
    /// The Mac-only symbol and color of a named space; nil when none was stored.
    func spaceAppearance(groupID: UUID) -> SpaceAppearance?
}

/// Something the catalog refused to do. Specific so the shell can phrase a message.
enum SpaceCatalogError: Error, Equatable, Sendable {
    /// 256 tabs across every space plus every essential. The cap counts essentials.
    case tooManyTabs
    /// A profile holds 48 pinned tabs already.
    case tooManyEssentials
    /// Only committed web URLs (http/https) can open in a tab or an essential.
    case invalidURL
    case tabNotFound
    case essentialNotFound
    case profileNotFound
    case spaceNotFound
    case windowNotFound
    case duplicateWindow
    /// The id is already a tab, pin, essential, split, or named space. A window with that
    /// id would make `snapshot()` reject the document.
    case duplicateIdentifier
    /// The catalog's state cannot be written as a schema-2 snapshot. Mutations reject
    /// these states; capturing throws this instead of trapping.
    case invalidSnapshot(SessionSnapshot2.Invalidity)
    /// Another window shows this space; bring that window forward instead of mirroring.
    case spaceOccupied(by: UUID)
    /// 32 windows persist at most.
    case tooManyWindows
    /// Tabs never cross the private boundary: a private tab stays private, a normal tab
    /// stays normal.
    case cannotMoveAcrossBrowsingModes
    /// Pinning stores the address the tab was pinned with; an unstarted tab has none.
    case tabHasNoCommittedURL
    /// Essentials stay in their profile's grid in this version.
    case cannotMoveEssential
    /// Reset applies to pinned tabs and essentials only.
    case notPinned
    /// A profile's default space shows the profile's name. It is not a tab group.
    case defaultSpaceProtected
    /// Personal is the default website data store and cannot be removed.
    case personalProfileProtected
    /// The address is longer than 8 KiB. Nothing was changed.
    case addressTooLong
    /// Saving would pass the schema-2 size limit. Nothing was changed.
    case sessionTooLarge
    /// A split takes two to four tabs, all different.
    case invalidSplitTabCount
    /// Split members are tabs of one space. A tile belongs to no space, and a pinned row
    /// stays out of splits (mac-session-pins D2): neither can be split.
    case cannotSplitAcrossSpaces
    /// The tab is already a pane of one of the space's splits.
    case tabAlreadyInSplit
    case splitNotFound
}

/// One window's place in the model: the space it shows, its captured frame, and optionally
/// the essential of that space's profile it has selected instead of the space's own
/// selection (which is kept so leaving the essential returns to it).
struct WindowState: Identifiable, Equatable, Sendable {
    let id: UUID
    fileprivate(set) var space: SpaceKey
    fileprivate(set) var selectedEssentialID: UUID?
    fileprivate(set) var frame: SessionWindowFrame?
}

/// One space: its sidebar rows (pinned above normal), its selection, and its splits.
/// Persisted spaces belong to a profile; a private window's ephemeral space has none.
/// Empty spaces are allowed: they exist in the tree and serialize nothing.
@MainActor
final class SpaceState: Identifiable {
    let key: SpaceKey
    /// nil for a private window's ephemeral space.
    let profileID: UUID?
    fileprivate(set) var name: String
    fileprivate(set) var symbol: String
    fileprivate(set) var color: String
    fileprivate(set) var pinnedTabs: [BrowserTab] = []
    fileprivate(set) var tabs: [BrowserTab] = []
    /// Nil when the space is empty, or when no row is selected.
    /// Internal setters: `SpaceCatalog+Split.swift` drives selection and split membership.
    internal(set) var selectedTabID: UUID?
    internal(set) var splits: [Session2Split] = []
    /// How the tabs sit in folders (mac-sidebar-folders). Empty while the session has no
    /// folder. Brought in step with `tabs` and `splits` by `syncOutline()`, never on each
    /// change, so a tab removed and put back keeps its folder.
    internal(set) var outline = TabOutline()

    nonisolated let id: SpaceKey
    var isPrivate: Bool { key.isPrivate }
    var isEmpty: Bool { pinnedTabs.isEmpty && tabs.isEmpty }
    var tabCount: Int { pinnedTabs.count + tabs.count }

    init(key: SpaceKey, profileID: UUID?, name: String, symbol: String, color: String) {
        self.key = key
        self.id = key
        self.profileID = profileID
        self.name = name
        self.symbol = symbol
        self.color = color
    }

    /// Neighbour selection after the normal row at `index` was removed (the list is already
    /// shorter): the successor now at `index`, else the predecessor, else the last pinned row.
    func selectionAfterRemovingNormal(at index: Int) -> UUID? {
        if index < tabs.count { return tabs[index].id }
        if index - 1 >= 0 { return tabs[index - 1].id }
        return pinnedTabs.last?.id
    }

    /// Neighbour selection after the pinned row at `index` was removed (the list is already
    /// shorter): the successor now at `index`, else the predecessor, else the first normal row.
    func selectionAfterRemovingPinned(at index: Int) -> UUID? {
        if index < pinnedTabs.count { return pinnedTabs[index].id }
        if index - 1 >= 0 { return pinnedTabs[index - 1].id }
        return tabs.first?.id
    }

    /// Neighbour after Close unloads the pinned row at `index` but keeps it.
    /// The next normal tab, else the previous pinned tab, else the next pinned tab.
    /// Nil when this pin has no neighbour: the space then has no selection.
    func selectionOffRetainedPin(at index: Int) -> UUID? {
        if let normal = tabs.first?.id { return normal }
        if index - 1 >= 0 { return pinnedTabs[index - 1].id }
        if index + 1 < pinnedTabs.count { return pinnedTabs[index + 1].id }
        return nil
    }

    /// Brings the outline in step with the tabs and splits (mac-sidebar-folders F4), then
    /// the tabs into the outline's order, so the flat list is always its depth-first order.
    /// Run before the sidebar draws, before a capture and before every folder edit.
    func syncOutline() {
        guard outline.hasFolders else {
            if !outline.nodes.isEmpty { outline = TabOutline() }
            return
        }
        outline.reconcile(with: tabs.map(\.id), splits: splits.map(\.tabIDs))
        applyOutlineOrder()
    }

    /// The tabs in the outline's depth-first order.
    func applyOutlineOrder() {
        let order = outline.tabIDs
        guard order != tabs.map(\.id) else { return }
        let byID = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = order.compactMap { byID[$0] }
        guard ordered.count == tabs.count else { return }
        tabs = ordered
    }

    /// The tabs a folder keeps: Clear closes the rest (mac-sidebar-folders F3).
    var folderTabIDs: Set<UUID> {
        guard outline.hasFolders else { return [] }
        return Set(outline.folders.flatMap { outline.tabs(in: $0.id) })
    }

    /// Schema-2 form of this space, or nil when empty: a space with no tabs has no state entry.
    /// A private space or a pin with no address cannot be written; those throw instead of
    /// trapping, as do the schema-2 constructors. A missing selection is stored as nil.
    func snapshotState() throws -> Session2SpaceState? {
        guard !isEmpty else { return nil }
        guard case let .persisted(ref) = key else {
            throw SpaceCatalogError.invalidSnapshot(.duplicateSpaceState)
        }
        let normalTabs = try tabs.filter { !$0.session.isShowingHTMLDocument }.map { tab in
            try SpaceCatalog.capturingSnapshot {
                try Session2Tab(id: tab.id, url: tab.session.committedURL)
            }
        }
        let pinned = try pinnedTabs.map { tab in
            guard let pinnedURL = tab.pinnedURL else {
                throw SpaceCatalogError.invalidSnapshot(.invalidURL)
            }
            // After Close/reset the browsed address is discarded (committedURL is nil), so
            // the row persists nil while unloaded — the schema's "unloaded after a reset"
            // form — and its pinned address once the reload is under way.
            return try SpaceCatalog.capturingSnapshot {
                try Session2PinnedTab(
                    id: tab.id,
                    url: tab.session.committedURL ?? (tab.isLoaded ? pinnedURL : nil),
                    pinnedURL: pinnedURL
                )
            }
        }
        guard !normalTabs.isEmpty || !pinned.isEmpty else { return nil }
        return try SpaceCatalog.capturingSnapshot {
            try Session2SpaceState(
                space: ref,
                tabs: normalTabs,
                pinnedTabs: pinned,
                selectedTabID: selectedTabID.flatMap { id in
                    (normalTabs.contains { $0.id == id } || pinned.contains { $0.id == id }) ? id : nil
                },
                splits: splits.filter { split in
                    split.tabIDs.allSatisfy { id in normalTabs.contains { $0.id == id } || pinned.contains { $0.id == id } }
                }
            )
        }
    }
}

/// One profile in the tree: its essentials grid (bounded by SessionSnapshot2.maximumEssentialsPerProfile), its default space, then its
/// named spaces in library order, and the context every tab of the profile shares.
@MainActor
final class ProfileState: Identifiable {
    fileprivate(set) var profile: BrowserProfile
    /// The profile's default space: name, symbol and color of the profile; not a tab group.
    let defaultSpace: SpaceState
    /// Named spaces (tab groups) in library order.
    fileprivate(set) var namedSpaces: [SpaceState]
    /// The profile's essentials grid, in grid order.
    fileprivate(set) var essentials: [BrowserTab] = []

    nonisolated let id: UUID
    var allSpaces: [SpaceState] { [defaultSpace] + namedSpaces }
    /// Lazy so an untouched profile never creates its website data store.
    lazy var context: BrowsingContext = BrowsingContext(mode: .normal, profileID: profile.id)

    init(profile: BrowserProfile, groups: [BrowserTabGroup], appearance: (UUID) -> SpaceAppearance?) {
        self.profile = profile
        self.id = profile.id
        self.defaultSpace = SpaceState(
            key: .persisted(.default(profileID: profile.id)),
            profileID: profile.id,
            name: profile.name,
            symbol: profile.symbol,
            color: profile.color
        )
        self.namedSpaces = groups.map { group in
            let look = appearance(group.id)
            return SpaceState(
                key: .persisted(.named(profileID: profile.id, groupID: group.id)),
                profileID: profile.id,
                name: group.name,
                symbol: look?.symbol ?? SpacePalette.defaultSymbol,
                color: look?.color ?? profile.color
            )
        }
    }

    /// Keeps the default space in step with the profile row it displays.
    func adopt(_ profile: BrowserProfile) {
        self.profile = profile
        defaultSpace.name = profile.name
        defaultSpace.symbol = profile.symbol
        defaultSpace.color = profile.color
    }
}

/// A closed tab that ⌘⇧T can reopen: the old tab's ID and its last committed URL.
struct ClosedTabEntry: Equatable, Sendable {
    let id: UUID
    let url: URL?
    /// The page's title when it closed, for the New Tab page's Recently Closed.
    var title: String = ""
}

/// The AppKit-free model of spaces that the window shell drives: profiles with their
/// essentials and spaces, windows bound one-per-space, and the closed-tab stacks.
/// Pure model work — the only bridge to runtimes is `activateTab(_:)`, which the shell
/// calls for the tab a window shows. Persistence goes through `snapshot()` / `apply(_:library:)`.
@MainActor
final class SpaceCatalog {
    static let maximumClosedTabsPerSpace = 20
    /// Shown when a profile already holds 48 pinned tabs and another add is refused.
    static let essentialsFullMessage = "You can pin up to \(SessionSnapshot2.maximumEssentialsPerProfile) tabs."
    /// An address longer than this (UTF-8 bytes) is refused before any pin or essential change.
    static let maximumAddressUTF8Bytes = 8 * 1024
    static let addressTooLongMessage = "That address is too long."
    static let sessionTooLargeMessage = "That address does not fit in the saved session."

    /// Builds a session for a tab: the requested ID, the metadata URL, the profile's
    /// context, and no runtime yet. The shell/tests inject it to control rules loading
    /// and web view creation; the default is a plain `BrowserSession`.
    typealias SessionFactory = @MainActor (UUID, URL?, BrowsingContext) -> BrowserSession

    private let sessionFactory: SessionFactory
    private(set) var profiles: [ProfileState]
    private(set) var windows: [WindowState] = []
    /// Ephemeral spaces keyed by their UUID. One is shown per private window; others may
    /// be unbound until a window shows them. All of them go when the private epoch ends.
    /// Internal get: `SpaceCatalog+Split.swift` looks up splits of ephemeral spaces too.
    private(set) var privateSpaces: [UUID: SpaceState] = [:]
    /// All private windows share one nonpersistent store per epoch. The epoch lasts while
    /// at least one window shows a private space.
    private var privateContext: BrowsingContext?
    private var closedStacks: [SpaceKey: [ClosedTabEntry]] = [:]

    init(library: any SpaceLibraryCatalog, sessionFactory: SessionFactory? = nil) {
        self.sessionFactory = sessionFactory ?? { id, url, context in
            BrowserSession(id: id, committedURL: url, browsingContext: context)
        }
        self.profiles = Self.makeProfiles(library: library)
    }

    private func makeSession(id: UUID, committedURL: URL?, context: BrowsingContext) -> BrowserSession {
        let session = sessionFactory(id, committedURL, context)
        precondition(
            session.id == id && session.browsingContext === context && session.runtime == nil,
            "the session factory must return an idle session with the requested ID and context"
        )
        return session
    }

    // MARK: Lookup

    func profile(id: UUID) -> ProfileState? {
        profiles.first { $0.id == id }
    }

    func space(_ key: SpaceKey) -> SpaceState? {
        switch key {
        case let .persisted(ref):
            guard let profile = profile(id: ref.profileID) else { return nil }
            switch ref {
            case .default:
                return profile.defaultSpace
            case .named:
                return profile.namedSpaces.first { $0.key == key }
            }
        case let .ephemeral(id):
            return privateSpaces[id]
        }
    }

    func window(id: UUID) -> WindowState? {
        windows.first { $0.id == id }
    }

    /// The window showing a space, when one does. A space is shown in at most one window.
    func windowShowing(_ space: SpaceKey) -> UUID? {
        windows.first { $0.space == space }?.id
    }

    /// Internal: `SpaceCatalog+Split.swift` resolves split members through the same lookup.
    enum TabLocation {
        case normal(SpaceState, Int)
        case pinned(SpaceState, Int)
        case essential(ProfileState, Int)
    }

    func findTab(_ id: UUID) -> TabLocation? {
        for profile in profiles {
            if let index = profile.essentials.firstIndex(where: { $0.id == id }) {
                return .essential(profile, index)
            }
            for space in profile.allSpaces {
                if let index = space.tabs.firstIndex(where: { $0.id == id }) {
                    return .normal(space, index)
                }
                if let index = space.pinnedTabs.firstIndex(where: { $0.id == id }) {
                    return .pinned(space, index)
                }
            }
        }
        for space in privateSpaces.values {
            if let index = space.tabs.firstIndex(where: { $0.id == id }) {
                return .normal(space, index)
            }
            if let index = space.pinnedTabs.firstIndex(where: { $0.id == id }) {
                return .pinned(space, index)
            }
        }
        return nil
    }

    // MARK: Windows

    /// A private window's own tab list, shared by nothing. Nonpersistent, never captured.
    /// It lives until its window closes or shows another space, or until the last private
    /// window closes and the epoch drops every private space with it.
    @discardableResult
    func makePrivateSpace() -> SpaceState {
        let id = UUID()
        let space = SpaceState(
            key: .ephemeral(id),
            profileID: nil,
            name: "Private",
            symbol: "hand.raised.fill",
            color: "purple"
        )
        privateSpaces[id] = space
        return space
    }

    @discardableResult
    func addWindow(id: UUID = UUID(), showing space: SpaceKey, frame: SessionWindowFrame? = nil) throws -> WindowState {
        guard self.space(space) != nil else { throw SpaceCatalogError.spaceNotFound }
        guard window(id: id) == nil else { throw SpaceCatalogError.duplicateWindow }
        // The id joins the schema-2 document once the window is persisted, including when
        // a private window later shows a normal space. It must not already be a tab, pin,
        // essential, split, or named space.
        try rejectReservedWindowID(id)
        if let holder = windowShowing(space) {
            throw SpaceCatalogError.spaceOccupied(by: holder)
        }
        if !space.isPrivate {
            // The schema-2 cap ranges over persisted windows; private ones never persist.
            try enforcePersistedWindowCap()
        }
        let window = WindowState(id: id, space: space, selectedEssentialID: nil, frame: frame)
        windows.append(window)
        return window
    }

    /// Appends a tab group that the library just created. The profile must already be in the tree.
    func insertNamedSpace(_ group: BrowserTabGroup, appearance: SpaceAppearance? = nil) throws {
        guard let profile = profile(id: group.profileID) else { throw SpaceCatalogError.profileNotFound }
        let key = SpaceKey.persisted(.named(profileID: group.profileID, groupID: group.id))
        guard !profile.namedSpaces.contains(where: { $0.key == key }) else { return }
        profile.namedSpaces.append(SpaceState(
            key: key,
            profileID: group.profileID,
            name: group.name,
            symbol: appearance?.symbol ?? SpacePalette.defaultSymbol,
            color: appearance?.color ?? profile.profile.color
        ))
    }

    /// One imported session for `insertImported`: its library row, its tabs (unloaded) and splits.
    struct ImportedSpaceInsert {
        struct Tab {
            let id: UUID
            let url: URL
            /// The source's title, shown until the tab loads (the session file keeps no titles).
            let title: String?
            /// A pinned row of the session (mac-session-pins), pinned at `url`.
            let pinned: Bool
        }

        let group: BrowserTabGroup
        let appearance: SpaceAppearance
        let tabs: [Tab]
        let splits: [Session2Split]
        /// The folders and the tabs that aren't pinned rows, in order (mac-sidebar-folders
        /// F13). Empty for a session without folders.
        var outline: [OutlineNode] = []
    }

    /// Adds imported sessions after the profile's named spaces, each with its pinned rows and
    /// tabs asleep and its first tab selected inside it, and imported tiles at the end of the
    /// profile's grid. A pinned row is never part of a split.
    /// No window changes what it shows. All or nothing: the result is checked as the saved
    /// session would be (tab cap, tile cap, size, addresses) before anything changes.
    /// `checkOnly` runs every check and changes nothing, so the library can be written knowing
    /// the insert will fit.
    func insertImported(_ inserts: [ImportedSpaceInsert], tiles: [(id: UUID, url: URL, title: String?)], profileID: UUID, checkOnly: Bool = false) throws {
        guard let profile = profile(id: profileID) else { throw SpaceCatalogError.profileNotFound }
        let added = tiles.count + inserts.reduce(0) { $0 + $1.tabs.count }
        guard totalTabCount + added <= SessionSnapshot2.maximumTabCount else { throw SpaceCatalogError.tooManyTabs }
        guard profile.essentials.count + tiles.count <= SessionSnapshot2.maximumEssentialsPerProfile else {
            throw SpaceCatalogError.tooManyEssentials
        }
        for insert in inserts {
            guard insert.group.profileID == profileID else { throw SpaceCatalogError.profileNotFound }
            let key = SpaceKey.persisted(.named(profileID: profileID, groupID: insert.group.id))
            guard space(key) == nil else { throw SpaceCatalogError.invalidSnapshot(.duplicateSpaceState) }
            for tab in insert.tabs {
                guard SessionTab.isCommittedWebURL(tab.url) else { throw SpaceCatalogError.invalidURL }
                try refuseUnstorableAddress(tab.url)
            }
        }
        for tile in tiles {
            guard SessionTab.isCommittedWebURL(tile.url) else { throw SpaceCatalogError.invalidURL }
            try refuseUnstorableAddress(tile.url)
        }
        try refuseIfSaving { current in
            var spaces = current.spaces
            for insert in inserts where !insert.tabs.isEmpty {
                spaces.append(try Session2SpaceState(
                    space: .named(profileID: profileID, groupID: insert.group.id),
                    tabs: try insert.tabs.filter { !$0.pinned }.map { try Session2Tab(id: $0.id, url: $0.url) },
                    pinnedTabs: try insert.tabs.filter(\.pinned).map { try Session2PinnedTab(id: $0.id, url: $0.url, pinnedURL: $0.url) },
                    selectedTabID: insert.tabs.first?.id,
                    splits: insert.splits
                ))
            }
            var essentials = current.essentials
            if !tiles.isEmpty {
                let models = try tiles.map { try Session2Essential(id: $0.id, pinnedURL: $0.url, url: $0.url) }
                if let index = essentials.firstIndex(where: { $0.profileID == profileID }) {
                    essentials[index] = try Session2ProfileEssentials(profileID: profileID, essentials: essentials[index].essentials + models)
                } else {
                    essentials.append(try Session2ProfileEssentials(profileID: profileID, essentials: models))
                }
            }
            var next = try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: essentials)
            next.interactionStates = current.interactionStates
            return next
        }
        if checkOnly { return }
        for insert in inserts {
            try insertNamedSpace(insert.group, appearance: insert.appearance)
            guard let space = space(.persisted(.named(profileID: profileID, groupID: insert.group.id))) else { continue }
            let context = context(for: space)
            let made = insert.tabs.map { tab -> BrowserTab in
                let session = makeSession(id: tab.id, committedURL: tab.url, context: context)
                if let title = tab.title, !title.isEmpty { session.title = title }
                return BrowserTab(session: session, pinnedURL: tab.pinned ? tab.url : nil)
            }
            space.pinnedTabs = made.filter { $0.pinnedURL != nil }
            space.tabs = made.filter { $0.pinnedURL == nil }
            space.selectedTabID = insert.tabs.first?.id
            space.splits = insert.splits
            // Folders, nested and folded as at the source; reconciled like a loaded folders
            // file, so the flat list follows the outline and nothing is lost or doubled.
            if !insert.outline.isEmpty {
                space.outline = TabOutline(nodes: insert.outline)
                space.syncOutline()
            }
        }
        for tile in tiles {
            let session = makeSession(id: tile.id, committedURL: tile.url, context: profile.context)
            if let title = tile.title, !title.isEmpty { session.title = title }
            profile.essentials.append(BrowserTab(session: session, pinnedURL: tile.url))
        }
    }

    /// Remove This Import: closes the given tabs and tiles wherever they are now, without
    /// offering them to Reopen Closed Tab. Returns how many were still there.
    @discardableResult
    func removeImported(tabIDs: Set<UUID>) -> Int {
        var removed = 0
        for id in tabIDs {
            guard let location = findTab(id) else { continue }
            removed += 1
            switch location {
            case let .normal(space, index):
                let tab = space.tabs.remove(at: index)
                tab.session.close()
                if space.selectedTabID == id { space.selectedTabID = space.selectionAfterRemovingNormal(at: index) }
                removeFromSplits(id, in: space)
            case let .pinned(space, index):
                let tab = space.pinnedTabs.remove(at: index)
                tab.session.close()
                if space.selectedTabID == id { space.selectedTabID = space.selectionAfterRemovingPinned(at: index) }
                removeFromSplits(id, in: space)
            case let .essential(profile, index):
                let tab = profile.essentials.remove(at: index)
                tab.session.close()
                for wIndex in windows.indices where windows[wIndex].selectedEssentialID == id {
                    windows[wIndex].selectedEssentialID = nil
                }
            }
        }
        return removed
    }

    /// Drops a named space that has no window. Tabs it still holds are closed.
    func removeNamedSpace(groupID: UUID, profileID: UUID) {
        guard let profile = profile(id: profileID) else { return }
        let key = SpaceKey.persisted(.named(profileID: profileID, groupID: groupID))
        guard windowShowing(key) == nil else { return }
        if let space = profile.namedSpaces.first(where: { $0.key == key }) {
            closeAllTabs(of: space)
        }
        profile.namedSpaces.removeAll { $0.key == key }
    }

    /// Personal first, then library order. Within a profile: the default space, then named spaces.
    func orderedSpaces() -> [SpaceState] {
        profiles.flatMap(\.allSpaces)
    }

    func insertProfile(_ profile: BrowserProfile) {
        guard self.profile(id: profile.id) == nil else { return }
        profiles.append(ProfileState(profile: profile, groups: [], appearance: { _ in nil }))
    }

    func renameDisplayedProfile(id: UUID, to name: String) throws {
        guard let profile = profile(id: id) else { throw SpaceCatalogError.profileNotFound }
        var updated = profile.profile
        updated.name = name
        profile.adopt(updated)
    }

    func renameDisplayedSpace(_ key: SpaceKey, to name: String) throws {
        guard case .persisted(.named) = key else { throw SpaceCatalogError.defaultSpaceProtected }
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        space.name = name
    }

    /// Named spaces write their own marks. The default space writes the profile's, because that is what it shows.
    func setDisplayedAppearance(_ key: SpaceKey, symbol: String, color: String) throws {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        if key.isDefaultSpace, let profileID = key.profileID, let profile = profile(id: profileID) {
            var updated = profile.profile
            updated.symbol = symbol
            updated.color = color
            profile.adopt(updated)
            return
        }
        space.symbol = symbol
        space.color = color
    }

    /// Releases every runtime in the space and keeps the rows. Essentials belong to the profile, not the space.
    func unloadSpace(_ key: SpaceKey) throws {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        for tab in space.pinnedTabs + space.tabs {
            tab.session.unload(resumingAt: tab.session.committedURL ?? tab.pinnedURL)
            tab.session.presentsUnloadedSpace = true
        }
    }

    /// One tab's metadata, enough to build an unloaded session again after a failed profile deletion.
    struct RebuiltTab {
        var id: UUID
        var pinnedURL: URL?
        var committedURL: URL?
        /// The address the next activation loads once, as `unload(resumingAt:)` would.
        var resumeURL: URL?
    }

    /// One space's rows after that rebuild. Splits and the selection travel with the rows.
    struct RebuiltSpace {
        var key: SpaceKey
        var pinned: [RebuiltTab]
        var tabs: [RebuiltTab]
        var selectedTabID: UUID?
        var splits: [Session2Split]
    }

    /// Replaces sessions that `close()` made permanent. The new sessions are unloaded and
    /// re-armed: no runtime until something selects the tab, then one load of `resumeURL`.
    func rebuildClosedProfile(_ id: UUID, spaces rebuilt: [RebuiltSpace], essentials: [RebuiltTab]) {
        guard let profile = profile(id: id) else { return }
        let context = profile.context
        for record in rebuilt {
            guard let space = profile.allSpaces.first(where: { $0.key == record.key }) else { continue }
            space.pinnedTabs = record.pinned.map { makeRebuilt($0, context: context) }
            space.tabs = record.tabs.map { makeRebuilt($0, context: context) }
            space.selectedTabID = record.selectedTabID
            space.splits = record.splits
        }
        profile.essentials = essentials.map { makeRebuilt($0, context: context) }
    }

    private func makeRebuilt(_ record: RebuiltTab, context: BrowsingContext) -> BrowserTab {
        let session = makeSession(id: record.id, committedURL: record.committedURL, context: context)
        session.unload(resumingAt: record.resumeURL)
        return BrowserTab(session: session, pinnedURL: record.pinnedURL)
    }

    /// The windows must already have left. Closes remaining tabs and essentials, then drops the profile.
    func removeProfile(id: UUID) throws {
        guard id != BrowserProfile.personalID else { throw SpaceCatalogError.personalProfileProtected }
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { throw SpaceCatalogError.profileNotFound }
        let profile = profiles[index]
        for space in profile.allSpaces {
            if let holder = windowShowing(space.key) {
                throw SpaceCatalogError.spaceOccupied(by: holder)
            }
        }
        for space in profile.allSpaces {
            closeAllTabs(of: space)
        }
        for essential in profile.essentials {
            essential.session.close()
        }
        profile.essentials = []
        profiles.remove(at: index)
    }

    /// Drops a private space that never got a window, and ends the epoch when nothing private remains.
    func abandonPrivateSpace(_ key: SpaceKey) {
        guard key.isPrivate, windowShowing(key) == nil else { return }
        discardPrivateSpace(key)
        endPrivateEpochIfIdle()
    }

    /// Removing the window of a private space closes its tabs and removes the space:
    /// an ephemeral space lives only for its window. The private epoch lasts while at
    /// least one window shows a private space. Closing the last one discards the shared
    /// context and every remaining private space, unbound or orphaned, so the next
    /// private window browses on a fresh nonpersistent store.
    func removeWindow(id: UUID) throws {
        guard let index = windows.firstIndex(where: { $0.id == id }) else {
            throw SpaceCatalogError.windowNotFound
        }
        let removed = windows.remove(at: index)
        guard removed.space.isPrivate else { return }
        discardPrivateSpace(removed.space)
        endPrivateEpochIfIdle()
    }

    /// Points a window at another space. Refused when another window already shows it,
    /// when a private window moving onto a persisted space would pass the window cap, and
    /// when that persisted window's id is already a tab, pin, essential, split, or named
    /// space. Leaving a private space removes it. Leaving the last private window ends
    /// the epoch. A refusal happens before either change.
    func show(space: SpaceKey, in windowID: UUID) throws {
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            throw SpaceCatalogError.windowNotFound
        }
        guard self.space(space) != nil else { throw SpaceCatalogError.spaceNotFound }
        if let holder = windowShowing(space), holder != windowID {
            throw SpaceCatalogError.spaceOccupied(by: holder)
        }
        let leaving = windows[index].space
        // A private window newly pointed at a persisted space becomes a persisted window.
        if !space.isPrivate && leaving.isPrivate {
            try enforcePersistedWindowCap()
        }
        if !space.isPrivate {
            try rejectReservedWindowID(windows[index].id)
        }
        if leaving.isPrivate && leaving != space {
            discardPrivateSpace(leaving)
        }
        windows[index].space = space
        // The essential override belonged to the previous space's profile.
        windows[index].selectedEssentialID = nil
        // Only a private window that just became normal can take the live count to zero.
        // A normal window changing spaces must leave a not-yet-shown private space alone.
        if leaving.isPrivate && !space.isPrivate {
            endPrivateEpochIfIdle()
        }
    }

    func setFrame(_ frame: SessionWindowFrame?, for windowID: UUID) throws {
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            throw SpaceCatalogError.windowNotFound
        }
        windows[index].frame = frame
    }

    /// Selects an essential of the window's space's profile for that window, or clears the
    /// override with nil (the window then follows the space's own selection).
    /// Pure selection; loading is `activateTab(_:)`.
    func selectEssential(_ essentialID: UUID?, for windowID: UUID) throws {
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            throw SpaceCatalogError.windowNotFound
        }
        if let essentialID {
            guard let profileID = windows[index].space.profileID,
                  profile(id: profileID)?.essentials.contains(where: { $0.id == essentialID }) == true
            else { throw SpaceCatalogError.essentialNotFound }
        }
        windows[index].selectedEssentialID = essentialID
    }

    // MARK: Tabs

    /// A new tab at the end of the space's normal list, selected. `url` is the address the
    /// tab loads on its first activation; nil leaves it on the start page. Windows showing
    /// the space drop their essential override, as after `selectTab`.
    @discardableResult
    /// `selects: false` (an agent's tab, mac-agent-bridge D7) leaves the space's selection
    /// alone, unless the space has none and no window shows it.
    func newTab(in spaceKey: SpaceKey, url: URL? = nil, after sourceID: UUID? = nil, selects: Bool = true) throws -> BrowserTab {
        guard let space = self.space(spaceKey) else { throw SpaceCatalogError.spaceNotFound }
        if let url, !SessionTab.isCommittedWebURL(url) { throw SpaceCatalogError.invalidURL }
        guard totalTabCount < SessionSnapshot2.maximumTabCount else { throw SpaceCatalogError.tooManyTabs }
        let tab = BrowserTab(session: makeSession(id: UUID(), committedURL: url, context: context(for: space)))
        if let sourceID, let index = space.tabs.firstIndex(where: { $0.id == sourceID }) {
            space.tabs.insert(tab, at: index + 1)
        } else if sourceID != nil {
            space.tabs.insert(tab, at: 0)
        } else {
            space.tabs.append(tab)
        }
        if selects {
            space.selectedTabID = tab.id
            clearEssentialOverrides(showing: spaceKey)
        } else if space.selectedTabID == nil, windowShowing(spaceKey) == nil {
            space.selectedTabID = tab.id
        }
        return tab
    }

    /// Expand hands a preview's existing session into the space, after the current normal tab.
    /// A pinned or essential current row has no following normal slot, so the tab is inserted at the top.
    /// The session keeps its runtime. This does not build a new one.
    func insertExistingTab(_ session: BrowserSession, after currentID: UUID, in spaceKey: SpaceKey, selects: Bool = true) throws {
        guard let space = self.space(spaceKey) else { throw SpaceCatalogError.spaceNotFound }
        let insertAt: Int
        switch findTab(currentID) {
        case let .normal(owner, index) where owner === space:
            insertAt = index + 1
        case let .pinned(owner, _) where owner === space:
            insertAt = 0
        case let .essential(profile, _) where space.profileID == profile.id:
            insertAt = 0
        default:
            throw SpaceCatalogError.tabNotFound
        }
        guard session.runtime != nil else { throw SpaceCatalogError.tabNotFound }
        if findTab(session.id) != nil || snapshotIdentityContains(session.id) {
            throw SpaceCatalogError.duplicateIdentifier
        }
        guard session.browsingContext === context(for: space) else {
            throw SpaceCatalogError.cannotMoveAcrossBrowsingModes
        }
        guard totalTabCount < SessionSnapshot2.maximumTabCount else { throw SpaceCatalogError.tooManyTabs }
        let tab = BrowserTab(session: session)
        space.tabs.insert(tab, at: min(insertAt, space.tabs.count))
        guard selects else { return }
        space.selectedTabID = tab.id
        clearEssentialOverrides(showing: spaceKey)
    }

    /// A space-level selection change ends the essential override of windows showing it.
    /// Internal: `SpaceCatalog+Split.swift` changes the selection when unsplitting.
    func clearEssentialOverrides(showing spaceKey: SpaceKey) {
        for index in windows.indices where windows[index].space == spaceKey {
            windows[index].selectedEssentialID = nil
        }
    }

    /// Selects a tab of the space (pinned or normal) and ends any essential override in
    /// windows showing the space. Pure selection; loading is `activateTab(_:)`.
    func selectTab(_ id: UUID, in spaceKey: SpaceKey) throws {
        guard let space = self.space(spaceKey) else { throw SpaceCatalogError.spaceNotFound }
        guard space.tabs.contains(where: { $0.id == id }) || space.pinnedTabs.contains(where: { $0.id == id }) else {
            throw SpaceCatalogError.tabNotFound
        }
        space.selectedTabID = id
        clearEssentialOverrides(showing: spaceKey)
    }

    /// Closes one tab.
    /// A normal tab is removed permanently and pushed on its space's closed-tab stack; the
    /// selection moves to a neighbour. A pinned tab or an essential is not removed: it
    /// unloads back to its pinned address and the selection moves to a neighbour. Closing
    /// the only pin leaves the space with no selection.
    func closeTab(_ id: UUID) throws {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        switch location {
        case let .normal(space, index):
            let tab = space.tabs.remove(at: index)
            pushClosed(tab, in: space.key)
            tab.session.close()
            if space.selectedTabID == id {
                space.selectedTabID = space.selectionAfterRemovingNormal(at: index)
            }
            removeFromSplits(id, in: space)
        case let .pinned(space, index):
            let tab = space.pinnedTabs[index]
            tab.unloadToPinnedAddress()
            // The row leaves its split as if removed; a split below two members dissolves.
            removeFromSplits(id, in: space)
            if space.selectedTabID == id {
                space.selectedTabID = space.selectionOffRetainedPin(at: index)
            }
        case let .essential(profile, index):
            let tab = profile.essentials[index]
            tab.unloadToPinnedAddress()
            for wIndex in windows.indices where windows[wIndex].selectedEssentialID == id {
                windows[wIndex].selectedEssentialID = nil
            }
        }
    }

    /// Moves a space tab to another space, keeping its section (pinned stays pinned).
    /// A tab that changes profiles gets a fresh `BrowserSession` with the same ID in the
    /// new profile's context, so it reloads from the new profile's data store on its next
    /// activation. Essentials stay in their profile's grid.
    func moveTab(_ id: UUID, to destinationKey: SpaceKey) throws {
        guard let destination = space(destinationKey) else { throw SpaceCatalogError.spaceNotFound }
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        let sourceSpace: SpaceState
        let sourceIndex: Int
        let wasPinned: Bool
        switch location {
        case .essential:
            throw SpaceCatalogError.cannotMoveEssential
        case let .normal(space, index):
            (sourceSpace, sourceIndex, wasPinned) = (space, index, false)
        case let .pinned(space, index):
            (sourceSpace, sourceIndex, wasPinned) = (space, index, true)
        }
        guard sourceSpace !== destination else { return }
        // Private tabs never become persisted tabs and vice versa.
        guard sourceSpace.isPrivate == destination.isPrivate else {
            throw SpaceCatalogError.cannotMoveAcrossBrowsingModes
        }

        let tab: BrowserTab
        if wasPinned {
            tab = sourceSpace.pinnedTabs.remove(at: sourceIndex)
        } else {
            tab = sourceSpace.tabs.remove(at: sourceIndex)
        }
        if sourceSpace.selectedTabID == id {
            // The row is gone: read neighbours after the removal.
            sourceSpace.selectedTabID = wasPinned
                ? sourceSpace.selectionAfterRemovingPinned(at: sourceIndex)
                : sourceSpace.selectionAfterRemovingNormal(at: sourceIndex)
        }
        removeFromSplits(id, in: sourceSpace)

        let moved: BrowserTab
        if sourceSpace.profileID == destination.profileID {
            // Same profile (or between private lists): the session keeps its data store.
            moved = tab
        } else {
            let session: BrowserSession
            if tab.showsPinnedAddress, let pinnedURL = tab.pinnedURL {
                // A pin-reset row stays reset: armed for its pinned address, and nothing
                // about the browsed-away URL crosses into the new profile.
                session = makeSession(id: tab.id, committedURL: nil, context: context(for: destination))
                session.unloadToAddress(pinnedURL)
            } else {
                session = makeSession(
                    id: tab.id,
                    committedURL: tab.session.committedURL,
                    context: context(for: destination)
                )
            }
            if let document = tab.session.openHTMLDocument {
                // Transfer the same grant before closing the old profile's session.
                if tab.session.isShowingHTMLDocument {
                    session.loadHTMLDocument(document)
                } else {
                    session.retainHTMLDocumentAuthorization(document)
                }
            }
            tab.session.close()
            moved = BrowserTab(session: session, pinnedURL: tab.pinnedURL)
        }
        if wasPinned {
            destination.pinnedTabs.append(moved)
        } else {
            destination.tabs.append(moved)
        }
        // An empty destination has no selection to keep; the moved tab becomes it.
        if destination.selectedTabID == nil {
            destination.selectedTabID = moved.id
        }
    }

    /// Pins a normal tab in its own session at the address it holds now: the row moves to
    /// the end of the session's pinned rows and never shows in another session. It leaves its split, as a tile does. Pinned rows and tiles are unchanged.
    func pinTab(_ id: UUID) throws {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        guard case let .normal(space, index) = location else { return }
        let tab = space.tabs[index]
        guard let address = tab.session.committedURL, SessionTab.isCommittedWebURL(address) else {
            throw SpaceCatalogError.tabHasNoCommittedURL
        }
        try refuseUnstorableAddress(address)
        try refuseIfSaving { current in
            try Self.pinning(tab.id, address: address, in: current)
        }
        removeFromSplits(tab.id, in: space)
        space.tabs.remove(at: index)
        tab.pin(at: address)
        space.pinnedTabs.append(tab)
    }

    /// A pinned row joins the top of its session's tabs. A tile returns to its profile's
    /// default session (a window puts it in its own session: `BrowserWorkspace.removeEssential`).
    func unpinTab(_ id: UUID) throws {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        switch location {
        case .normal:
            return
        case let .pinned(space, index):
            let tab = space.pinnedTabs.remove(at: index)
            tab.unpin()
            space.tabs.insert(tab, at: 0)
        case let .essential(profile, _):
            try returnEssential(id, to: profile.defaultSpace.key)
        }
    }

    /// Moves a pinned row among its session's pinned rows, before `target` (nil: last).
    func movePinnedRow(_ id: UUID, before target: UUID?) throws {
        guard case let .pinned(space, index)? = findTab(id) else { throw SpaceCatalogError.notPinned }
        guard target != id else { return }
        if let target, !space.pinnedTabs.contains(where: { $0.id == target }) { return }
        let tab = space.pinnedTabs.remove(at: index)
        let destination = target.flatMap { target in space.pinnedTabs.firstIndex { $0.id == target } } ?? space.pinnedTabs.count
        space.pinnedTabs.insert(tab, at: destination)
    }

    /// Stores the tab's current address as its pinned address. The row stays put.
    /// A normal tab, or a pin whose current address is missing, is refused.
    func replacePinnedAddress(_ id: UUID) throws {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        let tab: BrowserTab
        switch location {
        case let .pinned(space, index):
            tab = space.pinnedTabs[index]
        case let .essential(profile, index):
            tab = profile.essentials[index]
        case .normal:
            throw SpaceCatalogError.notPinned
        }
        guard let address = tab.session.committedURL, SessionTab.isCommittedWebURL(address) else {
            throw SpaceCatalogError.tabHasNoCommittedURL
        }
        try refuseUnstorableAddress(address)
        try refuseIfSaving { current in
            try Self.replacingPin(tab.id, address: address, in: current)
        }
        tab.pin(at: address)
    }

    /// What the Tab menu can do with this tab. Nil when the id is not a tab.
    func commandState(for id: UUID) -> TabCommandState? {
        guard let location = findTab(id) else { return nil }
        switch location {
        case let .normal(space, index):
            let tab = space.tabs[index]
            let web = Self.hasWebAddress(tab)
            return TabCommandState(
                canReload: tab.session.canReload,
                canDuplicate: tab.session.committedURL.map(SessionTab.isCommittedWebURL) == true && tab.session.webView != nil && !tab.session.presentsUnloadedSpace,
                canCopyLink: tab.session.committedURL.map(SessionTab.isCommittedWebURL) == true,
                canCloseOthers: space.tabs.contains { $0.id != id },
                canCloseBelow: index < space.tabs.count - 1,
                role: .normal,
                profileID: space.profileID,
                canPin: web && !space.isPrivate,
                canUnpin: false,
                canReset: false,
                canReplace: false,
                canAddEssential: web && space.profileID != nil,
                canRemoveEssential: false
            )
        case let .pinned(space, index):
            let tab = space.pinnedTabs[index]
            return TabCommandState(
                canReload: tab.session.canReload,
                canDuplicate: tab.session.committedURL.map(SessionTab.isCommittedWebURL) == true && tab.session.webView != nil && !tab.session.presentsUnloadedSpace,
                canCopyLink: tab.session.committedURL.map(SessionTab.isCommittedWebURL) == true,
                canCloseOthers: !space.tabs.isEmpty,
                canCloseBelow: !space.tabs.isEmpty,
                role: .pinned,
                profileID: space.profileID,
                canPin: false,
                canUnpin: true,
                canReset: Self.addressDiffersFromPin(tab),
                canReplace: Self.hasWebAddress(tab),
                canAddEssential: Self.hasWebAddress(tab) && space.profileID != nil,
                canRemoveEssential: false
            )
        case let .essential(profile, index):
            let tab = profile.essentials[index]
            return TabCommandState(
                canReload: tab.session.canReload,
                canCopyLink: (tab.session.committedURL ?? tab.pinnedURL).map(SessionTab.isCommittedWebURL) == true,
                role: .essential,
                profileID: profile.id,
                canPin: false,
                canUnpin: true,
                canReset: Self.addressDiffersFromPin(tab),
                canReplace: tab.session.committedURL.map(SessionTab.isCommittedWebURL) == true,
                canAddEssential: false,
                canRemoveEssential: true
            )
        }
    }

    /// The site a pinned tab or an essential must stay on: its current address, or the
    /// pinned address while it is unloaded. Nil for a normal tab.
    func pinnedNavigationAnchor(for id: UUID) -> URL? {
        guard let location = findTab(id) else { return nil }
        let tab: BrowserTab
        switch location {
        case .normal:
            return nil
        case let .pinned(space, index):
            tab = space.pinnedTabs[index]
        case let .essential(profile, index):
            tab = profile.essentials[index]
        }
        if let current = tab.session.committedURL, SessionTab.isCommittedWebURL(current) {
            return current
        }
        return tab.pinnedURL
    }

    /// Unloads a pinned tab or an essential back to its pinned address, keeping the row.
    /// Selection is not moved (Close moves it; the hover reset does not).
    func resetPinnedTab(_ id: UUID) throws {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        switch location {
        case let .pinned(space, index):
            space.pinnedTabs[index].unloadToPinnedAddress()
        case let .essential(profile, index):
            profile.essentials[index].unloadToPinnedAddress()
        case .normal:
            throw SpaceCatalogError.notPinned
        }
    }

    /// The tab became visible in a window: loads it (a restored or unloaded tab loads its
    /// resume URL exactly once). A pin-reset row keeps showing its pinned address until a
    /// replacement navigation commits.
    func activateTab(_ id: UUID) throws {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        let tab: BrowserTab
        switch location {
        case let .normal(space, index): tab = space.tabs[index]
        case let .pinned(space, index): tab = space.pinnedTabs[index]
        case let .essential(profile, index): tab = profile.essentials[index]
        }
        tab.session.activate()
    }

    // MARK: Essentials

    /// Adds an essential to a profile's grid: a pinned tab shown above every space of the
    /// profile. It holds no web view until selected. The 48-per-profile cap refuses with
    /// `tooManyEssentials`; the 256-tab cap counts essentials.
    @discardableResult
    func addEssential(url: URL, toProfile profileID: UUID) throws -> BrowserTab {
        guard SessionTab.isCommittedWebURL(url) else { throw SpaceCatalogError.invalidURL }
        try refuseUnstorableAddress(url)
        guard let profile = profile(id: profileID) else { throw SpaceCatalogError.profileNotFound }
        guard profile.essentials.count < SessionSnapshot2.maximumEssentialsPerProfile else {
            throw SpaceCatalogError.tooManyEssentials
        }
        guard totalTabCount < SessionSnapshot2.maximumTabCount else { throw SpaceCatalogError.tooManyTabs }
        let id = UUID()
        try refuseIfSaving { current in
            try Self.addingEssential(id: id, url: url, profileID: profileID, to: current)
        }
        let tab = BrowserTab(
            session: makeSession(id: id, committedURL: url, context: profile.context),
            pinnedURL: url
        )
        profile.essentials.append(tab)
        return tab
    }

    /// The tab leaves its space and becomes an essential of that space's profile, pinned
    /// at the address it holds now. The 48-per-profile cap refuses before anything moves.
    /// An essential is unchanged. A private tab has no profile grid.
    @discardableResult
    func addEssential(fromTab id: UUID, selectingIn windowIDs: Set<UUID> = []) throws -> BrowserTab {
        guard let location = findTab(id) else { throw SpaceCatalogError.tabNotFound }
        if case let .essential(profile, index) = location {
            return profile.essentials[index]
        }
        let space: SpaceState
        let index: Int
        let wasPinned: Bool
        switch location {
        case let .normal(source, sourceIndex):
            (space, index, wasPinned) = (source, sourceIndex, false)
        case let .pinned(source, sourceIndex):
            (space, index, wasPinned) = (source, sourceIndex, true)
        case .essential:
            throw SpaceCatalogError.essentialNotFound
        }
        guard let profileID = space.profileID, let profile = profile(id: profileID) else {
            throw SpaceCatalogError.profileNotFound
        }
        guard profile.essentials.count < SessionSnapshot2.maximumEssentialsPerProfile else {
            throw SpaceCatalogError.tooManyEssentials
        }
        let tab = wasPinned ? space.pinnedTabs[index] : space.tabs[index]
        let address = tab.session.committedURL ?? tab.pinnedURL
        guard let address, SessionTab.isCommittedWebURL(address) else {
            throw SpaceCatalogError.tabHasNoCommittedURL
        }
        try refuseUnstorableAddress(address)
        try refuseIfSaving { current in
            try Self.movingTabToEssential(id, address: address, profileID: profileID, selectingIn: windowIDs, in: current)
        }
        if wasPinned {
            space.pinnedTabs.remove(at: index)
            if space.selectedTabID == id {
                space.selectedTabID = space.selectionAfterRemovingPinned(at: index)
            }
        } else {
            space.tabs.remove(at: index)
            if space.selectedTabID == id {
                space.selectedTabID = space.selectionAfterRemovingNormal(at: index)
            }
        }
        removeFromSplits(id, in: space)
        tab.pin(at: address)
        profile.essentials.append(tab)
        return tab
    }

    /// The essential leaves the grid and becomes a normal tab at the top of `spaceKey`.
    /// An unloaded essential keeps the pinned address as its current address. Close, by
    /// contrast, unloads an essential and leaves it in the grid.
    func returnEssential(_ id: UUID, to spaceKey: SpaceKey) throws {
        guard let space = space(spaceKey) else { throw SpaceCatalogError.spaceNotFound }
        guard let location = findTab(id), case let .essential(profile, index) = location else {
            throw SpaceCatalogError.essentialNotFound
        }
        guard space.profileID == profile.id else { throw SpaceCatalogError.profileNotFound }
        let tab = profile.essentials.remove(at: index)
        tab.unpin()
        space.tabs.insert(tab, at: 0)
        if space.selectedTabID == nil {
            space.selectedTabID = tab.id
        }
        for wIndex in windows.indices where windows[wIndex].selectedEssentialID == id {
            windows[wIndex].selectedEssentialID = nil
        }
    }

    // MARK: Closed-tab stack

    func closedTabs(in space: SpaceKey) -> [ClosedTabEntry] {
        closedStacks[space] ?? []
    }

    /// Removes and returns the most recently closed tab of the space, for reopen.
    func popClosedTab(in space: SpaceKey) -> ClosedTabEntry? {
        closedStacks[space]?.popLast()
    }

    /// Every tab, pin, essential, and private-window session this catalog still owns.
    func forEachSession(_ body: (BrowserSession) -> Void) {
        for profile in profiles {
            for essential in profile.essentials {
                body(essential.session)
            }
            for space in profile.allSpaces {
                for tab in space.pinnedTabs + space.tabs {
                    body(tab.session)
                }
            }
        }
        for space in privateSpaces.values {
            for tab in space.pinnedTabs + space.tabs {
                body(tab.session)
            }
        }
    }

    /// The browsing context tabs of this space share. Nil when the space is not in the tree.
    /// Resolving a private space adopts the current private epoch.
    func browsingContext(for key: SpaceKey) -> BrowsingContext? {
        guard let space = space(key) else { return nil }
        return context(for: space)
    }

    /// The nonpersistent store shared by every private window of the current epoch.
    /// Nil when no private window is showing a private space.
    var privateEpoch: BrowsingContext? { privateContext }

    /// Appends a closed tab as a normal tab of `spaceKey` and selects it.
    /// Reuses `entry.id` when that id is not already a tab, pin, essential, split, named
    /// space, or window; otherwise mints a new id. The caller activates the visible tab.
    @discardableResult
    func reopen(_ entry: ClosedTabEntry, in spaceKey: SpaceKey) throws -> BrowserTab {
        guard let space = space(spaceKey) else { throw SpaceCatalogError.spaceNotFound }
        if let url = entry.url, !SessionTab.isCommittedWebURL(url) { throw SpaceCatalogError.invalidURL }
        guard totalTabCount < SessionSnapshot2.maximumTabCount else { throw SpaceCatalogError.tooManyTabs }
        let id: UUID
        if findTab(entry.id) == nil, window(id: entry.id) == nil, !snapshotIdentityContains(entry.id) {
            id = entry.id
        } else {
            id = UUID()
        }
        let tab = BrowserTab(session: makeSession(id: id, committedURL: entry.url, context: context(for: space)))
        space.tabs.append(tab)
        space.selectedTabID = tab.id
        clearEssentialOverrides(showing: spaceKey)
        return tab
    }

    /// Restore (`mac-tab-selection` D6): a closed tab back at `index` of its session's tabs
    /// (clamped), not selected and not loaded, with its old id when that is free.
    func restoreTab(_ entry: ClosedTabEntry, in spaceKey: SpaceKey, at index: Int) throws -> BrowserTab {
        guard let space = space(spaceKey) else { throw SpaceCatalogError.spaceNotFound }
        if let url = entry.url, !SessionTab.isCommittedWebURL(url) { throw SpaceCatalogError.invalidURL }
        guard totalTabCount < SessionSnapshot2.maximumTabCount else { throw SpaceCatalogError.tooManyTabs }
        let free = findTab(entry.id) == nil && window(id: entry.id) == nil && !snapshotIdentityContains(entry.id)
        let tab = BrowserTab(session: makeSession(id: free ? entry.id : UUID(), committedURL: entry.url, context: context(for: space)))
        // Asleep, it keeps the title it had, as a restored session does, so it reads and
        // searches as before.
        if !entry.title.isEmpty { tab.session.title = entry.title }
        space.tabs.insert(tab, at: min(max(0, index), space.tabs.count))
        return tab
    }

    // MARK: Persistence

    /// The schema-2 form of the persisted tree: windows on spaces, per-space tab state and
    /// per-profile essentials. Private windows and ephemeral spaces are never captured.
    /// Mutations reject states the schema cannot encode. If one is still present, this
    /// throws `invalidSnapshot` instead of trapping.
    func snapshot() throws -> SessionSnapshot2 {
        var windowModels: [Session2Window] = []
        windowModels.reserveCapacity(windows.count)
        for window in windows {
            guard case let .persisted(ref) = window.space else { continue }
            windowModels.append(
                Session2Window(id: window.id, frame: window.frame, space: ref, selectedEssentialID: window.selectedEssentialID)
            )
        }
        var spaceStates: [Session2SpaceState] = []
        var essentialEntries: [Session2ProfileEssentials] = []
        var folders = SessionFolders()
        for profile in profiles {
            for space in profile.allSpaces {
                // A reconciled copy: capturing never reorders `tabs`, so a caller holding an
                // index across a save preflight still finds the same tab.
                if case let .persisted(ref) = space.key, space.outline.hasFolders {
                    var outline = space.outline
                    outline.reconcile(with: space.tabs.map(\.id), splits: space.splits.map(\.tabIDs))
                    if outline.hasFolders { folders.spaces[ref] = outline }
                }
                guard !space.isEmpty else { continue }
                if let state = try space.snapshotState() {
                    spaceStates.append(state)
                }
            }
            if !profile.essentials.isEmpty {
                let models = try profile.essentials.map { tab in
                    // An essential always carries its pinned address and, per schema 2,
                    // a current address (after Close the current address is the pin).
                    guard let pinnedURL = tab.pinnedURL else {
                        throw SpaceCatalogError.invalidSnapshot(.invalidURL)
                    }
                    // After Close/reset the browsed address is discarded, so the current
                    // address is then the pin.
                    return try Self.capturingSnapshot {
                        try Session2Essential(
                            id: tab.id,
                            pinnedURL: pinnedURL,
                            url: tab.session.committedURL ?? pinnedURL
                        )
                    }
                }
                essentialEntries.append(try Self.capturingSnapshot {
                    try Session2ProfileEssentials(profileID: profile.id, essentials: models)
                })
            }
        }
        return try Self.capturingSnapshot {
            var snapshot = try SessionSnapshot2(windows: windowModels, spaces: spaceStates, essentials: essentialEntries)
            snapshot.folders = folders
            forEachSession { session in
                if let state = session.captureInteractionState() { snapshot.interactionStates[session.id] = state }
            }
            snapshot.interactionStates = SessionInteractionState.bounded(snapshot.interactionStates)
            forEachSession { session in
                if snapshot.interactionStates[session.id] == nil { session.evictInteractionState() }
            }
            return snapshot
        }
    }

    /// Restores the persisted tree from a snapshot, reconciling it against the library:
    /// - a named space whose group is missing from the library folds into its profile's
    ///   default space (tabs and pinned tabs appended after the default space's own, the
    ///   space's own selection preferred, splits travel with their tabs);
    /// - a space of a profile missing from the library folds into Personal's default space;
    /// - essentials of a missing profile are dropped;
    /// - each window is re-pointed at the space its space ref folded into; when two windows
    ///   land on one space the first in file order wins and the other is dropped, keeping
    ///   one window per space. A stale `selectedEssentialID` is cleared.
    /// Replaces all persisted state; private windows and their ephemeral spaces survive.
    /// The snapshot is assumed valid as decoded (`SessionSnapshot2` enforces the schema-2
    /// invariants). The one cap a valid snapshot can still break is the catalog-wide tab
    /// count: retained private tabs count too. Throws `tooManyTabs` in that case and
    /// replaces nothing.
    func apply(_ snapshot: SessionSnapshot2, library: any SpaceLibraryCatalog) throws {
        let incoming = snapshot.spaces.reduce(0) { $0 + $1.tabs.count + $1.pinnedTabs.count }
            + snapshot.essentials.reduce(0) { $0 + $1.essentials.count }
        let retainedPrivate = privateSpaces.values.reduce(0) { $0 + $1.tabCount }
        guard incoming + retainedPrivate <= SessionSnapshot2.maximumTabCount else {
            throw SpaceCatalogError.tooManyTabs
        }
        for profile in profiles {
            for tab in profile.essentials {
                tab.session.close()
            }
            for space in profile.allSpaces {
                closeAllTabs(of: space)
            }
        }
        profiles = Self.makeProfiles(library: library)
        windows.removeAll { !$0.space.isPrivate }
        closedStacks = closedStacks.filter { $0.key.isPrivate }

        // Fold every snapshot space ref onto the space the library actually has.
        var folded: [Session2SpaceRef: SpaceState] = [:]
        func resolve(_ ref: Session2SpaceRef) -> SpaceState {
            if let space = folded[ref] { return space }
            let resolved: SpaceState
            switch ref {
            case let .named(profileID, _):
                if let profile = profile(id: profileID), let named = profile.namedSpaces.first(where: { $0.key == .persisted(ref) }) {
                    resolved = named
                } else if let profile = profile(id: profileID) {
                    resolved = profile.defaultSpace
                } else {
                    resolved = personalProfile().defaultSpace
                }
            case let .default(profileID):
                resolved = profile(id: profileID)?.defaultSpace ?? personalProfile().defaultSpace
            }
            folded[ref] = resolved
            return resolved
        }

        // Native states first so a space's own tabs lead and its own selection wins,
        // including an explicit "no selection". A folded space fills a selection only
        // when this space had no state of its own.
        var lockedSelection = Set<ObjectIdentifier>()
        for passNative in [true, false] {
            for state in snapshot.spaces {
                let target = resolve(state.space)
                let isNative = target.key == .persisted(state.space)
                guard isNative == passNative else { continue }
                let identity = ObjectIdentifier(target)
                if isNative {
                    absorb(state, into: target, selection: .replace)
                    lockedSelection.insert(identity)
                } else if lockedSelection.contains(identity) {
                    absorb(state, into: target, selection: .keep)
                } else {
                    absorb(state, into: target, selection: .fillIfEmpty)
                }
            }
        }

        for entry in snapshot.essentials {
            // A missing profile's essentials have no home: they are dropped.
            guard let profile = profile(id: entry.profileID) else { continue }
            for essential in entry.essentials {
                let session = makeSession(id: essential.id, committedURL: essential.url, context: profile.context)
                profile.essentials.append(BrowserTab(session: session, pinnedURL: essential.pinnedURL))
            }
        }

        for window in snapshot.windows {
            let target = resolve(window.space)
            guard windowShowing(target.key) == nil, self.window(id: window.id) == nil else { continue }
            // Pinned rows stay in their own session; a stale tile
            // selection is dropped.
            var selectedEssential = window.selectedEssentialID
            if let selected = selectedEssential,
               target.profileID.flatMap(profile(id:))?.essentials.contains(where: { $0.id == selected }) != true {
                selectedEssential = nil
            }
            windows.append(WindowState(id: window.id, space: target.key, selectedEssentialID: selectedEssential, frame: window.frame))
        }
        forEachSession { session in
            session.installInteractionState(snapshot.interactionStates[session.id])
        }

        // Folders come back for the tabs that are still here (mac-sidebar-folders F4).
        for profile in profiles {
            for space in profile.allSpaces {
                guard case let .persisted(ref) = space.key, let outline = snapshot.folders.spaces[ref] else { continue }
                space.outline = outline
                space.syncOutline()
            }
        }
    }

    func reorderEssential(_ id: UUID, before targetID: UUID?) throws {
        guard case let .essential(profile, index)? = findTab(id) else { throw SpaceCatalogError.essentialNotFound }
        guard targetID != id else { return }
        if let targetID, !profile.essentials.contains(where: { $0.id == targetID }) { return }
        let tab = profile.essentials.remove(at: index)
        let destination = targetID.flatMap { target in profile.essentials.firstIndex { $0.id == target } } ?? profile.essentials.count
        profile.essentials.insert(tab, at: destination)
    }

    // MARK: Internals

    private static func makeProfiles(library: any SpaceLibraryCatalog) -> [ProfileState] {
        var result = library.profiles().map { profile in
            ProfileState(
                profile: profile,
                groups: library.tabGroups(profileID: profile.id),
                appearance: { library.spaceAppearance(groupID: $0) }
            )
        }
        if !result.contains(where: { $0.id == BrowserProfile.personalID }) {
            // The library always seeds Personal; stay usable if a fake forgets it.
            result.insert(
                ProfileState(
                    profile: BrowserProfile(id: BrowserProfile.personalID, name: "Personal"),
                    groups: [],
                    appearance: { _ in nil }
                ),
                at: 0
            )
        }
        return result
    }

    private func personalProfile() -> ProfileState {
        // Guaranteed by makeProfiles.
        guard let profile = profile(id: BrowserProfile.personalID) else {
            preconditionFailure("the profile tree always contains Personal")
        }
        return profile
    }

    private func context(for space: SpaceState) -> BrowsingContext {
        guard let profileID = space.profileID else { return privateBrowsingContext() }
        guard let profile = profile(id: profileID) else {
            preconditionFailure("a persisted space always has its profile in the tree")
        }
        return profile.context
    }

    private func privateBrowsingContext() -> BrowsingContext {
        if let privateContext { return privateContext }
        let created = BrowsingContext(mode: .privateBrowsing)
        privateContext = created
        return created
    }

    /// Persisted windows only. Private windows are omitted from `snapshot()` and do not
    /// count toward `SessionSnapshot2.maximumWindowCount`.
    private func persistedWindowCount() -> Int {
        windows.reduce(0) { $0 + ($1.space.isPrivate ? 0 : 1) }
    }

    private func enforcePersistedWindowCap() throws {
        guard persistedWindowCount() < SessionSnapshot2.maximumWindowCount else {
            throw SpaceCatalogError.tooManyWindows
        }
    }

    private func refuseUnstorableAddress(_ url: URL) throws {
        guard url.absoluteString.utf8.count <= Self.maximumAddressUTF8Bytes else {
            throw SpaceCatalogError.addressTooLong
        }
    }

    /// Encodes the session as it would look after `transform`, before any live change.
    /// Internal: `SpaceCatalog+Split.swift` preflights split creation through it.
    func refuseIfSaving(_ transform: (SessionSnapshot2) throws -> SessionSnapshot2) throws {
        let current = try snapshot()
        do {
            let next = try transform(current)
            _ = try next.encodedData()
        } catch let error as Session2Error {
            switch error {
            case .oversize:
                throw SpaceCatalogError.sessionTooLarge
            case let .invalidSnapshot(reason):
                throw SpaceCatalogError.invalidSnapshot(reason)
            default:
                throw error
            }
        }
    }

    /// The saved form of `pinTab`: the row leaves its tabs and split for the pinned rows.
    private static func pinning(_ tabID: UUID, address: URL, in current: SessionSnapshot2) throws -> SessionSnapshot2 {
        var spaces = current.spaces
        guard let index = spaces.firstIndex(where: { $0.tabs.contains { $0.id == tabID } }) else {
            return current
        }
        let state = spaces[index]
        spaces[index] = try Session2SpaceState(
            space: state.space,
            tabs: state.tabs.filter { $0.id != tabID },
            pinnedTabs: state.pinnedTabs + [try Session2PinnedTab(id: tabID, url: address, pinnedURL: address)],
            selectedTabID: state.selectedTabID,
            splits: state.splits.compactMap { $0.removing(tab: tabID) }
        )
        return try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: current.essentials)
    }

    private static func replacingPin(_ tabID: UUID, address: URL, in current: SessionSnapshot2) throws -> SessionSnapshot2 {
        var spaces = current.spaces
        var essentials = current.essentials
        var found = false
        for index in spaces.indices {
            guard spaces[index].pinnedTabs.contains(where: { $0.id == tabID }) else { continue }
            let state = spaces[index]
            let pinned = try state.pinnedTabs.map { tab in
                tab.id == tabID ? try Session2PinnedTab(id: tabID, url: address, pinnedURL: address) : tab
            }
            spaces[index] = try Session2SpaceState(
                space: state.space,
                tabs: state.tabs,
                pinnedTabs: pinned,
                selectedTabID: state.selectedTabID,
                splits: state.splits
            )
            found = true
            break
        }
        if !found {
            for index in essentials.indices {
                guard essentials[index].essentials.contains(where: { $0.id == tabID }) else { continue }
                let entry = essentials[index]
                let items = try entry.essentials.map { item in
                    item.id == tabID ? try Session2Essential(id: tabID, pinnedURL: address, url: address) : item
                }
                essentials[index] = try Session2ProfileEssentials(profileID: entry.profileID, essentials: items)
                found = true
                break
            }
        }
        guard found else { return current }
        return try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: essentials)
    }

    private static func addingEssential(
        id: UUID,
        url: URL,
        profileID: UUID,
        to current: SessionSnapshot2
    ) throws -> SessionSnapshot2 {
        let created = try Session2Essential(id: id, pinnedURL: url, url: url)
        var essentials = current.essentials
        if let index = essentials.firstIndex(where: { $0.profileID == profileID }) {
            essentials[index] = try Session2ProfileEssentials(
                profileID: profileID,
                essentials: essentials[index].essentials + [created]
            )
        } else {
            essentials.append(try Session2ProfileEssentials(profileID: profileID, essentials: [created]))
        }
        return try SessionSnapshot2(windows: current.windows, spaces: current.spaces, essentials: essentials)
    }

    private static func movingTabToEssential(
        _ tabID: UUID,
        address: URL,
        profileID: UUID,
        selectingIn windowIDs: Set<UUID>,
        in current: SessionSnapshot2
    ) throws -> SessionSnapshot2 {
        var spaces: [Session2SpaceState] = []
        spaces.reserveCapacity(current.spaces.count)
        for state in current.spaces {
            let tabs = state.tabs.filter { $0.id != tabID }
            let pinned = state.pinnedTabs.filter { $0.id != tabID }
            if tabs.isEmpty && pinned.isEmpty { continue }
            let members = Set(tabs.map(\.id) + pinned.map(\.id))
            var selected = state.selectedTabID
            if let currentSelection = selected, !members.contains(currentSelection) {
                if let index = state.tabs.firstIndex(where: { $0.id == tabID }) {
                    selected = index < tabs.count ? tabs[index].id : (tabs.last?.id ?? pinned.last?.id)
                } else if let index = state.pinnedTabs.firstIndex(where: { $0.id == tabID }) {
                    selected = index < pinned.count ? pinned[index].id : (pinned.last?.id ?? tabs.first?.id)
                }
            }
            let splits = state.splits.compactMap { $0.removing(tab: tabID) }
            spaces.append(try Session2SpaceState(
                space: state.space,
                tabs: tabs,
                pinnedTabs: pinned,
                selectedTabID: selected,
                splits: splits
            ))
        }
        let windows = current.windows.map { window in
            Session2Window(id: window.id, frame: window.frame, space: window.space,
                           selectedEssentialID: windowIDs.contains(window.id) ? tabID : window.selectedEssentialID)
        }
        let base = try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: current.essentials)
        let result = try addingEssential(id: tabID, url: address, profileID: profileID, to: base)
        return try SessionSnapshot2(windows: windows, spaces: result.spaces, essentials: result.essentials)
    }

    /// Schema-2 constructors report `Session2Error`. An invalid document becomes
    /// `SpaceCatalogError.invalidSnapshot`; any other failure propagates.
    fileprivate static func capturingSnapshot<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as Session2Error {
            guard case let .invalidSnapshot(reason) = error else { throw error }
            throw SpaceCatalogError.invalidSnapshot(reason)
        }
    }

    /// An ephemeral space lives only for the window that shows it. Closing that window,
    /// or pointing it elsewhere, drops the space and its closed-tab stack.
    private func discardPrivateSpace(_ key: SpaceKey) {
        guard case let .ephemeral(id) = key, let space = privateSpaces.removeValue(forKey: id) else { return }
        closeAllTabs(of: space)
        closedStacks[key] = nil
    }

    /// Called only after a transition takes the live private-window count to zero.
    /// Leftover private spaces have no window left to show them.
    private func endPrivateEpochIfIdle() {
        guard !windows.contains(where: { $0.space.isPrivate }) else { return }
        for id in Array(privateSpaces.keys) {
            discardPrivateSpace(.ephemeral(id))
        }
        privateContext = nil
    }

    /// Tabs, pins, essentials, splits, and named-space group ids share the schema-2
    /// identifier set with persisted windows. Profile ids do not.
    private func rejectReservedWindowID(_ id: UUID) throws {
        guard !snapshotIdentityContains(id) else { throw SpaceCatalogError.duplicateIdentifier }
    }

    private func snapshotIdentityContains(_ id: UUID) -> Bool {
        for profile in profiles {
            if profile.essentials.contains(where: { $0.id == id }) { return true }
            for space in profile.allSpaces {
                if case let .persisted(.named(_, groupID)) = space.key, groupID == id { return true }
                if spaceHoldsSnapshotID(space, id) { return true }
            }
        }
        for space in privateSpaces.values where spaceHoldsSnapshotID(space, id) {
            return true
        }
        return false
    }

    private func spaceHoldsSnapshotID(_ space: SpaceState, _ id: UUID) -> Bool {
        space.tabs.contains { $0.id == id }
            || space.pinnedTabs.contains { $0.id == id }
            || space.splits.contains { $0.id == id }
    }

    /// Every tab and essential in every profile, plus private tabs: what the 256 cap counts.
    var totalTabCount: Int {
        var count = 0
        for profile in profiles {
            count += profile.essentials.count
            for space in profile.allSpaces {
                count += space.tabCount
            }
        }
        for space in privateSpaces.values {
            count += space.tabCount
        }
        return count
    }

    private static func hasWebAddress(_ tab: BrowserTab) -> Bool {
        if let url = tab.session.committedURL, SessionTab.isCommittedWebURL(url) { return true }
        if let url = tab.pinnedURL, SessionTab.isCommittedWebURL(url) { return true }
        return false
    }

    private static func addressDiffersFromPin(_ tab: BrowserTab) -> Bool {
        guard let pinned = tab.pinnedURL, let current = tab.session.committedURL else { return false }
        return current.absoluteString != pinned.absoluteString
    }

    private func pushClosed(_ tab: BrowserTab, in space: SpaceKey) {
        var stack = closedStacks[space] ?? []
        stack.append(ClosedTabEntry(id: tab.id, url: tab.session.committedURL, title: tab.session.title))
        if stack.count > Self.maximumClosedTabsPerSpace {
            stack.removeFirst(stack.count - Self.maximumClosedTabsPerSpace)
        }
        closedStacks[space] = stack
    }

    private func closeAllTabs(of space: SpaceState) {
        for tab in space.tabs + space.pinnedTabs {
            tab.session.close()
        }
        space.tabs = []
        space.pinnedTabs = []
        space.selectedTabID = nil
        space.splits = []
    }

    private enum SelectionWrite {
        /// This space's own state, even when the selection is nil.
        case replace
        /// A folded space, and this space has no state of its own yet.
        case fillIfEmpty
        /// A folded space joining one whose own state already set the selection.
        case keep
    }

    /// One snapshot space state's tabs join a space (its own, or the fold target).
    private func absorb(_ state: Session2SpaceState, into space: SpaceState, selection: SelectionWrite) {
        let context = context(for: space)
        switch selection {
        case .replace:
            space.selectedTabID = state.selectedTabID
        case .fillIfEmpty:
            if space.selectedTabID == nil {
                space.selectedTabID = state.selectedTabID
            }
        case .keep:
            break
        }
        for pinned in state.pinnedTabs {
            let session = makeSession(id: pinned.id, committedURL: pinned.url, context: context)
            if pinned.url == nil {
                // Persisted url is nil only for a row unloaded back to its pin.
                session.unloadToAddress(pinned.pinnedURL)
            }
            space.pinnedTabs.append(BrowserTab(session: session, pinnedURL: pinned.pinnedURL))
        }
        for tab in state.tabs {
            let session = makeSession(id: tab.id, committedURL: tab.url, context: context)
            space.tabs.append(BrowserTab(session: session))
        }
        // Splits travel with their tabs; folding keeps the members together in the target.
        // The first occurrence of a split ID wins.
        for split in state.splits where !space.splits.contains(where: { $0.id == split.id }) {
            space.splits.append(split)
        }
    }

    /// A tab leaving its space shortens its split; a split that drops below two panes
    /// dissolves. The fraction math (survivors keep their ratios, sum stays 1) lives in
    /// `Session2Split.removing(tab:)`.
    private func removeFromSplits(_ tabID: UUID, in space: SpaceState) {
        space.splits = space.splits.compactMap { $0.removing(tab: tabID) }
    }
}
