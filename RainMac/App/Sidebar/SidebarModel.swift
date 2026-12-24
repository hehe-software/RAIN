// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

struct LibrarySectionRow {
    let title: String
    let symbol: String
    let accessibilityIdentifier: String
}

/// What the sidebar shows for one window, projected from the catalog.
/// Essentials belong to the current space's profile. Pinned rows stay above normal rows.
@MainActor
struct SidebarModel: Equatable {
    struct Item: Equatable, Identifiable {
        let id: UUID
        var title: String
        var monogram: String
        var isSelected: Bool
        var isCurrent: Bool? = nil
        var isLoaded: Bool
        /// The pinned address and the current address differ. The row can reset.
        var offersPinReset: Bool
        /// A normal tab with a committed web address, in a profile.
        var canPin: Bool
        /// A pin or an essential whose current address can replace `pinnedURL`.
        var canReplacePinned: Bool
        /// A web address that can move onto the profile's essentials grid.
        var canAddEssential: Bool
        /// Empty tab: no committed page and no host. The row shows a page symbol.
        var isStartPage: Bool
        /// Host used in the tooltip, including a non-default port.
        var host: String = ""
        /// A page on a local server: the row shows `host` on a second line, as Arc's rows
        /// show a local server's host and port.
        var showsHostLine: Bool = false
        /// Origin key for `SidebarFaviconStore`. Empty when the row has no web address.
        var faviconKey: String = ""
    }

    struct SpaceButton: Equatable, Identifiable {
        var id: SpaceKey
        var name: String
        var symbol: String
        var colorName: String
        var isCurrent: Bool
    }

    var splits: [[UUID]] = []
    /// The rows as the session's folders draw them (mac-sidebar-folders): empty while it
    /// has no folder, when `normal` alone gives the order.
    var folderLines: [TabOutline.Line] = []
    /// Every folder of the session with its path ("A › B"), for menus.
    var folderPaths: [FolderPath] = []
    /// The folder each tab is in.
    var tabFolders: [UUID: UUID] = [:]
    /// The session's outline, for where a drag lands (mac-sidebar-folders F9).
    var outline = TabOutline()

    struct FolderPath: Equatable {
        let id: UUID
        let path: String
        let depth: Int
        let tabCount: Int
    }

    var domain: String
    var essentials: [Item]
    var spaceName: String
    var spaceSymbol: String
    var spaceColorName: String
    var pinned: [Item]
    var normal: [Item]
    var spaces: [SpaceButton]
    var isPrivate: Bool
    /// The profile's default space. Rename and delete stay disabled.
    var spaceIsDefault: Bool
    /// The space this projection shows. Nil on the empty model, before a window has one.
    var spaceKey: SpaceKey?

    var closableID: UUID? {
        if let essential = essentials.first(where: \.isSelected) { return essential.id }
        if let pinned = pinned.first(where: \.isSelected) { return pinned.id }
        return normal.first(where: \.isSelected)?.id
    }

    /// Rows, pins and essentials: wherever a tab's own loading spinner should show.
    func containsTab(_ id: UUID) -> Bool {
        essentials.contains { $0.id == id }
            || pinned.contains { $0.id == id }
            || normal.contains { $0.id == id }
    }

    static let empty = SidebarModel(
        domain: "",
        essentials: [],
        spaceName: "",
        spaceSymbol: "square.grid.2x2",
        spaceColorName: "blue",
        pinned: [],
        normal: [],
        spaces: [],
        isPrivate: false,
        spaceIsDefault: false,
        spaceKey: nil
    )

    static func make(catalog: SpaceCatalog, windowID: UUID) -> SidebarModel? {
        guard let window = catalog.window(id: windowID),
              let space = catalog.space(window.space) else { return nil }
        let profile = space.profileID.flatMap { catalog.profile(id: $0) }
        let essentialID = window.selectedEssentialID
        let allowsProfileActions = space.profileID != nil
        let essentials = (profile?.essentials ?? []).map {
            item($0, selected: $0.id == essentialID, section: .essential, allowsProfileActions: false)
        }
        let rowSelected = essentialID == nil ? space.selectedTabID : nil
        // The flat list in the outline's order before the rows are made from it.
        space.syncOutline()
        let pinned = space.pinnedTabs.map {
            item($0, selected: $0.id == rowSelected, section: .pinned, allowsProfileActions: allowsProfileActions)
        }
        let normal = space.tabs.map {
            item($0, selected: $0.id == rowSelected, section: .normal, allowsProfileActions: allowsProfileActions)
        }
        let buttons: [SpaceButton]
        if space.isPrivate {
            buttons = []
        } else {
            buttons = catalog.profiles.flatMap { profile in
                profile.allSpaces.map { candidate in
                    SpaceButton(
                        id: candidate.key,
                        name: candidate.name,
                        symbol: candidate.symbol,
                        colorName: candidate.color,
                        isCurrent: candidate.key == space.key
                    )
                }
            }
        }
        let visible = visibleTab(space: space, profile: profile, essentialID: essentialID)
        var lines: [TabOutline.Line] = []
        var paths: [FolderPath] = []
        var tabFolders: [UUID: UUID] = [:]
        if space.outline.hasFolders {
            // The selected tab, and its split partners, stay in sight under a folded folder.
            let showing = rowSelected.map { id in Set(space.splits.first { $0.tabIDs.contains(id) }?.tabIDs ?? [id]) } ?? []
            lines = space.outline.lines(showing: showing)
            paths = space.outline.folders.map { folder in
                let chain = space.outline.path(to: folder.id)
                return FolderPath(id: folder.id, path: chain.map(\.title).joined(separator: " › "), depth: chain.count,
                                  tabCount: space.outline.tabs(in: folder.id).count)
            }
            for tab in space.tabs { if let parent = space.outline.parent(ofTab: tab.id) { tabFolders[tab.id] = parent } }
        }
        return SidebarModel(
            splits: space.isPrivate ? [] : space.splits.map(\.tabIDs),
            folderLines: lines,
            folderPaths: paths,
            tabFolders: tabFolders,
            outline: space.outline,
            domain: visible.map(domain(of:)) ?? "",
            essentials: essentials,
            spaceName: space.name,
            spaceSymbol: space.symbol,
            spaceColorName: space.color,
            pinned: pinned,
            normal: normal,
            spaces: buttons,
            isPrivate: space.isPrivate,
            spaceIsDefault: space.key.isDefaultSpace,
            spaceKey: space.key
        )
    }

    /// Row title. A pin that was closed shows its pinned host, matching the workspace rows.
    static func title(of tab: BrowserTab) -> String {
        if tab.showsPinnedAddress, let pinnedURL = tab.pinnedURL {
            let host = AddressResolver.hostForDisplay(pinnedURL)
            if !host.isEmpty { return host }
            return pinnedURL.absoluteString
        }
        // A Playlist item playing on the New Tab page names the tab (`mac-new-tab-page` D9).
        if let item = tab.session.startPagePlayingItem, !tab.session.showingPage, !item.title.isEmpty { return item.title }
        let title = tab.session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != "Rain" { return title }
        if let url = tab.session.committedURL ?? tab.pinnedURL {
            let host = AddressResolver.hostForDisplay(url)
            if !host.isEmpty { return host }
        }
        return "New Tab"
    }

    static func domain(of tab: BrowserTab) -> String {
        host(of: tab)
    }

    private enum Section {
        case normal
        case pinned
        case essential
    }

    private static func item(
        _ tab: BrowserTab,
        selected: Bool,
        section: Section,
        allowsProfileActions: Bool
    ) -> Item {
        let title = title(of: tab)
        let host = host(of: tab)
        let page = pageURL(of: tab)
        let site = page.map(displayHost(for:)) ?? ""
        let pinnedOrEssential = section != .normal
        return Item(
            id: tab.id,
            title: title,
            monogram: SiteMonogram.letter(for: host.isEmpty ? title : host),
            isSelected: selected,
            isCurrent: selected,
            isLoaded: tab.isLoaded,
            offersPinReset: pinnedOrEssential && addressDiffers(tab),
            canPin: section == .normal && allowsProfileActions && hasCommittedWeb(tab),
            canReplacePinned: pinnedOrEssential && hasCommittedWeb(tab),
            canAddEssential: section != .essential && allowsProfileActions && hasWeb(tab),
            isStartPage: !tab.session.showingPage && !tab.session.presentsUnloadedSpace && host.isEmpty,
            host: site,
            showsHostLine: page.map(isLocalServer) ?? false,
            faviconKey: page.map { SidebarFaviconStore.key(for: $0) } ?? ""
        )
    }

    /// Address the row represents. A closed pin shows its pinned address.
    private static func pageURL(of tab: BrowserTab) -> URL? {
        if tab.showsPinnedAddress, let pinnedURL = tab.pinnedURL { return pinnedURL }
        return tab.session.committedURL ?? tab.pinnedURL
    }

    /// A page served from this Mac: localhost, a `.localhost` name or a loopback address.
    static func isLocalServer(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }

    /// Host plus a non-default port, so a local page can read `localhost:3000`.
    private static func displayHost(for url: URL) -> String {
        guard var host = url.host(), !host.isEmpty else { return "" }
        if host.lowercased().hasPrefix("www.") {
            host.removeFirst(4)
        }
        if host.contains(":") {
            host = "[\(host)]"
        }
        if let port = url.port, !((url.scheme == "https" && port == 443) || (url.scheme == "http" && port == 80)) {
            host += ":\(port)"
        }
        return host
    }

    private static func hasCommittedWeb(_ tab: BrowserTab) -> Bool {
        guard let url = tab.session.committedURL else { return false }
        return SessionTab.isCommittedWebURL(url)
    }

    private static func hasWeb(_ tab: BrowserTab) -> Bool {
        if hasCommittedWeb(tab) { return true }
        if let url = tab.pinnedURL, SessionTab.isCommittedWebURL(url) { return true }
        return false
    }

    private static func addressDiffers(_ tab: BrowserTab) -> Bool {
        guard let pinned = tab.pinnedURL, let current = tab.session.committedURL else { return false }
        return current.absoluteString != pinned.absoluteString
    }

    private static func host(of tab: BrowserTab) -> String {
        if tab.showsPinnedAddress, let pinnedURL = tab.pinnedURL {
            let host = AddressResolver.hostForDisplay(pinnedURL)
            if !host.isEmpty { return host }
        }
        if let url = tab.session.committedURL ?? tab.pinnedURL {
            return AddressResolver.hostForDisplay(url)
        }
        return ""
    }

    private static func visibleTab(space: SpaceState, profile: ProfileState?, essentialID: UUID?) -> BrowserTab? {
        if let essentialID, let essential = profile?.essentials.first(where: { $0.id == essentialID }) {
            return essential
        }
        guard let selected = space.selectedTabID else { return nil }
        return (space.pinnedTabs + space.tabs).first { $0.id == selected }
    }
}

/// Domain shown in the sidebar field while it is not being edited.
enum SidebarDomain {
    static func display(forAddress text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let url = URL(string: trimmed) else { return trimmed }
        let host = AddressResolver.hostForDisplay(url)
        return host.isEmpty ? trimmed : host
    }
}
