// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import GRDB

/// Mac library migrations. `v1-browser-library` stays registered and unchanged.
/// `mac-v2-library-parity` is one transaction: profiles, the history and bookmark
/// rebuild, Reading List, tab groups, site shields, playlist, and space appearance.
/// `mac-v3-downloads` adds the normal-window download table and does not rewrite earlier rows.
/// `mac-v4-download-policy` adds the initiating Shields snapshot. Older rows leave it null.
/// `mac-v5-site-shield-profiles` creates `browserSiteShieldProfile`, which keys every
/// profile other than Personal by (profileID, host). `browserSiteShield` keeps its host-only
/// primary key as Personal's storage, so a build that predates v5 still reads and writes
/// Personal's exceptions on a library this chain migrated.
/// `mac-v6-site-shield-legacy-restore` repairs libraries the in-development v5 rebuilt:
/// non-Personal rows move to the profile table and `browserSiteShield` regains its v2 shape.
/// It is a no-op for every other library.
/// `mac-v7-site-shield-profile-cleanup` removes orphan exceptions and cascades profile deletion.
/// A throw rolls that whole upgrade back and leaves the previous library readable.
/// `mac-v8-history-visits` adds `browserHistoryVisit` so a range clear can drop individual
/// visits, plus `browserHistory.foldedCount` and `browserHistory.foldedLastVisit` for visits
/// kept past the per-URL cap. Guard: a library that already has the table is not rebuilt,
/// each folded column is added only when it is missing, and the `(historyID, visitedAt)`
/// index is created only when it is missing.
/// Identifiers are Mac-only; iOS identifiers are never reused.
/// `eraseDatabaseOnSchemaChange` stays false.
enum BrowserLibraryMigrations {
    static let v1BrowserLibrary = "v1-browser-library"
    static let libraryParity = "mac-v2-library-parity"
    static let downloads = "mac-v3-downloads"
    static let downloadPolicy = "mac-v4-download-policy"
    static let siteShieldProfiles = "mac-v5-site-shield-profiles"
    static let siteShieldLegacyRestore = "mac-v6-site-shield-legacy-restore"

    static let siteShieldProfileCleanup = "mac-v7-site-shield-profile-cleanup"
    static let historyVisits = "mac-v8-history-visits"

    static let mediaCapture = "mac-v9-media-capture"

    static let siteDarkMode = "mac-v10-site-dark-mode"

    /// Import From Browser's records: what each import created, by Rain ID, so Remove This
    /// Import takes back exactly that. No URLs. Older builds skip a migration they don't know.
    static let browserImport = "mac-v11-browser-import"

    /// Address field suggestions (`mac-address-suggestions` D1, D5): a weight on each visit,
    /// the visit score as a cache on each history row, and the picks table. Only adds, with
    /// defaults, so an older build still opens, reads and writes the library.
    static let addressSuggestions = "mac-v12-address-suggestions"

    /// Import From Browser records the sidebar folders it made (`mac-sidebar-folders` F13), so
    /// Remove This Import takes them back: `browserImportItem.kind` also takes `folder`. The
    /// table is rebuilt with the same columns and rows; an older build reads it as before and
    /// skips the kind it doesn't know.
    static let browserImportFolders = "mac-v13-browser-import-folders"

    /// Certificates remembered with Always Visit (`mac-certificate-remember`). A new table
    /// only, so an older build opens the library as before and warns as it always did.
    static let certificateExceptions = "mac-v14-certificate-exceptions"

    static let identifiers = [
        v1BrowserLibrary,
        libraryParity,
        downloads,
        downloadPolicy,
        siteShieldProfiles,
        siteShieldLegacyRestore,
        siteShieldProfileCleanup,
        historyVisits,
        mediaCapture,
        siteDarkMode,
        browserImport,
        addressSuggestions,
        browserImportFolders,
        certificateExceptions,
    ]

    /// `through` stops after that identifier, inclusive. Nil registers the full chain.
    static func register(on migrator: inout DatabaseMigrator, through lastIdentifier: String? = nil) {
        guard includes(v1BrowserLibrary, through: lastIdentifier) else { return }
        migrator.registerMigration(v1BrowserLibrary) { db in
            try migrateV1(db)
        }
        guard includes(libraryParity, through: lastIdentifier) else { return }
        migrator.registerMigration(libraryParity) { db in
            try migrateProfiles(db)
            try migrateReadingList(db)
            try migrateTabGroups(db)
            try migrateSiteShields(db)
            try migratePlaylist(db)
            try migrateSpaceAppearance(db)
        }
        guard includes(downloads, through: lastIdentifier) else { return }
        migrator.registerMigration(downloads) { db in
            try migrateDownloads(db)
        }
        guard includes(downloadPolicy, through: lastIdentifier) else { return }
        migrator.registerMigration(downloadPolicy) { db in
            try migrateDownloadPolicy(db)
        }
        guard includes(siteShieldProfiles, through: lastIdentifier) else { return }
        migrator.registerMigration(siteShieldProfiles) { db in
            try migrateSiteShieldProfiles(db)
        }
        guard includes(siteShieldLegacyRestore, through: lastIdentifier) else { return }
        migrator.registerMigration(siteShieldLegacyRestore) { db in
            try migrateSiteShieldLegacyRestore(db)
        }
        guard includes(siteShieldProfileCleanup, through: lastIdentifier) else { return }
        migrator.registerMigration(siteShieldProfileCleanup) { db in
            try migrateSiteShieldProfileCleanup(db)
        }
        guard includes(historyVisits, through: lastIdentifier) else { return }
        migrator.registerMigration(historyVisits) { db in
            try migrateHistoryVisits(db)
        }
        guard includes(mediaCapture, through: lastIdentifier) else { return }
        migrator.registerMigration(mediaCapture) { db in
            try db.create(table: "browserMediaCapture") { table in
                table.column("profileID", .text).notNull().references("browserProfile", onDelete: .cascade)
                table.column("origin", .text).notNull()
                table.column("device", .text).notNull()
                table.column("choice", .text).notNull()
                table.primaryKey(["profileID", "origin", "device"])
            }
        }
        guard includes(siteDarkMode, through: lastIdentifier) else { return }
        migrator.registerMigration(siteDarkMode) { db in
            try db.execute(sql: """
                CREATE TABLE browserSiteDarkMode (
                    profileID TEXT NOT NULL REFERENCES browserProfile(id) ON DELETE CASCADE,
                    host TEXT NOT NULL, mode TEXT NOT NULL CHECK (mode IN ('on','off')),
                    updated DOUBLE NOT NULL, PRIMARY KEY (profileID, host)
                )
                """)
        }
        guard includes(browserImport, through: lastIdentifier) else { return }
        migrator.registerMigration(browserImport) { db in
            try db.execute(sql: """
                CREATE TABLE browserImportRecord (
                    id TEXT PRIMARY KEY NOT NULL,
                    profileID TEXT NOT NULL REFERENCES browserProfile(id) ON DELETE CASCADE,
                    browserID TEXT NOT NULL,
                    sourceProfile TEXT NOT NULL,
                    started DOUBLE NOT NULL,
                    state TEXT NOT NULL CHECK (state IN ('applying', 'done', 'removed')),
                    report BLOB NOT NULL
                );
                CREATE TABLE browserImportItem (
                    recordID TEXT NOT NULL REFERENCES browserImportRecord(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL CHECK (kind IN ('profile', 'session', 'tab', 'tile', 'readingList', 'bookmark')),
                    rainID TEXT NOT NULL,
                    sourceID TEXT NOT NULL,
                    folderPath TEXT,
                    emoji TEXT,
                    PRIMARY KEY (recordID, kind, rainID)
                );
                """)
        }
        guard includes(addressSuggestions, through: lastIdentifier) else { return }
        migrator.registerMigration(addressSuggestions) { db in
            try db.alter(table: "browserHistoryVisit") { table in
                table.add(column: "weight", .double).notNull().defaults(to: 1)
            }
            try db.alter(table: "browserHistory") { table in
                table.add(column: "foldedWeight", .double).notNull().defaults(to: 0)
                table.add(column: "score", .double).notNull().defaults(to: 0)
                table.add(column: "scoreAt", .double)
                table.add(column: "scoreKey", .double)
                table.add(column: "scoreVisitCount", .integer).notNull().defaults(to: 0)
            }
            // Folded visits start at weight 1 each, at most the seed's 10. Every row's
            // `scoreVisitCount` is 0 now, so the store rebuilds each score when it opens.
            try db.execute(sql: "UPDATE browserHistory SET foldedWeight = MIN(foldedCount, 10)")
            try db.execute(sql: """
                CREATE TABLE browserAddressPick (
                    historyID BLOB NOT NULL REFERENCES browserHistory(id) ON DELETE CASCADE,
                    input TEXT NOT NULL,
                    count INTEGER NOT NULL,
                    lastUsed DOUBLE NOT NULL,
                    PRIMARY KEY (historyID, input)
                );
                CREATE INDEX browserAddressPick_input ON browserAddressPick(input);
                CREATE INDEX browserAddressPick_lastUsed ON browserAddressPick(lastUsed);
                """)
        }
        guard includes(browserImportFolders, through: lastIdentifier) else { return }
        migrator.registerMigration(browserImportFolders) { db in
            try db.execute(sql: """
                CREATE TABLE browserImportItem_new (
                    recordID TEXT NOT NULL REFERENCES browserImportRecord(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL CHECK (kind IN ('profile', 'session', 'tab', 'tile', 'readingList', 'bookmark', 'folder')),
                    rainID TEXT NOT NULL,
                    sourceID TEXT NOT NULL,
                    folderPath TEXT,
                    emoji TEXT,
                    PRIMARY KEY (recordID, kind, rainID)
                );
                INSERT INTO browserImportItem_new (recordID, kind, rainID, sourceID, folderPath, emoji)
                    SELECT recordID, kind, rainID, sourceID, folderPath, emoji FROM browserImportItem;
                DROP TABLE browserImportItem;
                ALTER TABLE browserImportItem_new RENAME TO browserImportItem;
                """)
        }
        guard includes(certificateExceptions, through: lastIdentifier) else { return }
        migrator.registerMigration(certificateExceptions) { db in
            try db.execute(sql: """
                CREATE TABLE browserCertificateExceptions (
                    profileID TEXT NOT NULL REFERENCES browserProfile(id) ON DELETE CASCADE,
                    host TEXT NOT NULL, port INTEGER NOT NULL, leaf BLOB NOT NULL,
                    subject TEXT NOT NULL, remembered DOUBLE NOT NULL,
                    PRIMARY KEY (profileID, host, port)
                )
                """)
        }
    }

    private static func includes(_ identifier: String, through last: String?) -> Bool {
        guard let last else { return true }
        guard let end = identifiers.firstIndex(of: last),
              let index = identifiers.firstIndex(of: identifier) else { return false }
        return index <= end
    }

    /// Original Mac history and bookmark tables. Do not edit this migration.
    private static func migrateV1(_ db: Database) throws {
        try db.create(table: "browserHistory") { table in
            table.primaryKey("id", .blob)
            table.column("url", .text).notNull().unique()
            table.column("title", .text).notNull()
            table.column("visitCount", .integer).notNull().defaults(to: 1)
            table.column("lastVisit", .double).notNull()
        }
        try db.create(
            index: "browserHistory_lastVisit",
            on: "browserHistory",
            columns: ["lastVisit"]
        )
        try db.create(table: "browserBookmark") { table in
            table.primaryKey("id", .blob)
            table.column("url", .text).notNull().unique()
            table.column("title", .text).notNull()
            table.column("sortOrder", .integer).notNull()
            table.column("created", .double).notNull()
        }
    }

    /// Seeds Personal and rebuilds history and bookmarks the way iOS `v3-browser-profiles` does.
    /// Mac has no `browserTab` and no `browserSession`, so those alters and the session row are omitted.
    /// `selectedGroupID` and `hasTabSession` are created here; iOS added them in later migrations
    /// onto a table that already existed. `hasTabSession` stays false: nothing to backfill.
    private static func migrateProfiles(_ db: Database) throws {
        let personal = BrowserProfile.personalID.uuidString
        try db.create(table: "browserProfile") { table in
            table.primaryKey("id", .text)
            table.column("name", .text).notNull()
            table.column("symbol", .text).notNull()
            table.column("color", .text).notNull()
            table.column("selectedTabID", .blob)
            table.column("selectedGroupID", .text)
            table.column("hasTabSession", .boolean).notNull().defaults(to: false)
        }
        try db.execute(
            sql: "INSERT INTO browserProfile (id, name, symbol, color) VALUES (?, 'Personal', 'person.fill', 'blue')",
            arguments: [personal]
        )
        // Rebuild URL uniqueness within each profile, preserving every row.
        // Dropping the renamed tables also drops `browserHistory_lastVisit`, so the new index can reuse that name.
        for table in ["browserHistory", "browserBookmark"] {
            try db.rename(table: table, to: "\(table)_v2")
        }
        try db.execute(sql: """
            CREATE TABLE browserHistory (
                id BLOB PRIMARY KEY NOT NULL, url TEXT NOT NULL, title TEXT NOT NULL,
                visitCount INTEGER NOT NULL DEFAULT 1, lastVisit DOUBLE NOT NULL,
                profileID TEXT NOT NULL, UNIQUE(profileID, url)
            );
            CREATE TABLE browserBookmark (
                id BLOB PRIMARY KEY NOT NULL, url TEXT NOT NULL, title TEXT NOT NULL,
                sortOrder INTEGER NOT NULL, created DOUBLE NOT NULL,
                profileID TEXT NOT NULL, UNIQUE(profileID, url)
            );
            """)
        try db.execute(
            sql: "INSERT INTO browserHistory SELECT id, url, title, visitCount, lastVisit, ? FROM browserHistory_v2",
            arguments: [personal]
        )
        try db.execute(
            sql: "INSERT INTO browserBookmark SELECT id, url, title, sortOrder, created, ? FROM browserBookmark_v2",
            arguments: [personal]
        )
        try db.drop(table: "browserHistory_v2")
        try db.drop(table: "browserBookmark_v2")
        try db.create(
            index: "browserHistory_lastVisit",
            on: "browserHistory",
            columns: ["profileID", "lastVisit"]
        )
    }

    /// iOS `browserReadingList` columns and `UNIQUE(profileID, url)`.
    private static func migrateReadingList(_ db: Database) throws {
        try db.create(table: "browserReadingList") { table in
            table.primaryKey("id", .blob)
            table.column("profileID", .text).notNull()
            table.column("url", .text).notNull()
            table.column("title", .text).notNull()
            table.column("summary", .text).notNull().defaults(to: "")
            table.column("thumbnail", .blob)
            table.column("created", .double).notNull()
            table.column("isRead", .boolean).notNull().defaults(to: false)
            table.uniqueKey(["profileID", "url"])
        }
    }

    /// iOS `browserTabGroup` without altering `browserTab`, which Mac does not have.
    /// `browserProfile.selectedGroupID` is already on the profile table.
    private static func migrateTabGroups(_ db: Database) throws {
        try db.create(table: "browserTabGroup") { table in
            table.primaryKey("id", .text)
            table.column("profileID", .text).notNull()
            table.column("name", .text).notNull()
            table.column("selectedTabID", .blob)
            table.uniqueKey(["profileID", "name"])
        }
    }

    /// iOS `browserSiteShield` columns and defaults. Keyed by host, this table is Personal's
    /// storage; other profiles live in `browserSiteShieldProfile`.
    private static func migrateSiteShields(_ db: Database) throws {
        try createLegacySiteShieldTable(db)
    }

    /// The v2 shape. `createLegacySiteShieldTable` and the v6 restore must generate
    /// identical DDL, so both go through this one definition.
    private static func createLegacySiteShieldTable(_ db: Database) throws {
        try db.create(table: "browserSiteShield") { table in
            table.primaryKey("host", .text)
            table.column("shieldsEnabled", .boolean).notNull().defaults(to: true)
            table.column("adsLevel", .text).notNull().defaults(to: "standard")
            table.column("blockScripts", .boolean).notNull().defaults(to: false)
            table.column("fingerprinting", .text).notNull().defaults(to: "standard")
            table.column("cookies", .text).notNull().defaults(to: "thirdParty")
            table.column("updated", .double).notNull()
        }
    }

    /// The `browserSiteShield` columns plus the profile key, with the same defaults.
    private static func createSiteShieldProfileTable(
        _ db: Database, ifNotExists: Bool = false, cascadesProfileDeletion: Bool = false
    ) throws {
        try db.create(table: "browserSiteShieldProfile", ifNotExists: ifNotExists) { table in
            let profile = table.column("profileID", .text).notNull()
            if cascadesProfileDeletion {
                profile.references("browserProfile", onDelete: .cascade)
            }
            table.column("host", .text).notNull()
            table.primaryKey(["profileID", "host"])
            table.column("shieldsEnabled", .boolean).notNull().defaults(to: true)
            table.column("adsLevel", .text).notNull().defaults(to: "standard")
            table.column("blockScripts", .boolean).notNull().defaults(to: false)
            table.column("fingerprinting", .text).notNull().defaults(to: "standard")
            table.column("cookies", .text).notNull().defaults(to: "thirdParty")
            table.column("updated", .double).notNull()
        }
    }

    /// Every profile except Personal stores its exceptions here. The legacy table is not
    /// touched, so a pre-v5 build opening this library still sees Personal's rows.
    private static func migrateSiteShieldProfiles(_ db: Database) throws {
        try createSiteShieldProfileTable(db)
    }

    /// The in-development v5 rebuilt `browserSiteShield` with a (profileID, host) key.
    /// A library that applied it misreads under a pre-v5 build, so its non-Personal rows
    /// move to the profile table and the legacy table regains its v2 shape. A library that
    /// never saw that rebuild already has the right shape, and this is a no-op.
    private static func migrateSiteShieldLegacyRestore(_ db: Database) throws {
        let columns = try db.columns(in: "browserSiteShield").map(\.name)
        guard columns.contains("profileID") else { return }
        try createSiteShieldProfileTable(db, ifNotExists: true)
        try db.execute(
            sql: """
            INSERT INTO browserSiteShieldProfile
                (profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
            SELECT profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated
            FROM browserSiteShield
            WHERE profileID != ?
            """,
            arguments: [BrowserProfile.personalID.uuidString]
        )
        try db.rename(table: "browserSiteShield", to: "browserSiteShieldPreRestore")
        try createLegacySiteShieldTable(db)
        try db.execute(
            sql: """
            INSERT INTO browserSiteShield
                (host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
            SELECT host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated
            FROM browserSiteShieldPreRestore
            WHERE profileID = ?
            """,
            arguments: [BrowserProfile.personalID.uuidString]
        )
        try db.drop(table: "browserSiteShieldPreRestore")
    }

    /// Foreign keys are enabled by the library's configuration, including on older builds.
    /// Rebuild only the profile table; Personal keeps its legacy host-only storage.
    private static func migrateSiteShieldProfileCleanup(_ db: Database) throws {
        try db.rename(table: "browserSiteShieldProfile", to: "browserSiteShieldProfilePreCleanup")
        try createSiteShieldProfileTable(db, cascadesProfileDeletion: true)
        try db.execute(sql: """
            INSERT INTO browserSiteShieldProfile
                (profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
            SELECT profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated
            FROM browserSiteShieldProfilePreCleanup
            WHERE EXISTS (SELECT 1 FROM browserProfile WHERE id = profileID)
            """)
        try db.drop(table: "browserSiteShieldProfilePreCleanup")
    }

    /// One timestamp per recorded visit. `historyID` cascades when the aggregate is deleted.
    /// Visits trimmed past the per-URL cap stay in `foldedCount`, and `foldedLastVisit` is the
    /// newest of them. Guard: skip the table when it already exists, add each folded column
    /// only when it is missing, and create the index only if it is missing.
    private static func migrateHistoryVisits(_ db: Database) throws {
        let columns = Set(try db.columns(in: "browserHistory").map(\.name))
        if columns.contains("foldedCount") == false {
            try db.alter(table: "browserHistory") { table in
                table.add(column: "foldedCount", .integer).notNull().defaults(to: 0)
            }
        }
        if columns.contains("foldedLastVisit") == false {
            try db.alter(table: "browserHistory") { table in
                table.add(column: "foldedLastVisit", .double)
            }
        }
        if try db.tableExists("browserHistoryVisit") == false {
            try db.create(table: "browserHistoryVisit") { table in
                table.primaryKey("id", .blob)
                table.column("historyID", .blob).notNull()
                    .references("browserHistory", onDelete: .cascade)
                table.column("visitedAt", .double).notNull()
            }
        }
        try db.create(
            index: "browserHistoryVisit_historyID_visitedAt",
            on: "browserHistoryVisit",
            columns: ["historyID", "visitedAt"],
            ifNotExists: true
        )
    }

    /// iOS playlist tables. `folderID` cascades; `browserProfileID` becomes NULL when the profile is deleted.
    /// Created in one migration because Mac profiles already exist. `PlaylistStore` writes these rows and does not register another migration.
    private static func migratePlaylist(_ db: Database) throws {
        try db.create(table: "playlistFolder") { table in
            table.primaryKey("id", .blob)
            table.column("title", .text).notNull()
            table.column("sortOrder", .integer).notNull()
        }
        try db.create(table: "playlistItem") { table in
            table.primaryKey("id", .blob)
            table.column("title", .text).notNull()
            table.column("subtitle", .text).notNull()
            table.column("pageURL", .text)
            table.column("streamURL", .text)
            table.column("streamKind", .text)
            table.column("thumbnailURL", .text)
            table.column("duration", .double)
            table.column("dateAdded", .double).notNull()
            table.column("sortOrder", .integer).notNull()
            table.column("folderID", .blob).notNull()
                .references("playlistFolder", onDelete: .cascade)
            table.column("lastPosition", .double).notNull().defaults(to: 0.0)
            table.column("lastPlayed", .double)
            table.column("storageState", .text).notNull().defaults(to: "none")
            table.column("storageBookmark", .blob)
            table.column("storageBytes", .integer).notNull().defaults(to: 0)
            table.column("browserProfileID", .text)
                .references("browserProfile", onDelete: .setNull)
        }
        try db.create(
            index: "playlistItem_folderID_sortOrder",
            on: "playlistItem",
            columns: ["folderID", "sortOrder"]
        )
        try db.execute(
            sql: "INSERT INTO playlistFolder (id, title, sortOrder) VALUES (?, ?, ?)",
            arguments: [PlaylistSchema.defaultFolderID, PlaylistSchema.defaultFolderTitle, 0]
        )
    }

    /// Normal-window downloads only. Private transfers are not written here.
    private static func migrateDownloads(_ db: Database) throws {
        try db.create(table: "browserDownload") { table in
            table.primaryKey("id", .blob)
            table.column("name", .text).notNull()
            table.column("sourceURL", .text).notNull()
            table.column("destinationPath", .text)
            table.column("destinationBookmark", .blob)
            table.column("created", .double).notNull()
            table.column("state", .text).notNull()
            table.column("error", .text)
        }
        try db.create(
            index: "browserDownload_created",
            on: "browserDownload",
            columns: ["created"]
        )
    }

    /// Shields on/off, ads level, and the initiating site's registrable domain.
    /// Null means a row from before this migration. Callers retry those with Shields on at standard.
    private static func migrateDownloadPolicy(_ db: Database) throws {
        try db.alter(table: "browserDownload") { table in
            table.add(column: "initiatingHost", .text)
            table.add(column: "shieldsEnabled", .boolean)
            table.add(column: "adsLevel", .text)
        }
    }

    /// Deleted with its tab group, by the foreign key and by `deleteTabGroup` / `deleteProfile`.
    private static func migrateSpaceAppearance(_ db: Database) throws {
        try db.create(table: "spaceAppearance") { table in
            table.primaryKey("groupID", .text)
                .references("browserTabGroup", onDelete: .cascade)
            table.column("symbol", .text).notNull()
            table.column("color", .text).notNull()
        }
    }
}
