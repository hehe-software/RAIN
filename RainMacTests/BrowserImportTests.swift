// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropImport
import RaindropModels
import UniformTypeIdentifiers
import WebKit
import XCTest
import ZIPFoundation
@testable import RainMac

final class BrowserImportTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    func testSafariExportImportsIntoTheChosenProfileAndNeverOpensSecrets() async throws {
        let zip = try safariExport()
        let data = try Data(contentsOf: zip)
        try assertSecretEntriesCannotBeExtracted(data)

        let batch = try SafariArchiveImporter.importArchive(at: zip)
        let encoded = String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)
        XCTAssertFalse(encoded.contains(Self.passwordCanary))
        XCTAssertFalse(encoded.contains(Self.cardCanary))
        XCTAssertEqual(batch.source, .safariArchive(browserName: "Safari", browserVersion: "18.6"))
        XCTAssertTrue(batch.skipped.contains { $0.reason == .passwordsNotImported && $0.entryName == "Passwords.csv" })
        XCTAssertTrue(batch.skipped.contains { $0.reason == .paymentCardsNotImported && $0.entryName == "PaymentCards.json" })

        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("library.sqlite"))
        let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        let favorite = URL(string: "https://example.com/fav")!
        try await store.addBookmark(url: favorite, title: "Mine", privacy: .normal, profileID: work.id)

        let counts = try await store.importBatch(batch, into: work.id, kinds: .all)
        XCTAssertEqual(counts.imported, 4)
        XCTAssertEqual(counts.skippedDuplicates, 1)
        XCTAssertEqual(counts.rejected, 1)

        let bookmarks = try await store.bookmarks(profileID: work.id)
        XCTAssertEqual(bookmarks.map(\.title), ["Mine", "Favorites / Nested"])
        XCTAssertEqual(bookmarks.map(\.url.absoluteString), [favorite.absoluteString, "https://example.com/nested"])
        XCTAssertEqual(bookmarks.map(\.sortOrder), [0, 1])

        let reading = try await store.readingList(profileID: work.id)
        XCTAssertEqual(reading.map(\.url.absoluteString), ["https://example.com/later"])
        XCTAssertEqual(reading.map(\.title), ["Later"])
        XCTAssertEqual(reading.map(\.isRead), [false])

        let history = try await store.history(matching: "", limit: 10, profileID: work.id)
        XCTAssertEqual(history.map(\.url.absoluteString), ["https://work.example/only", "https://example.com/hist"])
        XCTAssertEqual(history.map(\.visitCount), [2, 4])
        XCTAssertEqual(history.map(\.lastVisit), [
            Date(timeIntervalSince1970: 9),
            Date(timeIntervalSince1970: 5),
        ])

        let personalBookmarks = try await store.bookmarks()
        let personalReading = try await store.readingList()
        let personalHistory = try await store.history(matching: "", limit: 10)
        let profileNames = try await store.profiles().map(\.name)
        XCTAssertEqual(personalBookmarks.count, 0)
        XCTAssertEqual(personalReading.count, 0)
        XCTAssertEqual(personalHistory.count, 0)
        XCTAssertEqual(profileNames, ["Personal", "Work"])
        try assertDatabaseLacks([Self.passwordCanary, Self.cardCanary, Self.credentialCanary])
        try await importingTheSameSafariExportTwiceCreatesNoDuplicates()
        try await importRollsBackWhenALaterKindFails()
    }

    private func importingTheSameSafariExportTwiceCreatesNoDuplicates() async throws {
        let batch = try SafariArchiveImporter.importArchive(at: try safariExport())
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("twice.sqlite"))
        let work = try await store.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")

        let first = try await store.importBatch(batch, into: work.id, kinds: .all)
        XCTAssertEqual(first.imported, 5)
        XCTAssertEqual(first.skippedDuplicates, 0)
        XCTAssertEqual(first.rejected, 1)

        let reading = try await store.readingList(profileID: work.id)
        let item = try XCTUnwrap(reading.first)
        try await store.setReadingListRead(id: item.id, isRead: true, privacy: .normal, profileID: work.id)

        let again = try await store.importBatch(batch, into: work.id, kinds: .all)
        XCTAssertEqual(again.imported, 0)
        XCTAssertEqual(again.skippedDuplicates, 5)
        XCTAssertEqual(again.rejected, 1)

        let bookmarks = try await store.bookmarks(profileID: work.id)
        let readFlags = try await store.readingList(profileID: work.id).map(\.isRead)
        let visitCounts = try await store.history(matching: "", limit: 10, profileID: work.id).map(\.visitCount)
        let personalBookmarks = try await store.bookmarks()
        let personalHistory = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(bookmarks.map(\.title), ["Favorites / Favorite", "Favorites / Nested"])
        XCTAssertEqual(readFlags, [true])
        XCTAssertEqual(visitCounts, [2, 4])
        XCTAssertEqual(personalBookmarks.count, 0)
        XCTAssertEqual(personalHistory.count, 0)
    }

    func testNetscapeFoldersFlattenInOrderAndUnsafeURLsAreRejected() async throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3>Work</H3>
            <DL><p>
                <DT><H3>Specs</H3>
                <DL><p>
                    <DT><A HREF="https://example.com/a">Alpha</A>
                    <DT><A HREF="javascript:alert(1)">Bad script</A>
                </DL><p>
                <DT><A HREF="https://example.com/b">Beta</A>
            </DL><p>
            <DT><A HREF="file:///tmp/secret.html">Local</A>
            <DT><A HREF="https://user:pw@example.com/secret">Creds</A>
            <DT><A HREF="https://example.com/c">Gamma</A>
        </DL><p>
        """
        let file = root.appendingPathComponent("bookmarks.html")
        try Data(html.utf8).write(to: file)
        // F12 runs the production parse entry, the same call the Import coordinator makes.
        let batch = try BrowserImportParser.parse(file).batch
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("html.sqlite"))
        let counts = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all)

        let bookmarks = try await store.bookmarks()
        XCTAssertEqual(bookmarks.map(\.title), ["Work / Specs / Alpha", "Work / Beta", "Gamma"])
        XCTAssertEqual(bookmarks.map(\.sortOrder), [0, 1, 2])
        XCTAssertEqual(bookmarks.map(\.url.absoluteString), [
            "https://example.com/a",
            "https://example.com/b",
            "https://example.com/c",
        ])
        let readingList = try await store.readingList()
        XCTAssertEqual(counts.imported, 3)
        XCTAssertEqual(counts.skippedDuplicates, 0)
        XCTAssertEqual(counts.rejected, 3)
        XCTAssertEqual(readingList.count, 0)
        try assertDatabaseLacks(["javascript:", "file://", "user:pw"])
        try await rejectedRowsCountOnlyTheSelectedKind()
        try readingListIDAllowsWhitespaceAroundEquals()
    }

    func testHistoryMergeKeepsTheLargerCountAndTheLaterVisit() async throws {
        executionTimeAllowance = 600
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("merge.sqlite"))
        let kept = URL(string: "https://example.com/kept")!
        let stays = URL(string: "https://example.com/stays")!
        let added = URL(string: "https://example.com/added")!
        let early = Date(timeIntervalSince1970: 100)
        let middle = Date(timeIntervalSince1970: 200)
        let later = Date(timeIntervalSince1970: 300)
        try await store.recordVisit(url: kept, title: "Kept", date: middle, privacy: .normal)
        try await store.recordVisit(url: stays, title: "Stays", date: later, privacy: .normal)
        // recordVisit starts at 1. Bring the stored counts up to the fixture.
        try await store.recordVisit(url: kept, title: "Kept", date: middle, privacy: .normal)
        try await store.recordVisit(url: kept, title: "Kept", date: middle, privacy: .normal)
        try await store.recordVisit(url: kept, title: "Kept", date: middle, privacy: .normal)
        try await store.recordVisit(url: stays, title: "Stays", date: later, privacy: .normal)
        try await store.recordVisit(url: stays, title: "Stays", date: later, privacy: .normal)

        let batch = ImportBatch(
            source: .bookmarksHTML,
            bookmarks: [],
            readingList: [],
            historyByProfile: ["": [
                ImportedHistoryVisit(url: kept, title: "From import", visitCount: 2, lastVisit: later),
                ImportedHistoryVisit(url: stays, title: "Old import", visitCount: 9, lastVisit: early),
                ImportedHistoryVisit(url: added, title: "Added", visitCount: 1, lastVisit: middle),
                ImportedHistoryVisit(
                    url: URL(string: "https://user:pw@example.com/secret")!,
                    title: "Secret",
                    visitCount: 8,
                    lastVisit: later
                ),
            ]],
            skipped: []
        )
        let counts = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all)
        XCTAssertEqual(counts.imported, 3)
        XCTAssertEqual(counts.skippedDuplicates, 0)
        XCTAssertEqual(counts.rejected, 1)

        let rows = try await store.history(matching: "", limit: 10)
        let byURL = Dictionary(uniqueKeysWithValues: rows.map { ($0.url.absoluteString, $0) })
        XCTAssertEqual(byURL[kept.absoluteString]?.visitCount, 4)
        XCTAssertEqual(byURL[kept.absoluteString]?.lastVisit, later)
        XCTAssertEqual(byURL[kept.absoluteString]?.title, "From import")
        XCTAssertEqual(byURL[stays.absoluteString]?.visitCount, 9)
        XCTAssertEqual(byURL[stays.absoluteString]?.lastVisit, later)
        XCTAssertEqual(byURL[stays.absoluteString]?.title, "Stays")
        XCTAssertEqual(byURL[added.absoluteString]?.visitCount, 1)
        XCTAssertEqual(rows.count, 3)
        try assertDatabaseLacks(["user:pw"])

        let again = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all)
        let mergedCounts = try await store.history(matching: "", limit: 10).map(\.visitCount).sorted()
        XCTAssertEqual(again.imported, 0)
        XCTAssertEqual(again.skippedDuplicates, 3)
        XCTAssertEqual(again.rejected, 1)
        XCTAssertEqual(mergedCounts, [1, 4, 9])
        try await historyImportKeepsTheNewest10000()
        try await prunedHistoryIsNotCountedAsImported()
        try await historyStaysBoundedToLatest10000()
    }

    private func historyImportKeepsTheNewest10000() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("cap.sqlite"))
        let old = URL(string: "https://old.example/gone")!
        try await store.recordVisit(url: old, title: "Old", date: Date(timeIntervalSince1970: 0), privacy: .normal)
        var visits: [ImportedHistoryVisit] = []
        visits.reserveCapacity(10_000)
        for index in 1...10_000 {
            // "H1" is a substring of H10, H100, and H10000. The oldest row needs its own token.
            let oldest = index == 1
            visits.append(ImportedHistoryVisit(
                url: URL(string: oldest ? "https://kept-first.example/only" : "https://hist.example/\(index)")!,
                title: oldest ? "KeptFirst" : "H\(index)",
                visitCount: 1,
                lastVisit: Date(timeIntervalSince1970: Double(index))
            ))
        }
        let batch = ImportBatch(
            source: .bookmarksHTML,
            bookmarks: [],
            readingList: [],
            historyByProfile: ["": visits],
            skipped: []
        )
        _ = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all)
        let gone = try await store.history(matching: "Old", limit: 10)
        XCTAssertEqual(gone, [])
        let rows = try await store.history(matching: "", limit: 10_000)
        XCTAssertEqual(rows.count, 10_000)
        let oldestKept = try await store.history(matching: "KeptFirst", limit: 10)
        XCTAssertEqual(rows.first?.lastVisit, Date(timeIntervalSince1970: 10_000))
        XCTAssertEqual(rows.first?.visitCount, 1)
        XCTAssertEqual(oldestKept.count, 1)
        XCTAssertEqual(oldestKept.first?.url.absoluteString, "https://kept-first.example/only")
        XCTAssertEqual(oldestKept.first?.visitCount, 1)
        XCTAssertEqual(oldestKept.first?.lastVisit, Date(timeIntervalSince1970: 1))
    }

    private func historyStaysBoundedToLatest10000() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("visit-cap.sqlite"))
        for index in 0...BrowserLibraryStore.maximumHistoryResultCount {
            let page = URL(string: "https://n\(index).example.invalid/")!
            try await store.recordVisit(
                url: page,
                title: "n\(index)",
                date: Date(timeIntervalSince1970: Double(index)),
                privacy: .normal
            )
        }
        let rows = try await store.history(matching: "", limit: BrowserLibraryStore.maximumHistoryResultCount)
        XCTAssertEqual(rows.count, BrowserLibraryStore.maximumHistoryResultCount)
        XCTAssertEqual(rows.first?.title, "n\(BrowserLibraryStore.maximumHistoryResultCount)")
        XCTAssertEqual(rows.last?.title, "n1")
        let dropped = try await store.history(matching: "n0", limit: 10)
        XCTAssertEqual(dropped, [])
    }

    private func readingListIDAllowsWhitespaceAroundEquals() throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p>
        <DT><H3 id = "com.apple.ReadingList">Reading List</H3>
        <DL><p>
        <DT><A HREF="https://example.com/later">Later</A>
        <DT><A HREF="javascript:alert(1)">Bad</A>
        </DL></DL>
        """
        let file = root.appendingPathComponent("reading.html")
        try Data(html.utf8).write(to: file)
        let parsed = try ImportSanitizer.importHTML(at: file)
        XCTAssertEqual(parsed.batch.readingList.map(\.url.absoluteString), ["https://example.com/later"])
        XCTAssertEqual(parsed.batch.bookmarks.map(\.url.absoluteString), [])
        XCTAssertEqual(parsed.rejections.first { $0.kind == .readingList }?.count, 1)
        XCTAssertNil(parsed.rejections.first { $0.kind == .bookmarks })

        let single = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <H3 id = 'com.apple.ReadingList'>List</H3>
        <DL><p><A HREF="javascript:alert(1)">Bad</A></DL>
        """
        let counts = try ImportSanitizer.scanBookmarks(Data(single.utf8))
        XCTAssertEqual(counts[.readingList], 1)
        XCTAssertNil(counts[.bookmarks])
    }

    private func unencryptedExportNoteIsOnlyForASafariArchive() {
        let zip = BrowserImportSummary.make(
            counts: BrowserImportCounts(imported: 2, skippedDuplicates: 1, rejected: 3),
            source: .safariArchive(browserName: "Safari", browserVersion: "18.6")
        )
        XCTAssertEqual(zip.unencryptedExportNote, BrowserImportSummary.unencryptedExportNote)
        XCTAssertTrue(zip.text.contains("Imported 2."))
        XCTAssertTrue(zip.text.contains("Skipped 1 duplicate."))
        XCTAssertTrue(zip.text.contains("Rejected 3."))
        XCTAssertTrue(zip.text.contains(BrowserImportSummary.unencryptedExportNote))

        let html = BrowserImportSummary.make(
            counts: BrowserImportCounts(imported: 0, skippedDuplicates: 2, rejected: 0),
            source: .bookmarksHTML
        )
        XCTAssertNil(html.unencryptedExportNote)
        XCTAssertTrue(html.text.contains("Skipped 2 duplicates."))
        XCTAssertFalse(html.text.contains("isn't encrypted"))
    }

    @MainActor
    func testPrivateWindowCannotStartImport() async throws {
        let coordinator = BrowserImportCoordinator()
        var chose = 0
        coordinator.chooseFile = {
            chose += 1
            return nil
        }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: true,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        XCTAssertEqual(chose, 0)

        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: false,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        XCTAssertEqual(chose, 0)

        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        XCTAssertEqual(chose, 1)

        let personal = BrowserProfile(id: BrowserProfile.personalID, name: "Personal")
        let work = BrowserProfile(id: UUID(), name: "Work")
        XCTAssertEqual(
            BrowserImportFormatting.resolvedProfileID(in: [personal, work], preferred: work.id),
            work.id
        )

        unencryptedExportNoteIsOnlyForASafariArchive()
        await parseRunsOffTheMainThreadAndALargeFileShowsProgress()
        try await previewCountsASharedHistoryURLOnceAndTheSummaryReportsTheMerge()
        await readerChildOfAPrivateWindowCannotStartImport()
        try await cancelStopsALargeImportAndDismissesQuickly()
        try await failedImportFormatsTheFailureText()
    }

    /// The coordinator's failure dialog comes from `failureText`: a LocalizedError's
    /// description when one exists (the production parser's refusal), otherwise the
    /// generic line. The open panel's extension filter refuses the same file.
    @MainActor
    private func failedImportFormatsTheFailureText() async throws {
        struct PlainFailure: Error {}
        let zip = try safariExport()
        let coordinator = BrowserImportCoordinator()
        var failures: [String] = []
        coordinator.chooseFile = { zip }
        coordinator.loadProfiles = { [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")] }
        coordinator.presentReview = { preview, _ in
            XCTAssertEqual(preview.sourceTitle, "Safari 18.6")
            return BrowserImportDecision(profileID: BrowserProfile.personalID, kinds: .all)
        }
        coordinator.importBatch = { _, _, _, _ in throw PlainFailure() }
        coordinator.presentFailure = { failures.append($0) }
        coordinator.presentSummary = { _ in XCTFail("summary after a failed import") }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        XCTAssertEqual(
            failures,
            ["The file couldn't be read.\n\n" + BrowserImportSummary.unencryptedExportNote]
        )

        let odd = root.appendingPathComponent("notes.txt")
        try Data("not an export".utf8).write(to: odd)
        XCTAssertTrue(BrowserImportPanel.allowsFileExtension("zip"))
        XCTAssertFalse(BrowserImportPanel.allowsFileExtension("txt"))
        coordinator.chooseFile = { odd }
        coordinator.presentReview = { _, _ in
            XCTFail("review after a failed parse")
            return nil
        }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        XCTAssertEqual(
            failures,
            ["The file couldn't be read.\n\n" + BrowserImportSummary.unencryptedExportNote,
             "The file couldn't be read."]
        )
    }

    @MainActor
    private func parseRunsOffTheMainThreadAndALargeFileShowsProgress() async {
        let large = root.appendingPathComponent("large.html")
        FileManager.default.createFile(atPath: large.path, contents: Data(count: BrowserImportCoordinator.largeFileByteCount))
        let small = root.appendingPathComponent("small.html")
        try? Data("<TITLE>Bookmarks</TITLE>".utf8).write(to: small)
        let probe = ImportProbe()
        let coordinator = coordinatorForProbe(probe)

        coordinator.chooseFile = { large }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        let largeResult = probe.snapshot()
        XCTAssertEqual(largeResult.progressBytes, Optional(BrowserImportCoordinator.largeFileByteCount))
        XCTAssertTrue(largeResult.parsedOffMain)
        XCTAssertTrue(largeResult.sawProgressBeforeParse)

        probe.reset()
        coordinator.chooseFile = { small }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        let smallResult = probe.snapshot()
        XCTAssertNil(smallResult.progressBytes)
        XCTAssertTrue(smallResult.parsedOffMain)
        XCTAssertFalse(smallResult.sawProgressBeforeParse)
    }

    private func importRollsBackWhenALaterKindFails() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("rollback.sqlite"))
        let kept = URL(string: "https://kept.example/already")!
        try await store.addBookmark(url: kept, title: "Already", privacy: .normal)
        let batch = ImportBatch(
            source: .bookmarksHTML,
            bookmarks: [ImportedBookmark(
                title: "Imported",
                url: URL(string: "https://imported.example/bookmark")!,
                folderPath: [],
                addedAt: nil
            )],
            readingList: [],
            historyByProfile: ["": [
                ImportedHistoryVisit(
                    url: URL(string: "https://imported.example/history")!,
                    title: "Imported history",
                    visitCount: 2,
                    lastVisit: Date(timeIntervalSince1970: 50)
                ),
            ]],
            skipped: []
        )
        do {
            _ = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all, failAfterBookmarks: true)
            XCTFail("the import should throw and roll back")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, .writeFailed)
        }
        let bookmarks = try await store.bookmarks()
        let history = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(bookmarks.map(\.title), ["Already"])
        XCTAssertEqual(bookmarks.map(\.url.absoluteString), [kept.absoluteString])
        XCTAssertEqual(history, [])
    }

    private func prunedHistoryIsNotCountedAsImported() async throws {
        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("pruned.sqlite"))
        var visits: [ImportedHistoryVisit] = [
            ImportedHistoryVisit(
                url: URL(string: "https://pruned-row.example/only")!,
                title: "PrunedRow",
                visitCount: 1,
                lastVisit: Date(timeIntervalSince1970: 0)
            ),
        ]
        for index in 1...10_000 {
            visits.append(ImportedHistoryVisit(
                url: URL(string: "https://kept-row.example/\(index)")!,
                title: "Kept\(index)",
                visitCount: 1,
                lastVisit: Date(timeIntervalSince1970: Double(index))
            ))
        }
        let batch = ImportBatch(
            source: .bookmarksHTML,
            bookmarks: [],
            readingList: [],
            historyByProfile: ["": visits],
            skipped: []
        )
        let counts = try await store.importBatch(batch, into: BrowserProfile.personalID, kinds: .all)
        XCTAssertEqual(counts.imported, 10_000)
        XCTAssertEqual(counts.olderThanHistoryLimit, 1)
        XCTAssertEqual(counts.rejected, 0)
        let pruned = try await store.history(matching: "PrunedRow", limit: 10)
        let rows = try await store.history(matching: "", limit: 10_000)
        XCTAssertEqual(pruned, [])
        XCTAssertEqual(rows.count, 10_000)
        let summary = BrowserImportSummary.make(counts: counts, source: .bookmarksHTML)
        XCTAssertTrue(summary.text.contains("1 row is older than the history limit."))
        XCTAssertFalse(summary.text.contains("Merged"))
    }

    @MainActor
    private func previewCountsASharedHistoryURLOnceAndTheSummaryReportsTheMerge() async throws {
        let shared = URL(string: "https://shared.example/once")!
        let other = URL(string: "https://shared.example/other")!
        let early = Date(timeIntervalSince1970: 10)
        let later = Date(timeIntervalSince1970: 20)
        let sharedOnly = ImportBatch(
            source: .safariArchive(browserName: "Safari", browserVersion: "18.6"),
            bookmarks: [],
            readingList: [],
            historyByProfile: [
                "": [ImportedHistoryVisit(url: shared, title: "Default", visitCount: 2, lastVisit: early)],
                "Work": [ImportedHistoryVisit(url: shared, title: "Work", visitCount: 5, lastVisit: later)],
            ],
            skipped: []
        )
        let profiles = [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")]
        let once = BrowserImportCoordinator.makePreview(
            parsed: BrowserImportParse(batch: sharedOnly),
            profiles: profiles,
            preferredProfileID: BrowserProfile.personalID
        )
        XCTAssertEqual(once?.historyCount, 1)

        let distinct = ImportBatch(
            source: .safariArchive(browserName: "Safari", browserVersion: "18.6"),
            bookmarks: [],
            readingList: [],
            historyByProfile: [
                "": [ImportedHistoryVisit(url: shared, title: "Default", visitCount: 1, lastVisit: early)],
                "Work": [ImportedHistoryVisit(url: other, title: "Other", visitCount: 1, lastVisit: later)],
            ],
            skipped: []
        )
        let both = BrowserImportCoordinator.makePreview(
            parsed: BrowserImportParse(batch: distinct),
            profiles: profiles,
            preferredProfileID: BrowserProfile.personalID
        )
        XCTAssertEqual(both?.historyCount, 2)

        let store = try await BrowserLibraryStore.open(at: root.appendingPathComponent("merged.sqlite"))
        let counts = try await store.importBatch(
            sharedOnly,
            into: BrowserProfile.personalID,
            kinds: .all,
            rejections: []
        )
        XCTAssertEqual(counts.imported, 1)
        XCTAssertEqual(counts.mergedRows, 1)
        let summary = BrowserImportSummary.make(counts: counts, source: sharedOnly.source)
        XCTAssertTrue(summary.text.contains("Merged 1 row."))
        XCTAssertTrue(summary.text.contains("Imported 1."))
    }

    private func rejectedRowsCountOnlyTheSelectedKind() async throws {
        let html = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <DL><p>
            <DT><A HREF="javascript:alert(1)">Bad bookmark</A>
            <DT><A HREF="https://example.com/keep">Keep</A>
            <DT><H3 id="com.apple.ReadingList">Reading List</H3>
            <DL><p>
                <DT><A HREF="javascript:alert(2)">Bad reading</A>
                <DT><A HREF="https://example.com/later">Later</A>
            </DL><p>
        </DL><p>
        """
        let file = root.appendingPathComponent("kinds.html")
        try Data(html.utf8).write(to: file)
        let parsed = try ImportSanitizer.importHTML(at: file)
        let bookmarkRejections = parsed.rejections.first { $0.kind == .bookmarks }?.count
        let readingRejections = parsed.rejections.first { $0.kind == .readingList }?.count
        XCTAssertEqual(bookmarkRejections, 1)
        XCTAssertEqual(readingRejections, 1)

        let readingStore = try await BrowserLibraryStore.open(at: root.appendingPathComponent("kinds-reading.sqlite"))
        let readingKinds = BrowserImportKinds(bookmarks: false, readingList: true, history: false)
        let reading = try await readingStore.importBatch(
            parsed.batch,
            into: BrowserProfile.personalID,
            kinds: readingKinds,
            rejections: parsed.rejections
        )
        let readingBookmarks = try await readingStore.bookmarks()
        let readingRows = try await readingStore.readingList()
        XCTAssertEqual(reading.rejected, 1)
        XCTAssertEqual(reading.imported, 1)
        XCTAssertEqual(readingBookmarks, [])
        XCTAssertEqual(readingRows.map(\.url.absoluteString), ["https://example.com/later"])

        let bookmarkStore = try await BrowserLibraryStore.open(at: root.appendingPathComponent("kinds-bookmarks.sqlite"))
        let bookmarkKinds = BrowserImportKinds(bookmarks: true, readingList: false, history: false)
        let bookmarks = try await bookmarkStore.importBatch(
            parsed.batch,
            into: BrowserProfile.personalID,
            kinds: bookmarkKinds,
            rejections: parsed.rejections
        )
        let bookmarkRows = try await bookmarkStore.bookmarks()
        let bookmarkReading = try await bookmarkStore.readingList()
        XCTAssertEqual(bookmarks.rejected, 1)
        XCTAssertEqual(bookmarks.imported, 1)
        XCTAssertEqual(bookmarkRows.map(\.url.absoluteString), ["https://example.com/keep"])
        XCTAssertEqual(bookmarkReading, [])
    }

    @MainActor
    private func readerChildOfAPrivateWindowCannotStartImport() async {
        let privateSession = BrowserSession(
            browsingContext: BrowsingContext(mode: .privateBrowsing),
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                WKWebView(frame: .zero, configuration: configuration)
            }
        )
        let privateWindow = BrowserWindowController(session: privateSession)
        let reader = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        reader.isReleasedWhenClosed = false
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer {
            privateWindow.window?.removeChildWindow(reader)
            reader.removeChildWindow(panel)
            panel.close()
            reader.close()
            privateWindow.close()
        }
        privateWindow.window?.addChildWindow(reader, ordered: .above)
        reader.addChildWindow(panel, ordered: .above)
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 90),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheet.isReleasedWhenClosed = false
        WindowOrdering.makeKeyAndOrderFront(privateWindow.window)
        WindowOrdering.makeKeyAndOrderFront(reader)
        reader.beginSheet(sheet, completionHandler: nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        defer { reader.endSheet(sheet); sheet.close() }
        XCTAssertTrue(privateWindow.session.isPrivate)
        XCTAssertTrue(BrowserImportPrivacy.blocksImport(from: reader))
        XCTAssertTrue(BrowserImportPrivacy.blocksImport(from: panel))
        XCTAssertTrue(BrowserImportPrivacy.blocksImport(from: privateWindow.window))
        XCTAssertEqual(sheet.sheetParent, reader)
        XCTAssertTrue(BrowserImportPrivacy.blocksImport(from: sheet))

        let normalSession = BrowserSession(
            rulesLoader: { _ in [] },
            webViewFactory: { configuration in
                WKWebView(frame: .zero, configuration: configuration)
            }
        )
        let normalWindow = BrowserWindowController(session: normalSession)
        let normalReader = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        normalReader.isReleasedWhenClosed = false
        defer {
            normalWindow.window?.removeChildWindow(normalReader)
            normalReader.close()
            normalWindow.close()
        }
        normalWindow.window?.addChildWindow(normalReader, ordered: .above)
        XCTAssertFalse(BrowserImportPrivacy.blocksImport(from: normalReader))
        XCTAssertFalse(BrowserImportPrivacy.blocksImport(from: normalWindow.window))

        let stranger = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 80, height: 60),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        stranger.isReleasedWhenClosed = false
        defer { stranger.close() }
        XCTAssertNil(BrowserImportPrivacy.owningController(from: stranger))
        XCTAssertFalse(BrowserImportPrivacy.blocksImport(from: stranger))

        let coordinator = BrowserImportCoordinator()
        var chose = 0
        coordinator.chooseFile = {
            chose += 1
            return nil
        }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: BrowserImportPrivacy.blocksImport(from: reader),
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await coordinator.finish()
        XCTAssertEqual(chose, 0)
    }

    @MainActor
    private func cancelStopsALargeImportAndDismissesQuickly() async throws {
        let file = root.appendingPathComponent("cancel.zip")
        let payload = Data(repeating: UInt8(ascii: "a"), count: 15 * 1024 * 1024)
        let built = storedZip([("Bookmarks.html", payload)])
        try built.data.write(to: file)
        let started = expectation(description: "parse started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = CancelProbe()
        let coordinator = BrowserImportCoordinator()
        coordinator.chooseFile = { file }
        coordinator.fileByteCount = { url in
            try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        coordinator.parseFile = { url in
            started.fulfill()
            release.wait()
            return try ImportSanitizer.importZIP(at: url)
        }
        coordinator.loadProfiles = { [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")] }
        coordinator.presentProgress = { _, _, onCancel in
            probe.cancel = onCancel
            return BrowserImportProgressToken { probe.dismissedAt = ContinuousClock().now }
        }
        coordinator.presentReview = { _, _ in
            probe.reviewed = true
            return nil
        }
        coordinator.presentFailure = { probe.failure = $0 }
        coordinator.begin(BrowserImportCoordinator.StartRequest(
            privateWindowIsKey: false,
            libraryAvailable: true,
            defaultProfileID: BrowserProfile.personalID
        ))
        await fulfillment(of: [started], timeout: 10)
        let cancelAt = ContinuousClock().now
        probe.cancel?()
        release.signal()
        let dismissedAt = try XCTUnwrap(probe.dismissedAt)
        XCTAssertLessThan(cancelAt.duration(to: dismissedAt), .milliseconds(200))
        await coordinator.finish()
        XCTAssertLessThan(cancelAt.duration(to: .now), .seconds(2))
        XCTAssertFalse(probe.reviewed)
        XCTAssertNil(probe.failure)
    }

    @MainActor
    private func coordinatorForProbe(_ probe: ImportProbe) -> BrowserImportCoordinator {
        let coordinator = BrowserImportCoordinator()
        coordinator.fileByteCount = { url in
            try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        coordinator.parseFile = { _ in
            probe.noteParse()
            return BrowserImportParse(batch: ImportBatch(
                source: .bookmarksHTML,
                bookmarks: [],
                readingList: [],
                historyByProfile: [:],
                skipped: []
            ))
        }
        coordinator.loadProfiles = { [BrowserProfile(id: BrowserProfile.personalID, name: "Personal")] }
        coordinator.presentProgress = { bytes, _, _ in
            probe.noteProgress(bytes)
            return BrowserImportProgressToken {}
        }
        coordinator.presentReview = { _, _ in nil }
        coordinator.presentSummary = { _ in }
        coordinator.presentFailure = { _ in }
        return coordinator
    }

    private func safariExport() throws -> URL {
        let bookmarks = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <HTML>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <Title>Bookmarks</Title>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3>Favorites</H3>
            <DL><p>
                <DT><A HREF="https://example.com/fav">Favorite</A>
                <DT><A HREF="https://example.com/nested">Nested</A>
            </DL><p>
            <DT><H3 id="com.apple.ReadingList">Reading List</H3>
            <DL><p>
                <DT><A HREF="https://example.com/later" ADD_DATE="1700000200">Later</A>
            </DL><p>
            <DT><A HREF="https://user:\(Self.credentialCanary)@example.com/hidden">Hidden</A>
        </DL><p>
        </HTML>
        """
        let history = """
        {"metadata":{"browser_name":"Safari","browser_version":"18.6","data_type":"history"},"history":[{"url":"https://example.com/hist","title":"Hist","time_usec":5000000,"visits_count":4}]}
        """
        let workHistory = """
        {"metadata":{"data_type":"history"},"history":[{"url":"https://work.example/only","title":"Work page","time_usec":9000000,"visits_count":2}]}
        """
        let passwords = "url,username,password\nhttps://example.com,ada,\(Self.passwordCanary)\n"
        let cards = """
        {"metadata":{"data_type":"payment_cards"},"credit_cards":[{"name_on_card":"Ada","card_number":"\(Self.cardCanary)"}]}
        """
        var data = try makeZip(entries: [
            ("Bookmarks.html", Data(bookmarks.utf8)),
            ("History.json", Data(history.utf8)),
            ("History_Work.json", Data(workHistory.utf8)),
            ("Passwords.csv", Data(passwords.utf8)),
            ("PaymentCards.json", Data(cards.utf8)),
        ])
        try poisonSecretLocalHeaders(&data, names: ["Passwords.csv", "PaymentCards.json"])
        let url = root.appendingPathComponent("Safari Export.zip")
        try data.write(to: url)
        return url
    }

    private func assertSecretEntriesCannotBeExtracted(_ data: Data) throws {
        let archive = try Archive(data: data, accessMode: .read)
        let entries = Array(archive)
        for name in ["Passwords.csv", "PaymentCards.json"] {
            let entry = try XCTUnwrap(entries.first { $0.path == name })
            XCTAssertThrowsError(try archive.extract(entry) { _ in })
        }
        let bookmarks = try XCTUnwrap(entries.first { $0.path == "Bookmarks.html" })
        var html = Data()
        XCTAssertNoThrow(try archive.extract(bookmarks) { html.append($0) })
        XCTAssertTrue(String(decoding: html, as: UTF8.self).contains("example.com/nested"))
        let history = try XCTUnwrap(entries.first { $0.path == "History.json" })
        XCTAssertNoThrow(try archive.extract(history) { _ in })
    }

    private func assertDatabaseLacks(_ needles: [String]) throws {
        let base = root.appendingPathComponent("library.sqlite").path
        let twice = root.appendingPathComponent("twice.sqlite").path
        let html = root.appendingPathComponent("html.sqlite").path
        let merge = root.appendingPathComponent("merge.sqlite").path
        for path in [base, twice, html, merge] {
            for suffix in ["", "-wal", "-shm"] {
                let file = path + suffix
                guard FileManager.default.fileExists(atPath: file) else { continue }
                let data = try Data(contentsOf: URL(fileURLWithPath: file))
                for needle in needles {
                    XCTAssertFalse(
                        data.contains(Data(needle.utf8)),
                        "\(URL(fileURLWithPath: file).lastPathComponent) contains \(needle)"
                    )
                }
            }
        }
    }

    private static let passwordCanary = "hunter2-canary"
    private static let cardCanary = "4242424242424242"
    private static let credentialCanary = "s3cret-token"
}

func storedZip(_ entries: [(name: String, data: Data)]) -> (data: Data, payloads: [String: Range<Int>]) {
    var local = Data()
    var central = Data()
    var payloads: [String: Range<Int>] = [:]
    for entry in entries {
        let name = Data(entry.name.utf8)
        let offset = local.count
        let payloadStart = offset + 30 + name.count
        payloads[entry.name] = payloadStart..<(payloadStart + entry.data.count)
        appendLocalStored(&local, name: name, bytes: entry.data, offset: offset)
        appendCentralStored(&central, name: name, bytes: entry.data, offset: offset)
    }
    return (finishZip(local: local, central: central, count: entries.count), payloads)
}

private func appendLocalStored(_ data: inout Data, name: Data, bytes: Data, offset: Int) {
    _ = offset
    data.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
    zipAppend16(&data, 20)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend32(&data, 0)
    zipAppend32(&data, bytes.count)
    zipAppend32(&data, bytes.count)
    zipAppend16(&data, name.count)
    zipAppend16(&data, 0)
    data.append(name)
    data.append(bytes)
}

private func appendCentralStored(_ data: inout Data, name: Data, bytes: Data, offset: Int) {
    data.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
    zipAppend16(&data, 20)
    zipAppend16(&data, 20)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend32(&data, 0)
    zipAppend32(&data, bytes.count)
    zipAppend32(&data, bytes.count)
    zipAppend16(&data, name.count)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend32(&data, 0)
    zipAppend32(&data, offset)
    data.append(name)
}

private func finishZip(local: Data, central: Data, count: Int) -> Data {
    var data = local
    data.append(central)
    data.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
    zipAppend16(&data, 0)
    zipAppend16(&data, 0)
    zipAppend16(&data, count)
    zipAppend16(&data, count)
    zipAppend32(&data, central.count)
    zipAppend32(&data, local.count)
    zipAppend16(&data, 0)
    return data
}

private func zipAppend16(_ data: inout Data, _ value: Int) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func zipAppend32(_ data: inout Data, _ value: Int) {
    var rest = value
    for _ in 0..<4 {
        data.append(UInt8(rest & 0xFF))
        rest >>= 8
    }
}

private func makeZip(entries: [(name: String, data: Data)]) throws -> Data {
    let archive = try Archive(accessMode: .create)
    for entry in entries {
        let payload = entry.data
        try archive.addEntry(
            with: entry.name,
            type: .file,
            uncompressedSize: Int64(payload.count),
            compressionMethod: .deflate,
            provider: { position, size in
                let start = Int(position)
                guard start < payload.count else { return Data() }
                let end = min(start + size, payload.count)
                return payload.subdata(in: start..<end)
            }
        )
    }
    return archive.data ?? Data()
}

/// Sets an unknown compression method on each named entry's local header.
/// Listing the archive still works. Extracting the entry throws.
/// A flipped deflate byte does not: ZIPFoundation's consumer extract returns a CRC
/// and does not compare it, and a stored deflate block still inflates.
private func poisonSecretLocalHeaders(_ data: inout Data, names: Set<String>) throws {
    guard let end = zipEndOfCentralDirectory(data) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    var cursor = end.centralOffset
    let endOfDirectory = end.centralOffset + end.centralSize
    var poisoned: Set<String> = []
    while cursor + 46 <= endOfDirectory && cursor + 4 <= data.count {
        guard zip32(data, cursor) == 0x02014b50 else { break }
        let nameLength = zip16(data, cursor + 28)
        let extraLength = zip16(data, cursor + 30)
        let commentLength = zip16(data, cursor + 32)
        let localOffset = zip32(data, cursor + 42)
        let nameStart = cursor + 46
        let nameEnd = nameStart + nameLength
        guard nameEnd <= data.count else { throw CocoaError(.fileReadCorruptFile) }
        let name = String(decoding: data[nameStart..<nameEnd], as: UTF8.self)
        if names.contains(name) {
            guard localOffset + 10 <= data.count, zip32(data, localOffset) == 0x04034b50 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data[localOffset + 8] = 99
            data[localOffset + 9] = 0
            poisoned.insert(name)
        }
        cursor = nameEnd + extraLength + commentLength
    }
    guard poisoned == names else { throw CocoaError(.fileReadCorruptFile) }
}

private func zipEndOfCentralDirectory(_ data: Data) -> (centralOffset: Int, centralSize: Int)? {
    guard data.count >= 22 else { return nil }
    var index = data.count - 22
    let floor = max(0, data.count - 22 - 65_535)
    while index >= floor {
        if data[index] == 0x50, data[index + 1] == 0x4B, data[index + 2] == 0x05, data[index + 3] == 0x06 {
            return (zip32(data, index + 16), zip32(data, index + 12))
        }
        if index == 0 { break }
        index -= 1
    }
    return nil
}

private func zip16(_ data: Data, _ offset: Int) -> Int {
    Int(data[offset]) | (Int(data[offset + 1]) << 8)
}

private func zip32(_ data: Data, _ offset: Int) -> Int {
    var value = 0
    for shift in 0..<4 {
        value |= Int(data[offset + shift]) << (8 * shift)
    }
    return value
}

private final class CancelProbe: @unchecked Sendable {
    var cancel: (() -> Void)?
    var dismissedAt: ContinuousClock.Instant?
    var reviewed = false
    var failure: String?
}

private final class ImportProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var progressBytes: Int?
    private var parsedOffMain = false
    private var sawProgressBeforeParse = false

    func noteProgress(_ bytes: Int) {
        lock.lock()
        progressBytes = bytes
        lock.unlock()
    }

    func noteParse() {
        lock.lock()
        parsedOffMain = !Thread.isMainThread
        sawProgressBeforeParse = progressBytes != nil
        lock.unlock()
    }

    func snapshot() -> (progressBytes: Int?, parsedOffMain: Bool, sawProgressBeforeParse: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (progressBytes, parsedOffMain, sawProgressBeforeParse)
    }

    func reset() {
        lock.lock()
        progressBytes = nil
        parsedOffMain = false
        sawProgressBeforeParse = false
        lock.unlock()
    }
}
