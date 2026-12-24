// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB
import RaindropModels

/// Library adapted from Rain iOS 1.1.4 (`5ff28c5`): profiles, profile-scoped history
/// and bookmarks, Reading List, tab groups, and per-host Shields.
/// Playlist rows are written by `PlaylistStore` on `databaseQueue`. This type adds no playlist migration.
/// Open tabs stay in the session JSON. Callers must pass only committed normal
/// navigations; `Privacy` is an extra guard.
actor BrowserLibraryStore {
    /// `history(matching:limit:)` accepts `1...maximumHistoryResultCount`.
    /// That ceiling matches how many history rows a successful `recordVisit` keeps
    /// inside one profile.
    static let maximumHistoryResultCount = 10_000
    static let maximumTitleLength = 2_048
    /// `String.count` is graphemes. A single grapheme can still carry an unbounded combining sequence.
    static let maximumTitleUTF8Bytes = 8_192
    /// Search text is copied into a LIKE pattern. Inputs above this are `invalidQuery`.
    static let maximumHistoryQueryUTF8Bytes = 8_192
    static let maximumURLLength = 8_192
    /// iOS caps a Reading List summary at 500 characters (`String.prefix`).
    static let maximumReadingListSummaryLength = 500
    /// iOS rejects a tab group name longer than this after trimming.
    static let maximumTabGroupNameLength = 60
    /// Newest visit timestamps kept per history row. Older visits stay in `visitCount`
    /// and `foldedCount`; `foldedLastVisit` is the newest time among them.
    private static let maximumStoredVisitsPerURL = 100
    /// A visit loses half its weight in the score every 30 days (`mac-address-suggestions` D1).
    static let scoreHalfLife: Double = 30 * 24 * 60 * 60
    /// Counts without visit times (an import, an older build) start the score at no more than this.
    private static let maximumSeedWeight: Double = 10

    /// How a visit came (`mac-address-suggestions` D1, D2). Only its weight is stored.
    nonisolated enum HistoryVisitKind: Sendable, Equatable {
        /// Opened from the address field: a typed address, or a history, favorite or address row.
        case typed
        case link
        case reload
        case backForward
        /// A restored or woken tab.
        case restore
        /// A failed load tried again.
        case retry
        case other

        var weight: Double {
            switch self {
            case .typed: 3
            case .link, .other: 1
            case .reload, .backForward, .restore, .retry: 0
            }
        }
    }

    /// How a visit came and, for one opened from the address field, the text that was typed
    /// there (`mac-address-suggestions` D2, D5).
    nonisolated struct HistoryVisitContext: Sendable, Equatable {
        var kind: HistoryVisitKind = .link
        var pick: String? = nil
    }

    /// Picks kept per profile; the least recently used go first.
    static let maximumPicksPerProfile = 2_000

    /// The text a pick is kept under: trimmed, lowercased, inner whitespace collapsed, 1–64
    /// characters. Nil for text that could name a user, a query or a fragment (D5).
    nonisolated static func pickInput(_ text: String) -> String? {
        let input = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !input.isEmpty, input.count <= 64,
              !input.contains("@"), !input.contains("?"), !input.contains("#") else { return nil }
        return input
    }

    nonisolated enum Privacy: Sendable {
        case normal
        case privateBrowsing
    }

    /// Period offered by Clear History. `.all` has no lower bound.
    /// Titles match the sheet popup.
    nonisolated enum HistoryClearRange: Int, CaseIterable, Sendable {
        case lastHour = 1
        case today
        case todayAndYesterday
        case all

        var title: String {
            switch self {
            case .lastHour: "the last hour"
            case .today: "today"
            case .todayAndYesterday: "today and yesterday"
            case .all: "all history"
            }
        }

        /// Visits at or after this instant are removed. Nil removes every visit.
        func cutoff(now: Date, calendar: Calendar) -> Date? {
            switch self {
            case .lastHour:
                return now.addingTimeInterval(-60 * 60)
            case .today:
                return calendar.startOfDay(for: now)
            case .todayAndYesterday:
                let startOfToday = calendar.startOfDay(for: now)
                // `date(byAdding: .day)` keeps the clock time. A civil day that starts at
                // 01:00 would otherwise leave the previous day's first hour in place.
                let previous = calendar.date(byAdding: .day, value: -1, to: startOfToday)
                    ?? startOfToday.addingTimeInterval(-24 * 60 * 60)
                return calendar.startOfDay(for: previous)
            case .all:
                return nil
            }
        }
    }

    nonisolated enum LibraryError: Error, Equatable, Sendable {
        case openFailed
        case readFailed
        case writeFailed
        case invalidURL
        case invalidTimestamp
        case invalidTitle
        case invalidQuery
        case invalidLimit
        case privateBrowsingRejected
        case bookmarkMissing
        case invalidPermutation
        case personalProfileUndeletable
        case profileMissing
        case invalidProfileName
        case invalidProfileAppearance
        case readingListMissing
        case tabGroupMissing
        case invalidHost
    }

    nonisolated struct HistoryEntry: Identifiable, Equatable, Sendable {
        let id: UUID
        let url: URL
        let title: String
        let visitCount: Int
        let lastVisit: Date
        /// The visit score at `scoreAt` (`mac-address-suggestions` D1). Filled for the address field.
        var score: Double = 0
        var scoreAt: Date? = nil
        /// How strongly the typed text has led here before: a stored input equal to it, or
        /// starting with it; 0–1, fading by half every 30 days (D4, D5).
        var pickExact: Double = 0
        var pickPrefix: Double = 0
    }

    nonisolated struct Bookmark: Identifiable, Equatable, Sendable {
        let id: UUID
        let url: URL
        let title: String
        let sortOrder: Int
        let created: Date
    }

    /// A finished normal-window download. In-progress transfers stay in memory.
    /// `state` is `completed`, `failed`, or `cancelled`.
    nonisolated struct DownloadRecord: Identifiable, Equatable, Sendable {
        static let completed = "completed"
        static let failed = "failed"
        static let cancelled = "cancelled"

        let id: UUID
        let name: String
        let sourceURL: URL
        let destinationPath: String?
        let destinationBookmark: Data?
        let date: Date
        let state: String
        let error: String?
        /// Registrable domain of the page that started the transfer. Nil on an older row.
        let initiatingHost: String?
        /// Shields on or off for that page. Nil when the row has no snapshot.
        let shieldsEnabled: Bool?
        /// `standard` or `aggressive`. Nil when the row has no snapshot.
        let adsLevel: String?
    }

    /// Chmods the database path and any existing `-wal` / `-shm` sidecars.
    /// The second argument is the `LibraryError` to surface when enforcement fails.
    typealias PermissionEnforcer = @Sendable (String, LibraryError) throws -> Void

    private let queue: DatabaseQueue
    /// Same database `PlaylistStore` writes. Exposed so Playlist does not open a second connection.
    nonisolated let databaseQueue: DatabaseQueue
    private let enforcePermissions: PermissionEnforcer
    /// Same database. Registrable-domain lookups go through this store. The actor methods do not fold.
    nonisolated let siteShields: LibrarySiteShieldSettingsStore
    nonisolated let siteDarkMode: LibrarySiteDarkModeStore
    nonisolated let mediaCapture: LibraryMediaCaptureSettingsStore
    nonisolated let certificateExceptions: LibraryCertificateExceptionStore

    private init(queue: DatabaseQueue, enforcePermissions: @escaping PermissionEnforcer) {
        self.queue = queue
        self.databaseQueue = queue
        self.enforcePermissions = enforcePermissions
        self.siteShields = LibrarySiteShieldSettingsStore(queue: queue, enforcePermissions: enforcePermissions)
        self.siteDarkMode = LibrarySiteDarkModeStore(queue: queue, enforcePermissions: enforcePermissions)
        self.mediaCapture = LibraryMediaCaptureSettingsStore(queue: queue, enforcePermissions: enforcePermissions)
        self.certificateExceptions = LibraryCertificateExceptionStore(queue: queue, enforcePermissions: enforcePermissions)
    }

    /// Creates the parent at mode 0700, opens a WAL file, and migrates the library.
    /// Leaves any existing file in place when open or migration fails.
    /// The database is mode 0600 before the store is returned. Existing `-wal` and `-shm`
    /// files are included (see `restrictDatabaseFiles`).
    nonisolated static func open(at fileURL: URL) async throws -> BrowserLibraryStore {
        try await open(at: fileURL, enforcePermissions: { @Sendable path, failure in
            try restrictDatabaseFiles(at: path, failure: failure)
        })
    }

    /// `enforcePermissions` runs inside each successful mutation's transaction, before commit,
    /// and once after migration. A throw rolls the mutation back and is not swallowed.
    nonisolated static func open(
        at fileURL: URL,
        enforcePermissions: @escaping PermissionEnforcer
    ) async throws -> BrowserLibraryStore {
        try await Task.detached(priority: .utility) {
            try make(at: fileURL, enforcePermissions: enforcePermissions)
        }.value
    }

    /// Private browsing is a no-op. Normal visits upsert the exact URL inside `profileID`
    /// and drop that profile's rows past the newest 10_000.
    /// The visit row is inserted in that same transaction. A row with no visit timestamps
    /// is materialized first: one row at its current `lastVisit`, and `visitCount - 1`
    /// folded at that same time. Only the newest `maximumStoredVisitsPerURL` timestamps
    /// are kept; trimmed ones move into `foldedCount`, with `foldedLastVisit` set to the
    /// newest trimmed time.
    func recordVisit(
        url: URL,
        title: String,
        date: Date,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID,
        kind: HistoryVisitKind = .link,
        pick: String? = nil
    ) throws {
        guard privacy == .normal else { return }
        let web = try Self.validatedWebURL(url)
        guard date.timeIntervalSince1970.isFinite else { throw LibraryError.invalidTimestamp }
        let storedTitle = try Self.boundedTitle(title, fallbackHost: web.host)
        let profile = profileID.uuidString
        try write { db in
            guard try Self.profileExists(profileID, db) else { throw LibraryError.profileMissing }
            // Before `lastVisit` is overwritten, so a pre-v8 row keeps its old timestamp.
            try Self.reconcileHistoryVisits(db, profileID: profile, url: web.absolute)
            try db.execute(
                sql: """
                INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                VALUES (?, ?, ?, 1, ?, ?)
                ON CONFLICT(profileID, url) DO UPDATE SET
                    title = excluded.title,
                    visitCount = browserHistory.visitCount + 1,
                    lastVisit = excluded.lastVisit
                """,
                arguments: [UUID(), web.absolute, storedTitle, date.timeIntervalSince1970, profile]
            )
            guard let historyRow = try Row.fetchOne(
                db,
                sql: "SELECT id FROM browserHistory WHERE profileID = ? AND url = ?",
                arguments: [profile, web.absolute]
            ) else { throw LibraryError.writeFailed }
            let historyID = try Self.decode(UUID.self, column: "id", from: historyRow)
            try db.execute(
                sql: "INSERT INTO browserHistoryVisit (id, historyID, visitedAt, weight) VALUES (?, ?, ?, ?)",
                arguments: [UUID(), historyID, date.timeIntervalSince1970, kind.weight]
            )
            try Self.trimStoredVisits(db, historyID: historyID)
            try Self.rebuildScore(db, historyID: historyID, now: max(date, Date()))
            // The text typed in the address field, against the page the navigation reached.
            if let pick, let input = Self.pickInput(pick) {
                try db.execute(
                    sql: """
                    INSERT INTO browserAddressPick (historyID, input, count, lastUsed) VALUES (?, ?, 1, ?)
                    ON CONFLICT(historyID, input) DO UPDATE SET count = count + 1, lastUsed = excluded.lastUsed
                    """,
                    arguments: [historyID, input, date.timeIntervalSince1970]
                )
                try db.execute(
                    sql: """
                    DELETE FROM browserAddressPick WHERE rowid IN (
                        SELECT pick.rowid FROM browserAddressPick pick
                        JOIN browserHistory history ON history.id = pick.historyID
                        WHERE history.profileID = ?
                        ORDER BY pick.lastUsed DESC
                        LIMIT -1 OFFSET ?
                    )
                    """,
                    arguments: [profile, Self.maximumPicksPerProfile]
                )
            }
            try db.execute(
                sql: """
                DELETE FROM browserHistory
                WHERE profileID = ? AND rowid NOT IN (
                    SELECT rowid FROM browserHistory
                    WHERE profileID = ?
                    ORDER BY lastVisit DESC, id ASC
                    LIMIT ?
                )
                """,
                arguments: [profile, profile, Self.maximumHistoryResultCount]
            )
        }
    }

    /// Changes the title of an existing exact URL. Does not change `visitCount` or `lastVisit`.
    /// An unknown URL leaves the table unchanged.
    func updateHistoryTitle(
        url: URL,
        title: String,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws {
        try Self.rejectPrivate(privacy)
        let web = try Self.validatedWebURL(url)
        let storedTitle = try Self.boundedTitle(title, fallbackHost: nil)
        try write { db in
            try db.execute(
                sql: "UPDATE browserHistory SET title = ? WHERE url = ? AND profileID = ?",
                arguments: [storedTitle, web.absolute, profileID.uuidString]
            )
        }
    }

    /// Newest `lastVisit` first. Equal timestamps break ties by history id ascending.
    /// An empty query returns the newest rows. Other queries are literal substrings:
    /// `%`, `_`, and `\\` in the query are escaped and are not LIKE metacharacters.
    /// A query whose UTF-8 size exceeds `maximumHistoryQueryUTF8Bytes` throws `invalidQuery`.
    func history(
        matching query: String,
        limit: Int,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> [HistoryEntry] {
        guard (1...Self.maximumHistoryResultCount).contains(limit) else {
            throw LibraryError.invalidLimit
        }
        guard query.utf8.count <= Self.maximumHistoryQueryUTF8Bytes else {
            throw LibraryError.invalidQuery
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = profileID.uuidString
        return try read { db in
            let rows: [Row]
            if trimmed.isEmpty {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT id, url, title, visitCount, lastVisit
                    FROM browserHistory
                    WHERE profileID = ?
                    ORDER BY lastVisit DESC, id ASC
                    LIMIT ?
                    """,
                    arguments: [profile, limit]
                )
            } else {
                let pattern = Self.literalLikePattern(trimmed)
                rows = try Row.fetchAll(
                    db,
                    sql: """
                    SELECT id, url, title, visitCount, lastVisit
                    FROM browserHistory
                    WHERE profileID = ? AND (
                        title LIKE ? ESCAPE '\\' OR url LIKE ? ESCAPE '\\'
                    )
                    ORDER BY lastVisit DESC, id ASC
                    LIMIT ?
                    """,
                    arguments: [profile, pattern, pattern, limit]
                )
            }
            return try rows.map(Self.historyEntry)
        }
    }

    /// The stored title of each address in one profile's history, for restored tabs that
    /// haven't loaded yet. Addresses with no history row are absent from the result.
    func historyTitles(for urls: [URL], profileID: UUID) throws -> [URL: String] {
        var owners: [String: [URL]] = [:]
        for url in urls {
            guard let web = try? Self.validatedWebURL(url) else { continue }
            owners[web.absolute, default: []].append(url)
        }
        guard !owners.isEmpty else { return [:] }
        let keys = Array(owners.keys)
        return try read { db in
            var titles: [URL: String] = [:]
            for start in stride(from: 0, to: keys.count, by: 400) {
                let chunk = Array(keys[start..<min(start + 400, keys.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let rows = try Row.fetchAll(db, sql: "SELECT url, title FROM browserHistory WHERE profileID = ? AND url IN (\(marks))",
                                            arguments: StatementArguments([profileID.uuidString] + chunk))
                for row in rows {
                    let address: String = row["url"]
                    let title: String = row["title"]
                    guard Self.persistedTitle(title) else { continue }
                    for url in owners[address] ?? [] { titles[url] = title }
                }
            }
            return titles
        }
    }

    func frequentHistory(limit: Int, profileID: UUID = BrowserProfile.personalID) throws -> [HistoryEntry] {
        guard (1...Self.maximumHistoryResultCount).contains(limit) else { throw LibraryError.invalidLimit }
        return try read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, url, title, visitCount, lastVisit FROM browserHistory
                WHERE profileID = ? AND visitCount >= 2
                ORDER BY visitCount DESC, lastVisit DESC, id ASC LIMIT ?
                """, arguments: [profileID.uuidString, limit]).map(Self.historyEntry)
        }
    }

    /// Command-bar history. A host-prefix match sorts ahead of a title match before `LIMIT`,
    /// so an older host prefix is not dropped behind newer title hits.
    /// The History window keeps `history(matching:limit:profileID:)` in recency order.
    /// The host prefix uses `CommandBarModel.hostNeedle`, the same rule as in-memory ranking.
    func commandBarHistory(
        matching query: String,
        limit: Int,
        profileID: UUID = BrowserProfile.personalID,
        now: Date = Date()
    ) throws -> [HistoryEntry] {
        guard (1...Self.maximumHistoryResultCount).contains(limit) else {
            throw LibraryError.invalidLimit
        }
        guard query.utf8.count <= Self.maximumHistoryQueryUTF8Bytes else {
            throw LibraryError.invalidQuery
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Every word must match; words past the eighth are ignored (`mac-address-suggestions` D3).
        let words = trimmed.split(whereSeparator: \.isWhitespace).prefix(8).map(String.init)
        guard !words.isEmpty else { return try history(matching: trimmed, limit: limit, profileID: profileID) }
        let profile = profileID.uuidString
        let needle = CommandBarModel.hostNeedle(from: words[0])
        let pick = Self.pickInput(trimmed)
        return try read { db in
            let matches = words.map { _ in "(title LIKE ? ESCAPE '\\' OR url LIKE ? ESCAPE '\\')" }.joined(separator: " AND ")
            let wordArguments: [String] = words.flatMap { word -> [String] in
                let pattern = Self.literalLikePattern(word)
                return [pattern, pattern]
            }
            let select = "SELECT id, url, title, visitCount, lastVisit, score, scoreAt FROM browserHistory"
            let order = "ORDER BY scoreKey IS NULL, scoreKey DESC, lastVisit DESC, id ASC LIMIT ?"
            var pool: [HistoryEntry] = []
            var seen = Set<UUID>()
            func add(_ rows: [Row]) throws {
                for row in rows {
                    let entry = try Self.historyEntry(row)
                    if seen.insert(entry.id).inserted { pool.append(entry) }
                }
            }
            // The best addresses whose host starts with the first word, then the best of any
            // match: one busy host can't crowd out a daily page that matches by title.
            if !needle.isEmpty {
                let prefix = Self.likePrefixPattern(needle)
                let hostMatch = ["https://", "http://", "https://www.", "http://www."]
                    .map { _ in "lower(url) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ")
                var arguments: [DatabaseValueConvertible] = [profile]
                arguments += wordArguments
                arguments += ["https://", "http://", "https://www.", "http://www."].map { $0 + prefix }
                arguments.append(min(limit, 40))
                try add(Row.fetchAll(db, sql: "\(select) WHERE profileID = ? AND \(matches) AND (\(hostMatch)) \(order)",
                                     arguments: StatementArguments(arguments)))
            }
            var arguments: [DatabaseValueConvertible] = [profile]
            arguments += wordArguments
            arguments.append(min(limit, 40))
            try add(Row.fetchAll(db, sql: "\(select) WHERE profileID = ? AND \(matches) \(order)",
                                 arguments: StatementArguments(arguments)))
            pool = Array(pool.prefix(limit))
            // Pages this text, or text starting with it, led to before; they join the pool
            // even when it missed them (D5).
            guard let pick else { return pool }
            let picked = try Row.fetchAll(
                db,
                sql: """
                SELECT history.id, history.url, history.title, history.visitCount, history.lastVisit,
                       history.score, history.scoreAt, pick.input, pick.count, pick.lastUsed
                FROM browserAddressPick pick
                JOIN browserHistory history ON history.id = pick.historyID
                WHERE history.profileID = ? AND (pick.input = ? OR substr(pick.input, 1, ?) = ?)
                ORDER BY pick.lastUsed DESC
                LIMIT 20
                """,
                arguments: [profile, pick, pick.unicodeScalars.count, pick]
            )
            for row in picked {
                let entry = try Self.historyEntry(row)
                let input = try Self.decode(String.self, column: "input", from: row)
                let count = try Self.decode(Int.self, column: "count", from: row)
                let used = try Self.decode(Double.self, column: "lastUsed", from: row)
                let strength = Self.decayed(min(1, Double(count) / 3), from: used, to: now.timeIntervalSince1970)
                let index: Int
                if let found = pool.firstIndex(where: { $0.id == entry.id }) {
                    index = found
                } else {
                    pool.append(entry)
                    index = pool.count - 1
                }
                if input == pick {
                    pool[index].pickExact = max(pool[index].pickExact, strength)
                } else {
                    pool[index].pickPrefix = max(pool[index].pickPrefix, strength)
                }
            }
            return pool
        }
    }

    /// Removes visits in `range` for one profile, in one transaction.
    /// `.all` deletes every history row in that profile; visit rows cascade.
    /// A bounded range first reconciles aggregate-only writes, then deletes visit rows
    /// at or after the cutoff. Folded visits are at or before `foldedLastVisit`. They
    /// survive only when the cutoff is strictly later, and then count toward `visitCount`
    /// with `lastVisit` the later of the surviving rows and `foldedLastVisit`. When the
    /// range reaches the folded span, those visits are removed too. An aggregate with
    /// nothing left is deleted. Bookmarks and other profiles stay.
    func clearHistory(
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID,
        range: HistoryClearRange = .all,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws {
        try Self.rejectPrivate(privacy)
        let cutoff = range.cutoff(now: now, calendar: calendar)
        let profile = profileID.uuidString
        try write { db in
            if let cutoff {
                let stamp = cutoff.timeIntervalSince1970
                try Self.reconcileHistoryVisits(db, profileID: profile)
                // Rows the range reaches are deleted here or rewritten below.
                // The UPDATE reads each row's folded columns from before that rewrite.
                try db.execute(
                    sql: """
                    DELETE FROM browserHistory
                    WHERE profileID = ?
                      AND NOT (
                          EXISTS (
                              SELECT 1 FROM browserHistoryVisit
                              WHERE historyID = browserHistory.id AND visitedAt < ?
                          )
                          OR (
                              foldedCount > 0
                              AND foldedLastVisit IS NOT NULL
                              AND ? > foldedLastVisit
                          )
                      )
                      AND (
                          EXISTS (
                              SELECT 1 FROM browserHistoryVisit
                              WHERE historyID = browserHistory.id AND visitedAt >= ?
                          )
                          OR lastVisit >= ?
                          OR (
                              foldedCount > 0
                              AND (foldedLastVisit IS NULL OR foldedLastVisit >= ?)
                          )
                      )
                    """,
                    arguments: [profile, stamp, stamp, stamp, stamp, stamp]
                )
                try db.execute(
                    sql: """
                    UPDATE browserHistory
                    SET
                        visitCount = (
                            SELECT COUNT(*) FROM browserHistoryVisit
                            WHERE historyID = browserHistory.id AND visitedAt < ?
                        ) + CASE
                            WHEN foldedLastVisit IS NOT NULL AND ? > foldedLastVisit THEN foldedCount
                            ELSE 0
                        END,
                        lastVisit = (
                            SELECT MAX(candidate) FROM (
                                SELECT MAX(visitedAt) AS candidate FROM browserHistoryVisit
                                WHERE historyID = browserHistory.id AND visitedAt < ?
                                UNION ALL
                                SELECT CASE
                                    WHEN browserHistory.foldedLastVisit IS NOT NULL
                                        AND ? > browserHistory.foldedLastVisit
                                    THEN browserHistory.foldedLastVisit
                                    ELSE NULL
                                END
                            )
                        ),
                        foldedCount = CASE
                            WHEN foldedLastVisit IS NOT NULL AND ? > foldedLastVisit THEN foldedCount
                            ELSE 0
                        END,
                        foldedWeight = CASE
                            WHEN foldedLastVisit IS NOT NULL AND ? > foldedLastVisit THEN foldedWeight
                            ELSE 0
                        END,
                        foldedLastVisit = CASE
                            WHEN foldedLastVisit IS NOT NULL AND ? > foldedLastVisit THEN foldedLastVisit
                            ELSE NULL
                        END
                    WHERE profileID = ?
                      AND (
                          EXISTS (
                              SELECT 1 FROM browserHistoryVisit
                              WHERE historyID = browserHistory.id AND visitedAt < ?
                          )
                          OR (
                              foldedCount > 0
                              AND foldedLastVisit IS NOT NULL
                              AND ? > foldedLastVisit
                          )
                      )
                      AND (
                          EXISTS (
                              SELECT 1 FROM browserHistoryVisit
                              WHERE historyID = browserHistory.id AND visitedAt >= ?
                          )
                          OR lastVisit >= ?
                          OR (
                              foldedCount > 0
                              AND (foldedLastVisit IS NULL OR foldedLastVisit >= ?)
                          )
                      )
                    """,
                    arguments: [
                        stamp, stamp, stamp, stamp, stamp, stamp, stamp,
                        profile, stamp, stamp, stamp, stamp, stamp,
                    ]
                )
                try db.execute(
                    sql: """
                    DELETE FROM browserHistoryVisit
                    WHERE visitedAt >= ?
                      AND historyID IN (SELECT id FROM browserHistory WHERE profileID = ?)
                    """,
                    arguments: [stamp, profile]
                )
                // The cleared visits leave the score, and picks made in the range go
                // (`mac-address-suggestions` D1, D5).
                try db.execute(
                    sql: "UPDATE browserHistory SET scoreVisitCount = -1 WHERE profileID = ? AND scoreAt >= ?",
                    arguments: [profile, stamp]
                )
                try Self.repairScores(db, profileID: profile, now: now)
                try db.execute(
                    sql: """
                    DELETE FROM browserAddressPick
                    WHERE lastUsed >= ? AND historyID IN (SELECT id FROM browserHistory WHERE profileID = ?)
                    """,
                    arguments: [stamp, profile]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM browserHistory WHERE profileID = ?",
                    arguments: [profile]
                )
            }
        }
    }

    /// Gives an aggregate a visit row for a `lastVisit` or a count that the visit table
    /// does not yet explain. One synthetic row is inserted at `lastVisit`. Count beyond
    /// that row and the visits already folded is folded at the same time.
    nonisolated private static func reconcileHistoryVisits(
        _ db: Database,
        profileID: String,
        url: String? = nil
    ) throws {
        let sql = """
        SELECT id, lastVisit, visitCount, foldedCount, foldedLastVisit,
            (SELECT COUNT(*) FROM browserHistoryVisit WHERE historyID = browserHistory.id) AS rowCount,
            (SELECT MAX(visitedAt) FROM browserHistoryVisit WHERE historyID = browserHistory.id) AS maxVisited
        FROM browserHistory
        WHERE profileID = ?
        """
        let rows: [Row]
        if let url {
            rows = try Row.fetchAll(db, sql: sql + " AND url = ?", arguments: [profileID, url])
        } else {
            rows = try Row.fetchAll(db, sql: sql, arguments: [profileID])
        }
        for row in rows {
            try reconcileOneHistoryAggregate(db, row)
        }
    }

    nonisolated private static func reconcileOneHistoryAggregate(_ db: Database, _ row: Row) throws {
        let id = try decode(UUID.self, column: "id", from: row)
        let lastVisit = try decode(Double.self, column: "lastVisit", from: row)
        let visitCount = try decode(Int.self, column: "visitCount", from: row)
        let foldedCount = try decode(Int.self, column: "foldedCount", from: row)
        let rowCount = try decode(Int.self, column: "rowCount", from: row)
        let maxVisited = try decode(Double?.self, column: "maxVisited", from: row)
        let foldedLastVisit = try decode(Double?.self, column: "foldedLastVisit", from: row)
        let countAhead = visitCount > rowCount + foldedCount
        let timestampMissing: Bool
        if let maxVisited {
            timestampMissing = lastVisit > maxVisited
        } else if let foldedLastVisit {
            timestampMissing = lastVisit > foldedLastVisit
        } else {
            timestampMissing = visitCount > 0
        }
        guard countAhead || timestampMissing else { return }

        try db.execute(
            sql: "INSERT INTO browserHistoryVisit (id, historyID, visitedAt) VALUES (?, ?, ?)",
            arguments: [UUID(), id, lastVisit]
        )
        try trimStoredVisits(db, historyID: id)
        guard let stats = try Row.fetchOne(
            db,
            sql: """
            SELECT foldedCount, foldedWeight, foldedLastVisit,
                (SELECT COUNT(*) FROM browserHistoryVisit WHERE historyID = browserHistory.id) AS rowCount
            FROM browserHistory WHERE id = ?
            """,
            arguments: [id]
        ) else { throw LibraryError.writeFailed }
        let foldedNow = try decode(Int.self, column: "foldedCount", from: stats)
        let rowsNow = try decode(Int.self, column: "rowCount", from: stats)
        let excess = visitCount - rowsNow - foldedNow
        if excess > 0 {
            // Counted visits without times (an import, an older build) add weight 1 each,
            // seeding at most `maximumSeedWeight` with the synthetic visit above.
            let weightAt = try decode(Double?.self, column: "foldedLastVisit", from: stats)
            // An older build's clear zeroes the folded count and time but not the weight.
            let oldWeight = weightAt == nil || foldedNow == 0 ? 0 : try decode(Double.self, column: "foldedWeight", from: stats)
            let newLast = max(weightAt ?? lastVisit, lastVisit)
            let foldedWeight = decayed(oldWeight, from: weightAt ?? newLast, to: newLast)
                + decayed(min(Double(excess), maximumSeedWeight - 1), from: lastVisit, to: newLast)
            try db.execute(
                sql: """
                UPDATE browserHistory
                SET foldedCount = foldedCount + ?,
                    foldedWeight = ?,
                    foldedLastVisit = ?
                WHERE id = ?
                """,
                arguments: [excess, foldedWeight, newLast, id]
            )
        } else if excess < 0 {
            try db.execute(
                sql: "UPDATE browserHistory SET visitCount = visitCount + ? WHERE id = ?",
                arguments: [-excess, id]
            )
        }
    }

    /// Keeps the newest `maximumStoredVisitsPerURL` timestamps. Trimmed visits add to
    /// `foldedCount`, and `foldedLastVisit` becomes the newest trimmed time.
    nonisolated private static func trimStoredVisits(_ db: Database, historyID: UUID) throws {
        let trimmedRows = try Row.fetchAll(
            db,
            sql: """
            SELECT visitedAt, weight
            FROM browserHistoryVisit
            WHERE historyID = ? AND rowid NOT IN (
                SELECT rowid FROM browserHistoryVisit
                WHERE historyID = ?
                ORDER BY visitedAt DESC, id ASC
                LIMIT ?
            )
            """,
            arguments: [historyID, historyID, maximumStoredVisitsPerURL]
        )
        guard !trimmedRows.isEmpty else { return }
        let trimmed = try trimmedRows.map { row in
            (at: try decode(Double.self, column: "visitedAt", from: row), weight: try decode(Double.self, column: "weight", from: row))
        }
        let trimmedCount = trimmed.count
        let newestTrimmed = trimmed.map(\.at).max() ?? 0
        // Their weight joins the folded weight, decayed to the newest folded time.
        guard let folded = try Row.fetchOne(
            db, sql: "SELECT foldedCount, foldedWeight, foldedLastVisit FROM browserHistory WHERE id = ?", arguments: [historyID]
        ) else { return }
        let oldLast = try decode(Double?.self, column: "foldedLastVisit", from: folded)
        // An older build's clear zeroes the folded count and time but not the weight.
        let oldCount = try decode(Int.self, column: "foldedCount", from: folded)
        let oldWeight = oldLast == nil || oldCount == 0 ? 0 : try decode(Double.self, column: "foldedWeight", from: folded)
        let newLast = max(oldLast ?? newestTrimmed, newestTrimmed)
        let foldedWeight = decayed(oldWeight, from: oldLast ?? newLast, to: newLast)
            + trimmed.reduce(0) { $0 + decayed($1.weight, from: $1.at, to: newLast) }
        try db.execute(
            sql: """
            UPDATE browserHistory
            SET foldedCount = foldedCount + ?,
                foldedWeight = ?,
                foldedLastVisit = ?
            WHERE id = ?
            """,
            arguments: [trimmedCount, foldedWeight, newLast, historyID]
        )
        try db.execute(
            sql: """
            DELETE FROM browserHistoryVisit
            WHERE historyID = ? AND rowid NOT IN (
                SELECT rowid FROM browserHistoryVisit
                WHERE historyID = ?
                ORDER BY visitedAt DESC, id ASC
                LIMIT ?
            )
            """,
            arguments: [historyID, historyID, maximumStoredVisitsPerURL]
        )
    }

    /// `weight` at time `from`, as it counts at `to` (half every `scoreHalfLife`). A later
    /// `from` never grows it.
    nonisolated static func decayed(_ weight: Double, from: Double, to: Double) -> Double {
        guard weight > 0, weight.isFinite else { return 0 }
        return weight * pow(2, -max(0, to - from) / scoreHalfLife)
    }

    /// The visit score, rebuilt from the row's stored visits and its folded weight
    /// (`mac-address-suggestions` D1). Times past `now` are clamped to it. `scoreKey` sorts
    /// like the score at any later time; it is nil when the score is 0.
    nonisolated static func rebuildScore(_ db: Database, historyID: UUID, now: Date = Date()) throws {
        let nowStamp = now.timeIntervalSince1970
        // Cached statements: the first open after the migration runs this for every row.
        guard let row = try Row.fetchOne(
            db.cachedStatement(sql: "SELECT visitCount, foldedCount, foldedWeight, foldedLastVisit FROM browserHistory WHERE id = ?"),
            arguments: [historyID]
        ) else { return }
        var events = try Row.fetchAll(
            db.cachedStatement(sql: "SELECT visitedAt, weight FROM browserHistoryVisit WHERE historyID = ?"), arguments: [historyID]
        ).map { visit in
            (at: min(try decode(Double.self, column: "visitedAt", from: visit), nowStamp),
             weight: try decode(Double.self, column: "weight", from: visit))
        }
        if let foldedAt = try decode(Double?.self, column: "foldedLastVisit", from: row),
           try decode(Int.self, column: "foldedCount", from: row) > 0 {
            events.append((at: min(foldedAt, nowStamp), weight: try decode(Double.self, column: "foldedWeight", from: row)))
        }
        let at = events.map(\.at).max()
        let score = at.map { at in events.reduce(0) { $0 + decayed($1.weight, from: $1.at, to: at) } } ?? 0
        let key: Double? = if let at, score > 0, score.isFinite { log2(score) + at / scoreHalfLife } else { nil }
        try db.cachedStatement(
            sql: "UPDATE browserHistory SET score = ?, scoreAt = ?, scoreKey = ?, scoreVisitCount = visitCount WHERE id = ?"
        ).execute(arguments: [score.isFinite ? score : 0, at, key, historyID])
    }

    /// Rebuilds the score of every row whose visits changed without it: rows an older build
    /// or an import wrote, and rows a range clear rewrote (`mac-address-suggestions` D1).
    /// Count without visit rows is reconciled first, so it seeds the score.
    nonisolated static func repairScores(_ db: Database, profileID: String? = nil, now: Date = Date()) throws {
        var sql = """
        SELECT id, lastVisit, visitCount, foldedCount, foldedLastVisit,
            (SELECT COUNT(*) FROM browserHistoryVisit WHERE historyID = browserHistory.id) AS rowCount,
            (SELECT MAX(visitedAt) FROM browserHistoryVisit WHERE historyID = browserHistory.id) AS maxVisited
        FROM browserHistory
        WHERE visitCount != scoreVisitCount
        """
        var arguments: StatementArguments = []
        if let profileID {
            sql += " AND profileID = ?"
            arguments = [profileID]
        }
        for row in try Row.fetchAll(db, sql: sql, arguments: arguments) {
            try reconcileOneHistoryAggregate(db, row)
            try rebuildScore(db, historyID: try decode(UUID.self, column: "id", from: row), now: now)
        }
    }

    /// Inserts at the end of `profileID`, or updates the title of the exact URL already stored there.
    /// A duplicate keeps the existing id, sort order, and created time.
    func addBookmark(
        url: URL,
        title: String,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Bookmark {
        try Self.rejectPrivate(privacy)
        let web = try Self.validatedWebURL(url)
        let storedTitle = try Self.boundedTitle(title, fallbackHost: web.host)
        let profile = profileID.uuidString
        let bookmark: Bookmark = try write { db in
            guard try Self.profileExists(profileID, db) else { throw LibraryError.profileMissing }
            let nextRow = try Row.fetchOne(
                db,
                sql: """
                SELECT COALESCE(MAX(sortOrder), -1) + 1 AS nextOrder
                FROM browserBookmark WHERE profileID = ?
                """,
                arguments: [profile]
            )
            let next = try nextRow.map { try Self.decode(Int.self, column: "nextOrder", from: $0) } ?? 0
            try db.execute(
                sql: """
                INSERT INTO browserBookmark (id, url, title, sortOrder, created, profileID)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(profileID, url) DO UPDATE SET title = excluded.title
                """,
                arguments: [UUID(), web.absolute, storedTitle, next, Date().timeIntervalSince1970, profile]
            )
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, url, title, sortOrder, created
                FROM browserBookmark WHERE url = ? AND profileID = ?
                """,
                arguments: [web.absolute, profile]
            ) else { throw LibraryError.writeFailed }
            return try Self.bookmark(row)
        }
        return bookmark
    }

    func renameBookmark(
        id: UUID,
        title: String,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> Bookmark {
        try Self.rejectPrivate(privacy)
        let storedTitle = try Self.boundedTitle(title, fallbackHost: nil)
        let profile = profileID.uuidString
        return try write { db in
            guard try Row.fetchOne(
                db,
                sql: "SELECT id FROM browserBookmark WHERE id = ? AND profileID = ?",
                arguments: [id, profile]
            ) != nil else { throw LibraryError.bookmarkMissing }
            try db.execute(
                sql: "UPDATE browserBookmark SET title = ? WHERE id = ? AND profileID = ?",
                arguments: [storedTitle, id, profile]
            )
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, url, title, sortOrder, created
                FROM browserBookmark WHERE id = ? AND profileID = ?
                """,
                arguments: [id, profile]
            ) else { throw LibraryError.writeFailed }
            return try Self.bookmark(row)
        }
    }

    func removeBookmark(id: UUID, privacy: Privacy, profileID: UUID = BrowserProfile.personalID) throws {
        try Self.rejectPrivate(privacy)
        try write { db in
            try db.execute(
                sql: "DELETE FROM browserBookmark WHERE id = ? AND profileID = ?",
                arguments: [id, profileID.uuidString]
            )
            guard db.changesCount == 1 else { throw LibraryError.bookmarkMissing }
        }
    }

    /// `ids` must be exactly the current bookmark ids of `profileID`, each once. Order becomes `sortOrder`.
    /// Any other list throws `invalidPermutation` and leaves rows unchanged.
    func reorderBookmarks(
        ids: [UUID],
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws {
        try Self.rejectPrivate(privacy)
        try write { db in
            let idRows = try Row.fetchAll(
                db,
                sql: """
                SELECT id FROM browserBookmark
                WHERE profileID = ?
                ORDER BY sortOrder ASC, id ASC
                """,
                arguments: [profileID.uuidString]
            )
            let existing: [UUID]
            do {
                existing = try idRows.map { try $0.decode(UUID.self, forColumn: "id") }
            } catch let error as LibraryError {
                throw error
            } catch {
                throw LibraryError.readFailed
            }
            guard existing.count == ids.count, Set(existing) == Set(ids) else {
                throw LibraryError.invalidPermutation
            }
            for (index, id) in ids.enumerated() {
                try db.execute(
                    sql: "UPDATE browserBookmark SET sortOrder = ? WHERE id = ?",
                    arguments: [index, id]
                )
            }
        }
    }

    /// Ascending `sortOrder`, then id, within `profileID`.
    func bookmarks(profileID: UUID = BrowserProfile.personalID) throws -> [Bookmark] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, url, title, sortOrder, created
                FROM browserBookmark
                WHERE profileID = ?
                ORDER BY sortOrder ASC, id ASC
                """,
                arguments: [profileID.uuidString]
            )
            return try rows.map(Self.bookmark)
        }
    }

    /// Personal first, then profiles in insertion order.
    func profiles() throws -> [BrowserProfile] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, name, symbol, color, selectedTabID, selectedGroupID, hasTabSession
                FROM browserProfile
                ORDER BY rowid
                """
            )
            return try rows.map(Self.profile)
        }
    }

    func createProfile(
        name: String,
        symbol: String = "person.fill",
        color: String = "blue"
    ) throws -> BrowserProfile {
        let storedName = try Self.validatedProfileName(name)
        let storedSymbol = try Self.validatedProfileMark(symbol)
        let storedColor = try Self.validatedProfileMark(color)
        let id = UUID()
        return try write { db in
            try db.execute(
                sql: "INSERT INTO browserProfile (id, name, symbol, color) VALUES (?, ?, ?, ?)",
                arguments: [id.uuidString, storedName, storedSymbol, storedColor]
            )
            return try Self.fetchProfile(id: id, db)
        }
    }

    func renameProfile(id: UUID, name: String) throws -> BrowserProfile {
        let storedName = try Self.validatedProfileName(name)
        return try write { db in
            guard try Self.profileExists(id, db) else { throw LibraryError.profileMissing }
            try db.execute(
                sql: "UPDATE browserProfile SET name = ? WHERE id = ?",
                arguments: [storedName, id.uuidString]
            )
            return try Self.fetchProfile(id: id, db)
        }
    }

    func setProfileAppearance(id: UUID, symbol: String, color: String) throws -> BrowserProfile {
        let storedSymbol = try Self.validatedProfileMark(symbol)
        let storedColor = try Self.validatedProfileMark(color)
        return try write { db in
            guard try Self.profileExists(id, db) else { throw LibraryError.profileMissing }
            try db.execute(
                sql: "UPDATE browserProfile SET symbol = ?, color = ? WHERE id = ?",
                arguments: [storedSymbol, storedColor, id.uuidString]
            )
            return try Self.fetchProfile(id: id, db)
        }
    }

    /// Removes the profile's history, bookmarks, Reading List, tab groups, site Shields, and
    /// space appearance in one transaction. Playlist items that referenced it become
    /// profile-less via the foreign key. Personal's Shields rows live in `browserSiteShield`
    /// and are unreachable here: deleting Personal throws first.
    /// Does not touch the website data store; that is `ProfileDataStores`.
    /// Personal cannot be deleted.
    func deleteProfile(id: UUID) throws {
        guard id != BrowserProfile.personalID else { throw LibraryError.personalProfileUndeletable }
        let profile = id.uuidString
        try write { db in
            guard try Self.profileExists(id, db) else { throw LibraryError.profileMissing }
            for table in ["browserHistory", "browserBookmark", "browserReadingList"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE profileID = ?", arguments: [profile])
            }
            try db.execute(sql: "DELETE FROM browserSiteShieldProfile WHERE profileID = ?", arguments: [profile])
            try db.execute(
                sql: """
                DELETE FROM spaceAppearance
                WHERE groupID IN (SELECT id FROM browserTabGroup WHERE profileID = ?)
                """,
                arguments: [profile]
            )
            try db.execute(sql: "DELETE FROM browserTabGroup WHERE profileID = ?", arguments: [profile])
            try db.execute(sql: "DELETE FROM browserProfile WHERE id = ?", arguments: [profile])
            guard db.changesCount == 1 else { throw LibraryError.writeFailed }
        }
    }

    /// Newest `created` first. A second add of the same `(profileID, url)` updates title and summary.
    /// Summary is capped at 500 characters. A nil thumbnail leaves a stored thumbnail in place.
    @discardableResult
    func addToReadingList(
        url: URL,
        title: String,
        summary: String = "",
        thumbnail: Data? = nil,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> BrowserReadingListEntry {
        try Self.rejectPrivate(privacy)
        let web = try Self.validatedWebURL(url)
        let storedTitle = try Self.boundedTitle(title, fallbackHost: web.host)
        let storedSummary = String(summary.prefix(Self.maximumReadingListSummaryLength))
        let profile = profileID.uuidString
        return try write { db in
            guard try Self.profileExists(profileID, db) else { throw LibraryError.profileMissing }
            try db.execute(
                sql: """
                INSERT INTO browserReadingList
                    (id, profileID, url, title, summary, thumbnail, created, isRead)
                VALUES (?, ?, ?, ?, ?, ?, ?, 0)
                ON CONFLICT(profileID, url) DO UPDATE SET
                    title = excluded.title,
                    summary = excluded.summary,
                    thumbnail = COALESCE(excluded.thumbnail, browserReadingList.thumbnail)
                """,
                arguments: [
                    UUID(),
                    profile,
                    web.absolute,
                    storedTitle,
                    storedSummary,
                    thumbnail,
                    Date().timeIntervalSince1970,
                ]
            )
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, url, title, summary, thumbnail, created, isRead
                FROM browserReadingList
                WHERE profileID = ? AND url = ?
                """,
                arguments: [profile, web.absolute]
            ) else { throw LibraryError.writeFailed }
            return try Self.readingListEntry(row)
        }
    }

    func readingList(profileID: UUID = BrowserProfile.personalID) throws -> [BrowserReadingListEntry] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, url, title, summary, thumbnail, created, isRead
                FROM browserReadingList
                WHERE profileID = ?
                ORDER BY created DESC, id ASC
                """,
                arguments: [profileID.uuidString]
            )
            return try rows.map(Self.readingListEntry)
        }
    }

    func setReadingListRead(
        id: UUID,
        isRead: Bool,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws {
        try Self.rejectPrivate(privacy)
        let profile = profileID.uuidString
        try write { db in
            guard try Row.fetchOne(
                db,
                sql: "SELECT id FROM browserReadingList WHERE id = ? AND profileID = ?",
                arguments: [id, profile]
            ) != nil else { throw LibraryError.readingListMissing }
            try db.execute(
                sql: "UPDATE browserReadingList SET isRead = ? WHERE id = ? AND profileID = ?",
                arguments: [isRead, id, profile]
            )
        }
    }

    func removeReadingList(
        id: UUID,
        privacy: Privacy,
        profileID: UUID = BrowserProfile.personalID
    ) throws {
        try Self.rejectPrivate(privacy)
        try write { db in
            try db.execute(
                sql: "DELETE FROM browserReadingList WHERE id = ? AND profileID = ?",
                arguments: [id, profileID.uuidString]
            )
            guard db.changesCount == 1 else { throw LibraryError.readingListMissing }
        }
    }

    @discardableResult
    func createTabGroup(
        name: String,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> BrowserTabGroup {
        try write { db in
            guard try Self.profileExists(profileID, db) else { throw LibraryError.profileMissing }
            let stored = try Self.validatedGroupName(name, profileID: profileID, excluding: nil, db)
            let id = UUID()
            try db.execute(
                sql: """
                INSERT INTO browserTabGroup (id, profileID, name, selectedTabID)
                VALUES (?, ?, ?, NULL)
                """,
                arguments: [id.uuidString, profileID.uuidString, stored]
            )
            return BrowserTabGroup(id: id, profileID: profileID, name: stored, selectedTabID: nil)
        }
    }

    @discardableResult
    func renameTabGroup(
        id: UUID,
        name: String,
        profileID: UUID = BrowserProfile.personalID
    ) throws -> BrowserTabGroup {
        try write { db in
            guard try Row.fetchOne(
                db,
                sql: "SELECT id FROM browserTabGroup WHERE id = ? AND profileID = ?",
                arguments: [id.uuidString, profileID.uuidString]
            ) != nil else { throw LibraryError.tabGroupMissing }
            let stored = try Self.validatedGroupName(name, profileID: profileID, excluding: id, db)
            try db.execute(
                sql: "UPDATE browserTabGroup SET name = ? WHERE id = ? AND profileID = ?",
                arguments: [stored, id.uuidString, profileID.uuidString]
            )
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, profileID, name, selectedTabID
                FROM browserTabGroup WHERE id = ? AND profileID = ?
                """,
                arguments: [id.uuidString, profileID.uuidString]
            ) else { throw LibraryError.tabGroupMissing }
            return try Self.tabGroup(row)
        }
    }

    /// Also deletes the Mac-only `spaceAppearance` row and clears the profile selection when it pointed here.
    func deleteTabGroup(id: UUID, profileID: UUID = BrowserProfile.personalID) throws {
        let group = id.uuidString
        let profile = profileID.uuidString
        try write { db in
            guard try Row.fetchOne(
                db,
                sql: "SELECT id FROM browserTabGroup WHERE id = ? AND profileID = ?",
                arguments: [group, profile]
            ) != nil else { throw LibraryError.tabGroupMissing }
            try db.execute(sql: "DELETE FROM spaceAppearance WHERE groupID = ?", arguments: [group])
            try db.execute(
                sql: "UPDATE browserProfile SET selectedGroupID = NULL WHERE id = ? AND selectedGroupID = ?",
                arguments: [profile, group]
            )
            try db.execute(
                sql: "DELETE FROM browserTabGroup WHERE id = ? AND profileID = ?",
                arguments: [group, profile]
            )
            guard db.changesCount == 1 else { throw LibraryError.tabGroupMissing }
        }
    }

    func tabGroups(profileID: UUID = BrowserProfile.personalID) throws -> [BrowserTabGroup] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, profileID, name, selectedTabID
                FROM browserTabGroup
                WHERE profileID = ?
                ORDER BY rowid
                """,
                arguments: [profileID.uuidString]
            )
            return try rows.map(Self.tabGroup)
        }
    }

    func setSpaceAppearance(groupID: UUID, symbol: String, color: String) throws {
        let storedSymbol = try Self.validatedProfileMark(symbol)
        let storedColor = try Self.validatedProfileMark(color)
        try write { db in
            guard try Row.fetchOne(
                db,
                sql: "SELECT id FROM browserTabGroup WHERE id = ?",
                arguments: [groupID.uuidString]
            ) != nil else { throw LibraryError.tabGroupMissing }
            try db.execute(
                sql: """
                INSERT INTO spaceAppearance (groupID, symbol, color) VALUES (?, ?, ?)
                ON CONFLICT(groupID) DO UPDATE SET
                    symbol = excluded.symbol,
                    color = excluded.color
                """,
                arguments: [groupID.uuidString, storedSymbol, storedColor]
            )
        }
    }

    func spaceAppearance(groupID: UUID) throws -> SpaceAppearance? {
        try read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT symbol, color FROM spaceAppearance WHERE groupID = ?",
                arguments: [groupID.uuidString]
            ) else { return nil }
            let symbol = try Self.decode(String.self, column: "symbol", from: row)
            let color = try Self.decode(String.self, column: "color", from: row)
            guard !symbol.isEmpty, !color.isEmpty else { throw LibraryError.readFailed }
            return SpaceAppearance(groupID: groupID, symbol: symbol, color: color)
        }
    }

    /// Host is trimmed and stored as written. Registrable-domain folding is `siteShields`.
    func siteShield(for host: String) throws -> BrowserSiteShield? {
        try siteShields.fetch(host: host)
    }

    func setSiteShield(_ shield: BrowserSiteShield) throws {
        try siteShields.upsert(shield)
    }

    /// Inserts or replaces one finished normal download. Private browsing is refused.
    /// A failed or cancelled row stores no destination, so it cannot be read back as a completed file.
    func recordDownload(_ record: DownloadRecord, privacy: Privacy) throws {
        try Self.rejectPrivate(privacy)
        let web = try Self.validatedWebURL(record.sourceURL)
        guard record.date.timeIntervalSince1970.isFinite else { throw LibraryError.invalidTimestamp }
        let name = try Self.validatedDownloadName(record.name)
        let state = try Self.validatedDownloadState(record.state)
        let path = try Self.validatedDownloadPath(record.destinationPath, state: state)
        let error = Self.boundedDownloadError(record.error)
        let bookmark = Self.boundedDownloadBookmark(record.destinationBookmark, state: state)
        let policy = try Self.policyColumns(record)
        try write { db in
            try db.execute(
                sql: """
                INSERT INTO browserDownload (
                    id, name, sourceURL, destinationPath, destinationBookmark, created, state, error,
                    initiatingHost, shieldsEnabled, adsLevel
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    sourceURL = excluded.sourceURL,
                    destinationPath = excluded.destinationPath,
                    destinationBookmark = excluded.destinationBookmark,
                    created = excluded.created,
                    state = excluded.state,
                    error = excluded.error,
                    initiatingHost = excluded.initiatingHost,
                    shieldsEnabled = excluded.shieldsEnabled,
                    adsLevel = excluded.adsLevel
                """,
                arguments: [
                    record.id,
                    name,
                    web.absolute,
                    path,
                    bookmark,
                    record.date.timeIntervalSince1970,
                    state,
                    error,
                    policy.host,
                    policy.enabled,
                    policy.level,
                ]
            )
        }
    }

    /// Newest first. A row whose state or URL cannot be read fails the whole read.
    func downloads() throws -> [DownloadRecord] {
        try read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, name, sourceURL, destinationPath, destinationBookmark, created, state, error,
                       initiatingHost, shieldsEnabled, adsLevel
                FROM browserDownload
                ORDER BY created DESC, id ASC
                """
            )
            return try rows.map(Self.downloadRecord)
        }
    }

    /// Removes one normal-window row. A missing id leaves the table unchanged.
    func removeDownload(id: UUID, privacy: Privacy) throws {
        try Self.rejectPrivate(privacy)
        try write { db in
            try db.execute(
                sql: "DELETE FROM browserDownload WHERE id = ?",
                arguments: [id]
            )
        }
    }

    nonisolated private static func make(
        at fileURL: URL,
        enforcePermissions: @escaping PermissionEnforcer
    ) throws -> BrowserLibraryStore {
        let path = try localDatabasePath(fileURL)
        try ownParentDirectory(of: fileURL)
        do {
            var config = Configuration()
            config.journalMode = .wal
            config.foreignKeysEnabled = true
            let queue = try DatabaseQueue(path: path, configuration: config)
            var migrator = DatabaseMigrator()
            migrator.eraseDatabaseOnSchemaChange = false
            BrowserLibraryMigrations.register(on: &migrator)
            try migrator.migrate(queue)
            // Scores the migration seeded, or an older build or an import left behind. A
            // ranking cache never keeps the library from opening: a failed repair leaves the
            // rows behind and runs again on the next open.
            try? queue.write { db in try repairScores(db) }
            try enforcePermissions(path, .openFailed)
            return BrowserLibraryStore(queue: queue, enforcePermissions: enforcePermissions)
        } catch let error as LibraryError {
            throw error
        } catch {
            throw LibraryError.openFailed
        }
    }

    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        let enforcePermissions = self.enforcePermissions
        let path = queue.path
        do {
            return try queue.write { db in
                let value = try updates(db)
                // After the statement, so a sidecar created by this transaction is included.
                // A throw here aborts the transaction; nothing is committed and then reported failed.
                try enforcePermissions(path, .writeFailed)
                return value
            }
        } catch let error as LibraryError {
            throw error
        } catch let error as TabGroupError {
            throw error
        } catch {
            throw LibraryError.writeFailed
        }
    }

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        do {
            return try queue.read(value)
        } catch let error as LibraryError {
            throw error
        } catch let error as TabGroupError {
            throw error
        } catch {
            throw LibraryError.readFailed
        }
    }

    nonisolated private static func rejectPrivate(_ privacy: Privacy) throws {
        if privacy == .privateBrowsing {
            throw LibraryError.privateBrowsingRejected
        }
    }

    nonisolated private static func validatedDownloadName(_ name: String) throws -> String {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.hasPrefix("."),
              name.utf8.count <= 200
        else { throw LibraryError.invalidTitle }
        return name
    }

    nonisolated private static func validatedDownloadState(_ state: String) throws -> String {
        switch state {
        case DownloadRecord.completed, DownloadRecord.failed, DownloadRecord.cancelled:
            return state
        default:
            throw LibraryError.writeFailed
        }
    }

    /// Completed rows may name a file. Failed and cancelled rows never do.
    nonisolated private static func validatedDownloadPath(_ path: String?, state: String) throws -> String? {
        guard state == DownloadRecord.completed else { return nil }
        guard let path, !path.isEmpty, !path.contains("\0"), path.utf8.count <= 4_096 else {
            throw LibraryError.writeFailed
        }
        return path
    }

    nonisolated private static func boundedDownloadError(_ error: String?) -> String? {
        guard let error else { return nil }
        let trimmed = error.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.count <= 500 { return trimmed }
        var result = ""
        for character in trimmed {
            let next = result + String(character)
            if next.utf8.count > 500 { break }
            result = next
        }
        return result
    }

    nonisolated private static func boundedDownloadBookmark(_ data: Data?, state: String) -> Data? {
        guard state == DownloadRecord.completed, let data, !data.isEmpty, data.count <= 1_048_576 else {
            return nil
        }
        return data
    }

    nonisolated private static func downloadRecord(_ row: Row) throws -> DownloadRecord {
        let id = try decode(UUID.self, column: "id", from: row)
        let name = try decode(String.self, column: "name", from: row)
        let rawURL = try decode(String.self, column: "sourceURL", from: row)
        let path = try row.decode(String?.self, forColumn: "destinationPath")
        let bookmark = try row.decode(Data?.self, forColumn: "destinationBookmark")
        let stamp = try decode(Double.self, column: "created", from: row)
        let state = try decode(String.self, column: "state", from: row)
        let error = try row.decode(String?.self, forColumn: "error")
        guard stamp.isFinite,
              let validatedName = try? validatedDownloadName(name),
              let url = persistedWebURL(rawURL),
              state == DownloadRecord.completed
                || state == DownloadRecord.failed
                || state == DownloadRecord.cancelled
        else { throw LibraryError.readFailed }
        let storedPath = state == DownloadRecord.completed ? path : nil
        let storedBookmark = state == DownloadRecord.completed ? bookmark : nil
        let initiatingHost = try row.decode(String?.self, forColumn: "initiatingHost")
        let shieldsEnabled = try row.decode(Bool?.self, forColumn: "shieldsEnabled")
        let adsLevel = try row.decode(String?.self, forColumn: "adsLevel")
        return DownloadRecord(
            id: id,
            name: validatedName,
            sourceURL: url,
            destinationPath: storedPath,
            destinationBookmark: storedBookmark,
            date: Date(timeIntervalSince1970: stamp),
            state: state,
            error: error,
            initiatingHost: initiatingHost,
            shieldsEnabled: shieldsEnabled,
            adsLevel: adsLevel
        )
    }

    /// All three fields together, or all null. A partial snapshot is not a policy.
    private struct PolicyColumns: Sendable {
        var host: String?
        var enabled: Bool?
        var level: String?
    }

    nonisolated private static func policyColumns(_ record: DownloadRecord) throws -> PolicyColumns {
        switch (record.initiatingHost, record.shieldsEnabled, record.adsLevel) {
        case (nil, nil, nil):
            return PolicyColumns(host: nil, enabled: nil, level: nil)
        case let (host?, enabled?, level?):
            return PolicyColumns(
                host: try validatedPolicyHost(host),
                enabled: enabled,
                level: try validatedPolicyLevel(level)
            )
        default:
            throw LibraryError.writeFailed
        }
    }

    nonisolated private static func validatedPolicyHost(_ host: String) throws -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(" "),
              trimmed.utf8.count <= 253
        else { throw LibraryError.writeFailed }
        return trimmed
    }

    nonisolated private static func validatedPolicyLevel(_ level: String) throws -> String {
        guard level == SiteShieldSettings.AdsLevel.standard.rawValue
                || level == SiteShieldSettings.AdsLevel.aggressive.rawValue
        else { throw LibraryError.writeFailed }
        return level
    }

    nonisolated static func validatedWebURL(_ url: URL) throws -> (absolute: String, host: String) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw LibraryError.invalidURL
        }
        guard parts.scheme?.lowercased() == "http" || parts.scheme?.lowercased() == "https",
              let host = parts.host,
              !host.isEmpty,
              parts.user == nil,
              parts.password == nil
        else { throw LibraryError.invalidURL }
        let absolute = url.absoluteString
        guard (1...maximumURLLength).contains(absolute.count) else { throw LibraryError.invalidURL }
        return (absolute, host)
    }

    nonisolated static func boundedTitle(_ title: String, fallbackHost: String?) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = trimmed.isEmpty ? (fallbackHost ?? "") : trimmed
        guard (1...maximumTitleLength).contains(chosen.count),
              chosen.utf8.count <= maximumTitleUTF8Bytes
        else { throw LibraryError.invalidTitle }
        return chosen
    }

    /// Wraps `query` for a literal substring match. `\`, `%`, and `_` are escaped.
    nonisolated private static func literalLikePattern(_ query: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(query.count)
        for character in query {
            if character == "\\" || character == "%" || character == "_" {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        return "%\(escaped)%"
    }

    /// A prefix pattern: the escaped needle, then `%`. No leading wildcard.
    nonisolated private static func likePrefixPattern(_ needle: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(needle.count + 1)
        for character in needle {
            if character == "\\" || character == "%" || character == "_" {
                escaped.append("\\")
            }
            escaped.append(character)
        }
        escaped.append("%")
        return escaped
    }

    nonisolated private static func historyEntry(_ row: Row) throws -> HistoryEntry {
        let id = try decode(UUID.self, column: "id", from: row)
        let raw = try decode(String.self, column: "url", from: row)
        let title = try decode(String.self, column: "title", from: row)
        let visitCount = try decode(Int.self, column: "visitCount", from: row)
        let stamp = try decode(Double.self, column: "lastVisit", from: row)
        guard stamp.isFinite,
              visitCount > 0,
              persistedTitle(title),
              let url = persistedWebURL(raw)
        else { throw LibraryError.readFailed }
        var entry = HistoryEntry(
            id: id,
            url: url,
            title: title,
            visitCount: visitCount,
            lastVisit: Date(timeIntervalSince1970: stamp)
        )
        if row.hasColumn("score"), let score = try? decode(Double.self, column: "score", from: row), score.isFinite {
            entry.score = score
            entry.scoreAt = (try? decode(Double?.self, column: "scoreAt", from: row))?.flatMap { $0 }.map(Date.init(timeIntervalSince1970:))
        }
        return entry
    }

    nonisolated private static func bookmark(_ row: Row) throws -> Bookmark {
        let id = try decode(UUID.self, column: "id", from: row)
        let raw = try decode(String.self, column: "url", from: row)
        let title = try decode(String.self, column: "title", from: row)
        let sortOrder = try decode(Int.self, column: "sortOrder", from: row)
        let stamp = try decode(Double.self, column: "created", from: row)
        guard stamp.isFinite,
              sortOrder >= 0,
              persistedTitle(title),
              let url = persistedWebURL(raw)
        else { throw LibraryError.readFailed }
        return Bookmark(
            id: id,
            url: url,
            title: title,
            sortOrder: sortOrder,
            created: Date(timeIntervalSince1970: stamp)
        )
    }

    nonisolated static func decode<Value: DatabaseValueConvertible>(
        _ type: Value.Type,
        column: String,
        from row: Row
    ) throws -> Value {
        do {
            return try row.decode(type, forColumn: column)
        } catch let error as LibraryError {
            throw error
        } catch {
            throw LibraryError.readFailed
        }
    }

    nonisolated private static func validatedProfileName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maximumTitleLength).contains(trimmed.count),
              trimmed.utf8.count <= maximumTitleUTF8Bytes
        else { throw LibraryError.invalidProfileName }
        return trimmed
    }

    nonisolated static func validatedProfileMark(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maximumTitleLength).contains(trimmed.count),
              trimmed.utf8.count <= maximumTitleUTF8Bytes
        else { throw LibraryError.invalidProfileAppearance }
        return trimmed
    }

    /// Trim, then 1...60 characters. Uniqueness is `localizedCaseInsensitiveCompare` within the profile.
    /// SQL `UNIQUE(profileID, name)` is case-sensitive, so this check is what refuses `News` / `news`.
    nonisolated static func validatedGroupName(
        _ raw: String,
        profileID: UUID,
        excluding: UUID?,
        _ db: Database
    ) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= maximumTabGroupNameLength else { throw TabGroupError.invalidName }
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT id, name FROM browserTabGroup WHERE profileID = ?",
            arguments: [profileID.uuidString]
        )
        for row in rows {
            let existingID = try decode(String.self, column: "id", from: row)
            let existingName = try decode(String.self, column: "name", from: row)
            if let excluding, existingID == excluding.uuidString { continue }
            if existingName.localizedCaseInsensitiveCompare(name) == .orderedSame {
                throw TabGroupError.duplicateName
            }
        }
        return name
    }

    nonisolated static func profileExists(_ id: UUID, _ db: Database) throws -> Bool {
        try Row.fetchOne(
            db,
            sql: "SELECT id FROM browserProfile WHERE id = ?",
            arguments: [id.uuidString]
        ) != nil
    }

    nonisolated private static func fetchProfile(id: UUID, _ db: Database) throws -> BrowserProfile {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT id, name, symbol, color, selectedTabID, selectedGroupID, hasTabSession
            FROM browserProfile WHERE id = ?
            """,
            arguments: [id.uuidString]
        ) else { throw LibraryError.readFailed }
        return try profile(row)
    }

    nonisolated private static func profile(_ row: Row) throws -> BrowserProfile {
        let rawID = try decode(String.self, column: "id", from: row)
        guard let id = UUID(uuidString: rawID) else { throw LibraryError.readFailed }
        let name = try decode(String.self, column: "name", from: row)
        let symbol = try decode(String.self, column: "symbol", from: row)
        let color = try decode(String.self, column: "color", from: row)
        let selectedTabID = try optionalBlobUUID(column: "selectedTabID", from: row)
        let selectedGroupID = try optionalTextUUID(column: "selectedGroupID", from: row)
        let hasTabSession = try decode(Bool.self, column: "hasTabSession", from: row)
        guard !name.isEmpty, !symbol.isEmpty, !color.isEmpty else { throw LibraryError.readFailed }
        return BrowserProfile(
            id: id,
            name: name,
            symbol: symbol,
            color: color,
            selectedTabID: selectedTabID,
            selectedGroupID: selectedGroupID,
            hasTabSession: hasTabSession
        )
    }

    nonisolated private static func readingListEntry(_ row: Row) throws -> BrowserReadingListEntry {
        let id = try decode(UUID.self, column: "id", from: row)
        let raw = try decode(String.self, column: "url", from: row)
        let title = try decode(String.self, column: "title", from: row)
        let summary = try decode(String.self, column: "summary", from: row)
        let thumbnail = try optionalData(column: "thumbnail", from: row)
        let stamp = try decode(Double.self, column: "created", from: row)
        let isRead = try decode(Bool.self, column: "isRead", from: row)
        guard stamp.isFinite,
              persistedTitle(title),
              summary.count <= maximumReadingListSummaryLength,
              let url = persistedWebURL(raw)
        else { throw LibraryError.readFailed }
        return BrowserReadingListEntry(
            id: id,
            url: url,
            title: title,
            summary: summary,
            thumbnail: thumbnail,
            created: Date(timeIntervalSince1970: stamp),
            isRead: isRead
        )
    }

    nonisolated private static func tabGroup(_ row: Row) throws -> BrowserTabGroup {
        let rawID = try decode(String.self, column: "id", from: row)
        let rawProfile = try decode(String.self, column: "profileID", from: row)
        let name = try decode(String.self, column: "name", from: row)
        guard let id = UUID(uuidString: rawID),
              let profileID = UUID(uuidString: rawProfile),
              !name.isEmpty,
              name.count <= maximumTabGroupNameLength
        else { throw LibraryError.readFailed }
        let selectedTabID = try optionalBlobUUID(column: "selectedTabID", from: row)
        return BrowserTabGroup(id: id, profileID: profileID, name: name, selectedTabID: selectedTabID)
    }

    nonisolated private static func optionalBlobUUID(column: String, from row: Row) throws -> UUID? {
        do {
            return try row.decode(UUID?.self, forColumn: column)
        } catch let error as LibraryError {
            throw error
        } catch {
            throw LibraryError.readFailed
        }
    }

    nonisolated private static func optionalTextUUID(column: String, from row: Row) throws -> UUID? {
        let raw: String?
        do {
            raw = try row.decode(String?.self, forColumn: column)
        } catch let error as LibraryError {
            throw error
        } catch {
            throw LibraryError.readFailed
        }
        guard let raw else { return nil }
        guard let id = UUID(uuidString: raw) else { throw LibraryError.readFailed }
        return id
    }

    nonisolated private static func optionalData(column: String, from row: Row) throws -> Data? {
        do {
            return try row.decode(Data?.self, forColumn: column)
        } catch let error as LibraryError {
            throw error
        } catch {
            throw LibraryError.readFailed
        }
    }

    nonisolated private static func persistedTitle(_ title: String) -> Bool {
        (1...maximumTitleLength).contains(title.count)
            && title.utf8.count <= maximumTitleUTF8Bytes
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated private static func persistedWebURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              (try? validatedWebURL(url)) != nil
        else { return nil }
        return url
    }

    /// `DatabaseQueue` opens `URL.path` and ignores the URL's scheme and host.
    /// Only an absolute `file` URL with no foreign host is accepted, so a remote URL
    /// cannot create or open a different local file that happens to share that path.
    nonisolated private static func localDatabasePath(_ fileURL: URL) throws -> String {
        guard fileURL.isFileURL, fileURL.path.hasPrefix("/") else {
            throw LibraryError.openFailed
        }
        if let host = fileURL.host, !host.isEmpty,
           host.caseInsensitiveCompare("localhost") != .orderedSame {
            throw LibraryError.openFailed
        }
        return fileURL.path
    }

    nonisolated private static func ownParentDirectory(of fileURL: URL) throws {
        let parent = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        } catch {
            throw LibraryError.openFailed
        }
    }

    /// Chmods only paths that already exist: the base database and any `-wal` or `-shm` sidecar, to 0600.
    /// The parent directory is 0700 from `ownParentDirectory`.
    /// SQLite's Unix VFS takes the mode of a WAL or rollback journal from the base database file,
    /// not necessarily the process umask. This check does not describe a sidecar that does not exist yet.
    /// Callers invoke it before commit, so a failure does not change permissions after a committed write.
    nonisolated static func restrictDatabaseFiles(at path: String, failure: LibraryError) throws {
        let manager = FileManager.default
        do {
            for suffix in ["", "-wal", "-shm"] {
                let file = path + suffix
                guard manager.fileExists(atPath: file) else { continue }
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
            }
        } catch let error as LibraryError {
            throw error
        } catch {
            throw failure
        }
    }
}

extension BrowserLibraryStore {
    /// Writes every selected kind of `batch` into `profileID` in one transaction.
    /// The profile is checked before that transaction. A throw rolls the whole import back.
    /// `failAfterBookmarks` is the test seam that runs after bookmarks and before the other kinds.
    /// Pass `rejections` to count only those kinds. `nil` counts Raindrop's untyped skip list.
    /// Bookmarks append in import order. Rain has no bookmark folders, so the folder path is kept in the title.
    /// An existing bookmark URL keeps its title. Reading List upserts and keeps the stored read flag:
    /// the import model has no read flag to apply. History keeps the larger `visitCount` and the later `lastVisit`,
    /// then drops that profile's rows past the newest `maximumHistoryResultCount`.
    func importBatch(
        _ batch: ImportBatch,
        into profileID: UUID,
        kinds: BrowserImportKinds,
        rejections: [BrowserImportRejection]? = nil,
        failAfterBookmarks: Bool = false
    ) throws -> BrowserImportCounts {
        guard kinds.importsAnything else { return .zero }
        let exists = try read { db in try Self.profileExists(profileID, db) }
        guard exists else { throw LibraryError.profileMissing }

        let mergedVisits = BrowserImportRules.mergedHistory(batch.historyByProfile)
        let flatHistory = batch.historyByProfile.reduce(into: 0) { $0 += $1.value.count }
        return try write { db in
            guard try Self.profileExists(profileID, db) else { throw LibraryError.profileMissing }
            var counts = BrowserImportCounts.zero
            if kinds.bookmarks, !batch.bookmarks.isEmpty {
                counts.add(try self.importBookmarks(batch.bookmarks, into: profileID, db: db).counts)
            }
            if failAfterBookmarks {
                throw LibraryError.writeFailed
            }
            if kinds.readingList, !batch.readingList.isEmpty {
                counts.add(try self.importReadingListItems(batch.readingList, into: profileID, db: db))
            }
            if kinds.history, !mergedVisits.isEmpty {
                counts.add(try self.importHistoryVisits(mergedVisits, into: profileID, db: db))
                counts.mergedRows = flatHistory - mergedVisits.count
            }
            if let rejections {
                counts.rejected += BrowserImportRules.rejectedRowCount(in: rejections, kinds: kinds)
            } else {
                counts.rejected += BrowserImportRules.rejectedRowCount(in: batch.skipped)
            }
            return counts
        }
    }

    /// Adds bookmarks not already in the profile (by address), flat, with the folder path in
    /// the title. Returns the counts and the IDs it inserted, for an import's record.
    func importBookmarks(
        _ bookmarks: [ImportedBookmark],
        into profileID: UUID,
        db: Database
    ) throws -> (counts: BrowserImportCounts, inserted: [UUID]) {
        var inserted: [UUID] = []
        let profile = profileID.uuidString
        var counts = BrowserImportCounts.zero
        let nextRow = try Row.fetchOne(
                db,
                sql: """
                SELECT COALESCE(MAX(sortOrder), -1) + 1 AS nextOrder
                FROM browserBookmark WHERE profileID = ?
                """,
                arguments: [profile]
            )
            var nextOrder = try nextRow.map { try Self.decode(Int.self, column: "nextOrder", from: $0) } ?? 0
            for bookmark in bookmarks {
                let web: (absolute: String, host: String)
                let title: String
                do {
                    web = try Self.validatedWebURL(bookmark.url)
                    title = try Self.importedFavoriteTitle(bookmark, host: web.host)
                } catch let error as LibraryError {
                    guard Self.isRejectedImportRow(error) else { throw error }
                    counts.rejected += 1
                    continue
                }
                let existing = try Row.fetchOne(
                    db,
                    sql: "SELECT id FROM browserBookmark WHERE profileID = ? AND url = ?",
                    arguments: [profile, web.absolute]
                )
                if existing != nil {
                    counts.skippedDuplicates += 1
                    continue
                }
                let created = Self.finiteTimestamp(bookmark.addedAt) ?? Date().timeIntervalSince1970
                let id = UUID()
                try db.execute(
                    sql: """
                    INSERT INTO browserBookmark (id, url, title, sortOrder, created, profileID)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [id, web.absolute, title, nextOrder, created, profile]
                )
                inserted.append(id)
                nextOrder += 1
                counts.imported += 1
            }
        return (counts, inserted)
    }

    private func importReadingListItems(
        _ items: [ImportedReadingListItem],
        into profileID: UUID,
        db: Database
    ) throws -> BrowserImportCounts {
        let profile = profileID.uuidString
        var counts = BrowserImportCounts.zero
            for item in items {
                let web: (absolute: String, host: String)
                let title: String
                do {
                    web = try Self.validatedWebURL(item.url)
                    title = try Self.boundedTitle(item.title, fallbackHost: web.host)
                } catch let error as LibraryError {
                    guard Self.isRejectedImportRow(error) else { throw error }
                    counts.rejected += 1
                    continue
                }
                let summary = String((item.summary ?? "").prefix(Self.maximumReadingListSummaryLength))
                if let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT id, title, summary FROM browserReadingList
                    WHERE profileID = ? AND url = ?
                    """,
                    arguments: [profile, web.absolute]
                ) {
                    let id = try Self.decode(UUID.self, column: "id", from: row)
                    let storedTitle = try Self.decode(String.self, column: "title", from: row)
                    let storedSummary = try Self.decode(String.self, column: "summary", from: row)
                    if storedTitle == title && storedSummary == summary {
                        counts.skippedDuplicates += 1
                        continue
                    }
                    try db.execute(
                        sql: """
                        UPDATE browserReadingList SET title = ?, summary = ?
                        WHERE id = ? AND profileID = ?
                        """,
                        arguments: [title, summary, id, profile]
                    )
                    counts.imported += 1
                    continue
                }
                let created = Self.finiteTimestamp(item.addedAt) ?? Date().timeIntervalSince1970
                try db.execute(
                    sql: """
                    INSERT INTO browserReadingList
                        (id, profileID, url, title, summary, thumbnail, created, isRead)
                    VALUES (?, ?, ?, ?, ?, NULL, ?, 0)
                    """,
                    arguments: [UUID(), profile, web.absolute, title, summary, created]
                )
                counts.imported += 1
            }
        return counts
    }

    func importHistoryVisits(
        _ visits: [ImportedHistoryVisit],
        into profileID: UUID,
        db: Database
    ) throws -> BrowserImportCounts {
        let profile = profileID.uuidString
        var counts = BrowserImportCounts.zero
        var changed: [String] = []
        for visit in visits {
                guard let web = try? Self.validatedWebURL(visit.url),
                      visit.visitCount >= 1,
                      visit.lastVisit.timeIntervalSince1970.isFinite
                else {
                    counts.rejected += 1
                    continue
                }
                let incomingTitle = try? Self.boundedTitle(visit.title ?? "", fallbackHost: nil)
                if let row = try Row.fetchOne(
                    db,
                    sql: """
                    SELECT id, title, visitCount, lastVisit FROM browserHistory
                    WHERE profileID = ? AND url = ?
                    """,
                    arguments: [profile, web.absolute]
                ) {
                    let id = try Self.decode(UUID.self, column: "id", from: row)
                    let storedTitle = try Self.decode(String.self, column: "title", from: row)
                    let storedCount = try Self.decode(Int.self, column: "visitCount", from: row)
                    let storedVisit = try Self.decode(Double.self, column: "lastVisit", from: row)
                    let incomingVisit = visit.lastVisit.timeIntervalSince1970
                    let count = max(storedCount, visit.visitCount)
                    let later = incomingVisit > storedVisit
                    let title = later ? (incomingTitle ?? storedTitle) : storedTitle
                    let lastVisit = later ? incomingVisit : storedVisit
                    if count == storedCount && lastVisit == storedVisit && title == storedTitle {
                        counts.skippedDuplicates += 1
                        continue
                    }
                    try db.execute(
                        sql: """
                        UPDATE browserHistory SET title = ?, visitCount = ?, lastVisit = ?
                        WHERE id = ? AND profileID = ?
                        """,
                        arguments: [title, count, lastVisit, id, profile]
                    )
                    changed.append(id.uuidString)
                    counts.imported += 1
                    continue
                }
                let title: String
                do {
                    title = try Self.boundedTitle(visit.title ?? "", fallbackHost: web.host)
                } catch let error as LibraryError {
                    guard Self.isRejectedImportRow(error) else { throw error }
                    counts.rejected += 1
                    continue
                }
                let id = UUID()
                try db.execute(
                    sql: """
                    INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        id,
                        web.absolute,
                        title,
                        visit.visitCount,
                        visit.lastVisit.timeIntervalSince1970,
                        profile,
                    ]
                )
                changed.append(id.uuidString)
                counts.imported += 1
            }
            try db.execute(
                sql: """
                DELETE FROM browserHistory
                WHERE profileID = ? AND rowid NOT IN (
                    SELECT rowid FROM browserHistory
                    WHERE profileID = ?
                    ORDER BY lastVisit DESC, id ASC
                    LIMIT ?
                )
                """,
                arguments: [profile, profile, Self.maximumHistoryResultCount]
            )
            // Imported counts seed the score, capped; a learned score is never lowered.
            try Self.repairScores(db, profileID: profile)
            if !changed.isEmpty {
                let liveRows = try Row.fetchAll(
                    db,
                    sql: "SELECT id FROM browserHistory WHERE profileID = ?",
                    arguments: [profile]
                )
                let live = Set(try liveRows.map { try Self.decode(UUID.self, column: "id", from: $0).uuidString })
                let pruned = changed.reduce(into: 0) { count, id in
                    if !live.contains(id) { count += 1 }
                }
                counts.imported -= pruned
                counts.olderThanHistoryLimit += pruned
            }
        return counts
    }

    nonisolated private static func isRejectedImportRow(_ error: LibraryError) -> Bool {
        switch error {
        case .invalidURL, .invalidTitle, .invalidTimestamp:
            return true
        case .openFailed, .readFailed, .writeFailed, .invalidQuery, .invalidLimit,
             .privateBrowsingRejected, .bookmarkMissing, .invalidPermutation,
             .personalProfileUndeletable, .profileMissing, .invalidProfileName, .invalidProfileAppearance,
             .readingListMissing, .tabGroupMissing, .invalidHost:
            return false
        }
    }

    /// Flat favorites. Folder titles stay in order, separated so the path is still readable.
    nonisolated private static func importedFavoriteTitle(_ bookmark: ImportedBookmark, host: String) throws -> String {
        var parts: [String] = []
        parts.reserveCapacity(bookmark.folderPath.count + 1)
        for folder in bookmark.folderPath {
            let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                parts.append(name)
            }
        }
        let leaf = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !leaf.isEmpty {
            parts.append(leaf)
        }
        return try boundedTitle(parts.joined(separator: " / "), fallbackHost: host)
    }

    nonisolated private static func finiteTimestamp(_ date: Date?) -> Double? {
        guard let stamp = date?.timeIntervalSince1970, stamp.isFinite else { return nil }
        return stamp
    }
}
