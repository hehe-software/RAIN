// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Folder edits on the catalog (mac-sidebar-folders F2–F3, F7). Each one brings the
/// session's outline in step first, edits it, and puts the flat tab list in the outline's
/// order, so selection, splits, limits and the agent bridge never see a folder.
extension SpaceCatalog {
    /// The session holding a folder.
    func space(containingFolder id: UUID) -> SpaceState? {
        for profile in profiles {
            for space in profile.allSpaces where space.outline.folder(id) != nil { return space }
        }
        return nil
    }

    /// A new folder in `key`: at `place`, or where the first of `tabs` was, or at the end.
    @discardableResult
    func makeFolder(in key: SpaceKey, title: String? = nil, at place: TabOutline.Place? = nil, holding tabs: [UUID] = []) throws -> TabFolder {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        guard !space.isPrivate else { throw SpaceCatalogError.cannotMoveAcrossBrowsingModes }
        guard tabs.allSatisfy({ id in space.tabs.contains { $0.id == id } }) else { throw SpaceCatalogError.tabNotFound }
        startOutline(space)
        let at = place ?? tabs.first.flatMap { space.outline.place(ofTab: $0) } ?? .top(nil)
        let made = try space.outline.makeFolder(title: title, at: at, holding: tabs, groups: space.splits.map(\.tabIDs))
        space.syncOutline()
        return made
    }

    func renameFolder(_ id: UUID, to title: String) throws {
        guard let space = space(containingFolder: id) else { throw TabOutlineError.folderNotFound }
        try space.outline.rename(id, to: title)
    }

    func setFolder(_ id: UUID, folded: Bool) throws {
        guard let space = space(containingFolder: id) else { throw TabOutlineError.folderNotFound }
        try space.outline.setFolded(id, folded)
    }

    /// Moves a tab (with its split partners) into a folder of its session, at the end.
    func moveTab(_ tabID: UUID, intoFolder folderID: UUID) throws {
        guard let space = space(containingFolder: folderID) else { throw TabOutlineError.folderNotFound }
        guard space.tabs.contains(where: { $0.id == tabID }) else { throw SpaceCatalogError.tabNotFound }
        space.syncOutline()
        try space.outline.moveTab(tabID, to: .inside(folderID, nil), groups: space.splits.map(\.tabIDs))
        space.syncOutline()
    }

    /// Moves a tab (with its split partners) or a folder to `spot` in the session `key`
    /// (mac-sidebar-folders F9). A session without folders reorders its flat list through a
    /// loose outline, which is dropped again. The selection and the splits don't change.
    func move(_ item: TabOutline.Ref, to spot: TabOutline.Spot, in key: SpaceKey) throws {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        switch item {
        case let .tab(id):
            guard space.tabs.contains(where: { $0.id == id }) else { throw SpaceCatalogError.tabNotFound }
        case let .folder(id):
            guard space.outline.folder(id) != nil else { throw TabOutlineError.folderNotFound }
        }
        startOutline(space)
        try space.outline.move(item, to: spot, groups: space.splits.map(\.tabIDs))
        space.applyOutlineOrder()
        space.syncOutline()
    }

    /// A tab of the session `key` let go above the line under its pinned rows, or one of its
    /// pinned rows moved among them (mac-session-pins D6): pinned as Pin Tab pins it, then put
    /// before `target` (nil: last). The page stays as it is.
    func dropOnPinnedRows(_ id: UUID, before target: UUID?, in key: SpaceKey) throws {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        if space.tabs.contains(where: { $0.id == id }) {
            guard commandState(for: id)?.canPin == true else { throw SpaceCatalogError.tabHasNoCommittedURL }
            try pinTab(id)
        }
        guard space.pinnedTabs.contains(where: { $0.id == id }) else { throw SpaceCatalogError.notPinned }
        try movePinnedRow(id, before: target)
    }

    /// A pinned row of the session `key` let go under the line: unpinned as Unpin Tab unpins
    /// it, the same tab and page, at `spot` among the tabs (mac-session-pins D6).
    func unpinDropped(_ id: UUID, to spot: TabOutline.Spot, in key: SpaceKey) throws {
        guard let space = space(key), space.pinnedTabs.contains(where: { $0.id == id }) else { throw SpaceCatalogError.notPinned }
        // The place must still be there, or the row would be unpinned and left first.
        let anchor: TabOutline.Ref?
        switch spot {
        case let .before(ref), let .after(ref): anchor = ref
        case let .into(folder, _): anchor = .folder(folder)
        case .top: anchor = nil
        }
        switch anchor {
        case let .tab(tab)?: guard space.tabs.contains(where: { $0.id == tab }) else { throw SpaceCatalogError.tabNotFound }
        case let .folder(folder)?: guard space.outline.folder(folder) != nil else { throw TabOutlineError.folderNotFound }
        case nil: break
        }
        try unpinTab(id)
        try move(.tab(id), to: spot, in: key)
    }

    /// Moves picked tabs, in order, to `spot` in the session `key` (slice 4).
    func move(tabs ids: [UUID], to spot: TabOutline.Spot, in key: SpaceKey) throws {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        guard ids.allSatisfy({ id in space.tabs.contains { $0.id == id } }) else { throw SpaceCatalogError.tabNotFound }
        startOutline(space)
        try space.outline.move(tabs: ids, to: spot, groups: space.splits.map(\.tabIDs))
        space.applyOutlineOrder()
        space.syncOutline()
    }

    /// Folds or opens every folder of the session `key`.
    func setAllFolders(in key: SpaceKey, folded: Bool) throws {
        guard let space = space(key) else { throw SpaceCatalogError.spaceNotFound }
        space.outline.setAllFolded(folded)
    }

    /// Takes a tab out of its folder, one level up, right after that folder.
    func removeTabFromFolder(_ tabID: UUID) throws {
        guard let space = profiles.lazy.flatMap(\.allSpaces).first(where: { $0.tabs.contains { $0.id == tabID } }) else {
            throw SpaceCatalogError.tabNotFound
        }
        space.syncOutline()
        guard let folderID = space.outline.parent(ofTab: tabID) else { return }
        let above = space.outline.path(to: folderID).dropLast().last?.id
        // Right after the folder, in the folder above it (or at the top).
        let index = Self.index(ofFolder: folderID, in: space.outline, under: above).map { $0 + 1 }
        try space.outline.moveTab(tabID, to: above.map { .inside($0, index) } ?? .top(index), groups: space.splits.map(\.tabIDs))
        space.syncOutline()
    }

    /// Deletes a folder. What it held takes its place; the tabs it held are returned, so the
    /// caller can close them for Delete Folder and Close Tabs.
    /// With `withContents`, the folders inside go too (their tabs are about to close).
    @discardableResult
    func deleteFolder(_ id: UUID, withContents: Bool = false) throws -> [UUID] {
        guard let space = space(containingFolder: id) else { throw TabOutlineError.folderNotFound }
        space.syncOutline()
        let held = withContents ? try space.outline.removeSubtree(id) : try space.outline.deleteFolder(id)
        if !withContents { space.syncOutline() }
        return held
    }

    /// The session's first folder starts the outline from its tabs, all loose, in order.
    private func startOutline(_ space: SpaceState) {
        if space.outline.hasFolders {
            space.syncOutline()
        } else {
            space.outline = TabOutline(nodes: space.tabs.map { .tab($0.id) })
        }
    }

    private static func index(ofFolder id: UUID, in outline: TabOutline, under parent: UUID?) -> Int? {
        func level(_ nodes: [OutlineNode], parent: UUID?) -> [OutlineNode]? {
            if parent == nil { return nodes }
            for case let .folder(folder, children) in nodes {
                if folder.id == parent { return children }
                if let found = level(children, parent: parent) { return found }
            }
            return nil
        }
        return level(outline.nodes, parent: parent)?.firstIndex { node in
            if case let .folder(folder, _) = node { return folder.id == id }
            return false
        }
    }
}
