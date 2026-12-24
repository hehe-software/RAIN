// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels

/// What the destination allows, given by the app before planning.
public struct ImportTarget: Sendable, Equatable {
    /// How many tabs and tiles the import may add in all (Rain: 256 minus what is open, minus a reserve).
    public var tabAllowance: Int
    /// How many more tiles the destination profile can hold.
    public var tileRoom: Int
    public var existingTileURLs: Set<URL>
    /// Compared case-insensitively.
    public var existingSessionNames: [String]
    /// Spaces a previous import brought in whose sessions still exist.
    public var alreadyImportedSpaceIDs: Set<String>
    /// Spaces the user unchecked in the review.
    public var leftOutSpaceIDs: Set<String>
    /// Unpinned (Today) tabs become tabs within the allowance; otherwise Reading List items.
    public var unpinnedAsTabs: Bool
    /// Whether a session with no tabs is kept (else a space with nothing in it is skipped).
    public var keepsEmptySessions: Bool
    public var splitTabRange: ClosedRange<Int>
    public var nameLimit: Int
    /// A space without a name becomes "<untitledName> 1", "<untitledName> 2"…
    public var untitledName: String
    /// How many folders the import may make in all (Rain: 256 minus the folders it holds).
    /// Nil flattens every folder in place, its tabs in order, as before folders came over.
    public var folderRoom: Int?
    /// How deep folders nest: 1 is folders at the top only. A deeper folder's contents go
    /// into its ancestor at this depth.
    public var folderDepth: Int
    /// Past this many folders in one session, a folder's contents take its place.
    public var foldersPerSession: Int
    public var palette: ImportPalette

    public init(
        tabAllowance: Int,
        tileRoom: Int,
        existingTileURLs: Set<URL> = [],
        existingSessionNames: [String] = [],
        alreadyImportedSpaceIDs: Set<String> = [],
        leftOutSpaceIDs: Set<String> = [],
        unpinnedAsTabs: Bool = false,
        keepsEmptySessions: Bool = true,
        splitTabRange: ClosedRange<Int> = 2...4,
        nameLimit: Int = 60,
        untitledName: String = "Space",
        folderRoom: Int? = nil,
        folderDepth: Int = 3,
        foldersPerSession: Int = 64,
        palette: ImportPalette
    ) {
        self.tabAllowance = tabAllowance
        self.tileRoom = tileRoom
        self.existingTileURLs = existingTileURLs
        self.existingSessionNames = existingSessionNames
        self.alreadyImportedSpaceIDs = alreadyImportedSpaceIDs
        self.leftOutSpaceIDs = leftOutSpaceIDs
        self.unpinnedAsTabs = unpinnedAsTabs
        self.keepsEmptySessions = keepsEmptySessions
        self.splitTabRange = splitTabRange
        self.nameLimit = nameLimit
        self.untitledName = untitledName
        self.folderRoom = folderRoom
        self.folderDepth = folderDepth
        self.foldersPerSession = foldersPerSession
        self.palette = palette
    }
}

/// Exactly what an import will create, with every new identifier chosen up front so the
/// app can record it before writing and undo it exactly.
public struct ImportPlan: Sendable, Equatable {
    public struct Session: Sendable, Equatable {
        public let id: UUID
        public let sourceID: String
        public let name: String
        public let color: String
        public let symbol: String
        /// The source's own emoji, kept for the record.
        public let emoji: String?
        /// In order: the pinned tabs first, then any unpinned ones.
        public let tabs: [Tab]
        public let splits: [Split]
        /// The tabs and folders in that order, each tab of `tabs` once (depth-first, in the
        /// same order) and a split's tabs side by side in one folder. All tabs, at the top,
        /// when the session has no folders.
        public let nodes: [Node]

        /// Every folder, depth-first.
        public var folders: [Folder] {
            func walk(_ nodes: [Node]) -> [Folder] {
                nodes.flatMap { node -> [Folder] in
                    guard case let .folder(folder) = node else { return [] }
                    return [folder] + walk(folder.children)
                }
            }
            return walk(nodes)
        }
    }

    /// A folder the import makes: tabs (by id) and folders, in order.
    public struct Folder: Sendable, Equatable {
        public let id: UUID
        public let sourceID: String
        public let title: String
        public let isFolded: Bool
        /// The folders above it and its own title, outermost first, for the record.
        public let path: [String]
        public let children: [Node]
    }

    public indirect enum Node: Sendable, Equatable {
        case tab(UUID)
        case folder(Folder)
    }

    public struct Tab: Sendable, Equatable {
        public let id: UUID
        public let sourceID: String
        public let url: URL
        public let title: String?
        /// The folders it sat in at the source, outermost first. Empty when it wasn't in one.
        public let folderPath: [String]
        public let wasPinned: Bool
    }

    public struct Split: Sendable, Equatable {
        public let id: UUID
        public let tabIDs: [UUID]
        public let sideBySide: Bool
    }

    public struct Tile: Sendable, Equatable {
        public let id: UUID
        public let sourceID: String
        public let url: URL
        public let title: String?
    }

    public let sessions: [Session]
    public let tiles: [Tile]
    /// Tabs that go to the Reading List instead: unpinned ones by choice, and whatever
    /// didn't fit.
    public let readingList: [ImportedTab]
    /// Bookmarks, Reading List and history read from the source, passed on unchanged.
    public let library: ImportBatch?
    public let notes: [ImportNote]

    /// Tabs and tiles together: what the import takes from the allowance.
    public var addedCount: Int { sessions.reduce(tiles.count) { $0 + $1.tabs.count } }
}

/// Maps one source profile onto a destination, deterministically. Pure: reads nothing,
/// writes nothing.
public enum ImportPlanner {
    public static func plan(
        _ profile: ImportedProfile,
        readerNotes: [ImportNote] = [],
        target: ImportTarget,
        makeID: () -> UUID = UUID.init
    ) -> ImportPlan {
        var notes = Notes()
        for note in readerNotes { notes.add(note.kind, detail: note.detail, count: note.count) }
        var allowance = max(0, target.tabAllowance)
        var readingList: [ImportedTab] = []

        // 1. Favorites become tiles, first.
        var tiles: [ImportPlan.Tile] = []
        var tiled = target.existingTileURLs
        for favorite in profile.favorites {
            if tiled.contains(favorite.url) {
                notes.add(.favoriteAlreadyTiled)
            } else if tiles.count < target.tileRoom, allowance > 0 {
                tiles.append(.init(id: makeID(), sourceID: favorite.id, url: favorite.url, title: favorite.customTitle ?? favorite.title))
                tiled.insert(favorite.url)
                allowance -= 1
            } else {
                notes.add(.favoriteOverTileLimit)
                notes.add(.movedToReadingList, detail: "favorites")
                readingList.append(favorite)
            }
        }

        // 2. Which spaces come.
        var chosen: [ImportedSpace] = []
        for space in profile.spaces {
            if target.leftOutSpaceIDs.contains(space.id) {
                notes.add(.spaceLeftOut)
            } else if target.alreadyImportedSpaceIDs.contains(space.id) {
                notes.add(.spaceAlreadyImported)
            } else {
                chosen.append(space)
            }
        }

        // 3. Pinned tabs of every space, then unpinned ones, within the allowance. Folders
        //    come within the destination's room, depth and count; past those, and on the way
        //    to the Reading List, a folder's contents take its place.
        var entries: [[Placed]] = Array(repeating: [], count: chosen.count)
        var folders = FolderBudget(room: target.folderRoom, depth: target.folderDepth, perSession: target.foldersPerSession)
        var sessionFolders = Array(repeating: 0, count: chosen.count)
        for (index, space) in chosen.enumerated() {
            folders.inSession = sessionFolders[index]
            let spacePieces = pieces(space.pinned, path: [], level: 0, folders: &folders, target: target, notes: &notes)
            sessionFolders[index] = folders.inSession
            entries[index] += place(spacePieces, pinned: true, allowance: &allowance, readingList: &readingList, notes: &notes)
        }
        for (index, space) in chosen.enumerated() where !space.unpinned.isEmpty {
            if target.unpinnedAsTabs {
                folders.inSession = sessionFolders[index]
                let spacePieces = pieces(space.unpinned, path: [], level: 0, folders: &folders, target: target, notes: &notes)
                sessionFolders[index] = folders.inSession
                entries[index] += place(spacePieces, pinned: false, allowance: &allowance, readingList: &readingList, notes: &notes)
            } else {
                let tabs = units(space.unpinned, path: [], target: target, notes: &notes).flatMap(\.tabs).map(\.tab)
                readingList.append(contentsOf: tabs)
                notes.add(.movedToReadingList, detail: "unpinned", count: tabs.count)
            }
        }

        // 4. Sessions: names, colours, symbols, splits.
        var taken = Set(target.existingSessionNames.map { $0.lowercased() })
        var sessions: [ImportPlan.Session] = []
        var unnamed = 0
        var cycled = 0
        for (index, space) in chosen.enumerated() {
            let spaceEntries = entries[index]
            if spaceEntries.isEmpty && !target.keepsEmptySessions {
                notes.add(.emptySpaceSkipped)
                continue
            }
            var tabs: [ImportPlan.Tab] = []
            var splits: [ImportPlan.Split] = []
            // Identifiers in reading order: a folder's before what it holds.
            func emit(_ placed: [Placed]) -> [ImportPlan.Node] {
                var nodes: [ImportPlan.Node] = []
                for item in placed {
                    switch item {
                    case let .entry(entry):
                        let ids = entry.tabs.map { _ in makeID() }
                        for (tab, id) in zip(entry.tabs, ids) {
                            tabs.append(.init(id: id, sourceID: tab.tab.id, url: tab.tab.url, title: tab.tab.title, folderPath: tab.path, wasPinned: entry.pinned))
                        }
                        if let sideBySide = entry.split {
                            splits.append(.init(id: makeID(), tabIDs: ids, sideBySide: sideBySide))
                        }
                        nodes += ids.map { .tab($0) }
                    case let .folder(head, children):
                        let id = makeID()
                        nodes.append(.folder(.init(id: id, sourceID: head.id, title: head.title, isFolded: head.isFolded,
                                                   path: head.path, children: emit(children))))
                    }
                }
                return nodes
            }
            let nodes = emit(spaceEntries)

            var base = space.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty {
                unnamed += 1
                base = "\(target.untitledName) \(unnamed)"
            }
            let suffixRoom = 14
            base = String(base.prefix(max(1, target.nameLimit - suffixRoom)))
            var name = base
            var attempt = 1
            while taken.contains(name.lowercased()) {
                name = attempt == 1 ? "\(base) (imported)" : "\(base) (imported \(attempt))"
                attempt += 1
            }
            if name != space.name { notes.add(.renamedSession, detail: name) }
            taken.insert(name.lowercased())

            let color: String
            if let source = space.color, let mapped = ImportAppearance.color(source, in: target.palette) {
                color = mapped
            } else {
                color = ImportAppearance.cycledColor(cycled, in: target.palette) ?? ""
                cycled += 1
                notes.add(.colorAssigned)
            }
            let symbol = ImportAppearance.symbol(emoji: space.emoji, iconName: space.iconName, name: base, in: target.palette)
            if space.emoji != nil || space.iconName != nil { notes.add(.symbolMapped) }

            sessions.append(.init(id: makeID(), sourceID: space.id, name: name, color: color, symbol: symbol, emoji: space.emoji,
                                  tabs: tabs, splits: splits, nodes: nodes))
        }

        return ImportPlan(sessions: sessions, tiles: tiles, readingList: readingList, library: profile.library, notes: notes.list)
    }

    // MARK: - Units

    struct PathTab {
        let tab: ImportedTab
        let path: [String]
    }

    /// A tab or a whole split: what goes in, or out, as one.
    struct Unit {
        let tabs: [PathTab]
        /// Side by side (true) or stacked (false) when the unit is a split.
        let split: Bool?
    }

    struct Entry {
        let tabs: [PathTab]
        let split: Bool?
        let pinned: Bool
    }

    /// A folder that comes over: its source id, title, folded state and path.
    struct FolderHead {
        let id: String
        let title: String
        let isFolded: Bool
        let path: [String]
    }

    /// Units and the folders that hold them, in the source's order.
    indirect enum Piece {
        case unit(Unit)
        case folder(FolderHead, [Piece])
    }

    /// Placed within the allowance: what the session gets.
    indirect enum Placed {
        case entry(Entry)
        case folder(FolderHead, [Placed])
    }

    /// How many folders may still come: in all, and in the session being planned.
    struct FolderBudget {
        /// Nil: no folders at all, every one flattened.
        var room: Int?
        let depth: Int
        let perSession: Int
        var inSession = 0

        /// Takes one for a folder at `level` (1 at the top), if it fits.
        mutating func take(level: Int) -> Bool {
            guard let left = room, left > 0, level <= depth, inSession < perSession else { return false }
            room = left - 1
            inSession += 1
            return true
        }
    }

    /// The source's tree as units and folders. A folder past the budget is flattened in place
    /// (counted), its contents at its level.
    static func pieces(_ nodes: [ImportedNode], path: [String], level: Int, folders: inout FolderBudget, target: ImportTarget, notes: inout Notes) -> [Piece] {
        var out: [Piece] = []
        for node in nodes {
            guard case let .folder(folder) = node else {
                out += units([node], path: path, target: target, notes: &notes).map { .unit($0) }
                continue
            }
            let inner = path + [folder.title]
            if folders.take(level: level + 1) {
                let head = FolderHead(id: folder.id, title: folder.title, isFolded: folder.isFolded, path: inner)
                out.append(.folder(head, pieces(folder.children, path: inner, level: level + 1, folders: &folders, target: target, notes: &notes)))
            } else {
                notes.add(.folderFlattened)
                out += pieces(folder.children, path: inner, level: level, folders: &folders, target: target, notes: &notes)
            }
        }
        return out
    }

    /// Flattens folders in place (counting them) and fits splits to the range Rain takes.
    static func units(_ nodes: [ImportedNode], path: [String], target: ImportTarget, notes: inout Notes) -> [Unit] {
        var out: [Unit] = []
        for node in nodes {
            switch node {
            case .tab(let tab):
                if tab.customTitle != nil { notes.add(.customTitleDropped) }
                out.append(Unit(tabs: [PathTab(tab: tab, path: path)], split: nil))
            case .folder(let folder):
                notes.add(.folderFlattened)
                out.append(contentsOf: units(folder.children, path: path + [folder.title], target: target, notes: &notes))
            case .split(let split):
                for tab in split.tabs where tab.customTitle != nil { notes.add(.customTitleDropped) }
                let tabs = split.tabs.map { PathTab(tab: $0, path: path) }
                let upper = target.splitTabRange.upperBound
                if tabs.count < target.splitTabRange.lowerBound {
                    out.append(contentsOf: tabs.map { Unit(tabs: [$0], split: nil) })
                } else if tabs.count > upper {
                    notes.add(.splitTrimmed)
                    out.append(Unit(tabs: Array(tabs.prefix(upper)), split: split.sideBySide ?? true))
                    out.append(contentsOf: tabs.dropFirst(upper).map { Unit(tabs: [$0], split: nil) })
                } else {
                    out.append(Unit(tabs: tabs, split: split.sideBySide ?? true))
                }
            }
        }
        return out
    }

    /// Each unit within the allowance, in order; what doesn't fit goes to the Reading List.
    /// A folder comes even when nothing in it fits.
    static func place(_ pieces: [Piece], pinned: Bool, allowance: inout Int, readingList: inout [ImportedTab], notes: inout Notes) -> [Placed] {
        var out: [Placed] = []
        for piece in pieces {
            switch piece {
            case let .folder(head, children):
                out.append(.folder(head, place(children, pinned: pinned, allowance: &allowance, readingList: &readingList, notes: &notes)))
            case let .unit(unit) where unit.tabs.count <= allowance:
                out.append(.entry(Entry(tabs: unit.tabs, split: unit.split, pinned: pinned)))
                allowance -= unit.tabs.count
            case let .unit(unit):
                if unit.split != nil { notes.add(.splitDropped) }
                readingList.append(contentsOf: unit.tabs.map(\.tab))
                notes.add(.movedToReadingList, detail: "overflow", count: unit.tabs.count)
            }
        }
        return out
    }
}
