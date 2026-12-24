// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import GRDB
import RaindropModels
import XCTest
@testable import RainMac

final class BrowserLibraryStoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testReopenPreservesHistoryAndOrderedBookmarks() async throws {
        let url = root.appendingPathComponent("library.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let older = URL(string: "https://older.example.invalid/a")!
        let newer = URL(string: "https://newer.example.invalid/b")!
        try await store.recordVisit(url: older, title: "Older", date: Date(timeIntervalSince1970: 10), privacy: .normal)
        try await store.recordVisit(url: newer, title: "Newer", date: Date(timeIntervalSince1970: 20), privacy: .normal)
        let tiedA = URL(string: "https://tie-a.example.invalid/")!
        let tiedB = URL(string: "https://tie-b.example.invalid/")!
        let tie = Date(timeIntervalSince1970: 30)
        try await store.recordVisit(url: tiedA, title: "Tie A", date: tie, privacy: .normal)
        try await store.recordVisit(url: tiedB, title: "Tie B", date: tie, privacy: .normal)
        let first = try await store.addBookmark(url: older, title: "First", privacy: .normal)
        let second = try await store.addBookmark(url: newer, title: "Second", privacy: .normal)
        let history = try await store.history(matching: "", limit: 10)
        let marks = try await store.bookmarks()
        let tied = history.filter { $0.lastVisit == tie }
        let tiedByID = tied.sorted { uuidData($0.id).lexicographicallyPrecedes(uuidData($1.id)) }
        XCTAssertEqual(tied.map(\.id), tiedByID.map(\.id))
        XCTAssertEqual(history.map(\.lastVisit), [tie, tie, Date(timeIntervalSince1970: 20), Date(timeIntervalSince1970: 10)])

        let reopened = try await BrowserLibraryStore.open(at: url)
        let historyAgain = try await reopened.history(matching: " ", limit: 10)
        let marksAgain = try await reopened.bookmarks()
        XCTAssertEqual(historyAgain, history)
        XCTAssertEqual(marksAgain.map(\.id), [first.id, second.id])
        XCTAssertEqual(marksAgain.map(\.sortOrder), [0, 1])
        XCTAssertEqual(marksAgain, marks)
        try assertModes(url)

        try await revisitIncrementsAndTitleUpdateDoesNot()
        try await literalWildcardSearchAndBoundedLimit()
        try await duplicateBookmarkRetainsIdentityAndOrder()
        try await reorderSurvivesReopenAndInvalidPermutationIsUnchanged()
        try await clearHistoryPreservesBookmarks()
    }

    private func revisitIncrementsAndTitleUpdateDoesNot() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("visits.sqlite"))
        let page = URL(string: "https://visits.example.invalid/path")!
        try await store.recordVisit(url: page, title: "One", date: Date(timeIntervalSince1970: 5), privacy: .normal)
        try await store.recordVisit(url: page, title: "Two", date: Date(timeIntervalSince1970: 9), privacy: .normal)
        let afterRevisit = try await store.history(matching: "", limit: 1)
        XCTAssertEqual(afterRevisit.count, 1)
        XCTAssertEqual(afterRevisit[0].visitCount, 2)
        XCTAssertEqual(afterRevisit[0].title, "Two")
        XCTAssertEqual(afterRevisit[0].lastVisit, Date(timeIntervalSince1970: 9))
        let stableID = afterRevisit[0].id

        try await store.updateHistoryTitle(url: page, title: "Renamed", privacy: .normal)
        let afterTitle = try await store.history(matching: "", limit: 1)
        XCTAssertEqual(afterTitle[0].id, stableID)
        XCTAssertEqual(afterTitle[0].visitCount, 2)
        XCTAssertEqual(afterTitle[0].title, "Renamed")
        XCTAssertEqual(afterTitle[0].lastVisit, Date(timeIntervalSince1970: 9))

        // Restored tabs read titles by address, only within their own profile.
        let unknown = URL(string: "https://unknown.example.invalid/")!
        let titles = try await store.historyTitles(for: [page, unknown], profileID: BrowserProfile.personalID)
        XCTAssertEqual(titles, [page: "Renamed"])
        let elsewhere = try await store.historyTitles(for: [page], profileID: UUID())
        XCTAssertTrue(elsewhere.isEmpty)
    }

    func testCommandBarHistoryRanksAnOlderHostPrefixAheadOfFortyTitleMatches() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("ranked-history.sqlite"))
        let hostURL = URL(string: "https://prefix.example/old")!
        try await store.recordVisit(
            url: hostURL,
            title: "Archived",
            date: Date(timeIntervalSince1970: 1_000),
            privacy: .normal
        )
        var titleURLs: [URL] = []
        for index in 0..<40 {
            let url = URL(string: "https://other\(index).example/page")!
            titleURLs.append(url)
            try await store.recordVisit(
                url: url,
                title: "prefix notes \(index)",
                date: Date(timeIntervalSince1970: 2_000 + TimeInterval(index)),
                privacy: .normal
            )
        }
        let ranked = try await store.commandBarHistory(matching: "prefix", limit: 40)
        XCTAssertEqual(ranked.count, 40)
        XCTAssertEqual(ranked[0].url, hostURL)
        XCTAssertFalse(ranked.contains { $0.url == titleURLs[0] })
        XCTAssertTrue(ranked.contains { $0.url == titleURLs[39] })

        let recent = try await store.history(matching: "prefix", limit: 40)
        XCTAssertEqual(recent.count, 40)
        XCTAssertFalse(recent.contains { $0.url == hostURL })
        XCTAssertEqual(recent[0].url, titleURLs[39])
    }

    private func literalWildcardSearchAndBoundedLimit() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("search.sqlite"))
        try await store.recordVisit(
            url: URL(string: "https://percent.example.invalid/a")!,
            title: "100% done",
            date: Date(timeIntervalSince1970: 3),
            privacy: .normal
        )
        try await store.recordVisit(
            url: URL(string: "https://plain.example.invalid/a")!,
            title: "100X done",
            date: Date(timeIntervalSince1970: 2),
            privacy: .normal
        )
        try await store.recordVisit(
            url: URL(string: "https://score.example.invalid/a_b")!,
            title: "a_b",
            date: Date(timeIntervalSince1970: 4),
            privacy: .normal
        )
        try await store.recordVisit(
            url: URL(string: "https://score.example.invalid/axb")!,
            title: "axb",
            date: Date(timeIntervalSince1970: 1),
            privacy: .normal
        )

        let percent = try await store.history(matching: "%", limit: 10)
        XCTAssertEqual(percent.map(\.title), ["100% done"])
        let underscore = try await store.history(matching: "_", limit: 10)
        XCTAssertEqual(underscore.map(\.title), ["a_b"])
        let newest = try await store.history(matching: "", limit: 1)
        XCTAssertEqual(newest.map(\.title), ["a_b"])

        do {
            _ = try await store.history(matching: "%", limit: 0)
            XCTFail("expected invalidLimit")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidLimit)
        }
        do {
            _ = try await store.history(matching: "%", limit: BrowserLibraryStore.maximumHistoryResultCount + 1)
            XCTFail("expected invalidLimit")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidLimit)
        }
        let still = try await store.history(matching: "%", limit: 10)
        XCTAssertEqual(still.map(\.title), ["100% done"])
    }

    private func duplicateBookmarkRetainsIdentityAndOrder() async throws {
        let url = root.appendingPathComponent("marks.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let firstURL = URL(string: "https://marks.example.invalid/1")!
        let secondURL = URL(string: "https://marks.example.invalid/2")!
        let original = try await store.addBookmark(url: firstURL, title: " ", privacy: .normal)
        _ = try await store.addBookmark(url: secondURL, title: "Keep", privacy: .normal)
        XCTAssertEqual(original.title, "marks.example.invalid")
        let again = try await store.addBookmark(url: firstURL, title: "Updated", privacy: .normal)
        XCTAssertEqual(again.id, original.id)
        XCTAssertEqual(again.sortOrder, original.sortOrder)
        XCTAssertEqual(again.created, original.created)
        XCTAssertEqual(again.title, "Updated")
        let listed = try await store.bookmarks()
        XCTAssertEqual(listed.map(\.id), [original.id, listed[1].id])
        XCTAssertEqual(listed.map(\.sortOrder), [0, 1])
        XCTAssertEqual(listed[0].title, "Updated")

        let reopened = try await BrowserLibraryStore.open(at: url)
        let persisted = try await reopened.bookmarks()
        XCTAssertEqual(persisted, listed)
    }

    private func reorderSurvivesReopenAndInvalidPermutationIsUnchanged() async throws {
        let url = root.appendingPathComponent("order.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let a = try await store.addBookmark(url: URL(string: "https://order.example.invalid/a")!, title: "A", privacy: .normal)
        let b = try await store.addBookmark(url: URL(string: "https://order.example.invalid/b")!, title: "B", privacy: .normal)
        let c = try await store.addBookmark(url: URL(string: "https://order.example.invalid/c")!, title: "C", privacy: .normal)
        let before = try await store.bookmarks()
        try await store.reorderBookmarks(ids: [c.id, a.id, b.id], privacy: .normal)
        let ordered = try await store.bookmarks()
        XCTAssertEqual(ordered.map(\.id), [c.id, a.id, b.id])
        XCTAssertEqual(ordered.map(\.sortOrder), [0, 1, 2])

        do {
            try await store.reorderBookmarks(ids: [b.id, a.id], privacy: .normal)
            XCTFail("expected invalidPermutation")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidPermutation)
        }
        do {
            try await store.reorderBookmarks(ids: [a.id, a.id, b.id], privacy: .normal)
            XCTFail("expected invalidPermutation")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidPermutation)
        }
        let afterReject = try await store.bookmarks()
        XCTAssertEqual(afterReject, ordered)

        let reopened = try await BrowserLibraryStore.open(at: url)
        let persisted = try await reopened.bookmarks()
        XCTAssertEqual(persisted.map(\.id), [c.id, a.id, b.id])
        XCTAssertEqual(before.map(\.id), [a.id, b.id, c.id])

        do {
            _ = try await reopened.renameBookmark(id: UUID(), title: "nope", privacy: .normal)
            XCTFail("expected bookmarkMissing")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .bookmarkMissing)
        }
        do {
            try await reopened.removeBookmark(id: UUID(), privacy: .normal)
            XCTFail("expected bookmarkMissing")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .bookmarkMissing)
        }
        let untouched = try await reopened.bookmarks()
        XCTAssertEqual(untouched, persisted)
    }

    func testPrivateAttemptsLeaveRowsAndBytesUntouched() async throws {
        let url = root.appendingPathComponent("private.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let page = URL(string: "https://kept.example.invalid/")!
        try await store.recordVisit(url: page, title: "Kept", date: Date(timeIntervalSince1970: 4), privacy: .normal)
        let mark = try await store.addBookmark(url: page, title: "Kept", privacy: .normal)
        let historyBefore = try await store.history(matching: "", limit: 10)
        let marksBefore = try await store.bookmarks()
        let bytesBefore = try snapshot(url)

        try await store.recordVisit(
            url: URL(string: "https://secret.example.invalid/private")!,
            title: "hidden",
            date: Date(timeIntervalSince1970: 99),
            privacy: .privateBrowsing
        )
        let privateMutations: [() async throws -> Void] = [
            { try await store.updateHistoryTitle(url: page, title: "no", privacy: .privateBrowsing) },
            { try await store.clearHistory(privacy: .privateBrowsing) },
            { _ = try await store.addBookmark(url: URL(string: "https://secret.example.invalid/mark")!, title: "no", privacy: .privateBrowsing) },
            { _ = try await store.renameBookmark(id: mark.id, title: "no", privacy: .privateBrowsing) },
            { try await store.removeBookmark(id: mark.id, privacy: .privateBrowsing) },
            { try await store.reorderBookmarks(ids: [mark.id], privacy: .privateBrowsing) },
        ]
        for mutation in privateMutations {
            do {
                try await mutation()
                XCTFail("expected privateBrowsingRejected")
            } catch let error as BrowserLibraryStore.LibraryError {
                XCTAssertEqual(error, .privateBrowsingRejected)
            }
        }

        let bytesAfter = try snapshot(url)
        let historyAfter = try await store.history(matching: "", limit: 10)
        let marksAfter = try await store.bookmarks()
        XCTAssertEqual(bytesAfter, bytesBefore)
        XCTAssertEqual(historyAfter, historyBefore)
        XCTAssertEqual(marksAfter, marksBefore)
    }

    func testMalformedInputsRejectedBeforeMutation() async throws {
        let url = root.appendingPathComponent("reject.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let page = URL(string: "https://ok.example.invalid/x")!
        try await store.recordVisit(url: page, title: "Ok", date: Date(timeIntervalSince1970: 1), privacy: .normal)
        _ = try await store.addBookmark(url: page, title: "Ok", privacy: .normal)
        let historyBefore = try await store.history(matching: "", limit: 10)
        let marksBefore = try await store.bookmarks()
        let bytesBefore = try snapshot(url)

        let badURLs = [
            URL(string: "file:///tmp/local")!,
            URL(string: "https://user:secret@creds.example.invalid/path")!,
            URL(string: "https://user@creds.example.invalid/")!,
            URL(string: "javascript:alert(1)")!,
            URL(string: "https:///missing-host")!,
        ]
        for bad in badURLs {
            do {
                try await store.recordVisit(url: bad, title: "x", date: Date(timeIntervalSince1970: 2), privacy: .normal)
                XCTFail("expected invalidURL")
            } catch let error as BrowserLibraryStore.LibraryError {
                XCTAssertEqual(error, .invalidURL)
            }
            do {
                _ = try await store.addBookmark(url: bad, title: "x", privacy: .normal)
                XCTFail("expected invalidURL")
            } catch let error as BrowserLibraryStore.LibraryError {
                XCTAssertEqual(error, .invalidURL)
            }
            let afterURL = try snapshot(url)
            let historyAfterURL = try await store.history(matching: "", limit: 10)
            let marksAfterURL = try await store.bookmarks()
            XCTAssertEqual(afterURL, bytesBefore)
            XCTAssertEqual(historyAfterURL, historyBefore)
            XCTAssertEqual(marksAfterURL, marksBefore)
        }
        do {
            try await store.recordVisit(
                url: page,
                title: "x",
                date: Date(timeIntervalSince1970: .infinity),
                privacy: .normal
            )
            XCTFail("expected invalidTimestamp")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidTimestamp)
        }
        do {
            try await store.updateHistoryTitle(url: page, title: " ", privacy: .normal)
            XCTFail("expected invalidTitle")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidTitle)
        }

        let bytesAfter = try snapshot(url)
        let historyAfter = try await store.history(matching: "", limit: 10)
        let marksAfter = try await store.bookmarks()
        XCTAssertEqual(bytesAfter, bytesBefore)
        XCTAssertEqual(historyAfter, historyBefore)
        XCTAssertEqual(marksAfter, marksBefore)
        try await combiningMarkTitleAndHugeQueryRejectedBeforeMutation()
        try await rejectionPermutationAndMissingBookmarkLeaveRows()
    }

    private func clearHistoryPreservesBookmarks() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("clear.sqlite"))
        let page = URL(string: "https://clear.example.invalid/")!
        try await store.recordVisit(url: page, title: "Gone", date: Date(timeIntervalSince1970: 8), privacy: .normal)
        let mark = try await store.addBookmark(url: page, title: "Stay", privacy: .normal)
        try await store.clearHistory(privacy: .normal)
        let history = try await store.history(matching: "", limit: 10)
        let marks = try await store.bookmarks()
        XCTAssertEqual(history, [])
        XCTAssertEqual(marks, [mark])
    }

    func testPermissionFailureDuringWriteRollsBackAndRetryCommitsOnce() async throws {
        let url = root.appendingPathComponent("chmod.sqlite")
        let failures = PermissionFailureBudget(remaining: 1)
        let store = try await BrowserLibraryStore.open(at: url, enforcePermissions: { @Sendable path, failure in
            try failures.enforce(path: path, failure: failure)
        })
        let page = URL(string: "https://chmod.example.invalid/")!
        try await store.recordVisit(url: page, title: "Once", date: Date(timeIntervalSince1970: 1), privacy: .normal)
        failures.arm()
        let before = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(before.map(\.visitCount), [1])

        do {
            try await store.recordVisit(url: page, title: "Twice", date: Date(timeIntervalSince1970: 2), privacy: .normal)
            XCTFail("expected writeFailed")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .writeFailed)
        }
        let rolledBack = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(rolledBack.map(\.visitCount), [1])
        XCTAssertEqual(rolledBack.map(\.title), ["Once"])
        XCTAssertEqual(rolledBack.map(\.lastVisit), [Date(timeIntervalSince1970: 1)])

        try await store.recordVisit(url: page, title: "Twice", date: Date(timeIntervalSince1970: 2), privacy: .normal)
        let after = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(after.map(\.visitCount), [2])
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after[0].visitCount, 2)
        XCTAssertEqual(after[0].title, "Twice")
        XCTAssertEqual(after[0].id, before[0].id)
        try assertModes(url)
        try await malformedHistoryRowReadsAsReadFailedAndKeepsFile()
        try await openRejectsURLWhosePathIsADifferentLocalFile()
        try await corruptFileOpenPreservesBytes()
    }

    private func malformedHistoryRowReadsAsReadFailedAndKeepsFile() async throws {
        let url = root.appendingPathComponent("malformed.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let page = URL(string: "https://kept.example.invalid/row")!
        try await store.recordVisit(url: page, title: "Kept", date: Date(timeIntervalSince1970: 4), privacy: .normal)

        let other = try DatabaseQueue(path: url.path)
        let corruptURL = "https://malformed.example.invalid/"
        try await other.write { db in
            try db.execute(
                sql: """
                INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    "not-a-uuid", corruptURL, "Nope", "not-a-count", 4.0,
                    BrowserProfile.personalID.uuidString,
                ]
            )
        }
        let beforeRead = try snapshot(url)
        do {
            _ = try await store.history(matching: "", limit: 10)
            XCTFail("expected readFailed")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .readFailed)
        }
        let afterRead = try snapshot(url)
        XCTAssertEqual(afterRead[""], beforeRead[""])
        XCTAssertEqual(afterRead["-wal"], beforeRead["-wal"])
        let urls = try await other.read { db in
            try String.fetchAll(db, sql: "SELECT url FROM browserHistory ORDER BY url ASC")
        }
        XCTAssertEqual(urls, [page.absoluteString, corruptURL].sorted())
    }

    private func combiningMarkTitleAndHugeQueryRejectedBeforeMutation() async throws {
        let url = root.appendingPathComponent("title-bytes.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let page = URL(string: "https://title.example.invalid/x")!
        try await store.recordVisit(url: page, title: "Ok", date: Date(timeIntervalSince1970: 1), privacy: .normal)
        _ = try await store.addBookmark(url: page, title: "Ok", privacy: .normal)
        let historyBefore = try await store.history(matching: "", limit: 10)
        let marksBefore = try await store.bookmarks()
        let bytesBefore = try snapshot(url)

        let marks = String(repeating: "\u{0301}", count: BrowserLibraryStore.maximumTitleUTF8Bytes / 2)
        let hugeTitle = "e" + marks
        XCTAssertEqual(hugeTitle.count, 1)
        XCTAssertGreaterThan(hugeTitle.utf8.count, BrowserLibraryStore.maximumTitleUTF8Bytes)
        let other = URL(string: "https://title.example.invalid/new")!
        do {
            try await store.recordVisit(url: page, title: hugeTitle, date: Date(timeIntervalSince1970: 2), privacy: .normal)
            XCTFail("expected invalidTitle")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidTitle)
        }
        do {
            _ = try await store.addBookmark(url: other, title: hugeTitle, privacy: .normal)
            XCTFail("expected invalidTitle")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidTitle)
        }
        let hugeQuery = String(repeating: "q", count: BrowserLibraryStore.maximumHistoryQueryUTF8Bytes + 1)
        do {
            _ = try await store.history(matching: hugeQuery, limit: 10)
            XCTFail("expected invalidQuery")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .invalidQuery)
        }

        let bytesAfter = try snapshot(url)
        let historyAfter = try await store.history(matching: "", limit: 10)
        let marksAfter = try await store.bookmarks()
        XCTAssertEqual(bytesAfter, bytesBefore)
        XCTAssertEqual(historyAfter, historyBefore)
        XCTAssertEqual(marksAfter, marksBefore)
        XCTAssertEqual(marksAfter.map(\.url), [page])
    }

    private func openRejectsURLWhosePathIsADifferentLocalFile() async throws {
        let name = "not-created-\(UUID().uuidString).sqlite"
        let local = root.appendingPathComponent(name)
        let remote = URL(string: "https://library.example.invalid\(root.path)/\(name)")!
        XCTAssertEqual(remote.path, local.path)
        do {
            _ = try await BrowserLibraryStore.open(at: remote)
            XCTFail("expected openFailed")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .openFailed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))

        let foreign = URL(string: "file://remote.example.invalid\(root.path)/\(name)")!
        XCTAssertEqual(foreign.path, local.path)
        do {
            _ = try await BrowserLibraryStore.open(at: foreign)
            XCTFail("expected openFailed")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .openFailed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
    }

    private func corruptFileOpenPreservesBytes() async throws {
        let url = root.appendingPathComponent("corrupt.sqlite")
        let bytes = Data(repeating: 0xFF, count: 64)
        try bytes.write(to: url)
        do {
            _ = try await BrowserLibraryStore.open(at: url)
            XCTFail("expected openFailed")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .openFailed)
        }
        let after = try Data(contentsOf: url)
        XCTAssertEqual(after, bytes)
    }

    /// §4 rejection rows that are not URL/title/query/limit: a subset permutation, a duplicate
    /// permutation, and a missing bookmark on rename and remove. Bytes and rows stay put.
    private func rejectionPermutationAndMissingBookmarkLeaveRows() async throws {
        let url = root.appendingPathComponent("reject-order.sqlite")
        let store = try await BrowserLibraryStore.open(at: url)
        let a = try await store.addBookmark(url: URL(string: "https://order.example.invalid/a")!, title: "A", privacy: .normal)
        let b = try await store.addBookmark(url: URL(string: "https://order.example.invalid/b")!, title: "B", privacy: .normal)
        let c = try await store.addBookmark(url: URL(string: "https://order.example.invalid/c")!, title: "C", privacy: .normal)
        let rowsBefore = try await store.bookmarks()
        let bytesBefore = try snapshot(url)
        let refusals: [() async throws -> Void] = [
            { try await store.reorderBookmarks(ids: [b.id, a.id], privacy: .normal) },
            { try await store.reorderBookmarks(ids: [a.id, a.id, b.id], privacy: .normal) },
            { _ = try await store.renameBookmark(id: UUID(), title: "nope", privacy: .normal) },
            { try await store.removeBookmark(id: UUID(), privacy: .normal) },
        ]
        let expected: [BrowserLibraryStore.LibraryError] = [
            .invalidPermutation, .invalidPermutation, .bookmarkMissing, .bookmarkMissing,
        ]
        for (refusal, error) in zip(refusals, expected) {
            do {
                try await refusal()
                XCTFail("expected \(error)")
            } catch let caught as BrowserLibraryStore.LibraryError {
                XCTAssertEqual(caught, error)
            }
            let bytesAfter = try snapshot(url)
            let rowsAfter = try await store.bookmarks()
            XCTAssertEqual(bytesAfter, bytesBefore)
            XCTAssertEqual(rowsAfter, rowsBefore)
        }
        XCTAssertEqual(rowsBefore.map(\.id), [a.id, b.id, c.id])
    }

    /// Visits at now−30 min, now−5 h (today), now−26 h (yesterday), and now−5 days.
    /// The clear clock is 15:00 local so those offsets stay in those calendar buckets.
    func testClearHistoryRangeDropsOnlyTheVisitsInsideIt() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("range.sqlite"))
        let calendar = Calendar.current
        var parts = calendar.dateComponents([.year, .month, .day], from: Date())
        parts.hour = 15
        parts.minute = 0
        parts.second = 0
        let now = try XCTUnwrap(calendar.date(from: parts))
        let hourURL = URL(string: "https://last-hour.example.invalid/")!
        let todayURL = URL(string: "https://earlier-today.example.invalid/")!
        let yesterdayURL = URL(string: "https://yesterday.example.invalid/")!
        let olderURL = URL(string: "https://five-days.example.invalid/")!
        try await store.recordVisit(url: hourURL, title: "Hour", date: now.addingTimeInterval(-30 * 60), privacy: .normal)
        try await store.recordVisit(url: todayURL, title: "Today", date: now.addingTimeInterval(-5 * 60 * 60), privacy: .normal)
        try await store.recordVisit(url: yesterdayURL, title: "Yesterday", date: now.addingTimeInterval(-26 * 60 * 60), privacy: .normal)
        try await store.recordVisit(url: olderURL, title: "Older", date: now.addingTimeInterval(-5 * 24 * 60 * 60), privacy: .normal)
        let other = try await store.createProfile(name: "Work")
        let otherURL = URL(string: "https://other-profile.example.invalid/hour")!
        try await store.recordVisit(
            url: otherURL,
            title: "Other",
            date: now.addingTimeInterval(-30 * 60),
            privacy: .normal,
            profileID: other.id
        )
        let kept = try await store.addBookmark(url: olderURL, title: "Stay", privacy: .normal)

        try await store.clearHistory(privacy: .normal, range: .lastHour, now: now, calendar: calendar)
        let afterHour = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(Set(afterHour.map(\.url)), [todayURL, yesterdayURL, olderURL])
        let otherAfterHour = try await store.history(matching: "", limit: 10, profileID: other.id)
        XCTAssertEqual(otherAfterHour.map(\.url), [otherURL])

        try await store.clearHistory(privacy: .normal, range: .todayAndYesterday, now: now, calendar: calendar)
        let afterDays = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(afterDays.map(\.url), [olderURL])
        let marks = try await store.bookmarks()
        XCTAssertEqual(marks, [kept])
        let otherStill = try await store.history(matching: "", limit: 10, profileID: other.id)
        XCTAssertEqual(otherStill.map(\.url), [otherURL])
    }

    /// America/Santiago on 2026-09-06 starts at 01:00. Yesterday's boundary is that
    /// day's civil midnight, not 01:00.
    func testTodayAndYesterdayUsesTheCivilMidnightAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        calendar.timeZone = zone
        var parts = DateComponents()
        parts.calendar = calendar
        parts.timeZone = zone
        parts.year = 2026
        parts.month = 9
        parts.day = 6
        parts.hour = 15
        let now = try XCTUnwrap(calendar.date(from: parts))
        let startOfToday = calendar.startOfDay(for: now)
        XCTAssertEqual(calendar.component(.hour, from: startOfToday), 1)
        XCTAssertEqual(
            BrowserLibraryStore.HistoryClearRange.today.cutoff(now: now, calendar: calendar),
            startOfToday
        )
        let shifted = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: startOfToday))
        XCTAssertEqual(calendar.component(.hour, from: shifted), 1)
        let startOfYesterday = calendar.startOfDay(for: shifted)
        XCTAssertEqual(calendar.component(.hour, from: startOfYesterday), 0)
        XCTAssertEqual(
            BrowserLibraryStore.HistoryClearRange.todayAndYesterday.cutoff(now: now, calendar: calendar),
            startOfYesterday
        )
    }

    /// One URL visited five days ago and again thirty minutes ago. Clearing the last
    /// hour keeps the earlier visit. A legacy row with no visit rows is one visit at
    /// `lastVisit`: inside the range it is deleted, outside it is kept.
    func testClearHistoryKeepsEarlierVisitsToTheSameURL() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("repeat.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = now.addingTimeInterval(-5 * 24 * 60 * 60)
        let recent = now.addingTimeInterval(-30 * 60)
        let url = URL(string: "https://repeat.example.invalid/")!
        try await store.recordVisit(url: url, title: "Repeat", date: older, privacy: .normal)
        try await store.recordVisit(url: url, title: "Repeat", date: recent, privacy: .normal)
        let inside = now.addingTimeInterval(-10 * 60)
        let outside = now.addingTimeInterval(-3 * 24 * 60 * 60)
        let personal = BrowserProfile.personalID.uuidString
        try await store.databaseQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [UUID(), "https://legacy-inside.example.invalid/", "Inside", 7, inside.timeIntervalSince1970, personal]
            )
            try db.execute(
                sql: """
                INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [UUID(), "https://legacy-outside.example.invalid/", "Outside", 4, outside.timeIntervalSince1970, personal]
            )
        }

        try await store.clearHistory(privacy: .normal, range: .lastHour, now: now, calendar: Calendar(identifier: .gregorian))
        let rows = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(rows.map(\.url.absoluteString).sorted(), [
            "https://legacy-outside.example.invalid/",
            "https://repeat.example.invalid/",
        ])
        let kept = try XCTUnwrap(rows.first { $0.url == url })
        XCTAssertEqual(kept.visitCount, 1)
        XCTAssertEqual(kept.lastVisit, older)
        let legacy = try XCTUnwrap(rows.first { $0.url.absoluteString == "https://legacy-outside.example.invalid/" })
        XCTAssertEqual(legacy.visitCount, 4)
        XCTAssertEqual(legacy.lastVisit, outside)
    }

    /// A pre-v8 row has a count and `lastVisit` but no visit timestamps. Revisiting it
    /// must keep that older visit when the new one is cleared.
    func testRevisitingALegacyRowKeepsTheOlderVisitAfterARangedClear() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("legacy-revisit.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = now.addingTimeInterval(-5 * 24 * 60 * 60)
        let url = URL(string: "https://legacy-revisit.example.invalid/")!
        try await store.databaseQueue.write { db in
            try db.execute(
                sql: """
                INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    UUID(), url.absoluteString, "Legacy", 1, older.timeIntervalSince1970,
                    BrowserProfile.personalID.uuidString,
                ]
            )
        }
        try await store.recordVisit(url: url, title: "Legacy", date: now, privacy: .normal)

        try await store.clearHistory(
            privacy: .normal,
            range: .lastHour,
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        let rows = try await store.history(matching: "", limit: 10)
        let kept = try XCTUnwrap(rows.first { $0.url == url })
        XCTAssertEqual(rows.map(\.url), [url])
        XCTAssertEqual(kept.visitCount, 1)
        XCTAssertEqual(kept.lastVisit, older)
    }

    /// One visit five days ago, then 100 inside the last hour. The cap folds the old
    /// timestamp; clearing the hour must still restore it.
    func testClearingTheLastHourKeepsAVisitFoldedPastTheCap() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("capped.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = now.addingTimeInterval(-5 * 24 * 60 * 60)
        let recent = now.addingTimeInterval(-30 * 60)
        let url = URL(string: "https://capped.example.invalid/")!
        try await store.recordVisit(url: url, title: "Old", date: older, privacy: .normal)
        for offset in 0..<100 {
            try await store.recordVisit(
                url: url,
                title: "Recent",
                date: recent.addingTimeInterval(TimeInterval(offset)),
                privacy: .normal
            )
        }

        try await store.clearHistory(
            privacy: .normal,
            range: .lastHour,
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        let rows = try await store.history(matching: "", limit: 10)
        let kept = try XCTUnwrap(rows.first { $0.url == url })
        XCTAssertEqual(rows.map(\.url), [url])
        XCTAssertEqual(kept.visitCount, 1)
        XCTAssertEqual(kept.lastVisit, older)
    }

    /// The visit score (`mac-address-suggestions` D1): visits fade by half every 30 days,
    /// reloads add nothing and typed visits count three times; a range clear takes its visits
    /// and picks out; imported counts seed it, capped and never in the future; and writes an
    /// older build made after a rollback are rebuilt when this version opens the library.
    func testVisitScoreFadesIgnoresReloadsSurvivesClearsImportsAndRollback() async throws {
        let path = root.appendingPathComponent("score.sqlite")
        var store = try await BrowserLibraryStore.open(at: path)
        let now = Date()
        let day: TimeInterval = 24 * 60 * 60
        let daily = URL(string: "https://daily.example.invalid/")!
        let yearAgo = URL(string: "https://year-ago.example.invalid/")!
        let cleared = URL(string: "https://cleared.example.invalid/")!
        for index in 0..<30 {
            try await store.recordVisit(url: daily, title: "Daily", date: now.addingTimeInterval(-Double(index) * day), privacy: .normal)
        }
        for index in 0..<120 {
            try await store.recordVisit(url: yearAgo, title: "Old", date: now.addingTimeInterval(-365 * day - Double(index) * 60), privacy: .normal)
        }
        func score(_ url: URL) async throws -> (score: Double, at: Double?, key: Double?) {
            try await store.databaseQueue.read { db in
                let row = try XCTUnwrap(try Row.fetchOne(db, sql: "SELECT score, scoreAt, scoreKey FROM browserHistory WHERE url = ?", arguments: [url.absoluteString]))
                return (row["score"], row["scoreAt"], row["scoreKey"])
            }
        }
        // The stored score is the value at the newest visit; compare both as of now.
        func current(_ value: (score: Double, at: Double?, key: Double?)) throws -> Double {
            BrowserLibraryStore.decayed(value.score, from: try XCTUnwrap(value.at), to: now.timeIntervalSince1970)
        }
        let dailyScore = try await score(daily), oldScore = try await score(yearAgo)
        XCTAssertGreaterThan(try current(dailyScore), try current(oldScore), "A page visited daily this month must beat 120 visits a year ago")
        XCTAssertGreaterThan(try XCTUnwrap(dailyScore.key), try XCTUnwrap(oldScore.key), "The sort key must order like the score")
        XCTAssertLessThan(try current(oldScore), 1, "Visits a year old weigh almost nothing")
        // The 120 visits overflowed the 100 stored: the folded ones keep their weight.
        let folded = try await store.databaseQueue.read { db in
            try Double.fetchOne(db, sql: "SELECT foldedWeight FROM browserHistory WHERE url = ?", arguments: [yearAgo.absoluteString])
        }
        XCTAssertGreaterThan(try XCTUnwrap(folded), 19.9)

        for _ in 0..<20 { try await store.recordVisit(url: daily, title: "Daily", date: now, privacy: .normal, kind: .reload) }
        let afterReloads = try await score(daily).score
        XCTAssertEqual(afterReloads, dailyScore.score, accuracy: 0.01, "Reloads must not raise the score")
        try await store.recordVisit(url: daily, title: "Daily", date: now, privacy: .normal, kind: .typed)
        let afterTyped = try await score(daily).score
        XCTAssertEqual(afterTyped - afterReloads, 3, accuracy: 0.01, "A typed visit counts three")

        // One visit 30 days old reads half; a weight-0 visit a day later moves the score's
        // time but not its rank.
        let month = URL(string: "https://month.example.invalid/")!
        try await store.recordVisit(url: month, title: "Month", date: now.addingTimeInterval(-30 * day), privacy: .normal)
        let monthScore = try await score(month)
        XCTAssertEqual(try current(monthScore), 0.5, accuracy: 0.001, "The half-life is 30 days")
        try await store.recordVisit(url: month, title: "Month", date: now.addingTimeInterval(-29 * day), privacy: .normal, kind: .reload)
        let moved = try await score(month)
        XCTAssertEqual(try XCTUnwrap(moved.at), now.timeIntervalSince1970 - 29 * day, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(moved.key), try XCTUnwrap(monthScore.key), accuracy: 1e-9, "A reload must not change the rank")

        // An import of a page already learned adds its count, capped, and never lowers it.
        let beforeImport = try current(try await score(daily))
        let batch = ImportBatch(source: .browserFolder(browserID: "chrome"), bookmarks: [], readingList: [],
                                historyByProfile: ["": [ImportedHistoryVisit(url: daily, title: "Daily", visitCount: 400,
                                                                             lastVisit: now.addingTimeInterval(-2 * day))]],
                                skipped: [])
        _ = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all)
        let afterImport = try current(try await score(daily))
        XCTAssertGreaterThanOrEqual(afterImport, beforeImport, "An import must never lower a learned score")
        XCTAssertLessThanOrEqual(afterImport - beforeImport, 10.001, "An import adds at most the seed")

        // An older build's clear zeroes the folded count and time but leaves the weight: a
        // later trim must not bring the cleared weight back.
        try await store.databaseQueue.write { db in
            try db.execute(sql: "UPDATE browserHistory SET foldedCount = 0, foldedLastVisit = NULL, visitCount = 100 WHERE url = ?",
                           arguments: [yearAgo.absoluteString])
        }
        for index in 0..<2 {
            try await store.recordVisit(url: yearAgo, title: "Old", date: now.addingTimeInterval(-300 * day + Double(index)), privacy: .normal)
        }
        let foldedAfter = try await store.databaseQueue.read { db in
            try Double.fetchOne(db, sql: "SELECT foldedWeight FROM browserHistory WHERE url = ?", arguments: [yearAgo.absoluteString])
        }
        XCTAssertLessThan(try XCTUnwrap(foldedAfter), 2.5, "Folded weight an older build cleared came back")

        // Clearing the last hour takes its visits out of the score, and its picks with them.
        for index in 0..<3 { try await store.recordVisit(url: cleared, title: "Cleared", date: now.addingTimeInterval(-10 * day - Double(index)), privacy: .normal) }
        let beforeRecent = try await score(cleared).score
        for index in 0..<5 { try await store.recordVisit(url: cleared, title: "Cleared", date: now.addingTimeInterval(-Double(index) * 60), privacy: .normal, kind: .typed) }
        try await store.databaseQueue.write { db in
            for (input, used) in [("cl", now.timeIntervalSince1970 - 60), ("cle", now.timeIntervalSince1970 - 20 * day)] {
                try db.execute(sql: """
                    INSERT INTO browserAddressPick (historyID, input, count, lastUsed)
                    SELECT id, ?, 1, ? FROM browserHistory WHERE url = ?
                    """, arguments: [input, used, cleared.absoluteString])
            }
        }
        try await store.clearHistory(privacy: .normal, range: .lastHour, now: now)
        let afterClear = try await score(cleared)
        XCTAssertEqual(afterClear.score, beforeRecent, accuracy: 0.01, "The cleared hour must leave the score")
        let picks = try await store.databaseQueue.read { db in
            try String.fetchAll(db, sql: "SELECT input FROM browserAddressPick ORDER BY input")
        }
        XCTAssertEqual(picks, ["cle"], "A pick made in the cleared hour must go, an older one stays")

        // An import (or an older build) writes a count without visit times, one with a date
        // in the future, and an older build adds a visit without touching the score.
        let imported = URL(string: "https://imported.example.invalid/")!
        try await store.databaseQueue.write { db in
            try db.execute(sql: """
                INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID)
                VALUES (?, ?, 'Imported', 500, ?, ?)
                """, arguments: [UUID(), imported.absoluteString, now.timeIntervalSince1970 + 365 * day, BrowserProfile.personalID.uuidString])
            try db.execute(sql: """
                UPDATE browserHistory SET visitCount = visitCount + 1, lastVisit = ? WHERE url = ?
                """, arguments: [now.timeIntervalSince1970, cleared.absoluteString])
            try db.execute(sql: """
                INSERT INTO browserHistoryVisit (id, historyID, visitedAt)
                SELECT ?, id, ? FROM browserHistory WHERE url = ?
                """, arguments: [UUID(), now.timeIntervalSince1970, cleared.absoluteString])
        }
        store = try await BrowserLibraryStore.open(at: path)
        let seeded = try await score(imported)
        XCTAssertEqual(seeded.score, 10, accuracy: 0.01, "500 imported visits seed at most 10")
        XCTAssertLessThanOrEqual(try XCTUnwrap(seeded.at), Date().timeIntervalSince1970 + 1, "A future date is clamped to now")
        let repaired = try await score(cleared).score
        XCTAssertEqual(repaired, BrowserLibraryStore.decayed(beforeRecent, from: now.timeIntervalSince1970 - 10 * day, to: now.timeIntervalSince1970) + 1,
                       accuracy: 0.05, "An older build's visit must be in the score after reopening")
    }

    /// The migrations on a library from before them. `mac-v12-address-suggestions`: folded
    /// visits start at weight 1 each, capped at 10, and the first open rebuilds every score.
    /// `mac-v13-browser-import-folders` rebuilds the import items' table: its rows stay, it
    /// takes a `folder` item, and removing a record still takes its items.
    func testMigrationSeedsEveryScoreOnAnOlderLibrary() async throws {
        let path = root.appendingPathComponent("older.sqlite")
        let queue = try DatabaseQueue(path: path.path)
        var migrator = DatabaseMigrator()
        BrowserLibraryMigrations.register(on: &migrator, through: BrowserLibraryMigrations.browserImport)
        try migrator.migrate(queue)
        let now = Date().timeIntervalSince1970
        let rows = 10_000
        try await queue.write { db in
            for index in 0..<rows {
                let id = UUID()
                let folded = index % 40
                try db.execute(sql: """
                    INSERT INTO browserHistory (id, url, title, visitCount, lastVisit, profileID, foldedCount, foldedLastVisit)
                    VALUES (?, ?, 'Page', ?, ?, ?, ?, ?)
                    """, arguments: [id, "https://older\(index).example.invalid/", 3 + folded, now - Double(index) * 60,
                                     BrowserProfile.personalID.uuidString, folded, folded > 0 ? now - Double(index) * 60 - 3600 : nil])
                for visit in 0..<3 {
                    try db.execute(sql: "INSERT INTO browserHistoryVisit (id, historyID, visitedAt) VALUES (?, ?, ?)",
                                   arguments: [UUID(), id, now - Double(index) * 60 - Double(visit)])
                }
            }
        }
        let record = UUID(), tab = UUID(), session = UUID()
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO browserImportRecord (id, profileID, browserID, sourceProfile, started, state, report)
                VALUES (?, ?, 'arc', 'Default', ?, 'done', ?)
                """, arguments: [record.uuidString, BrowserProfile.personalID.uuidString, now, Data()])
            try db.execute(sql: "INSERT INTO browserImportItem (recordID, kind, rainID, sourceID, folderPath) VALUES (?, 'tab', ?, 't-1', 'Docs')",
                           arguments: [record.uuidString, tab.uuidString])
            try db.execute(sql: "INSERT INTO browserImportItem (recordID, kind, rainID, sourceID, emoji) VALUES (?, 'session', ?, 's-1', '💼')",
                           arguments: [record.uuidString, session.uuidString])
        }
        try queue.close()
        // Measured 2026-11-25 (Debug, this Mac): 0.47 s for the 10,000 rows, once.
        let store = try await BrowserLibraryStore.open(at: path)
        let summary = try await store.databaseQueue.read { db in
            try XCTUnwrap(try Row.fetchOne(db, sql: """
                SELECT SUM(scoreVisitCount != visitCount) AS stale, SUM(scoreKey IS NULL) AS unkeyed,
                       MAX(foldedWeight) AS maxFolded, MIN(score) AS minScore
                FROM browserHistory
                """))
        }
        XCTAssertEqual(summary["stale"] as Int, 0, "Every score must be rebuilt on the first open")
        XCTAssertEqual(summary["unkeyed"] as Int, 0)
        XCTAssertEqual(summary["maxFolded"] as Double, 10, accuracy: 0.001, "Folded visits seed at most 10")
        XCTAssertGreaterThan(summary["minScore"] as Double, 2.9)

        let folder = UUID()
        let items = try await store.databaseQueue.write { db -> [Row] in
            try db.execute(sql: "INSERT INTO browserImportItem (recordID, kind, rainID, sourceID, folderPath) VALUES (?, 'folder', ?, 'f-1', 'Docs')",
                           arguments: [record.uuidString, folder.uuidString])
            return try Row.fetchAll(db, sql: "SELECT kind, rainID, sourceID, folderPath, emoji FROM browserImportItem ORDER BY kind")
        }
        XCTAssertEqual(items.map { $0["kind"] as String }, ["folder", "session", "tab"])
        XCTAssertEqual(items.map { $0["folderPath"] as String? }, ["Docs", nil, "Docs"], "the rows from before keep every column")
        XCTAssertEqual(items.map { $0["emoji"] as String? }, [nil, "💼", nil])
        let recorded = try await store.browserImportRecords(profileID: BrowserProfile.personalID)
        XCTAssertEqual(recorded.first?.items[.folder], [folder: "f-1"])
        XCTAssertEqual(recorded.first?.items[.tab], [tab: "t-1"])
        let left = try await store.databaseQueue.write { db -> Int in
            try db.execute(sql: "DELETE FROM browserImportRecord WHERE id = ?", arguments: [record.uuidString])
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM browserImportItem") ?? -1
        }
        XCTAssertEqual(left, 0, "removing a record takes its items")
    }

    /// An older build can raise `visitCount` and `lastVisit` without a visit row.
    /// Clearing the hour removes that recent visit and keeps the one already timestamped.
    func testClearingTheLastHourDropsAnAggregateOnlyRecentVisit() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("stale-writer.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = now.addingTimeInterval(-5 * 24 * 60 * 60)
        let url = URL(string: "https://stale-writer.example.invalid/")!
        try await store.recordVisit(url: url, title: "Old", date: older, privacy: .normal)
        try await store.databaseQueue.write { db in
            try db.execute(
                sql: """
                UPDATE browserHistory
                SET visitCount = visitCount + 1, lastVisit = ?
                WHERE url = ?
                """,
                arguments: [now.timeIntervalSince1970, url.absoluteString]
            )
        }

        try await store.clearHistory(
            privacy: .normal,
            range: .lastHour,
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        let rows = try await store.history(matching: "", limit: 10)
        let kept = try XCTUnwrap(rows.first { $0.url == url })
        XCTAssertEqual(rows.map(\.url), [url])
        XCTAssertEqual(kept.visitCount, 1)
        XCTAssertEqual(kept.lastVisit, older)
    }

    private func uuidData(_ id: UUID) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    private func snapshot(_ database: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: database.path + suffix)
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            files[suffix] = try Data(contentsOf: file)
        }
        return files
    }

    private func assertModes(_ database: URL) throws {
        let parentMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: database.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
        )
        XCTAssertEqual(parentMode.uint16Value & 0o777, 0o700)
        for suffix in ["", "-wal", "-shm"] {
            let path = database.path + suffix
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let mode = try XCTUnwrap(
                FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
            )
            XCTAssertEqual(mode.uint16Value & 0o777, 0o600)
        }
    }
}

private final class PermissionFailureBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var remaining: Int

    init(remaining: Int) {
        self.remaining = remaining
    }

    /// The next `writeFailed` enforcement consumes one failure. Open and the seed write stay successful.
    func arm() {
        lock.lock()
        armed = true
        lock.unlock()
    }

    func enforce(path: String, failure: BrowserLibraryStore.LibraryError) throws {
        let shouldFail: Bool = lock.withLock {
            guard armed, failure == .writeFailed, remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        if shouldFail {
            throw BrowserLibraryStore.LibraryError.writeFailed
        }
        try BrowserLibraryStore.restrictDatabaseFiles(at: path, failure: failure)
    }
}
