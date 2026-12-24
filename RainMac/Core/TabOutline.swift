// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The placement rules (three levels, a subtree that may not go inside itself or past the
// depth, a folder removed by moving what it held up into its place, and the tab you are on
// kept in sight under a folded folder) are adapted from Search's `PinTree`
// (`Sources/Search/PinFolders.swift`, revision a504a1d): Search's licence follows.
//
// MIT License
//
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation

/// A folder in a session's tab list (mac-sidebar-folders F2).
struct TabFolder: Equatable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var isFolded: Bool
}

/// One item of a session's tab list: a tab, or a folder and what it holds, in order.
indirect enum OutlineNode: Equatable, Sendable {
    case tab(UUID)
    case folder(TabFolder, [OutlineNode])
}

enum TabOutlineError: Error, Equatable {
    case folderNotFound, folderTooDeep, tooManyFolders, tabNotFound
}

/// How a session's tabs sit in folders (mac-sidebar-folders F1–F3). Pure: the catalog keeps
/// it in step with the flat tab list, which stays in the outline's depth-first order.
struct TabOutline: Equatable, Sendable {
    /// A folder, in a folder, in a folder: no deeper.
    static let maxDepth = 3
    static let maxFolders = 64
    /// Every session's folders together (F2). Import From Browser keeps to it.
    static let maxFoldersInAll = 256
    static let maxTitleLength = 80
    static let defaultTitle = "New Folder"

    private(set) var nodes: [OutlineNode] = []

    init(nodes: [OutlineNode] = []) { self.nodes = nodes }

    /// Where something goes: at the top, or inside a folder; at an index of that level's
    /// items, or at the end (nil).
    enum Place: Equatable {
        case top(Int?)
        case inside(UUID, Int?)
    }

    /// One line of the sidebar: a folder's heading, or a tab, with how far in it is set.
    enum Line: Equatable {
        case folder(TabFolder, depth: Int, count: Int)
        case tab(UUID, depth: Int)
    }

    var hasFolders: Bool { !folders.isEmpty }

    /// Every tab, depth-first, each once: the order of the flat tab list.
    var tabIDs: [UUID] {
        var out: [UUID] = []
        func walk(_ nodes: [OutlineNode]) {
            for node in nodes {
                switch node {
                case let .tab(id): out.append(id)
                case let .folder(_, children): walk(children)
                }
            }
        }
        walk(nodes)
        return out
    }

    /// Every folder, depth-first.
    var folders: [TabFolder] {
        var out: [TabFolder] = []
        func walk(_ nodes: [OutlineNode]) {
            for case let .folder(folder, children) in nodes {
                out.append(folder)
                walk(children)
            }
        }
        walk(nodes)
        return out
    }

    func folder(_ id: UUID) -> TabFolder? { folders.first { $0.id == id } }

    /// The folder holding a tab, or nil at the top.
    func parent(ofTab id: UUID) -> UUID? { locate(.tab(id))?.parent }

    /// Where a tab is now, as a place a folder made from it would take.
    func place(ofTab id: UUID) -> Place? {
        guard let found = locate(.tab(id)) else { return nil }
        return found.parent.map { .inside($0, found.index) } ?? .top(found.index)
    }

    /// The folder and the folders around it, outermost first.
    func path(to id: UUID) -> [TabFolder] {
        var chain: [TabFolder] = []
        func walk(_ nodes: [OutlineNode], _ above: [TabFolder]) -> Bool {
            for case let .folder(folder, children) in nodes {
                if folder.id == id { chain = above + [folder]; return true }
                if walk(children, above + [folder]) { return true }
            }
            return false
        }
        _ = walk(nodes, [])
        return chain
    }

    /// 1 for a folder at the top.
    func depth(of id: UUID) -> Int { path(to: id).count }

    /// The levels a folder and the folders in it take: 1 for one holding no folder.
    func height(of id: UUID) -> Int {
        guard let children = children(of: id) else { return 0 }
        func measure(_ nodes: [OutlineNode]) -> Int {
            nodes.reduce(0) { best, node in
                guard case let .folder(_, inner) = node else { return best }
                return max(best, 1 + measure(inner))
            }
        }
        return 1 + measure(children)
    }

    /// Every tab inside a folder, at any depth.
    func tabs(in id: UUID) -> [UUID] {
        guard let children = children(of: id) else { return [] }
        return TabOutline(nodes: children).tabIDs
    }

    /// Whether a new folder may be made at `place`.
    func canMake(at place: Place) -> Bool {
        guard folders.count < Self.maxFolders else { return false }
        guard case let .inside(parent, _) = place else { return true }
        return folder(parent) != nil && depth(of: parent) < Self.maxDepth
    }

    /// Whether a folder may go to `place`: never inside itself, never past the depth.
    func canMove(folder id: UUID, to place: Place) -> Bool {
        guard folder(id) != nil else { return false }
        guard case let .inside(parent, _) = place else { return true }
        if parent == id || path(to: parent).contains(where: { $0.id == id }) { return false }
        return folder(parent) != nil && depth(of: parent) + height(of: id) <= Self.maxDepth
    }

    // MARK: Edits

    /// A new folder at `place`, holding `tabs` (each moved there with its split partners,
    /// in their order). Its title is trimmed and cut; empty means "New Folder".
    @discardableResult
    mutating func makeFolder(title: String?, at place: Place, holding tabs: [UUID] = [], groups: [[UUID]] = []) throws -> TabFolder {
        guard canMake(at: place) else {
            if folders.count >= Self.maxFolders { throw TabOutlineError.tooManyFolders }
            if case let .inside(parent, _) = place, folder(parent) == nil { throw TabOutlineError.folderNotFound }
            throw TabOutlineError.folderTooDeep
        }
        let made = TabFolder(id: UUID(), title: Self.title(title), isFolded: false)
        var members: [UUID] = []
        for id in tabs {
            for member in Self.group(of: id, in: groups) where !members.contains(member) { members.append(member) }
        }
        guard members.allSatisfy({ locate(.tab($0)) != nil }) else { throw TabOutlineError.tabNotFound }
        // Members before the place, at its level, leave gaps: the folder takes the place they
        // leave, not one row later.
        let (parent, index) = Self.split(place)
        let before = index.map { at in members.filter { member in
            guard let found = locate(.tab(member)) else { return false }
            return found.parent == parent && found.index < at
        }.count } ?? 0
        for id in members { _ = remove(.tab(id)) }
        let adjusted: Place = parent.map { .inside($0, index.map { $0 - before }) } ?? .top(index.map { $0 - before })
        insert(.folder(made, members.map { .tab($0) }), at: adjusted)
        return made
    }

    mutating func rename(_ id: UUID, to title: String) throws {
        guard update(id, { $0.title = Self.title(title) }) else { throw TabOutlineError.folderNotFound }
    }

    mutating func setFolded(_ id: UUID, _ folded: Bool) throws {
        guard update(id, { $0.isFolded = folded }) else { throw TabOutlineError.folderNotFound }
    }

    /// Moves a tab, with its split partners, to `place`.
    mutating func moveTab(_ id: UUID, to place: Place, groups: [[UUID]] = []) throws {
        if case let .inside(parent, _) = place, folder(parent) == nil { throw TabOutlineError.folderNotFound }
        let members = Self.group(of: id, in: groups)
        guard members.allSatisfy({ locate(.tab($0)) != nil }) else { throw TabOutlineError.tabNotFound }
        for member in members { _ = remove(.tab(member)) }
        for (offset, member) in members.enumerated() { insert(.tab(member), at: Self.offset(place, by: offset)) }
    }

    /// Puts a closed tab back where it was (`mac-tab-selection` D6): at `place`, or at the top
    /// level where its folder is gone. A tab the outline already names stays where it is.
    mutating func restoreTab(_ id: UUID, at place: Place) {
        guard locate(.tab(id)) == nil else { return }
        if case let .inside(parent, index) = place, folder(parent) == nil {
            insert(.tab(id), at: .top(index))
            return
        }
        insert(.tab(id), at: place)
    }

    mutating func moveFolder(_ id: UUID, to place: Place) throws {
        guard folder(id) != nil else { throw TabOutlineError.folderNotFound }
        guard canMove(folder: id, to: place) else { throw TabOutlineError.folderTooDeep }
        guard let node = remove(.folder(TabFolder(id: id, title: "", isFolded: false), [])) else { throw TabOutlineError.folderNotFound }
        insert(node, at: place)
    }

    /// Takes a folder away: what it held, tabs and folders, takes its place, in order.
    /// Returns the tabs it held, at any depth.
    @discardableResult
    mutating func deleteFolder(_ id: UUID) throws -> [UUID] {
        guard let children = children(of: id) else { throw TabOutlineError.folderNotFound }
        let held = TabOutline(nodes: children).tabIDs
        func splice(_ nodes: [OutlineNode]) -> [OutlineNode] {
            nodes.flatMap { node -> [OutlineNode] in
                guard case let .folder(folder, inner) = node else { return [node] }
                if folder.id == id { return inner }
                return [.folder(folder, splice(inner))]
            }
        }
        nodes = splice(nodes)
        return held
    }

    /// Takes a folder away with everything in it, and returns the tabs it held, for Delete
    /// Folder and Close Tabs: no emptied subfolders are left behind.
    @discardableResult
    mutating func removeSubtree(_ id: UUID) throws -> [UUID] {
        let held = tabs(in: id)
        guard remove(.folder(TabFolder(id: id, title: "", isFolded: false), [])) != nil else { throw TabOutlineError.folderNotFound }
        return held
    }

    // MARK: Keeping in step

    /// Brings the outline in step with the session's flat tab list and splits, so that every
    /// tab is in it exactly once and nothing else is:
    /// - a tab that is gone, or named twice after its first place, is dropped;
    /// - a tab it doesn't name is loose, after the top-level row of its flat predecessor;
    /// - split partners join the first member's folder, after it, in order;
    /// - folders deeper than three levels, or past the count, give their contents to the
    ///   folder above; titles are trimmed and cut.
    mutating func reconcile(with flat: [UUID], splits: [[UUID]]) {
        let present = Set(flat)
        var seen = Set<UUID>()
        var folderCount = 0
        func clean(_ nodes: [OutlineNode], depth: Int) -> [OutlineNode] {
            nodes.flatMap { node -> [OutlineNode] in
                switch node {
                case let .tab(id):
                    guard present.contains(id), seen.insert(id).inserted else { return [] }
                    return [node]
                case let .folder(folder, children):
                    guard depth < Self.maxDepth, folderCount < Self.maxFolders else {
                        return clean(children, depth: depth)
                    }
                    folderCount += 1
                    var kept = folder
                    kept.title = Self.title(folder.title)
                    return [.folder(kept, clean(children, depth: depth + 1))]
                }
            }
        }
        var seenFolders = Set<UUID>()
        func dedupeFolders(_ nodes: [OutlineNode]) -> [OutlineNode] {
            nodes.flatMap { node -> [OutlineNode] in
                guard case let .folder(folder, children) = node else { return [node] }
                guard seenFolders.insert(folder.id).inserted else { return dedupeFolders(children) }
                return [.folder(folder, dedupeFolders(children))]
            }
        }
        nodes = clean(dedupeFolders(nodes), depth: 0)
        // Tabs the outline doesn't name: loose, after their flat predecessor's top-level row.
        for (index, id) in flat.enumerated() where !seen.contains(id) {
            seen.insert(id)
            let topIndex: Int
            if index > 0, let at = topLevelIndex(containing: flat[index - 1]) {
                topIndex = at + 1
            } else {
                topIndex = 0
            }
            nodes.insert(.tab(id), at: min(topIndex, nodes.count))
        }
        // Split partners share the first member's place.
        for members in splits where members.count > 1 {
            guard let first = members.first, let home = locate(.tab(first)) else { continue }
            let partners = members.dropFirst().filter { member in locate(.tab(member))?.parent != home.parent }
            guard !partners.isEmpty else { continue }
            for member in partners { _ = remove(.tab(member)) }
            guard let anchor = locate(.tab(first)) else { continue }
            for (offset, member) in partners.enumerated() {
                let place: Place = anchor.parent.map { .inside($0, anchor.index + 1 + offset) } ?? .top(anchor.index + 1 + offset)
                insert(.tab(member), at: place)
            }
        }
    }

    /// The sidebar's lines: each folder's heading, then what it holds unless folded. A tab
    /// in `showing` (the selected tab and its split partners) inside a folded folder shows
    /// under the outermost folded heading, one level in.
    func lines(showing: Set<UUID> = []) -> [Line] {
        var out: [Line] = []
        func walk(_ nodes: [OutlineNode], depth: Int, foldedAt: Int?) {
            for node in nodes {
                switch node {
                case let .tab(id):
                    if let foldedAt {
                        if showing.contains(id) { out.append(.tab(id, depth: foldedAt + 1)) }
                    } else {
                        out.append(.tab(id, depth: depth))
                    }
                case let .folder(folder, children):
                    if foldedAt == nil {
                        out.append(.folder(folder, depth: depth, count: TabOutline(nodes: children).tabIDs.count))
                    }
                    walk(children, depth: depth + 1, foldedAt: foldedAt ?? (folder.isFolded ? depth : nil))
                }
            }
        }
        walk(nodes, depth: 0, foldedAt: nil)
        return out
    }

    // MARK: Helpers

    static func title(_ text: String?) -> String {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return trimmed.isEmpty ? defaultTitle : String(trimmed.prefix(maxTitleLength))
    }

    private static func split(_ place: Place) -> (parent: UUID?, index: Int?) {
        switch place {
        case let .top(index): (nil, index)
        case let .inside(parent, index): (parent, index)
        }
    }

    private static func group(of id: UUID, in groups: [[UUID]]) -> [UUID] {
        groups.first { $0.contains(id) } ?? [id]
    }

    private static func offset(_ place: Place, by amount: Int) -> Place {
        switch place {
        case let .top(index): .top(index.map { $0 + amount })
        case let .inside(parent, index): .inside(parent, index.map { $0 + amount })
        }
    }

    private func children(of id: UUID) -> [OutlineNode]? {
        func walk(_ nodes: [OutlineNode]) -> [OutlineNode]? {
            for case let .folder(folder, children) in nodes {
                if folder.id == id { return children }
                if let found = walk(children) { return found }
            }
            return nil
        }
        return walk(nodes)
    }

    /// Where a tab or folder is: its folder (nil at the top) and its index there.
    private func locate(_ target: OutlineNode) -> (parent: UUID?, index: Int)? {
        func matches(_ node: OutlineNode) -> Bool {
            switch (node, target) {
            case let (.tab(a), .tab(b)): a == b
            case let (.folder(a, _), .folder(b, _)): a.id == b.id
            default: false
            }
        }
        func walk(_ nodes: [OutlineNode], _ parent: UUID?) -> (UUID?, Int)? {
            for (index, node) in nodes.enumerated() {
                if matches(node) { return (parent, index) }
                if case let .folder(folder, children) = node, let found = walk(children, folder.id) { return found }
            }
            return nil
        }
        return walk(nodes, nil)
    }

    private func topLevelIndex(containing tab: UUID) -> Int? {
        nodes.firstIndex { node in
            switch node {
            case let .tab(id): id == tab
            case let .folder(_, children): TabOutline(nodes: children).tabIDs.contains(tab)
            }
        }
    }

    /// Removes a tab or folder (matched by id) and returns it.
    private mutating func remove(_ target: OutlineNode) -> OutlineNode? {
        var removed: OutlineNode?
        func matches(_ node: OutlineNode) -> Bool {
            switch (node, target) {
            case let (.tab(a), .tab(b)): a == b
            case let (.folder(a, _), .folder(b, _)): a.id == b.id
            default: false
            }
        }
        func walk(_ nodes: [OutlineNode]) -> [OutlineNode] {
            var out: [OutlineNode] = []
            for node in nodes {
                if removed == nil, matches(node) { removed = node; continue }
                if case let .folder(folder, children) = node { out.append(.folder(folder, walk(children))) } else { out.append(node) }
            }
            return out
        }
        nodes = walk(nodes)
        return removed
    }

    private mutating func insert(_ node: OutlineNode, at place: Place) {
        switch place {
        case let .top(index):
            nodes.insert(node, at: min(max(index ?? nodes.count, 0), nodes.count))
        case let .inside(parent, index):
            func walk(_ nodes: [OutlineNode]) -> [OutlineNode] {
                nodes.map { current in
                    guard case let .folder(folder, children) = current else { return current }
                    if folder.id == parent {
                        var inner = children
                        inner.insert(node, at: min(max(index ?? inner.count, 0), inner.count))
                        return .folder(folder, inner)
                    }
                    return .folder(folder, walk(children))
                }
            }
            nodes = walk(nodes)
        }
    }

    /// Folds or opens every folder.
    mutating func setAllFolded(_ folded: Bool) {
        for folder in folders { _ = update(folder.id) { $0.isFolded = folded } }
    }

    private mutating func update(_ id: UUID, _ change: (inout TabFolder) -> Void) -> Bool {
        var found = false
        func walk(_ nodes: [OutlineNode]) -> [OutlineNode] {
            nodes.map { node in
                guard case let .folder(folder, children) = node else { return node }
                var current = folder
                if current.id == id { change(&current); found = true }
                return .folder(current, walk(children))
            }
        }
        nodes = walk(nodes)
        return found
    }
}

// MARK: - Drag (mac-sidebar-folders F9)

/// Where a tab or folder dragged in the sidebar lands, and the move itself. The rules follow
/// Search's `PinTree.place` and `folderPlace`, extended to Rain's outline, where folders and
/// tabs mix at every level.
extension TabOutline {
    /// A tab or a folder in the outline.
    enum Ref: Hashable, Sendable {
        case tab(UUID)
        case folder(UUID)
    }

    /// Where a dragged tab or folder goes: beside a row, in that row's folder; inside a
    /// folder, first or last; or first or last at the top.
    enum Spot: Equatable, Sendable {
        case before(Ref)
        case after(Ref)
        case into(UUID, first: Bool)
        case top(last: Bool)
    }

    /// What the sidebar shows for a spot: a mark between rows at a level, or a lit heading.
    enum DropMark: Equatable {
        case gap(y: Double, depth: Int)
        case heading(UUID)
    }

    struct Drop: Equatable {
        let spot: Spot
        let mark: DropMark
    }

    /// A line as the sidebar drew it, top to bottom, where y grows downward.
    struct DrawnLine: Equatable {
        let line: Line
        let minY: Double
        let maxY: Double
    }

    /// Where `item` lands with the pointer at `y`, at indent level `level` (from its x),
    /// over `lines` as drawn. Nil over the item itself, inside a dragged folder, or where a
    /// folder would go too deep: nothing moves there. `others` are picked tabs dragged with
    /// it (slice 4): their lines count as the dragged item's.
    func drop(carrying item: Ref, with others: Set<UUID> = [], y: Double, level: Int, lines: [DrawnLine], groups: [[UUID]] = [],
              entering: Bool = false) -> Drop? {
        let blocks = blocks(lines, groups: groups)
        func covers(_ item: Ref, _ block: Block) -> Bool {
            if self.covers(item, block) { return true }
            switch block.kind {
            case let .tabs(ids), let .visiting(ids, _): return ids.contains(where: others.contains)
            case .folder: return false
            }
        }
        // The mark sits midway between two lines, so it doesn't jump crossing the gap.
        func above(_ index: Int) -> Double { index > 0 ? (blocks[index - 1].maxY + blocks[index].minY) / 2 : blocks[index].minY }
        func below(_ index: Int) -> Double { index + 1 < blocks.count ? (blocks[index].maxY + blocks[index + 1].minY) / 2 : blocks[index].maxY }
        let candidate: Drop
        if let first = blocks.first, y < first.minY {
            candidate = Drop(spot: .top(last: false), mark: .gap(y: above(0), depth: 0))
        } else if let index = blocks.firstIndex(where: { y <= $0.maxY }) {
            // Between two lines, the line below takes the pointer.
            let hit = blocks[index]
            // The next line that stays where it is: the dragged rows don't count.
            let next = blocks.indices.dropFirst(index + 1).first { !covers(item, blocks[$0]) }
            let nextDepth = next.map { blocks[$0].depth } ?? 0
            // At a folder's last line, the pointer's level picks how far out it goes.
            let out = min(max(level, nextDepth), hit.depth)
            let height = max(hit.maxY - hit.minY, 1)
            let lower = y >= hit.minY + height / 2
            if covers(item, hit) {
                // Over itself, only moving left at a folder's last line moves it: out, after
                // the folder at that level. Anywhere else over itself, nothing moves.
                guard hit.first == item || hit.kind.holds(item), lower, out < hit.depth,
                      let outer = ancestor(of: hit.first, atDepth: out) else { return nil }
                let lastCovered = (next ?? blocks.count) - 1
                candidate = Drop(spot: .after(.folder(outer)), mark: .gap(y: below(lastCovered), depth: out))
            } else {
                switch hit.kind {
                case .tabs:
                    if !lower {
                        candidate = Drop(spot: .before(hit.first), mark: .gap(y: above(index), depth: hit.depth))
                    } else if out < hit.depth, let outer = ancestor(of: hit.first, atDepth: out) {
                        candidate = Drop(spot: .after(.folder(outer)), mark: .gap(y: below(index), depth: out))
                    } else {
                        candidate = Drop(spot: .after(hit.last), mark: .gap(y: below(index), depth: hit.depth))
                    }
                case let .visiting(_, heading):
                    // The selected tab shown under a folded heading reads as that heading.
                    if out < hit.depth, let outer = ancestor(of: .folder(heading), atDepth: out) {
                        candidate = Drop(spot: .after(.folder(outer)), mark: .gap(y: below(index), depth: out))
                    } else {
                        candidate = Drop(spot: .into(heading, first: false), mark: .heading(heading))
                    }
                case let .folder(folder, open):
                    if y < hit.minY + height / 3 {
                        candidate = Drop(spot: .before(.folder(folder.id)), mark: .gap(y: above(index), depth: hit.depth))
                    } else if open {
                        candidate = Drop(spot: .into(folder.id, first: true), mark: .gap(y: below(index), depth: hit.depth + 1))
                    } else if out < hit.depth, let outer = ancestor(of: .folder(folder.id), atDepth: out) {
                        candidate = Drop(spot: .after(.folder(outer)), mark: .gap(y: below(index), depth: out))
                    } else {
                        candidate = Drop(spot: .into(folder.id, first: false), mark: .heading(folder.id))
                    }
                }
            }
        } else {
            candidate = Drop(spot: .top(last: true), mark: .gap(y: blocks.last?.maxY ?? 0, depth: 0))
        }
        return accepts(item, at: candidate.spot, entering: entering) ? candidate : nil
    }

    /// Whether `item` may go to `spot`: the row beside it and the folder must exist, and a
    /// folder never goes inside itself or past three levels. An `entering` tab isn't in the
    /// outline yet (a pinned row let go among the tabs, mac-session-pins D6).
    func accepts(_ item: Ref, at spot: Spot, entering: Bool = false) -> Bool {
        let parent: UUID?
        switch spot {
        case let .before(anchor), let .after(anchor):
            guard let found = locate(Self.node(anchor)) else { return false }
            parent = found.parent
        case let .into(id, _):
            guard folder(id) != nil else { return false }
            parent = id
        case .top:
            parent = nil
        }
        switch item {
        case let .tab(id):
            return entering || locate(.tab(id)) != nil
        case let .folder(id):
            return canMove(folder: id, to: parent.map { .inside($0, nil) } ?? .top(nil))
        }
    }

    /// Moves a tab (with its split partners) or a folder (with all it holds) to `spot`.
    /// Beside itself or a partner, nothing changes.
    mutating func move(_ item: Ref, to spot: Spot, groups: [[UUID]] = []) throws {
        let moving: [Ref]
        switch item {
        case let .tab(id): moving = Self.group(of: id, in: groups).map { .tab($0) }
        case .folder: moving = [item]
        }
        guard moving.allSatisfy({ locate(Self.node($0)) != nil }) else {
            if case .tab = item { throw TabOutlineError.tabNotFound }
            throw TabOutlineError.folderNotFound
        }
        switch spot {
        case let .before(anchor), let .after(anchor):
            if moving.contains(anchor) { return }
            guard locate(Self.node(anchor)) != nil else {
                if case .tab = anchor { throw TabOutlineError.tabNotFound }
                throw TabOutlineError.folderNotFound
            }
        case let .into(id, _):
            guard folder(id) != nil else { throw TabOutlineError.folderNotFound }
        case .top:
            break
        }
        guard accepts(item, at: spot) else { throw TabOutlineError.folderTooDeep }
        let removed = moving.compactMap { remove(Self.node($0)) }
        let place: Place
        switch spot {
        case let .before(anchor), let .after(anchor):
            guard let found = locate(Self.node(anchor)) else { throw TabOutlineError.folderNotFound }
            var index = found.index
            if case .after = spot { index += 1 }
            place = found.parent.map { .inside($0, index) } ?? .top(index)
        case let .into(id, first):
            place = .inside(id, first ? 0 : nil)
        case let .top(last):
            place = .top(last ? nil : 0)
        }
        for (offset, node) in removed.enumerated() { insert(node, at: Self.offset(place, by: offset)) }
    }

    /// Moves several tabs (each with its split partners) to `spot`, in the order given, one
    /// after another: picked tabs dragged together (slice 4). Beside one of them, nothing moves.
    mutating func move(tabs ids: [UUID], to spot: Spot, groups: [[UUID]] = []) throws {
        var units: [[UUID]] = []
        for id in ids where !units.contains(where: { $0.contains(id) }) { units.append(Self.group(of: id, in: groups)) }
        guard let first = units.first else { return }
        switch spot {
        case let .before(.tab(anchor)), let .after(.tab(anchor)):
            if units.contains(where: { $0.contains(anchor) }) { return }
        default:
            break
        }
        // On a copy, so a refusal part way leaves the outline as it was.
        var moved = self
        try moved.move(.tab(first[0]), to: spot, groups: groups)
        var previous = first[first.count - 1]
        for unit in units.dropFirst() {
            try moved.move(.tab(unit[0]), to: .after(.tab(previous)), groups: groups)
            previous = unit[unit.count - 1]
        }
        self = moved
    }

    // MARK: Drag helpers

    private struct Block {
        enum Kind {
            case tabs([UUID])
            /// Open: unfolded, with a line of its own below the heading.
            case folder(TabFolder, open: Bool)
            /// The selected tab (and its split partners) shown under the folded `heading`.
            case visiting([UUID], heading: UUID)

            func holds(_ item: Ref) -> Bool {
                switch (self, item) {
                case let (.tabs(ids), .tab(id)), let (.visiting(ids, _), .tab(id)): ids.contains(id)
                default: false
                }
            }
        }

        var kind: Kind
        var depth: Int
        var minY: Double
        var maxY: Double

        var first: Ref {
            switch kind {
            case let .tabs(ids), let .visiting(ids, _): .tab(ids[0])
            case let .folder(folder, _): .folder(folder.id)
            }
        }

        var last: Ref {
            switch kind {
            case let .tabs(ids), let .visiting(ids, _): .tab(ids[ids.count - 1])
            case let .folder(folder, _): .folder(folder.id)
            }
        }
    }

    /// The lines as the pointer meets them: split partners as one block, and the selected
    /// tab shown under a folded heading as a block of its own that stands for that heading.
    private func blocks(_ lines: [DrawnLine], groups: [[UUID]]) -> [Block] {
        var out: [Block] = []
        for (index, drawn) in lines.enumerated() {
            switch drawn.line {
            case let .folder(folder, depth, _):
                var nextDepth = -1
                if lines.indices.contains(index + 1) {
                    switch lines[index + 1].line {
                    case let .folder(_, inner, _): nextDepth = inner
                    case let .tab(_, inner): nextDepth = inner
                    }
                }
                let open = !folder.isFolded && nextDepth > depth
                out.append(Block(kind: .folder(folder, open: open), depth: depth, minY: drawn.minY, maxY: drawn.maxY))
            case let .tab(id, depth):
                if let heading = parent(ofTab: id).flatMap({ path(to: $0).first(where: \.isFolded) }) {
                    if var previous = out.last, case let .visiting(ids, shown) = previous.kind, shown == heading.id {
                        previous.kind = .visiting(ids + [id], heading: shown)
                        previous.maxY = max(previous.maxY, drawn.maxY)
                        out[out.count - 1] = previous
                    } else {
                        out.append(Block(kind: .visiting([id], heading: heading.id), depth: depth, minY: drawn.minY, maxY: drawn.maxY))
                    }
                    continue
                }
                if var previous = out.last, case let .tabs(ids) = previous.kind, previous.depth == depth,
                   let group = groups.first(where: { $0.contains(id) }), group.contains(ids[0]) {
                    previous.kind = .tabs(ids + [id])
                    previous.maxY = max(previous.maxY, drawn.maxY)
                    out[out.count - 1] = previous
                    continue
                }
                out.append(Block(kind: .tabs([id]), depth: depth, minY: drawn.minY, maxY: drawn.maxY))
            }
        }
        return out
    }

    /// Whether the block is the dragged item, or inside the dragged folder.
    private func covers(_ item: Ref, _ block: Block) -> Bool {
        switch (item, block.kind) {
        case let (.tab(id), .tabs(ids)), let (.tab(id), .visiting(ids, _)):
            return ids.contains(id)
        case (.tab, .folder):
            return false
        case let (.folder(id), .tabs(ids)), let (.folder(id), .visiting(ids, _)):
            return parent(ofTab: ids[0]).map { path(to: $0).contains { $0.id == id } } ?? false
        case let (.folder(id), .folder(folder, _)):
            return path(to: folder.id).contains { $0.id == id }
        }
    }

    /// The folder at `depth` (0: a top-level folder) around a tab or folder.
    private func ancestor(of ref: Ref, atDepth depth: Int) -> UUID? {
        let chain: [TabFolder]
        switch ref {
        case let .tab(id): chain = parent(ofTab: id).map { path(to: $0) } ?? []
        case let .folder(id): chain = path(to: id)
        }
        return chain.indices.contains(depth) ? chain[depth].id : nil
    }

    private static func node(_ ref: Ref) -> OutlineNode {
        switch ref {
        case let .tab(id): .tab(id)
        case let .folder(id): .folder(TabFolder(id: id, title: "", isFolded: false), [])
        }
    }
}
