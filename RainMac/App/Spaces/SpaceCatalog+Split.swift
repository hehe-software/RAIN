// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Split-view operations on the catalog. The pure fraction and geometry math lives in
/// `SplitLayout.swift`; here every mutation goes through the `Session2Split` initializer
/// (inside that math, or at creation), so a state the schema cannot store is never set.
/// Splits of a private window's ephemeral space work the same way and are never captured.
extension SpaceCatalog {
    /// Creates a split from two to four tabs of one space. Refused when a tab is unknown,
    /// an essential (essentials belong to no space), in another space, in a split of the
    /// space already, or listed twice. The selection is not moved.
    @discardableResult
    func split(tabs tabIDs: [UUID], layout: Session2Split.Layout) throws -> Session2Split {
        guard (SessionSnapshot2.minimumSplitTabCount ... SessionSnapshot2.maximumSplitTabCount).contains(tabIDs.count) else {
            throw SpaceCatalogError.invalidSplitTabCount
        }
        guard Set(tabIDs).count == tabIDs.count else { throw SpaceCatalogError.duplicateIdentifier }
        var owner: SpaceState?
        for tabID in tabIDs {
            guard let location = findTab(tabID) else { throw SpaceCatalogError.tabNotFound }
            let tabSpace: SpaceState
            switch location {
            case let .normal(space, _):
                tabSpace = space
            case .pinned, .essential:
                // A pinned row leaves its split when pinned and never joins one (mac-session-pins D2).
                throw SpaceCatalogError.cannotSplitAcrossSpaces
            }
            if let owner, owner !== tabSpace { throw SpaceCatalogError.cannotSplitAcrossSpaces }
            owner = tabSpace
        }
        // The count guard above ran first, so a space was always found.
        guard let space = owner else { throw SpaceCatalogError.invalidSplitTabCount }
        for tabID in tabIDs {
            guard !space.splits.contains(where: { $0.tabIDs.contains(tabID) }) else {
                throw SpaceCatalogError.tabAlreadyInSplit
            }
        }
        // The count, uniqueness and membership checks above are what the initializer
        // validates, and equal fractions always satisfy the pane minimum — but the
        // catalog reports a schema failure instead of forcing the construction.
        let created: Session2Split
        do {
            created = try Session2Split(
                id: UUID(),
                tabIDs: tabIDs,
                layout: layout,
                fractions: Session2Split.equalFractions(count: tabIDs.count)
            )
        } catch let error as Session2Error {
            guard case let .invalidSnapshot(reason) = error else { throw error }
            throw SpaceCatalogError.invalidSnapshot(reason)
        }
        // Preflight the encoding budget before anything is stored: a split that makes the
        // session unpersistable is refused with `sessionTooLarge`. Ephemeral spaces never
        // persist, so their splits don't touch the budget.
        if case let .persisted(ref) = space.key {
            try refuseIfSaving { try Self.addingSplit(created, toSpace: ref, in: $0) }
        }
        space.splits.append(created)
        return created
    }

    /// The snapshot as it would look with `split` appended to the space state for `ref`.
    /// Called through `refuseIfSaving` to preflight the encoded-size budget.
    private static func addingSplit(
        _ split: Session2Split,
        toSpace ref: Session2SpaceRef,
        in current: SessionSnapshot2
    ) throws -> SessionSnapshot2 {
        var spaces = current.spaces
        guard let index = spaces.firstIndex(where: { $0.space == ref }) else { return current }
        let state = spaces[index]
        spaces[index] = try Session2SpaceState(
            space: state.space,
            tabs: state.tabs,
            pinnedTabs: state.pinnedTabs,
            selectedTabID: state.selectedTabID,
            splits: state.splits + [split]
        )
        return try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: current.essentials)
    }

    /// The layout command with one selected tab: splits it with its next row, wrapping
    /// from the last row to the first. The order is the sidebar's: pinned, then normal.
    @discardableResult
    func splitWithNext(tab tabID: UUID, layout: Session2Split.Layout) throws -> Session2Split {
        guard let location = findTab(tabID) else { throw SpaceCatalogError.tabNotFound }
        let space: SpaceState
        switch location {
        case let .normal(tabSpace, _):
            space = tabSpace
        case .pinned, .essential:
            throw SpaceCatalogError.cannotSplitAcrossSpaces
        }
        let rows = space.tabs.map(\.id)
        guard let index = rows.firstIndex(of: tabID), rows.count >= SessionSnapshot2.minimumSplitTabCount else {
            throw SpaceCatalogError.invalidSplitTabCount
        }
        let next = rows[(index + 1) % rows.count]
        return try split(tabs: [tabID, next], layout: layout)
    }

    func canAdd(tab: UUID, toSplit splitID: UUID) -> Bool {
        (try? addition(tab: tab, toSplit: splitID)) != nil
    }

    private func addition(tab: UUID, toSplit splitID: UUID) throws -> Session2Split {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        let split = found.space.splits[found.index]
        guard split.tabIDs.count < SessionSnapshot2.maximumSplitTabCount else { throw SpaceCatalogError.invalidSplitTabCount }
        guard let location = findTab(tab) else { throw SpaceCatalogError.tabNotFound }
        switch location {
        case let .normal(space, _):
            guard space === found.space else { throw SpaceCatalogError.cannotSplitAcrossSpaces }
        case .pinned, .essential: throw SpaceCatalogError.cannotSplitAcrossSpaces
        }
        guard !found.space.splits.contains(where: { $0.tabIDs.contains(tab) }) else { throw SpaceCatalogError.tabAlreadyInSplit }
        let next = try Session2Split(id: split.id, tabIDs: split.tabIDs + [tab], layout: split.layout,
                                    fractions: Session2Split.equalFractions(count: split.tabIDs.count + 1))
        if case let .persisted(ref) = found.space.key {
            try refuseIfSaving { current in
                let spaces = try current.spaces.map { state in
                    guard state.space == ref else { return state }
                    return try Session2SpaceState(space: state.space, tabs: state.tabs, pinnedTabs: state.pinnedTabs,
                        selectedTabID: state.selectedTabID, splits: state.splits.map { $0.id == splitID ? next : $0 })
                }
                return try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: current.essentials)
            }
        }
        return next
    }

    // MARK: Dropping a tab on the page (mac-sidebar-drag-split D3)

    /// The split a tab dropped on `zone` would store, for the page's preview while it hovers:
    /// both tabs ordinary rows of one space, the tab not already a pane of the zone's split.
    /// Runs no encode; `drop` preflights.
    func dropCandidate(tab: UUID, on zone: SplitDropZone) -> Session2Split? {
        dropPlan(tab: tab, on: zone)?.result
    }

    private struct DropPlan {
        let space: SpaceState
        let splits: [Session2Split]
        let result: Session2Split
    }

    /// The space's splits after the drop: the tab leaves another split as Remove from Split
    /// does (a pair dissolves), and the zone's split is replaced, or a new one appended.
    private func dropPlan(tab: UUID, on zone: SplitDropZone) -> DropPlan? {
        guard tab != zone.pane, case let .normal(space, _)? = findTab(tab),
              case let .normal(paneSpace, _)? = findTab(zone.pane), space === paneSpace else { return nil }
        let target = space.splits.first { $0.tabIDs.contains(zone.pane) }
        let source = space.splits.first { $0.tabIDs.contains(tab) }
        guard source == nil || source?.id != target?.id,
              let result = Session2Split.dropping(tab, on: zone, into: target) else { return nil }
        var splits = space.splits
        if let source, let index = splits.firstIndex(where: { $0.id == source.id }) {
            if let kept = source.removingPane(tab: tab) { splits[index] = kept } else { splits.remove(at: index) }
        }
        if let index = splits.firstIndex(where: { $0.id == result.id }) { splits[index] = result } else { splits.append(result) }
        return DropPlan(space: space, splits: splits, result: result)
    }

    /// Stores a drop in one commit: leaving another split and joining (or making) this one are
    /// preflighted together, so a refused drop changes nothing. The selection is not moved.
    @discardableResult
    func drop(tab: UUID, on zone: SplitDropZone) throws -> Session2Split {
        guard let plan = dropPlan(tab: tab, on: zone) else { throw SpaceCatalogError.invalidSplitTabCount }
        if case let .persisted(ref) = plan.space.key {
            try refuseIfSaving { current in
                let spaces = try current.spaces.map { state in
                    guard state.space == ref else { return state }
                    return try Session2SpaceState(space: state.space, tabs: state.tabs, pinnedTabs: state.pinnedTabs,
                        selectedTabID: state.selectedTabID, splits: plan.splits)
                }
                return try SessionSnapshot2(windows: current.windows, spaces: spaces, essentials: current.essentials)
            }
        }
        plan.space.splits = plan.splits
        return plan.result
    }

    /// Appending resets shares, but leaves the selected tab and existing runtimes alone.
    func add(tab: UUID, toSplit splitID: UUID) throws {
        let next = try addition(tab: tab, toSplit: splitID)
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        found.space.splits[found.index] = next
    }

    func canRemove(tab: UUID, fromSplit splitID: UUID) -> Bool {
        guard let found = findSplit(splitID) else { return false }
        return found.space.splits[found.index].tabIDs.contains(tab)
    }

    /// Removing from a pair dissolves it. Otherwise edge neighbors in the old layout receive
    /// the removed share, proportionally, fitted to the surviving grid geometry.
    /// A grid reduced to a pair becomes side by side.
    func remove(tab: UUID, fromSplit splitID: UUID) throws {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        let split = found.space.splits[found.index]
        guard let index = split.tabIDs.firstIndex(of: tab) else { throw SpaceCatalogError.tabNotFound }
        if split.tabIDs.count == 2 { try unsplit(splitID: splitID); return }
        guard let next = split.removingPane(tab: tab) else { return }
        let ids = next.tabIDs
        found.space.splits[found.index] = next
        if found.space.selectedTabID == tab {
            found.space.selectedTabID = ids[min(index, ids.count - 1)]
            clearEssentialOverrides(showing: found.space.key)
        }
    }

    func canSwap(tab: UUID, with other: UUID, inSplit splitID: UUID) -> Bool {
        guard tab != other, let found = findSplit(splitID) else { return false }
        let ids = found.space.splits[found.index].tabIDs
        return ids.contains(tab) && ids.contains(other)
    }

    /// Fractions belong to positions; the active tab follows its new position.
    func swap(tab: UUID, with other: UUID, inSplit splitID: UUID) throws {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        let split = found.space.splits[found.index]
        guard canSwap(tab: tab, with: other, inSplit: splitID),
              let first = split.tabIDs.firstIndex(of: tab), let second = split.tabIDs.firstIndex(of: other)
        else { throw SpaceCatalogError.tabNotFound }
        var ids = split.tabIDs
        ids.swapAt(first, second)
        found.space.splits[found.index] = try Session2Split(id: split.id, tabIDs: ids, layout: split.layout, fractions: split.fractions)
    }

    /// ⌃⌘U: the split dissolves. Its tabs stay ordinary tabs of the same space, and the
    /// active pane's tab stays selected.
    func unsplit(splitID: UUID) throws {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        let activeTab = activePaneTab(of: found.space.splits[found.index], in: found.space)
        found.space.splits.remove(at: found.index)
        found.space.selectedTabID = activeTab
        // A space-level selection change ends the essential override, as after selectTab.
        clearEssentialOverrides(showing: found.space.key)
    }

    /// Keeps the tabs and resets the split to equal fractions in the new layout.
    func setLayout(_ layout: Session2Split.Layout, of splitID: UUID) throws {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        found.space.splits[found.index] = found.space.splits[found.index].withLayout(layout)
    }

    /// A divider drag. `position` is the boundary's coordinate as a fraction of the
    /// split's extent along the divider's axis; panes clamp at `minimumPaneFraction`,
    /// keep their ratios off the divider, and the fractions still sum to 1.
    func resize(splitID: UUID, divider: SplitDivider, to position: Double) throws {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        found.space.splits[found.index] = found.space.splits[found.index].resizing(divider: divider, to: position)
    }

    /// The tab shown in the split's active pane: the space's selected tab when it is a
    /// member, else the first pane. The pane views outline it in the space color.
    func activePane(in splitID: UUID) throws -> UUID {
        guard let found = findSplit(splitID) else { throw SpaceCatalogError.splitNotFound }
        return activePaneTab(of: found.space.splits[found.index], in: found.space)
    }

    private func activePaneTab(of split: Session2Split, in space: SpaceState) -> UUID {
        if let selected = space.selectedTabID, split.tabIDs.contains(selected) {
            return selected
        }
        return split.tabIDs[0]
    }

    /// The space holding a split and the split's index in it, or nil. A tab belongs to at
    /// most one split (mutations keep it so), so the first match is the answer.
    private func findSplit(_ splitID: UUID) -> (space: SpaceState, index: Int)? {
        for profile in profiles {
            for space in profile.allSpaces {
                if let index = space.splits.firstIndex(where: { $0.id == splitID }) {
                    return (space, index)
                }
            }
        }
        for space in privateSpaces.values {
            if let index = space.splits.firstIndex(where: { $0.id == splitID }) {
                return (space, index)
            }
        }
        return nil
    }
}
