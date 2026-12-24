// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB
import OSLog

/// Whether the library may hold more than the free item count.
/// The default seam keeps the free limit. A later purchase can replace it.
protocol PlaylistAllowance: Sendable {
    var allowsUnlimitedItems: Bool { get }
}

struct LimitedPlaylistAllowance: PlaylistAllowance {
    var allowsUnlimitedItems: Bool { false }
}

enum PlaylistAddOutcome: Equatable, Sendable {
    case added(PlaylistItem)
    case duplicate(PlaylistItem)
    /// The free count is full. Nothing was inserted.
    case limitReached
    case rejectedLive
    case invalid
}

enum PlaylistLibraryError: Error, Equatable {
    case defaultFolderProtected
    case folderNotFound(UUID)
    case itemNotFound(UUID)
    case invalidReorder
}

nonisolated struct PlaylistLibrary: Sendable {
    static let freeItemLimit = 10

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "PlaylistLibrary")

    private let store: PlaylistStore
    private let allowance: any PlaylistAllowance

    init(store: PlaylistStore, allowance: any PlaylistAllowance = LimitedPlaylistAllowance()) {
        self.store = store
        self.allowance = allowance
    }

    /// Adds one item to the default folder.
    ///
    /// Live media is rejected with no write. A candidate with neither URL is invalid.
    /// Identity is an exact `absoluteString`, with no scheme, slash, or fragment folding.
    /// A direct candidate matches the first item in `(folderID, sortOrder, id)` order
    /// with that stream string. A page-only candidate matches the first page-only item
    /// with that page string. A direct item and a page-only item may share a page URL.
    /// Re-adding an existing item does not change it and does not count against the
    /// free limit of 10 items in the whole library. A database rejection throws.
    func add(_ candidate: PlaylistCandidate) throws -> PlaylistAddOutcome {
        if candidate.isLive { return .rejectedLive }
        guard candidate.pageURL != nil || candidate.streamURL != nil else { return .invalid }
        return try mutate { db in
            try ensureDefaultFolder(db)
            if let existing = try matchingItem(for: candidate, db) {
                return .duplicate(existing)
            }
            if !allowance.allowsUnlimitedItems, try store.count(db) >= Self.freeItemLimit {
                return .limitReached
            }
            let folderID = PlaylistFolder.defaultID
            let item = PlaylistItem(
                id: UUID(),
                title: candidate.title,
                subtitle: candidate.subtitle,
                pageURL: candidate.pageURL,
                streamURL: candidate.streamURL,
                streamKind: candidate.streamURL.map {
                    PlaylistStreamKind.classify(url: $0, contentType: candidate.contentType)
                },
                thumbnailURL: candidate.thumbnailURL,
                duration: candidate.duration,
                dateAdded: Date(),
                order: try store.nextOrder(in: folderID, db),
                folderID: folderID,
                lastPosition: 0,
                lastPlayed: nil,
                storageState: .none,
                storageBookmark: nil,
                storageBytes: 0,
                browserProfileID: candidate.browserProfileID
            )
            try store.insert(item, db)
            guard let stored = try store.item(id: item.id, db) else {
                throw PlaylistStoreError.unreadableRow("playlistItem")
            }
            return .added(stored)
        }
    }

    func remove(id: UUID) throws {
        try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            try store.delete(id: id, db)
        }
    }

    func move(id: UUID, to folderID: UUID) throws {
        try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            guard try store.folder(id: folderID, db) != nil else {
                throw PlaylistLibraryError.folderNotFound(folderID)
            }
            let order = try store.nextOrder(in: folderID, db)
            try store.setPlacement(id: id, folderID: folderID, order: order, db)
        }
    }

    /// Moves `id` beside `target` in `folderID` and writes that folder's order.
    /// Validation and both writes share one transaction. `beforeCommit` runs after
    /// those writes; a throw rolls the membership and the order back.
    func place(
        id: UUID,
        beside target: UUID,
        placeAfter: Bool,
        in folderID: UUID,
        beforeCommit: (() throws -> Void)? = nil
    ) throws {
        if id == target { throw PlaylistLibraryError.invalidReorder }
        try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            guard try store.folder(id: folderID, db) != nil else {
                throw PlaylistLibraryError.folderNotFound(folderID)
            }
            let destination = try store.items(in: folderID, db)
            var ids = destination.map(\.id).filter { $0 != id }
            guard let targetIndex = ids.firstIndex(of: target) else {
                throw PlaylistLibraryError.itemNotFound(target)
            }
            let insertAt = min(placeAfter ? targetIndex + 1 : targetIndex, ids.count)
            ids.insert(id, at: insertAt)
            let orderByID = Dictionary(uniqueKeysWithValues: destination.map { ($0.id, $0.order) })
            let present = Set(destination.map(\.id))
            for (index, itemID) in ids.enumerated() {
                if itemID == id, !present.contains(itemID) {
                    try store.setPlacement(id: itemID, folderID: folderID, order: index, db)
                } else if orderByID[itemID] != index {
                    if itemID == id {
                        try store.setPlacement(id: itemID, folderID: folderID, order: index, db)
                    } else {
                        try store.setOrder(id: itemID, folderID: folderID, order: index, db)
                    }
                }
            }
            try beforeCommit?()
        }
    }

    /// `ids` must be unique and already in `folderID`. A rejected reorder writes nothing.
    func reorder(ids: [UUID], in folderID: UUID) throws {
        try mutate { db in
            guard try store.folder(id: folderID, db) != nil else {
                throw PlaylistLibraryError.folderNotFound(folderID)
            }
            let present = Set(try store.items(in: folderID, db).map(\.id))
            var seen = Set<UUID>()
            for id in ids {
                guard present.contains(id) else {
                    throw PlaylistLibraryError.itemNotFound(id)
                }
                guard seen.insert(id).inserted else {
                    throw PlaylistLibraryError.invalidReorder
                }
            }
            for (index, id) in ids.enumerated() {
                try store.setOrder(id: id, folderID: folderID, order: index, db)
            }
        }
    }

    func insertFolder(title: String) throws -> PlaylistFolder {
        try mutate { db in
            let order = (try store.folders(db).map(\.order).max() ?? -1) + 1
            let folder = PlaylistFolder(id: UUID(), title: title, order: order)
            try store.insertFolder(folder, db)
            return folder
        }
    }

    /// The default folder keeps its visible title. Other folders take `title` as given.
    func renameFolder(id: UUID, title: String) throws {
        if id == PlaylistFolder.defaultID {
            throw PlaylistLibraryError.defaultFolderProtected
        }
        try mutate { db in
            guard try store.folder(id: id, db) != nil else {
                throw PlaylistLibraryError.folderNotFound(id)
            }
            try store.renameFolder(id: id, title: title, db)
        }
    }

    /// Moves the folder's items onto the default folder, in their current order,
    /// then deletes the folder. The default folder cannot be deleted.
    func deleteFolder(id: UUID) throws {
        if id == PlaylistFolder.defaultID {
            throw PlaylistLibraryError.defaultFolderProtected
        }
        try mutate { db in
            try ensureDefaultFolder(db)
            guard try store.folder(id: id, db) != nil else {
                throw PlaylistLibraryError.folderNotFound(id)
            }
            let moving = try store.items(in: id, db)
            var order = try store.nextOrder(in: PlaylistFolder.defaultID, db)
            for item in moving {
                try store.setPlacement(id: item.id, folderID: PlaylistFolder.defaultID, order: order, db)
                order += 1
            }
            try store.deleteFolderRow(id: id, db)
        }
    }

    func updatePosition(id: UUID, seconds: Double, playedAt: Date = Date()) throws {
        try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            try store.updatePosition(id: id, seconds: seconds, playedAt: playedAt, db)
        }
    }

    /// Records preparation state for an existing item. Does not add or remove items.
    func updateStorage(id: UUID, state: PlaylistStorageState, bookmark: Data?, bytes: Int64) throws {
        try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            try store.updateStorage(id: id, state: state, bookmark: bookmark, bytes: bytes, db)
        }
    }

    /// Artwork chosen after the fact. Never replaces artwork that came with the page.
    /// A stale file path is replaced. Returns true when the row changed.
    @discardableResult
    func updateThumbnailIfMissing(id: UUID, url: URL) throws -> Bool {
        try mutate { db in
            guard let item = try store.item(id: id, db) else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            if item.thumbnailURL == url { return false }
            if let existing = item.thumbnailURL, !existing.isFileURL { return false }
            try store.updateThumbnail(id: id, url: url, db)
            return true
        }
    }

    /// Fills a missing or zero duration once playback knows a finite length.
    @discardableResult
    func updateDurationIfMissing(id: UUID, seconds: Double) throws -> Bool {
        guard seconds.isFinite, seconds > 0 else { return false }
        return try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            return try store.updateDurationIfMissing(id: id, seconds: seconds, db)
        }
    }

    /// Writes a replacement stream. The row keeps its id, order, position, and folder.
    func replaceStreamURL(id: UUID, url: URL) throws -> PlaylistItem {
        let kind = PlaylistStreamKind.classify(url: url, contentType: nil)
        return try mutate { db in
            guard try store.item(id: id, db) != nil else {
                throw PlaylistLibraryError.itemNotFound(id)
            }
            try store.updateStream(id: id, url: url, kind: kind, db)
            guard let stored = try store.item(id: id, db) else {
                throw PlaylistStoreError.unreadableRow("playlistItem")
            }
            return stored
        }
    }

    func folders() throws -> [PlaylistFolder] {
        try store.read { db in try store.folders(db) }
    }

    func items(in folderID: UUID) throws -> [PlaylistItem] {
        try store.read { db in try store.items(in: folderID, db) }
    }

    func item(id: UUID) throws -> PlaylistItem? {
        try store.read { db in try store.item(id: id, db) }
    }

    func recentlyPlayed() throws -> [PlaylistItem] {
        try store.read { db in try store.recentlyPlayed(db) }
    }

    func allItems() throws -> [PlaylistItem] {
        try store.read { db in try store.allItems(db) }
    }

    func totalStorageBytes() throws -> Int64 {
        try store.read { db in try store.totalStorageBytes(db) }
    }

    private func matchingItem(for candidate: PlaylistCandidate, _ db: Database) throws -> PlaylistItem? {
        if let stream = candidate.streamURL?.absoluteString {
            return try store.matchingDirect(streamURL: stream, db)
        }
        guard let page = candidate.pageURL?.absoluteString else { return nil }
        return try store.matchingPageOnly(pageURL: page, db)
    }

    private func ensureDefaultFolder(_ db: Database) throws {
        if try store.folder(id: PlaylistFolder.defaultID, db) != nil { return }
        try store.insertFolder(
            PlaylistFolder(id: PlaylistFolder.defaultID, title: PlaylistFolder.defaultTitle, order: 0),
            db
        )
    }

    private func mutate<T>(_ body: (Database) throws -> T) throws -> T {
        do {
            return try store.write(body)
        } catch let error as PlaylistLibraryError {
            throw error
        } catch {
            Self.logger.error("Playlist write failed: \(error.localizedDescription, privacy: .private)")
            FilterLog.log("playlist-library", "write failed")
            throw error
        }
    }
}
