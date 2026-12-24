// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB
import RaindropModels

/// The library half of Import From Browser: the sessions' rows, the Reading List items, the
/// history merge and the record, in one transaction. The record lists only what this import
/// inserted, so Remove This Import never touches a row the user already had.
struct BrowserImportLibraryWrite: Sendable {
    struct Session: Sendable, Equatable {
        let id: UUID
        let name: String
        let symbol: String
        let color: String
        let sourceID: String
        let emoji: String?
    }

    struct Item: Sendable, Equatable {
        let rainID: UUID
        let sourceID: String
        let folderPath: [String]
    }

    let recordID: UUID
    let profileID: UUID
    /// Set when the import created the destination profile, so undo can offer to delete it.
    let createdProfile: Bool
    let browserID: String
    let sourceProfile: String
    let started: Date
    let sessions: [Session]
    let tabs: [Item]
    let tiles: [Item]
    /// Sidebar folders it made (mac-sidebar-folders F13); `folderPath` ends with the folder's own title.
    var folders: [Item] = []
    let readingList: [ImportedTab]
    /// Flat in Rain: the folder path becomes part of the title, as for bookmarks files.
    var bookmarks: [ImportedBookmark] = []
    let history: [ImportedHistoryVisit]
    /// The planner's notes, encoded; counts only.
    let report: Data
}

struct BrowserImportLibraryResult: Equatable, Sendable {
    var bookmarksAdded = 0
    /// Already in the profile's bookmarks: left as they were and not recorded.
    var bookmarksAlreadyThere = 0
    var readingListAdded = 0
    /// Already in the Reading List: left as it was and not recorded.
    var readingListAlreadyThere = 0
    /// Addresses or titles the Reading List refuses: not added, and counted so none goes silently.
    var readingListRefused = 0
    var history = BrowserImportCounts.zero
}

struct BrowserImportRecord: Equatable, Sendable {
    enum State: String, Sendable {
        case applying, done, removed
    }

    enum Kind: String, Sendable {
        // An older build skips a kind it doesn't know, such as `folder`.
        case profile, session, tab, tile, readingList, bookmark, folder
    }

    let id: UUID
    let profileID: UUID
    let browserID: String
    let sourceProfile: String
    let started: Date
    let state: State
    let report: Data
    /// Rain IDs by kind, each with the source's own ID.
    let items: [Kind: [UUID: String]]
}

extension BrowserLibraryStore {
    func beginBrowserImport(_ request: BrowserImportLibraryWrite) throws -> BrowserImportLibraryResult {
        let profile = request.profileID.uuidString
        let record = request.recordID.uuidString
        return try write { db in
            guard try Self.profileExists(request.profileID, db) else { throw LibraryError.profileMissing }
            try db.execute(
                sql: """
                INSERT INTO browserImportRecord (id, profileID, browserID, sourceProfile, started, state, report)
                VALUES (?, ?, ?, ?, ?, 'applying', ?)
                """,
                arguments: [record, profile, request.browserID, request.sourceProfile, request.started.timeIntervalSince1970, request.report]
            )
            func remember(_ kind: BrowserImportRecord.Kind, _ id: UUID, _ source: String, folderPath: [String] = [], emoji: String? = nil) throws {
                try db.execute(
                    sql: "INSERT INTO browserImportItem (recordID, kind, rainID, sourceID, folderPath, emoji) VALUES (?, ?, ?, ?, ?, ?)",
                    arguments: [record, kind.rawValue, id.uuidString, source, folderPath.isEmpty ? nil : folderPath.joined(separator: "\u{1F}"), emoji]
                )
            }
            if request.createdProfile { try remember(.profile, request.profileID, "") }
            for session in request.sessions {
                let name = try Self.validatedGroupName(session.name, profileID: request.profileID, excluding: nil, db)
                try db.execute(
                    sql: "INSERT INTO browserTabGroup (id, profileID, name, selectedTabID) VALUES (?, ?, ?, NULL)",
                    arguments: [session.id.uuidString, profile, name]
                )
                try db.execute(
                    sql: "INSERT INTO spaceAppearance (groupID, symbol, color) VALUES (?, ?, ?)",
                    arguments: [session.id.uuidString, try Self.validatedProfileMark(session.symbol), try Self.validatedProfileMark(session.color)]
                )
                try remember(.session, session.id, session.sourceID, emoji: session.emoji)
            }
            for tab in request.tabs { try remember(.tab, tab.rainID, tab.sourceID, folderPath: tab.folderPath) }
            for tile in request.tiles { try remember(.tile, tile.rainID, tile.sourceID) }
            for folder in request.folders { try remember(.folder, folder.rainID, folder.sourceID, folderPath: folder.folderPath) }

            var result = BrowserImportLibraryResult()
            let now = Date().timeIntervalSince1970
            for (index, item) in request.readingList.enumerated() {
                guard let web = try? Self.validatedWebURL(item.url),
                      let title = try? Self.boundedTitle(item.customTitle ?? item.title ?? "", fallbackHost: web.host)
                else {
                    result.readingListRefused += 1
                    continue
                }
                if try Row.fetchOne(db, sql: "SELECT 1 FROM browserReadingList WHERE profileID = ? AND url = ?", arguments: [profile, web.absolute]) != nil {
                    result.readingListAlreadyThere += 1
                    continue
                }
                let id = UUID()
                try db.execute(
                    sql: """
                    INSERT INTO browserReadingList (id, profileID, url, title, summary, thumbnail, created, isRead)
                    VALUES (?, ?, ?, ?, '', NULL, ?, 0)
                    """,
                    // The list shows newest first: a millisecond apart, the source's order holds.
                    arguments: [id, profile, web.absolute, title, now - Double(index) / 1000]
                )
                try remember(.readingList, id, item.id)
                result.readingListAdded += 1
            }
            if !request.bookmarks.isEmpty {
                let added = try self.importBookmarks(request.bookmarks, into: request.profileID, db: db)
                for id in added.inserted { try remember(.bookmark, id, "") }
                result.bookmarksAdded = added.inserted.count
                result.bookmarksAlreadyThere = added.counts.skippedDuplicates
            }
            if !request.history.isEmpty {
                result.history = try self.importHistoryVisits(BrowserImportRules.mergedHistory(["": request.history]), into: request.profileID, db: db)
            }
            return result
        }
    }

    /// How many of the profile's own history pages would fall past the 10,000-page limit if
    /// `visits` were merged in. Read only, for the review.
    func historyPushedOut(by visits: [ImportedHistoryVisit], profileID: UUID) throws -> Int {
        guard !visits.isEmpty else { return 0 }
        return try read { db in
            var latest: [String: Double] = [:]
            var own = Set<String>()
            for row in try Row.fetchAll(db, sql: "SELECT url, lastVisit FROM browserHistory WHERE profileID = ?", arguments: [profileID.uuidString]) {
                let url = try Self.decode(String.self, column: "url", from: row)
                latest[url] = try Self.decode(Double.self, column: "lastVisit", from: row)
                own.insert(url)
            }
            guard own.count + visits.count > Self.maximumHistoryResultCount else { return 0 }
            for visit in visits {
                guard let web = try? Self.validatedWebURL(visit.url), visit.lastVisit.timeIntervalSince1970.isFinite else { continue }
                latest[web.absolute] = max(latest[web.absolute] ?? -.infinity, visit.lastVisit.timeIntervalSince1970)
            }
            let ranked = latest.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            return ranked.dropFirst(Self.maximumHistoryResultCount).filter { own.contains($0.key) }.count
        }
    }

    func setBrowserImportState(_ id: UUID, _ state: BrowserImportRecord.State) throws {
        try write { db in
            try db.execute(sql: "UPDATE browserImportRecord SET state = ? WHERE id = ?", arguments: [state.rawValue, id.uuidString])
        }
    }

    /// Newest first. Nil `profileID` lists every profile's.
    func browserImportRecords(profileID: UUID? = nil) throws -> [BrowserImportRecord] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, profileID, browserID, sourceProfile, started, state, report FROM browserImportRecord
                WHERE (? IS NULL OR profileID = ?) ORDER BY started DESC, rowid DESC
                """,
                arguments: [profileID?.uuidString, profileID?.uuidString]
            )
            return try rows.map { row in
                let id = try Self.decode(String.self, column: "id", from: row)
                var items: [BrowserImportRecord.Kind: [UUID: String]] = [:]
                for item in try Row.fetchAll(db, sql: "SELECT kind, rainID, sourceID FROM browserImportItem WHERE recordID = ?", arguments: [id]) {
                    guard let kind = BrowserImportRecord.Kind(rawValue: try Self.decode(String.self, column: "kind", from: item)),
                          let rainID = UUID(uuidString: try Self.decode(String.self, column: "rainID", from: item))
                    else { continue }
                    items[kind, default: [:]][rainID] = try Self.decode(String.self, column: "sourceID", from: item)
                }
                guard let recordID = UUID(uuidString: id),
                      let owner = UUID(uuidString: try Self.decode(String.self, column: "profileID", from: row)),
                      let state = BrowserImportRecord.State(rawValue: try Self.decode(String.self, column: "state", from: row))
                else { throw LibraryError.readFailed }
                return BrowserImportRecord(
                    id: recordID,
                    profileID: owner,
                    browserID: try Self.decode(String.self, column: "browserID", from: row),
                    sourceProfile: try Self.decode(String.self, column: "sourceProfile", from: row),
                    started: Date(timeIntervalSince1970: try Self.decode(Double.self, column: "started", from: row)),
                    state: state,
                    report: try Self.decode(Data.self, column: "report", from: row),
                    items: items
                )
            }
        }
    }

    /// What Remove This Import took out of the library.
    struct BrowserImportLibraryRemoval: Equatable, Sendable {
        var readingList = 0
        var bookmarks = 0
    }

    /// Removes this import's Reading List items and bookmarks that are still there and the
    /// given sessions' rows (the caller passes the ones that are empty now, and any the
    /// catalog no longer holds), then marks the record removed.
    @discardableResult
    func removeBrowserImportLibrary(_ recordID: UUID, sessionIDs: [UUID]) throws -> BrowserImportLibraryRemoval {
        try write { db in
            let record = recordID.uuidString
            guard let owner = try Row.fetchOne(db, sql: "SELECT profileID FROM browserImportRecord WHERE id = ?", arguments: [record]) else {
                throw LibraryError.readFailed
            }
            let profile = try Self.decode(String.self, column: "profileID", from: owner)
            var removed = BrowserImportLibraryRemoval()
            let ids = try String.fetchAll(db, sql: "SELECT rainID FROM browserImportItem WHERE recordID = ? AND kind = 'readingList'", arguments: [record])
            for id in ids.compactMap(UUID.init(uuidString:)) {
                try db.execute(sql: "DELETE FROM browserReadingList WHERE id = ? AND profileID = ?", arguments: [id, profile])
                removed.readingList += db.changesCount
            }
            // Only the bookmarks this import inserted: one the person already had was never recorded.
            let bookmarks = try String.fetchAll(db, sql: "SELECT rainID FROM browserImportItem WHERE recordID = ? AND kind = 'bookmark'", arguments: [record])
            for id in bookmarks.compactMap(UUID.init(uuidString:)) {
                try db.execute(sql: "DELETE FROM browserBookmark WHERE id = ? AND profileID = ?", arguments: [id, profile])
                removed.bookmarks += db.changesCount
            }
            let recorded = Set(try String.fetchAll(db, sql: "SELECT rainID FROM browserImportItem WHERE recordID = ? AND kind = 'session'", arguments: [record]))
            for group in sessionIDs.map(\.uuidString) where recorded.contains(group) {
                try db.execute(sql: "DELETE FROM spaceAppearance WHERE groupID = ?", arguments: [group])
                try db.execute(sql: "UPDATE browserProfile SET selectedGroupID = NULL WHERE id = ? AND selectedGroupID = ?", arguments: [profile, group])
                try db.execute(sql: "DELETE FROM browserTabGroup WHERE id = ? AND profileID = ?", arguments: [group, profile])
            }
            try db.execute(sql: "UPDATE browserImportRecord SET state = 'removed' WHERE id = ?", arguments: [record])
            return removed
        }
    }
}
