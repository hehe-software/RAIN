// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB

enum PlaylistStoreError: Error, Equatable {
    case unreadableRow(String)
    case writeRejected(String)
}

/// Reads and writes the playlist tables created by `mac-v2-library-parity`.
/// This type does not register a migration. The folder cascade and the
/// profile `ON DELETE SET NULL` already live on those tables.
nonisolated struct PlaylistStore: Sendable {
    let queue: DatabaseQueue

    init(queue: DatabaseQueue) {
        self.queue = queue
    }

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        try queue.read(value)
    }

    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        try queue.write(updates)
    }

    func folders(_ db: Database) throws -> [PlaylistFolder] {
        try Row.fetchAll(db, sql: "SELECT * FROM playlistFolder ORDER BY sortOrder, id").map { row in
            try Self.folder(from: row)
        }
    }

    func folder(id: UUID, _ db: Database) throws -> PlaylistFolder? {
        guard let row = try Row.fetchOne(
            db,
            sql: "SELECT * FROM playlistFolder WHERE id = ? LIMIT 1",
            arguments: [id]
        ) else { return nil }
        return try Self.folder(from: row)
    }

    func items(in folderID: UUID, _ db: Database) throws -> [PlaylistItem] {
        try Row.fetchAll(
            db,
            sql: "SELECT * FROM playlistItem WHERE folderID = ? ORDER BY sortOrder, id",
            arguments: [folderID]
        ).map { row in
            try Self.item(from: row)
        }
    }

    func matchingDirect(streamURL: String, _ db: Database) throws -> PlaylistItem? {
        try fetchItem(
            db,
            sql: """
            SELECT * FROM playlistItem
            WHERE streamURL = ?
            ORDER BY folderID, sortOrder, id
            LIMIT 1
            """,
            arguments: [streamURL]
        )
    }

    func matchingPageOnly(pageURL: String, _ db: Database) throws -> PlaylistItem? {
        try fetchItem(
            db,
            sql: """
            SELECT * FROM playlistItem
            WHERE streamURL IS NULL AND pageURL = ?
            ORDER BY folderID, sortOrder, id
            LIMIT 1
            """,
            arguments: [pageURL]
        )
    }

    func item(id: UUID, _ db: Database) throws -> PlaylistItem? {
        try fetchItem(
            db,
            sql: "SELECT * FROM playlistItem WHERE id = ? LIMIT 1",
            arguments: [id]
        )
    }

    private func fetchItem(_ db: Database, sql: String, arguments: StatementArguments) throws -> PlaylistItem? {
        guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else { return nil }
        return try Self.item(from: row)
    }

    func count(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM playlistItem") ?? 0
    }

    func recentlyPlayed(_ db: Database) throws -> [PlaylistItem] {
        try Row.fetchAll(
            db,
            sql: """
            SELECT * FROM playlistItem
            WHERE lastPlayed IS NOT NULL
            ORDER BY lastPlayed DESC, folderID, sortOrder, id
            """
        ).map { row in
            try Self.item(from: row)
        }
    }

    func allItems(_ db: Database) throws -> [PlaylistItem] {
        try Row.fetchAll(
            db,
            sql: "SELECT * FROM playlistItem ORDER BY dateAdded, id"
        ).map { row in
            try Self.item(from: row)
        }
    }

    func totalStorageBytes(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(
            db,
            sql: "SELECT COALESCE(SUM(storageBytes), 0) FROM playlistItem"
        ) ?? 0
    }

    func nextOrder(in folderID: UUID, _ db: Database) throws -> Int {
        let max = try Int.fetchOne(
            db,
            sql: "SELECT MAX(sortOrder) FROM playlistItem WHERE folderID = ?",
            arguments: [folderID]
        )
        return (max ?? -1) + 1
    }

    func insert(_ item: PlaylistItem, _ db: Database) throws {
        try db.execute(
            sql: """
            INSERT INTO playlistItem (
                id, title, subtitle, pageURL, streamURL, streamKind,
                thumbnailURL, duration, dateAdded, sortOrder, folderID,
                lastPosition, lastPlayed, storageState, storageBookmark, storageBytes, browserProfileID
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            arguments: Self.arguments(for: item)
        )
        try requireChange(db, "playlistItem.insert")
    }

    func delete(id: UUID, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM playlistItem WHERE id = ?", arguments: [id])
        try requireChange(db, "playlistItem.delete")
    }

    func setPlacement(id: UUID, folderID: UUID, order: Int, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE playlistItem SET folderID = ?, sortOrder = ? WHERE id = ?",
            arguments: [folderID, order, id]
        )
        try requireChange(db, "playlistItem.placement")
    }

    func setOrder(id: UUID, folderID: UUID, order: Int, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE playlistItem SET sortOrder = ? WHERE id = ? AND folderID = ?",
            arguments: [order, id, folderID]
        )
        try requireChange(db, "playlistItem.reorder")
    }

    func insertFolder(_ folder: PlaylistFolder, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO playlistFolder (id, title, sortOrder) VALUES (?, ?, ?)",
            arguments: [folder.id, folder.title, folder.order]
        )
        try requireChange(db, "playlistFolder.insert")
    }

    func renameFolder(id: UUID, title: String, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE playlistFolder SET title = ? WHERE id = ?",
            arguments: [title, id]
        )
        try requireChange(db, "playlistFolder.rename")
    }

    func deleteFolderRow(id: UUID, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM playlistFolder WHERE id = ?", arguments: [id])
        try requireChange(db, "playlistFolder.delete")
    }

    func updatePosition(id: UUID, seconds: Double, playedAt: Date, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE playlistItem SET lastPosition = ?, lastPlayed = ? WHERE id = ?",
            arguments: [seconds, playedAt.timeIntervalSince1970, id]
        )
        try requireChange(db, "playlistItem.position")
    }

    func updateStorage(
        id: UUID,
        state: PlaylistStorageState,
        bookmark: Data?,
        bytes: Int64,
        _ db: Database
    ) throws {
        try db.execute(
            sql: """
            UPDATE playlistItem
            SET storageState = ?, storageBookmark = ?, storageBytes = ?
            WHERE id = ?
            """,
            arguments: [state.rawValue, bookmark, bytes, id]
        )
        try requireChange(db, "playlistItem.storage")
    }

    func updateThumbnail(id: UUID, url: URL?, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE playlistItem SET thumbnailURL = ? WHERE id = ?",
            arguments: [url?.absoluteString, id]
        )
        try requireChange(db, "playlistItem.thumbnail")
    }

    /// Writes a finite positive duration only when the row has none or zero.
    @discardableResult
    func updateDurationIfMissing(id: UUID, seconds: Double, _ db: Database) throws -> Bool {
        guard seconds.isFinite, seconds > 0 else { return false }
        try db.execute(
            sql: """
            UPDATE playlistItem
            SET duration = ?
            WHERE id = ?
              AND (duration IS NULL OR duration = 0)
            """,
            arguments: [seconds, id]
        )
        return db.changesCount > 0
    }

    /// Replaces the stream only. Identity, order, position, and folder stay.
    func updateStream(id: UUID, url: URL, kind: PlaylistStreamKind, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE playlistItem SET streamURL = ?, streamKind = ? WHERE id = ?",
            arguments: [url.absoluteString, kind.rawValue, id]
        )
        try requireChange(db, "playlistItem.stream")
    }

    private func requireChange(_ db: Database, _ operation: String) throws {
        guard db.changesCount > 0 else {
            throw PlaylistStoreError.writeRejected(operation)
        }
    }

    private static func folder(from row: Row) throws -> PlaylistFolder {
        guard let id: UUID = row["id"],
              let storedTitle: String = row["title"],
              let order: Int = row["sortOrder"] else {
            throw PlaylistStoreError.unreadableRow("playlistFolder")
        }
        let title = id == PlaylistFolder.defaultID ? PlaylistFolder.defaultTitle : storedTitle
        return PlaylistFolder(id: id, title: title, order: order)
    }

    private static func item(from row: Row) throws -> PlaylistItem {
        guard let id: UUID = row["id"],
              let title: String = row["title"],
              let subtitle: String = row["subtitle"],
              let dateAdded: Double = row["dateAdded"],
              let order: Int = row["sortOrder"],
              let folderID: UUID = row["folderID"],
              let lastPosition: Double = row["lastPosition"],
              let storageRaw: String = row["storageState"],
              let storageState = PlaylistStorageState(rawValue: storageRaw),
              let storageBytes: Int64 = row["storageBytes"] else {
            throw PlaylistStoreError.unreadableRow("playlistItem")
        }
        let kindRaw: String? = row["streamKind"]
        let streamKind: PlaylistStreamKind?
        if let kindRaw {
            guard let kind = PlaylistStreamKind(rawValue: kindRaw) else {
                throw PlaylistStoreError.unreadableRow("playlistItem.streamKind")
            }
            streamKind = kind
        } else {
            streamKind = nil
        }
        let lastPlayed: Double? = row["lastPlayed"]
        let duration: Double? = row["duration"]
        let storageBookmark: Data? = row["storageBookmark"]
        return PlaylistItem(
            id: id,
            title: title,
            subtitle: subtitle,
            pageURL: url(row, "pageURL"),
            streamURL: url(row, "streamURL"),
            streamKind: streamKind,
            thumbnailURL: url(row, "thumbnailURL"),
            duration: duration,
            dateAdded: Date(timeIntervalSince1970: dateAdded),
            order: order,
            folderID: folderID,
            lastPosition: lastPosition,
            lastPlayed: lastPlayed.map { Date(timeIntervalSince1970: $0) },
            storageState: storageState,
            storageBookmark: storageBookmark,
            storageBytes: storageBytes,
            browserProfileID: (row["browserProfileID"] as String?).flatMap(UUID.init(uuidString:))
        )
    }

    private static func url(_ row: Row, _ column: String) -> URL? {
        guard let raw: String = row[column], !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    private static func arguments(for item: PlaylistItem) -> StatementArguments {
        [
            item.id,
            item.title,
            item.subtitle,
            item.pageURL?.absoluteString,
            item.streamURL?.absoluteString,
            item.streamKind?.rawValue,
            item.thumbnailURL?.absoluteString,
            item.duration,
            item.dateAdded.timeIntervalSince1970,
            item.order,
            item.folderID,
            item.lastPosition,
            item.lastPlayed?.timeIntervalSince1970,
            item.storageState.rawValue,
            item.storageBookmark,
            item.storageBytes,
            item.browserProfileID?.uuidString,
        ]
    }
}
