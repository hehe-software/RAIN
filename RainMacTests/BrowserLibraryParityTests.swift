// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import GRDB
import WebKit
import XCTest
@testable import RainMac

final class BrowserLibraryParityTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-library-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testV1RowsMigrateOntoPersonal() async throws {
        let url = try populateV1(named: "migrate.sqlite", blockLaterMigration: false)
        let store = try await BrowserLibraryStore.open(at: url)

        let history = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(history.map(\.id), [V1Fixture.orgHistory, V1Fixture.comHistory])
        XCTAssertEqual(history.map(\.url.absoluteString), [V1Fixture.orgURL, V1Fixture.comURL])
        XCTAssertEqual(history.map(\.title), ["Org", "Com"])
        XCTAssertEqual(history.map(\.visitCount), [2, 4])
        XCTAssertEqual(history.map { $0.lastVisit.timeIntervalSince1970 }, [1_725_000_100.5, 1_725_000_000.25])

        let marks = try await store.bookmarks()
        XCTAssertEqual(marks.map(\.id), [V1Fixture.orgBookmark, V1Fixture.comBookmark])
        XCTAssertEqual(marks.map(\.url.absoluteString), [V1Fixture.orgURL, V1Fixture.comURL])
        XCTAssertEqual(marks.map(\.title), ["Org mark", "Com mark"])
        XCTAssertEqual(marks.map(\.sortOrder), [2, 5])
        XCTAssertEqual(marks.map { $0.created.timeIntervalSince1970 }, [12, 11])

        let profiles = try await store.profiles()
        let personal = try XCTUnwrap(profiles.first { $0.id == BrowserProfile.personalID })
        XCTAssertEqual(personal.name, "Personal")
        XCTAssertEqual(personal.symbol, "person.fill")
        XCTAssertEqual(personal.color, "blue")
        XCTAssertNil(personal.selectedTabID)
        XCTAssertNil(personal.selectedGroupID)
        XCTAssertFalse(personal.hasTabSession)

        let applied = try read(url) { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        XCTAssertEqual(applied, BrowserLibraryMigrations.identifiers)

        let tables = try read(url) { db in
            Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
        }
        for name in [
            "browserProfile", "browserReadingList", "browserTabGroup", "browserSiteShield",
            "browserSiteShieldProfile", "playlistFolder", "playlistItem", "spaceAppearance",
        ] {
            XCTAssertTrue(tables.contains(name), name)
        }
        XCTAssertFalse(tables.contains("browserTab"))
        XCTAssertFalse(tables.contains("browserSession"))

        let historySQL = try read(url) { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'browserHistory'") ?? ""
        }
        XCTAssertTrue(historySQL.contains("profileID"))
        XCTAssertTrue(historySQL.contains("UNIQUE"))
        let indexSQL = try read(url) { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = 'browserHistory_lastVisit'") ?? ""
        }
        XCTAssertTrue(indexSQL.contains("profileID"))
        XCTAssertTrue(indexSQL.contains("lastVisit"))

        let profileIDs = try read(url) { db in
            try String.fetchAll(db, sql: "SELECT profileID FROM browserHistory UNION SELECT profileID FROM browserBookmark")
        }
        XCTAssertEqual(Set(profileIDs), [BrowserProfile.personalID.uuidString])

        let folderTitle = try read(url) { db in
            try String.fetchOne(
                db,
                sql: "SELECT title FROM playlistFolder WHERE id = ?",
                arguments: [PlaylistSchema.defaultFolderID]
            )
        }
        XCTAssertEqual(folderTitle, PlaylistSchema.defaultFolderTitle)
        try assertSiteShieldDefaults(at: url)
        try assertSiteShieldProfileTable(at: url)

        let reopened = try await BrowserLibraryStore.open(at: url)
        let reopenedHistory = try await reopened.history(matching: "", limit: 10)
        let reopenedMarks = try await reopened.bookmarks()
        XCTAssertEqual(reopenedHistory.map(\.id), history.map(\.id))
        XCTAssertEqual(reopenedMarks.map(\.id), marks.map(\.id))
    }

    func testFailedLaterMigrationRollsBackAndLeavesV1Rows() async throws {
        let url = try populateV1(named: "rollback.sqlite", blockLaterMigration: true)
        do {
            _ = try await BrowserLibraryStore.open(at: url)
            XCTFail("expected openFailed")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .openFailed)
        }

        let applied = try read(url) { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        XCTAssertEqual(applied, [BrowserLibraryMigrations.v1BrowserLibrary])

        let tables = try read(url) { db in
            Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
        }
        XCTAssertTrue(tables.contains("browserHistory"))
        XCTAssertTrue(tables.contains("browserBookmark"))
        XCTAssertTrue(tables.contains("spaceAppearance"))
        XCTAssertFalse(tables.contains("browserHistory_v2"))
        XCTAssertFalse(tables.contains("browserProfile"))
        XCTAssertFalse(tables.contains("browserReadingList"))
        XCTAssertFalse(tables.contains("playlistFolder"))

        let historyColumns = try columnNames(url, table: "browserHistory")
        let bookmarkColumns = try columnNames(url, table: "browserBookmark")
        XCTAssertEqual(historyColumns, ["id", "url", "title", "visitCount", "lastVisit"])
        XCTAssertEqual(bookmarkColumns, ["id", "url", "title", "sortOrder", "created"])
        let historySQL = try tableSQL(url, name: "browserHistory")
        let bookmarkSQL = try tableSQL(url, name: "browserBookmark")
        XCTAssertTrue(historySQL.contains("UNIQUE"))
        XCTAssertFalse(historySQL.contains("profileID"))
        XCTAssertTrue(bookmarkSQL.contains("UNIQUE"))
        XCTAssertFalse(bookmarkSQL.contains("profileID"))
        let indexSQL = try tableSQL(url, name: "browserHistory_lastVisit")
        XCTAssertTrue(indexSQL.contains("lastVisit"))
        XCTAssertFalse(indexSQL.contains("profileID"))

        let history = try read(url) { db in
            try Row.fetchAll(
                db,
                sql: "SELECT id, url, title, visitCount, lastVisit FROM browserHistory ORDER BY url"
            )
        }
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(try history[0].decode(UUID.self, forColumn: "id"), V1Fixture.comHistory)
        XCTAssertEqual(try history[0].decode(String.self, forColumn: "url"), V1Fixture.comURL)
        XCTAssertEqual(try history[0].decode(String.self, forColumn: "title"), "Com")
        XCTAssertEqual(try history[0].decode(Int.self, forColumn: "visitCount"), 4)
        XCTAssertEqual(try history[0].decode(Double.self, forColumn: "lastVisit"), 1_725_000_000.25)
        XCTAssertEqual(try history[1].decode(UUID.self, forColumn: "id"), V1Fixture.orgHistory)
        XCTAssertEqual(try history[1].decode(String.self, forColumn: "url"), V1Fixture.orgURL)
        XCTAssertEqual(try history[1].decode(String.self, forColumn: "title"), "Org")
        XCTAssertEqual(try history[1].decode(Int.self, forColumn: "visitCount"), 2)
        XCTAssertEqual(try history[1].decode(Double.self, forColumn: "lastVisit"), 1_725_000_100.5)

        let marks = try read(url) { db in
            try Row.fetchAll(
                db,
                sql: "SELECT id, url, title, sortOrder, created FROM browserBookmark ORDER BY sortOrder"
            )
        }
        XCTAssertEqual(try marks[0].decode(UUID.self, forColumn: "id"), V1Fixture.orgBookmark)
        XCTAssertEqual(try marks[0].decode(String.self, forColumn: "url"), V1Fixture.orgURL)
        XCTAssertEqual(try marks[0].decode(String.self, forColumn: "title"), "Org mark")
        XCTAssertEqual(try marks[0].decode(Int.self, forColumn: "sortOrder"), 2)
        XCTAssertEqual(try marks[0].decode(Double.self, forColumn: "created"), 12)
        XCTAssertEqual(try marks[1].decode(UUID.self, forColumn: "id"), V1Fixture.comBookmark)
        XCTAssertEqual(try marks[1].decode(String.self, forColumn: "url"), V1Fixture.comURL)
        XCTAssertEqual(try marks[1].decode(String.self, forColumn: "title"), "Com mark")
        XCTAssertEqual(try marks[1].decode(Int.self, forColumn: "sortOrder"), 5)
        XCTAssertEqual(try marks[1].decode(Double.self, forColumn: "created"), 11)
    }

    private func writesForADeletedProfileAreRejected() async throws {
        let url = root.appendingPathComponent("stale-profile.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        try await store.deleteProfile(id: work.id)
        let page = URL(string: "https://example.com/stale")!

        do {
            try await store.recordVisit(
                url: page, title: "Stale visit", date: Date(timeIntervalSince1970: 1),
                privacy: .normal, profileID: work.id
            )
            XCTFail("expected a stale visit to be refused")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .profileMissing)
        }
        do {
            _ = try await store.addBookmark(url: page, title: "Stale mark", privacy: .normal, profileID: work.id)
            XCTFail("expected a stale bookmark to be refused")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .profileMissing)
        }
        do {
            _ = try await store.addToReadingList(
                url: page, title: "Stale read", summary: "stale", privacy: .normal, profileID: work.id
            )
            XCTFail("expected a stale Reading List add to be refused")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .profileMissing)
        }
        do {
            _ = try await store.createTabGroup(name: "Stale space", profileID: work.id)
            XCTFail("expected a stale tab group to be refused")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .profileMissing)
        }

        let orphanRows = try read(url) { db in
            try Int.fetchOne(
                db,
                sql: """
                SELECT
                    (SELECT COUNT(*) FROM browserHistory WHERE profileID = ?)
                    + (SELECT COUNT(*) FROM browserBookmark WHERE profileID = ?)
                    + (SELECT COUNT(*) FROM browserReadingList WHERE profileID = ?)
                    + (SELECT COUNT(*) FROM browserTabGroup WHERE profileID = ?)
                """,
                arguments: [work.id.uuidString, work.id.uuidString, work.id.uuidString, work.id.uuidString]
            ) ?? 0
        }
        XCTAssertEqual(orphanRows, 0)
    }

    func testSameURLInTwoProfilesUpsertsWithinOne() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("scope.sqlite"))
        let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        let shared = URL(string: "https://example.com/shared")!

        try await store.recordVisit(
            url: shared, title: "Personal", date: Date(timeIntervalSince1970: 10), privacy: .normal
        )
        try await store.recordVisit(
            url: shared, title: "Work", date: Date(timeIntervalSince1970: 20), privacy: .normal, profileID: work.id
        )
        try await store.recordVisit(
            url: shared, title: "Personal again", date: Date(timeIntervalSince1970: 30), privacy: .normal
        )
        let personalHistory = try await store.history(matching: "", limit: 10)
        let workHistory = try await store.history(matching: "", limit: 10, profileID: work.id)
        XCTAssertEqual(personalHistory.count, 1)
        XCTAssertEqual(personalHistory[0].visitCount, 2)
        XCTAssertEqual(personalHistory[0].title, "Personal again")
        XCTAssertEqual(workHistory.count, 1)
        XCTAssertEqual(workHistory[0].visitCount, 1)
        XCTAssertEqual(workHistory[0].title, "Work")
        XCTAssertNotEqual(personalHistory[0].id, workHistory[0].id)

        let personalMark = try await store.addBookmark(url: shared, title: "Personal favorite", privacy: .normal)
        let workMark = try await store.addBookmark(url: shared, title: "Work favorite", privacy: .normal, profileID: work.id)
        let personalMarkAgain = try await store.addBookmark(url: shared, title: "Personal updated", privacy: .normal)
        XCTAssertEqual(personalMarkAgain.id, personalMark.id)
        XCTAssertEqual(personalMarkAgain.sortOrder, personalMark.sortOrder)
        XCTAssertEqual(personalMarkAgain.title, "Personal updated")
        XCTAssertNotEqual(personalMark.id, workMark.id)
        let personalMarks = try await store.bookmarks()
        let workMarks = try await store.bookmarks(profileID: work.id)
        XCTAssertEqual(personalMarks.map(\.title), ["Personal updated"])
        XCTAssertEqual(workMarks.map(\.title), ["Work favorite"])

        let personalEntry = try await store.addToReadingList(
            url: shared, title: "Personal read", summary: "one", privacy: .normal
        )
        let workEntry = try await store.addToReadingList(
            url: shared, title: "Work read", summary: "two", privacy: .normal, profileID: work.id
        )
        let longSummary = String(repeating: "s", count: 600)
        let updated = try await store.addToReadingList(
            url: shared, title: "Personal revised", summary: longSummary, privacy: .normal
        )
        XCTAssertEqual(updated.id, personalEntry.id)
        XCTAssertEqual(updated.title, "Personal revised")
        XCTAssertEqual(updated.summary, String(repeating: "s", count: 500))
        XCTAssertEqual(updated.created, personalEntry.created)
        XCTAssertFalse(updated.isRead)
        XCTAssertNotEqual(personalEntry.id, workEntry.id)
        let personalList = try await store.readingList()
        let workList = try await store.readingList(profileID: work.id)
        XCTAssertEqual(personalList.map(\.id), [personalEntry.id])
        XCTAssertEqual(workList.map(\.summary), ["two"])

        try await store.setReadingListRead(id: personalEntry.id, isRead: true, privacy: .normal)
        let personalRead = try await store.readingList()
        let workRead = try await store.readingList(profileID: work.id)
        XCTAssertEqual(personalRead.map(\.isRead), [true])
        XCTAssertEqual(workRead.map(\.isRead), [false])

        try await store.clearHistory(privacy: .normal, profileID: work.id)
        let workHistoryAfterClear = try await store.history(matching: "", limit: 10, profileID: work.id)
        let personalHistoryAfterClear = try await store.history(matching: "", limit: 10)
        XCTAssertTrue(workHistoryAfterClear.isEmpty)
        XCTAssertEqual(personalHistoryAfterClear.map(\.id), [personalHistory[0].id])
    }

    func testTabGroupNamesFollowIOSRules() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("groups.sqlite"))
        let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        let sixty = String(repeating: "a", count: 60)
        let padded = try await store.createTabGroup(name: " \(sixty) ", profileID: BrowserProfile.personalID)
        XCTAssertEqual(padded.name, sixty)

        do {
            _ = try await store.createTabGroup(
                name: String(repeating: "b", count: 61),
                profileID: BrowserProfile.personalID
            )
            XCTFail("expected a 61-character name to be refused")
        } catch let error as TabGroupError {
            XCTAssertEqual(error, .invalidName)
            XCTAssertEqual(error.errorDescription, "Enter a name with up to 60 characters.")
        }

        do {
            _ = try await store.createTabGroup(name: " \n\t ", profileID: BrowserProfile.personalID)
            XCTFail("expected a whitespace-only name to be refused")
        } catch let error as TabGroupError {
            XCTAssertEqual(error, .invalidName)
        }

        _ = try await store.createTabGroup(name: "News", profileID: BrowserProfile.personalID)
        for duplicate in ["news", "  NEWS  "] {
            do {
                _ = try await store.createTabGroup(name: duplicate, profileID: BrowserProfile.personalID)
                XCTFail("expected \(duplicate) to be refused")
            } catch let error as TabGroupError {
                XCTAssertEqual(error, .duplicateName)
                XCTAssertEqual(error.errorDescription, "A session with this name already exists.")
            }
        }

        let workNews = try await store.createTabGroup(name: "News", profileID: work.id)
        XCTAssertEqual(workNews.name, "News")
        let workGroups = try await store.tabGroups(profileID: work.id)
        XCTAssertEqual(workGroups.map(\.name), ["News"])

        let later = try await store.createTabGroup(name: "Later", profileID: BrowserProfile.personalID)
        do {
            _ = try await store.renameTabGroup(id: later.id, name: "news", profileID: BrowserProfile.personalID)
            XCTFail("expected rename onto an existing name to be refused")
        } catch let error as TabGroupError {
            XCTAssertEqual(error, .duplicateName)
        }
        let renamed = try await store.renameTabGroup(id: later.id, name: " Soon ", profileID: BrowserProfile.personalID)
        XCTAssertEqual(renamed.name, "Soon")
        let personalGroups = try await store.tabGroups()
        XCTAssertTrue(personalGroups.contains { $0.id == later.id && $0.name == "Soon" })
    }

    func testProfileDeleteCascadesAndKeepsOtherProfiles() async throws {
        let url = root.appendingPathComponent("cascade.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        var work = try await store.createProfile(name: "  Work  ", symbol: "person.fill", color: "blue")
        XCTAssertEqual(work.name, "Work")
        work = try await store.setProfileAppearance(id: work.id, symbol: "briefcase.fill", color: "purple")
        XCTAssertEqual(work.symbol, "briefcase.fill")
        XCTAssertEqual(work.color, "purple")
        let other = try await store.createProfile(name: "Other", symbol: "house.fill", color: "green")

        let workPage = URL(string: "https://example.com/work")!
        let otherPage = URL(string: "https://example.org/other")!
        let personalPage = URL(string: "https://example.com/personal")!
        try await store.recordVisit(
            url: workPage, title: "Work visit", date: Date(timeIntervalSince1970: 5), privacy: .normal, profileID: work.id
        )
        _ = try await store.addBookmark(url: workPage, title: "Work mark", privacy: .normal, profileID: work.id)
        _ = try await store.addToReadingList(
            url: workPage, title: "Work read", summary: "work", privacy: .normal, profileID: work.id
        )
        let workGroup = try await store.createTabGroup(name: "Work Space", profileID: work.id)
        try await store.setSpaceAppearance(groupID: workGroup.id, symbol: "star.fill", color: "orange")

        try await store.recordVisit(
            url: otherPage, title: "Other visit", date: Date(timeIntervalSince1970: 6), privacy: .normal, profileID: other.id
        )
        let otherMark = try await store.addBookmark(url: otherPage, title: "Other mark", privacy: .normal, profileID: other.id)
        let otherRead = try await store.addToReadingList(
            url: otherPage, title: "Other read", summary: "other", privacy: .normal, profileID: other.id
        )
        let otherGroup = try await store.createTabGroup(name: "Other Space", profileID: other.id)
        try await store.setSpaceAppearance(groupID: otherGroup.id, symbol: "circle.fill", color: "green")
        let temporary = try await store.createTabGroup(name: "Temporary", profileID: other.id)
        try await store.setSpaceAppearance(groupID: temporary.id, symbol: "xmark", color: "pink")

        let captureOrigin = MediaCaptureOrigin(scheme: "https", host: "example.com", port: 443)
        for profile in [work.id, other.id] {
            store.siteDarkMode.setChoice(.on, host: "example.com", profileID: profile)
            store.mediaCapture.setChoice(.allow, for: captureOrigin, device: .camera, profileID: profile)
        }
        let personalMark = try await store.addBookmark(url: personalPage, title: "Personal mark", privacy: .normal)

        let workClip = UUID()
        let otherClip = UUID()
        let extraFolder = UUID()
        let extraClip = UUID()
        try write(url) { db in
            try db.execute(
                sql: """
                INSERT INTO playlistItem (id, title, subtitle, dateAdded, sortOrder, folderID, browserProfileID)
                VALUES (?, 'Work clip', '', ?, 0, ?, ?)
                """,
                arguments: [workClip, 30.0, PlaylistSchema.defaultFolderID, work.id.uuidString]
            )
            try db.execute(
                sql: """
                INSERT INTO playlistItem (id, title, subtitle, dateAdded, sortOrder, folderID, browserProfileID)
                VALUES (?, 'Other clip', '', ?, 1, ?, ?)
                """,
                arguments: [otherClip, 31.0, PlaylistSchema.defaultFolderID, other.id.uuidString]
            )
            try db.execute(
                sql: "INSERT INTO playlistFolder (id, title, sortOrder) VALUES (?, 'Extra', 1)",
                arguments: [extraFolder]
            )
            try db.execute(
                sql: """
                INSERT INTO playlistItem (id, title, subtitle, dateAdded, sortOrder, folderID, browserProfileID)
                VALUES (?, 'Extra clip', '', ?, 0, ?, ?)
                """,
                arguments: [extraClip, 32.0, extraFolder, work.id.uuidString]
            )
        }

        try await store.deleteTabGroup(id: temporary.id, profileID: other.id)
        let temporaryLook = try await store.spaceAppearance(groupID: temporary.id)
        let otherLook = try await store.spaceAppearance(groupID: otherGroup.id)
        XCTAssertNil(temporaryLook)
        XCTAssertEqual(otherLook?.color, "green")

        try await store.deleteProfile(id: work.id)

        XCTAssertEqual(store.siteDarkMode.choice(host: "example.com", profileID: work.id), .default)
        XCTAssertEqual(store.siteDarkMode.choice(host: "example.com", profileID: other.id), .on)
        XCTAssertEqual(store.mediaCapture.choice(for: captureOrigin, device: .camera, profileID: work.id), .ask)
        XCTAssertEqual(store.mediaCapture.choice(for: captureOrigin, device: .camera, profileID: other.id), .allow)
        let deletedRows = try read(url) { db in
            try Int.fetchOne(db, sql: "SELECT (SELECT COUNT(*) FROM browserSiteDarkMode WHERE profileID = ?) + (SELECT COUNT(*) FROM browserMediaCapture WHERE profileID = ?)",
                             arguments: [work.id.uuidString, work.id.uuidString])
        }
        XCTAssertEqual(deletedRows, 0)
        let workHistoryAfter = try await store.history(matching: "", limit: 10, profileID: work.id)
        let workMarksAfter = try await store.bookmarks(profileID: work.id)
        let workListAfter = try await store.readingList(profileID: work.id)
        let workGroupsAfter = try await store.tabGroups(profileID: work.id)
        let workLookAfter = try await store.spaceAppearance(groupID: workGroup.id)
        let profilesAfterDelete = try await store.profiles()
        XCTAssertTrue(workHistoryAfter.isEmpty)
        XCTAssertTrue(workMarksAfter.isEmpty)
        XCTAssertTrue(workListAfter.isEmpty)
        XCTAssertTrue(workGroupsAfter.isEmpty)
        XCTAssertNil(workLookAfter)
        XCTAssertFalse(profilesAfterDelete.contains { $0.id == work.id })

        let otherHistory = try await store.history(matching: "", limit: 10, profileID: other.id)
        let otherMarks = try await store.bookmarks(profileID: other.id)
        let otherList = try await store.readingList(profileID: other.id)
        let otherGroups = try await store.tabGroups(profileID: other.id)
        let otherLookAfter = try await store.spaceAppearance(groupID: otherGroup.id)
        let personalMarksAfter = try await store.bookmarks()
        XCTAssertEqual(otherHistory.map(\.title), ["Other visit"])
        XCTAssertEqual(otherMarks.map(\.id), [otherMark.id])
        XCTAssertEqual(otherList.map(\.id), [otherRead.id])
        XCTAssertEqual(otherGroups.map(\.id), [otherGroup.id])
        XCTAssertEqual(otherLookAfter?.symbol, "circle.fill")
        XCTAssertEqual(personalMarksAfter.map(\.id), [personalMark.id])

        let workKept = try read(url) { db in
            try Row.fetchOne(
                db,
                sql: "SELECT title, browserProfileID FROM playlistItem WHERE id = ?",
                arguments: [workClip]
            )
        }
        let workRow = try XCTUnwrap(workKept)
        let workTitle = try workRow.decode(String.self, forColumn: "title")
        let workProfile: String? = workRow["browserProfileID"]
        XCTAssertEqual(workTitle, "Work clip")
        XCTAssertNil(workProfile)
        let otherOrigin = try read(url) { db in
            try String.fetchOne(db, sql: "SELECT browserProfileID FROM playlistItem WHERE id = ?", arguments: [otherClip])
        }
        XCTAssertEqual(otherOrigin, other.id.uuidString)
        let extraStillThere = try read(url) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM playlistItem WHERE id = ?", arguments: [extraClip]) ?? 0
        }
        XCTAssertEqual(extraStillThere, 1)
        let workAppearanceRows = try read(url) { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM spaceAppearance WHERE groupID = ?",
                arguments: [workGroup.id.uuidString]
            ) ?? 0
        }
        XCTAssertEqual(workAppearanceRows, 0)

        try write(url) { db in
            try db.execute(sql: "DELETE FROM playlistFolder WHERE id = ?", arguments: [extraFolder])
        }
        let extraGone = try read(url) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM playlistItem WHERE id = ?", arguments: [extraClip]) ?? 0
        }
        XCTAssertEqual(extraGone, 0)
        let otherClipRemains = try read(url) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM playlistItem WHERE id = ?", arguments: [otherClip]) ?? 0
        }
        XCTAssertEqual(otherClipRemains, 1)

        do {
            try await store.deleteProfile(id: BrowserProfile.personalID)
            XCTFail("expected Personal to be protected")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .personalProfileUndeletable)
        }
        let marksAfterRefusal = try await store.bookmarks()
        let profilesAfterRefusal = try await store.profiles()
        XCTAssertEqual(marksAfterRefusal.map(\.id), [personalMark.id])
        XCTAssertTrue(profilesAfterRefusal.contains { $0.id == BrowserProfile.personalID })
        XCTAssertTrue(profilesAfterRefusal.contains { $0.id == other.id })
        try await writesForADeletedProfileAreRejected()
    }

    func testSiteShieldSetReplacesTheSameHost() async throws {
        let url = root.appendingPathComponent("shields.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        try await store.setSiteShield(BrowserSiteShield(
            host: " example.com ",
            shieldsEnabled: true,
            adsLevel: .standard,
            blockScripts: false,
            fingerprinting: .standard,
            cookies: .thirdParty,
            updated: Date(timeIntervalSince1970: 10)
        ))
        let replacement = BrowserSiteShield(
            host: "example.com",
            shieldsEnabled: false,
            adsLevel: .aggressive,
            blockScripts: true,
            fingerprinting: .off,
            cookies: .all,
            updated: Date(timeIntervalSince1970: 20)
        )
        try await store.setSiteShield(replacement)
        try await store.setSiteShield(BrowserSiteShield(
            host: "example.org",
            shieldsEnabled: true,
            adsLevel: .standard,
            blockScripts: false,
            fingerprinting: .standard,
            cookies: .thirdParty,
            updated: Date(timeIntervalSince1970: 15)
        ))
        let storedCom = try await store.siteShield(for: "example.com")
        let storedOrg = try await store.siteShield(for: "example.org")
        XCTAssertEqual(storedCom, replacement)
        XCTAssertEqual(storedOrg?.host, "example.org")
        let reopened = try await BrowserLibraryStore.open(at: url)
        let reopenedCom = try await reopened.siteShield(for: "example.com")
        let reopenedOrg = try await reopened.siteShield(for: "example.org")
        XCTAssertEqual(reopenedCom, replacement)
        XCTAssertEqual(reopenedOrg?.adsLevel, .standard)
    }

    @MainActor
    func testProfileDataStoresIsolateCookies() async throws {
        let profileA = UUID()
        let profileB = UUID()
        do {
            // Personal stays on the default store in production. Asserted through the
            // pure seam: in this hosted process Personal maps to a per-run store, and
            // materializing the real default store would attach the user's data.
            XCTAssertEqual(
                ProfileDataStores.resolve(profileID: BrowserProfile.personalID, isolation: nil),
                .defaultStore
            )
            let cookiesA = try await Self.cookies(in: profileA, domain: "example.com", value: "profile-a")
            let cookiesB = try await Self.cookies(in: profileB, domain: "example.org", value: "profile-b")
            XCTAssertTrue(cookiesA.contains { $0.name == "rain_profile" && $0.value == "profile-a" })
            XCTAssertFalse(cookiesA.contains { $0.value == "profile-b" })
            XCTAssertTrue(cookiesB.contains { $0.name == "rain_profile" && $0.value == "profile-b" })
            XCTAssertFalse(cookiesB.contains { $0.value == "profile-a" })

            do {
                try await ProfileDataStores.removeWebsiteDataStore(for: BrowserProfile.personalID)
                XCTFail("expected the Personal store to be protected")
            } catch let error as ProfileDataStoreError {
                XCTAssertEqual(error, .personalStoreProtected)
            }
            // The cookie fetch keeps the store alive until this turn ends. Removal
            // fails with "in use" until WebKit drops that reference.
            await UIReviewSnapshots.removeWebsiteDataStore(profileB)
        } catch {
            await Self.removeStores([profileA, profileB])
            throw error
        }
        await Self.removeStores([profileA, profileB])
    }

    @MainActor
    private static func cookies(in profileID: UUID, domain: String, value: String) async throws -> [HTTPCookie] {
        let store = ProfileDataStores.websiteDataStore(for: profileID)
        XCTAssertEqual(store.identifier, profileID)
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: domain,
            .path: "/",
            .name: "rain_profile",
            .value: value,
            .secure: "TRUE",
        ]))
        await store.httpCookieStore.setCookie(cookie)
        return await store.httpCookieStore.allCookies()
    }

    /// `WKWebsiteDataStore.remove(forIdentifier:)` rejects a store the network process still holds.
    /// Public teardown does not kill that process, so the wait matches the 10-second preview budget.
    /// `ProfileDataStoreError` is not retried: Personal stays protected.
    @MainActor
    private static func removeWhenReleased(_ id: UUID) async throws {
        var lastError: Error?
        let deadline = Date().addingTimeInterval(10)
        while true {
            do {
                try await ProfileDataStores.removeWebsiteDataStore(for: id)
                return
            } catch let error as ProfileDataStoreError {
                throw error
            } catch {
                lastError = error
                if Date() >= deadline { break }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        if let lastError { throw lastError }
    }

    private static func removeStores(_ ids: [UUID]) async {
        for id in ids {
            await UIReviewSnapshots.removeWebsiteDataStore(id)
        }
    }

    private func populateV1(named name: String, blockLaterMigration: Bool) throws -> URL {
        let url = root.appendingPathComponent(name)
        let queue = try makeQueue(at: url)
        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = false
        BrowserLibraryMigrations.register(on: &migrator, through: BrowserLibraryMigrations.v1BrowserLibrary)
        try migrator.migrate(queue)
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO browserHistory (id, url, title, visitCount, lastVisit) VALUES (?, ?, ?, ?, ?)",
                arguments: [V1Fixture.comHistory, V1Fixture.comURL, "Com", 4, 1_725_000_000.25]
            )
            try db.execute(
                sql: "INSERT INTO browserHistory (id, url, title, visitCount, lastVisit) VALUES (?, ?, ?, ?, ?)",
                arguments: [V1Fixture.orgHistory, V1Fixture.orgURL, "Org", 2, 1_725_000_100.5]
            )
            try db.execute(
                sql: "INSERT INTO browserBookmark (id, url, title, sortOrder, created) VALUES (?, ?, ?, ?, ?)",
                arguments: [V1Fixture.comBookmark, V1Fixture.comURL, "Com mark", 5, 11.0]
            )
            try db.execute(
                sql: "INSERT INTO browserBookmark (id, url, title, sortOrder, created) VALUES (?, ?, ?, ?, ?)",
                arguments: [V1Fixture.orgBookmark, V1Fixture.orgURL, "Org mark", 2, 12.0]
            )
            if blockLaterMigration {
                // spaceAppearance is created last, after the history and bookmark rebuild.
                // The name collision aborts that whole upgrade transaction.
                try db.create(table: "spaceAppearance") { table in
                    table.column("groupID", .text)
                }
            }
        }
        return url
    }

    /// A library migrated only through `mac-v4-download-policy`, carrying two legacy
    /// `browserSiteShield` rows. v5 must leave them on the host-keyed table, where
    /// pre-v5 builds and the Personal store both read them.
    private func populateV4(named name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        let queue = try makeQueue(at: url)
        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = false
        BrowserLibraryMigrations.register(on: &migrator, through: BrowserLibraryMigrations.downloadPolicy)
        try migrator.migrate(queue)
        try queue.write { db in
            try db.execute(
                sql: """
                INSERT INTO browserSiteShield (host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
                VALUES ('example.com', 0, 'aggressive', 1, 'off', 'all', 10)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO browserSiteShield (host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
                VALUES ('example.org', 1, 'standard', 0, 'standard', 'thirdParty', 11)
                """
            )
        }
        return url
    }

    func testV4SiteShieldsKeepTheLegacyTableForPersonal() async throws {
        let url = try populateV4(named: "v4-shields.sqlite")

        // Opening at the latest version adds the profile table but leaves Personal's
        // host-keyed rows where a pre-v5 build would still find them.
        let store = try await BrowserLibraryStore.open(at: url)
        let personalRow = try await store.siteShield(for: "example.com")
        XCTAssertEqual(personalRow?.profileID, BrowserProfile.personalID)
        XCTAssertEqual(personalRow?.shieldsEnabled, false)
        XCTAssertEqual(personalRow?.adsLevel, .aggressive)
        let orgRow = try await store.siteShield(for: "example.org")
        XCTAssertEqual(orgRow?.cookies, .thirdParty)

        XCTAssertEqual(try columnNames(url, table: "browserSiteShield"), [
            "host", "shieldsEnabled", "adsLevel", "blockScripts", "fingerprinting", "cookies", "updated",
        ])
        try assertSiteShieldProfileTable(at: url)
        let profileRows = try read(url) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserSiteShieldProfile") ?? 0
        }
        XCTAssertEqual(profileRows, 0)

        let applied = try read(url) { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        XCTAssertEqual(applied, BrowserLibraryMigrations.identifiers)

        // Reopening at the latest version applies nothing and keeps every row.
        let reopened = try await BrowserLibraryStore.open(at: url)
        let reopenedCom = try await reopened.siteShield(for: "example.com")
        let reopenedOrg = try await reopened.siteShield(for: "example.org")
        XCTAssertEqual(reopenedCom, personalRow)
        XCTAssertEqual(reopenedOrg?.host, "example.org")
        let appliedAgain = try read(url) { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        XCTAssertEqual(appliedAgain, BrowserLibraryMigrations.identifiers)
    }

    /// Repair the original, already-recorded v5 schema, then prove an older host-only
    /// writer can still update Personal without touching the same host in Work.
    func testRebuiltV5SiteShieldsRepairAndReopen() async throws {
        let url = try populateV4(named: "rebuilt-v5.sqlite")
        let workID = UUID()
        let orphanID = UUID()
        try write(url) { db in
            try db.execute(sql: "INSERT INTO browserProfile (id, name, symbol, color) VALUES (?, 'Work', 'briefcase.fill', 'purple')",
                           arguments: [workID.uuidString])
            try db.execute(sql: """
                ALTER TABLE browserSiteShield RENAME TO oldShields;
                CREATE TABLE browserSiteShield (
                    profileID TEXT NOT NULL, host TEXT NOT NULL,
                    shieldsEnabled BOOLEAN NOT NULL DEFAULT 1,
                    adsLevel TEXT NOT NULL DEFAULT 'standard',
                    blockScripts BOOLEAN NOT NULL DEFAULT 0,
                    fingerprinting TEXT NOT NULL DEFAULT 'standard',
                    cookies TEXT NOT NULL DEFAULT 'thirdParty', updated DOUBLE NOT NULL,
                    PRIMARY KEY(profileID, host)
                );
                """)
            try db.execute(sql: """
                INSERT INTO browserSiteShield
                SELECT ?, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated
                FROM oldShields
                """, arguments: [BrowserProfile.personalID.uuidString])
            try db.execute(sql: """
                INSERT INTO browserSiteShield VALUES (?, 'example.com', 1, 'standard', 0, 'standard', 'thirdParty', 30)
                """, arguments: [workID.uuidString])
            // The original v5 also permitted rows belonging to an already-deleted profile.
            try db.execute(sql: """
                INSERT INTO browserSiteShield VALUES (?, 'orphan.example', 0, 'aggressive', 1, 'off', 'all', 31)
                """, arguments: [orphanID.uuidString])
            try db.execute(sql: "DROP TABLE oldShields")
            try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES (?)",
                           arguments: [BrowserLibraryMigrations.siteShieldProfiles])
        }
        let store = try await BrowserLibraryStore.open(at: url)
        try assertSiteShieldDefaults(at: url)
        try assertSiteShieldProfileTable(at: url)
        let personal = try await store.siteShield(for: "example.com")
        let work = try XCTUnwrap(store.siteShields.fetch(profileID: workID, host: "example.com"))
        XCTAssertEqual(personal?.shieldsEnabled, false)
        XCTAssertTrue(work.shieldsEnabled)
        XCTAssertEqual(work.updated, Date(timeIntervalSince1970: 30))
        XCTAssertNil(try store.siteShields.fetch(profileID: orphanID, host: "orphan.example"))
        // This is the legacy write shape used by builds before v5.
        try write(url) { db in
            try db.execute(sql: """
                INSERT INTO browserSiteShield(host, updated) VALUES ('example.com', 40)
                ON CONFLICT(host) DO UPDATE SET shieldsEnabled = 1, updated = excluded.updated
                """)
        }
        let reopened = try await BrowserLibraryStore.open(at: url)
        let updatedPersonal = try await reopened.siteShield(for: "example.com")
        XCTAssertEqual(updatedPersonal?.shieldsEnabled, true)
        XCTAssertEqual(updatedPersonal?.updated, Date(timeIntervalSince1970: 40))
        XCTAssertEqual(try reopened.siteShields.fetch(profileID: workID, host: "example.com"), work)
        let org = try await reopened.siteShield(for: "example.org")
        XCTAssertNotNil(org)
    }

    /// Regresses orphan retention and profile deletion by an older build's direct SQL.
    func testSiteShieldProfileCleanupRemovesOrphansAndCascadesLegacyDeletion() async throws {
        for version in [BrowserLibraryMigrations.siteShieldProfiles, BrowserLibraryMigrations.siteShieldLegacyRestore] {
            let url = try populateV4(named: "cleanup-\(version).sqlite")
            let queue = try makeQueue(at: url)
            var migrator = DatabaseMigrator()
            BrowserLibraryMigrations.register(on: &migrator, through: version)
            try migrator.migrate(queue)
            let workID = UUID()
            let survivorID = UUID()
            let orphanID = UUID()
            try await queue.write { db in
                for profileID in [workID, survivorID] {
                    try db.execute(
                        sql: "INSERT INTO browserProfile (id, name, symbol, color) VALUES (?, 'Work', 'briefcase.fill', 'purple')",
                        arguments: [profileID.uuidString]
                    )
                }
                for profileID in [workID, survivorID, orphanID] {
                    try db.execute(sql: """
                        INSERT INTO browserSiteShieldProfile
                            (profileID, host, shieldsEnabled, adsLevel, blockScripts, fingerprinting, cookies, updated)
                        VALUES (?, 'example.com', 0, 'aggressive', 1, 'off', 'all', 30)
                        """, arguments: [profileID.uuidString])
                }
            }
            let store = try await BrowserLibraryStore.open(at: url)
            let foreignKeysEnabled = try await store.databaseQueue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA foreign_keys")
            }
            XCTAssertEqual(foreignKeysEnabled, 1)
            XCTAssertNil(try store.siteShields.fetch(profileID: orphanID, host: "example.com"))
            let survivor = try XCTUnwrap(store.siteShields.fetch(profileID: survivorID, host: "example.com"))
            XCTAssertEqual(survivor.adsLevel, .aggressive)
            XCTAssertTrue(survivor.blockScripts)
            XCTAssertEqual(survivor.cookies, .all)
            XCTAssertEqual(survivor.fingerprinting, .off)
            XCTAssertEqual(survivor.updated, Date(timeIntervalSince1970: 30))
            XCTAssertEqual(try store.siteShields.fetch(profileID: workID, host: "example.com")?.host, "example.com")

            // A pre-v5 build has no knowledge of browserSiteShieldProfile.
            try write(url) { db in
                try db.execute(sql: "DELETE FROM browserProfile WHERE id = ?", arguments: [workID.uuidString])
            }
            XCTAssertNil(try store.siteShields.fetch(profileID: workID, host: "example.com"))
            XCTAssertEqual(try store.siteShields.fetch(profileID: survivorID, host: "example.com"), survivor)
            let personal = try await store.siteShield(for: "example.com")
            XCTAssertEqual(personal?.shieldsEnabled, false)
            XCTAssertEqual(personal?.updated, Date(timeIntervalSince1970: 10))

            let reopened = try await BrowserLibraryStore.open(at: url)
            XCTAssertEqual(try reopened.siteShields.fetch(profileID: survivorID, host: "example.com"), survivor)
            XCTAssertNil(try reopened.siteShields.fetch(profileID: workID, host: "example.com"))
            let violations = try read(url) { db in try Row.fetchAll(db, sql: "PRAGMA foreign_key_check") }
            XCTAssertTrue(violations.isEmpty)
        }
    }

    func testSiteShieldsStayWithinTheirProfile() async throws {
        let url = root.appendingPathComponent("shield-profiles.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")

        let personal = BrowserSiteShield(
            host: "example.com",
            shieldsEnabled: false,
            adsLevel: .aggressive,
            blockScripts: true,
            fingerprinting: .off,
            cookies: .all,
            updated: Date(timeIntervalSince1970: 20)
        )
        let workRow = BrowserSiteShield(
            profileID: work.id,
            host: "example.com",
            shieldsEnabled: true,
            adsLevel: .standard,
            blockScripts: false,
            fingerprinting: .standard,
            cookies: .thirdParty,
            updated: Date(timeIntervalSince1970: 30)
        )
        try await store.setSiteShield(personal)
        try await store.setSiteShield(workRow)

        // Same host, different settings: each profile reads back its own row.
        let personalRead = try await store.siteShield(for: "example.com")
        XCTAssertEqual(personalRead, personal)
        XCTAssertEqual(try store.siteShields.fetch(profileID: work.id, host: "example.com"), workRow)

        // Personal's row is in the legacy table; Work's is in the profile table.
        let legacyRows = try read(url) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserSiteShield") ?? 0
        }
        let workRows = try read(url) { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM browserSiteShieldProfile WHERE profileID = ?",
                arguments: [work.id.uuidString]
            ) ?? 0
        }
        XCTAssertEqual(legacyRows, 1)
        XCTAssertEqual(workRows, 1)

        // Deleting Work removes only its rows; Personal's exception stays.
        try await store.deleteProfile(id: work.id)
        let workRowsAfter = try read(url) { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM browserSiteShieldProfile WHERE profileID = ?",
                arguments: [work.id.uuidString]
            ) ?? 0
        }
        XCTAssertEqual(workRowsAfter, 0)
        let personalAfterDelete = try await store.siteShield(for: "example.com")
        XCTAssertEqual(personalAfterDelete, personal)
    }

    private func makeQueue(at url: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.journalMode = .wal
        config.busyMode = .timeout(5)
        config.foreignKeysEnabled = true
        return try DatabaseQueue(path: url.path, configuration: config)
    }

    private func columnNames(_ url: URL, table: String) throws -> [String] {
        try read(url) { db in
            var names: [String] = []
            for row in try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))") {
                names.append(try row.decode(String.self, forColumn: "name"))
            }
            return names
        }
    }

    private func tableSQL(_ url: URL, name: String) throws -> String {
        try read(url) { db in
            try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name = ?", arguments: [name]) ?? ""
        }
    }

    private func read<T>(_ url: URL, _ body: (Database) throws -> T) throws -> T {
        let queue = try makeQueue(at: url)
        return try queue.read(body)
    }

    private func write<T>(_ url: URL, _ body: (Database) throws -> T) throws -> T {
        let queue = try makeQueue(at: url)
        return try queue.write(body)
    }

    private func assertSiteShieldDefaults(at url: URL) throws {
        let columns = try read(url) { db in
            try Row.fetchAll(db, sql: "PRAGMA table_info(browserSiteShield)")
        }
        var info: [String: (notNull: Bool, defaultValue: String?)] = [:]
        for row in columns {
            let name = try row.decode(String.self, forColumn: "name")
            let notNull = try row.decode(Int.self, forColumn: "notnull") != 0
            let rawDefault: String? = row["dflt_value"]
            let normalized = rawDefault?.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            info[name] = (notNull, normalized)
        }
        XCTAssertEqual(Set(info.keys), [
            "host", "shieldsEnabled", "adsLevel", "blockScripts", "fingerprinting", "cookies", "updated",
        ])
        XCTAssertEqual(info["host"]?.notNull, true)
        XCTAssertEqual(info["shieldsEnabled"]?.notNull, true)
        XCTAssertTrue(info["shieldsEnabled"]?.defaultValue == "1" || info["shieldsEnabled"]?.defaultValue == "true")
        XCTAssertEqual(info["adsLevel"]?.defaultValue, "standard")
        XCTAssertTrue(info["blockScripts"]?.defaultValue == "0" || info["blockScripts"]?.defaultValue == "false")
        XCTAssertEqual(info["fingerprinting"]?.defaultValue, "standard")
        XCTAssertEqual(info["cookies"]?.defaultValue, "thirdParty")
        XCTAssertEqual(info["updated"]?.notNull, true)
        XCTAssertNil(info["updated"]?.defaultValue)
    }

    /// The non-Personal table: the legacy columns plus the leading profile key, with the
    /// (profileID, host) primary key. Empty until a profile other than Personal writes.
    private func assertSiteShieldProfileTable(at url: URL) throws {
        let columns = try read(url) { db in
            try Row.fetchAll(db, sql: "PRAGMA table_info(browserSiteShieldProfile)")
        }
        var info: [String: (notNull: Bool, primaryKeyOrdinal: Int, defaultValue: String?)] = [:]
        for row in columns {
            let name = try row.decode(String.self, forColumn: "name")
            let notNull = try row.decode(Int.self, forColumn: "notnull") != 0
            let primaryKeyOrdinal = try row.decode(Int.self, forColumn: "pk")
            let rawDefault: String? = row["dflt_value"]
            let normalized = rawDefault?.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            info[name] = (notNull, primaryKeyOrdinal, normalized)
        }
        XCTAssertEqual(Set(info.keys), [
            "profileID", "host", "shieldsEnabled", "adsLevel",
            "blockScripts", "fingerprinting", "cookies", "updated",
        ])
        XCTAssertEqual(info["profileID"]?.primaryKeyOrdinal, 1)
        XCTAssertEqual(info["host"]?.primaryKeyOrdinal, 2)
        XCTAssertEqual(info["profileID"]?.notNull, true)
        XCTAssertEqual(info["host"]?.notNull, true)
        XCTAssertEqual(info["shieldsEnabled"]?.notNull, true)
        XCTAssertTrue(info["shieldsEnabled"]?.defaultValue == "1" || info["shieldsEnabled"]?.defaultValue == "true")
        XCTAssertEqual(info["adsLevel"]?.defaultValue, "standard")
        XCTAssertTrue(info["blockScripts"]?.defaultValue == "0" || info["blockScripts"]?.defaultValue == "false")
        XCTAssertEqual(info["fingerprinting"]?.defaultValue, "standard")
        XCTAssertEqual(info["cookies"]?.defaultValue, "thirdParty")
        XCTAssertEqual(info["updated"]?.notNull, true)
        XCTAssertNil(info["updated"]?.defaultValue)
    }
}

private enum V1Fixture {
    static let comHistory = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    static let orgHistory = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    static let comBookmark = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    static let orgBookmark = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    static let comURL = "https://example.com/kept"
    static let orgURL = "https://example.org/also"
}
