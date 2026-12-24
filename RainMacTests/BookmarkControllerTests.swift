// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest
@testable import RainMac

@MainActor
final class BookmarkControllerTests: XCTestCase {
    private var root: URL!
    private var gates: [Gate] = []
    private var tasks: [Task<Void, Never>] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookmark-controller-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for gate in gates {
            gate.open()
        }
        gates.removeAll()
        for task in tasks {
            task.cancel()
        }
        tasks.removeAll()
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        try await super.tearDown()
    }

    func testBookmarkStoreRoundTripPreservesIdentityAndAdmission() async throws {
        executionTimeAllowance = 600
        try await productionRoundTripPreservesIdentityAndRejectsFrozenAdmission()
    }

    private func productionRoundTripPreservesIdentityAndRejectsFrozenAdmission() async throws {
        let database = root.appendingPathComponent("round-trip.sqlite")
        let controller = BrowserLibraryController(fileURL: database)
        let pageA = URL(string: "https://a.example.invalid/saved")!
        let pageB = URL(string: "https://b.example.invalid/saved")!
        let missing = UUID()

        await expectFailure(.unavailable) {
            _ = try await controller.addBookmark(url: pageA, title: "A", privacy: .normal)
        }
        await expectLibrary(.privateBrowsingRejected) {
            _ = try await controller.addBookmark(url: pageA, title: "Private", privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            _ = try await controller.renameBookmark(id: missing, title: "Private", privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            try await controller.removeBookmark(id: missing, privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            try await controller.reorderBookmarks(ids: [missing], privacy: .privateBrowsing)
        }
        XCTAssertEqual(controller.bookmarkRevision, 0)

        await controller.start()
        XCTAssertTrue(controller.isAvailable)
        let addedA = try await controller.addBookmark(url: pageA, title: "A", privacy: .normal)
        let addedB = try await controller.addBookmark(url: pageB, title: "B", privacy: .normal)
        let duplicateA = try await controller.addBookmark(url: pageA, title: "A revised", privacy: .normal)
        XCTAssertEqual(duplicateA.id, addedA.id)
        XCTAssertEqual(duplicateA.sortOrder, addedA.sortOrder)
        XCTAssertEqual(duplicateA.created, addedA.created)
        XCTAssertEqual(duplicateA.title, "A revised")
        let renamedB = try await controller.renameBookmark(id: addedB.id, title: "B revised", privacy: .normal)
        XCTAssertEqual(renamedB.id, addedB.id)
        XCTAssertEqual(renamedB.sortOrder, addedB.sortOrder)
        try await controller.reorderBookmarks(ids: [addedB.id, addedA.id], privacy: .normal)
        let reordered = try await controller.bookmarks()
        XCTAssertEqual(reordered.map(\.id), [addedB.id, addedA.id])
        XCTAssertEqual(reordered.map(\.title), ["B revised", "A revised"])
        XCTAssertEqual(reordered.map(\.sortOrder), [0, 1])
        let revisionBeforeClear = controller.bookmarkRevision
        try await controller.clearHistory()
        let afterClear = try await controller.bookmarks()
        XCTAssertEqual(afterClear, reordered)
        XCTAssertEqual(controller.bookmarkRevision, revisionBeforeClear)
        try await controller.removeBookmark(id: addedB.id, privacy: .normal)
        let remaining = try await controller.bookmarks()
        XCTAssertEqual(remaining.map(\.id), [addedA.id])
        XCTAssertEqual(remaining.map(\.title), ["A revised"])
        let revision = controller.bookmarkRevision
        XCTAssertGreaterThan(revision, revisionBeforeClear)

        await expectLibrary(.privateBrowsingRejected) {
            _ = try await controller.addBookmark(url: pageB, title: "Private", privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            _ = try await controller.renameBookmark(id: addedA.id, title: "Private", privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            try await controller.removeBookmark(id: addedA.id, privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            try await controller.reorderBookmarks(ids: [], privacy: .privateBrowsing)
        }
        XCTAssertEqual(controller.bookmarkRevision, revision)
        let afterPrivate = try await controller.bookmarks()
        XCTAssertEqual(afterPrivate, remaining)

        controller.suspend()
        await expectFailure(.suspended) {
            _ = try await controller.addBookmark(url: pageB, title: "Frozen", privacy: .normal)
        }
        await expectFailure(.suspended) {
            _ = try await controller.renameBookmark(id: addedA.id, title: "Frozen", privacy: .normal)
        }
        await expectFailure(.suspended) {
            try await controller.removeBookmark(id: addedA.id, privacy: .normal)
        }
        await expectFailure(.suspended) {
            try await controller.reorderBookmarks(ids: [addedA.id], privacy: .normal)
        }
        controller.resume()
        XCTAssertEqual(controller.bookmarkRevision, revision)
        let listed = try await controller.bookmarks()
        XCTAssertEqual(listed, remaining)
        let disk = try await BrowserLibraryStore.open(at: database)
        let reopened = try await disk.bookmarks()
        XCTAssertEqual(reopened, listed)
    }

    func testClearKeepsQueuedBookmarkAndOnlyPostClearHistory() async throws {
        let database = root.appendingPathComponent("clear-order.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let holdFirst = makeGate()
        let firstEntered = expectation(description: "first history write entered")
        var visits = 0
        let controller = BrowserLibraryController {
            self.operations(store: store, recordVisit: { url, title, date, profileID in
                visits += 1
                if visits == 1 {
                    firstEntered.fulfill()
                    await holdFirst.wait()
                }
                try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
            }, bookmarks: self.bookmarkOperations(store: store))
        }
        await controller.start()

        let firstURL = URL(string: "https://first.example.invalid/old")!
        let queuedURL = URL(string: "https://queued.example.invalid/drop")!
        let keptURL = URL(string: "https://kept.example.invalid/after")!
        let markURL = URL(string: "https://mark.example.invalid/kept")!
        let original = UUID()
        controller.recordCommitted(
            sessionID: original,
            navigationID: UUID(),
            url: firstURL,
            date: Date(timeIntervalSince1970: 1),
            privacy: .normal
        )
        await fulfillment(of: [firstEntered], timeout: 1)

        let bookmarkFinished = expectation(description: "bookmark add finished")
        let bookmarkAdmitted = expectation(description: "bookmark add admitted")
        var added: BrowserLibraryStore.Bookmark?
        let bookmarkTask = Task { @MainActor in
            bookmarkAdmitted.fulfill()
            do {
                added = try await controller.addBookmark(url: markURL, title: "Marked", privacy: .normal)
                bookmarkFinished.fulfill()
            } catch {
                XCTFail("bookmark add failed: \(error)")
            }
        }
        tasks.append(bookmarkTask)
        await fulfillment(of: [bookmarkAdmitted], timeout: 1)

        let queuedNavigation = UUID()
        controller.recordCommitted(
            sessionID: original,
            navigationID: queuedNavigation,
            url: queuedURL,
            date: Date(timeIntervalSince1970: 2),
            privacy: .normal
        )
        controller.updateTitle(
            sessionID: original,
            navigationID: queuedNavigation,
            url: queuedURL,
            title: "Queued title",
            privacy: .normal
        )

        let clearFinished = expectation(description: "clear finished")
        let clearAdmitted = expectation(description: "clear admitted")
        let clearTask = Task { @MainActor in
            clearAdmitted.fulfill()
            do {
                try await controller.clearHistory()
                clearFinished.fulfill()
            } catch {
                XCTFail("clear failed: \(error)")
            }
        }
        tasks.append(clearTask)
        await fulfillment(of: [clearAdmitted], timeout: 1)

        controller.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: keptURL,
            date: Date(timeIntervalSince1970: 3),
            privacy: .normal
        )
        holdFirst.open()
        await fulfillment(of: [bookmarkFinished, clearFinished], timeout: 1)
        try await controller.suspendAndDrain()

        guard let saved = added else {
            XCTFail("bookmark add returned no row")
            return
        }
        let marks = try await controller.bookmarks()
        XCTAssertEqual(marks, [saved])
        let storedMarks = try await store.bookmarks()
        XCTAssertEqual(storedMarks, marks)
        let rows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rows.map(\.url), [keptURL])
        XCTAssertEqual(rows.map(\.visitCount), [1])
        let storedRows = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(storedRows, rows)

        controller.resume()
        controller.updateTitle(
            sessionID: original,
            navigationID: queuedNavigation,
            url: queuedURL,
            title: "After clear",
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: original,
            navigationID: queuedNavigation,
            url: queuedURL,
            date: Date(timeIntervalSince1970: 4),
            privacy: .normal
        )
        try await controller.suspendAndDrain()
        let replayed = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(replayed.map(\.url), [keptURL])
        XCTAssertEqual(replayed.map(\.title), ["kept.example.invalid"])
        XCTAssertEqual(replayed.map(\.visitCount), [1])
        let replayedDisk = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(replayedDisk, replayed)
    }

    func testFailedExplicitBookmarkIsNotReplayed() async throws {
        let database = root.appendingPathComponent("bookmark-fail.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let holdFailure = makeGate()
        let addEntered = expectation(description: "bookmark operation entered")
        var mutationAttempts = 0
        let failingAdd: @MainActor (URL, String, UUID) async throws -> BrowserLibraryStore.Bookmark = { url, title, profileID in
            mutationAttempts += 1
            if mutationAttempts == 1 {
                addEntered.fulfill()
                await holdFailure.wait()
                throw BrowserLibraryStore.LibraryError.writeFailed
            }
            return try await store.addBookmark(url: url, title: title, privacy: .normal, profileID: profileID)
        }
        let controller = BrowserLibraryController {
            self.operations(
                store: store,
                bookmarks: self.bookmarkOperations(
                    store: store,
                    add: failingAdd,
                    rename: { id, title, profileID in
                        mutationAttempts += 1
                        return try await store.renameBookmark(id: id, title: title, privacy: .normal, profileID: profileID)
                    },
                    remove: { id, profileID in
                        mutationAttempts += 1
                        try await store.removeBookmark(id: id, privacy: .normal, profileID: profileID)
                    },
                    reorder: { ids, profileID in
                        mutationAttempts += 1
                        try await store.reorderBookmarks(ids: ids, privacy: .normal, profileID: profileID)
                    }
                )
            )
        }
        await controller.start()
        let mark = URL(string: "https://fail.example.invalid/mark")!
        let later = URL(string: "https://later.example.invalid/mark")!
        let page = URL(string: "https://after-invalid.example.invalid/")!

        let addFinished = expectation(description: "bookmark add finished")
        var addError: Error?
        let addTask = Task { @MainActor in
            do {
                _ = try await controller.addBookmark(url: mark, title: "Nope", privacy: .normal)
                XCTFail("expected writeFailed")
            } catch {
                addError = error
            }
            addFinished.fulfill()
        }
        tasks.append(addTask)
        await fulfillment(of: [addEntered], timeout: 1)

        let drainFinished = expectation(description: "drain finished")
        let drainEntered = expectation(description: "drain entered")
        var drainError: Error?
        let drainTask = Task { @MainActor in
            drainEntered.fulfill()
            do {
                try await controller.suspendAndDrain()
                XCTFail("expected writeFailed")
            } catch {
                drainError = error
            }
            drainFinished.fulfill()
        }
        tasks.append(drainTask)
        await fulfillment(of: [drainEntered], timeout: 1)
        holdFailure.open()
        await fulfillment(of: [addFinished, drainFinished], timeout: 1)
        XCTAssertEqual(addError as? BrowserLibraryStore.LibraryError, .writeFailed)
        XCTAssertEqual(drainError as? BrowserLibraryStore.LibraryError, .writeFailed)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(mutationAttempts, 1)
        let marksAfterFailure = try await store.bookmarks()
        XCTAssertEqual(marksAfterFailure, [])

        controller.resume()
        try await controller.retry()
        try await controller.suspendAndDrain()
        controller.resume()
        XCTAssertEqual(mutationAttempts, 1)
        let marksAfterRetry = try await store.bookmarks()
        XCTAssertEqual(marksAfterRetry, [])

        let saved = try await controller.addBookmark(url: later, title: "Once", privacy: .normal)
        XCTAssertEqual(mutationAttempts, 2)
        let marksAfterAdd = try await controller.bookmarks()
        XCTAssertEqual(marksAfterAdd, [saved])

        let overlong = String(repeating: "t", count: BrowserLibraryStore.maximumTitleLength + 1)
        await expectLibrary(.invalidTitle) {
            _ = try await controller.addBookmark(url: mark, title: overlong, privacy: .normal)
        }
        let marksAfterInvalid = try await controller.bookmarks()
        XCTAssertEqual(marksAfterInvalid, [saved])
        controller.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: page,
            date: Date(timeIntervalSince1970: 4),
            privacy: .normal
        )
        try await controller.suspendAndDrain()
        let rows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rows.map(\.url), [page])
        XCTAssertNil(controller.errorMessage)

        controller.resume()
        let attemptsBeforePrivate = mutationAttempts
        let preserved = try await store.bookmarks()
        await expectLibrary(.privateBrowsingRejected) {
            _ = try await controller.addBookmark(url: mark, title: "Private", privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            _ = try await controller.renameBookmark(id: saved.id, title: "Private", privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            try await controller.removeBookmark(id: saved.id, privacy: .privateBrowsing)
        }
        await expectLibrary(.privateBrowsingRejected) {
            try await controller.reorderBookmarks(ids: [saved.id], privacy: .privateBrowsing)
        }
        XCTAssertEqual(mutationAttempts, attemptsBeforePrivate)
        let marksAfterPrivate = try await store.bookmarks()
        XCTAssertEqual(marksAfterPrivate, preserved)
        let listedAfterPrivate = try await controller.bookmarks()
        XCTAssertEqual(listedAfterPrivate, preserved)
        try await historyFailureDropsUnrunBookmarkUntilLaterExplicitAdd()
    }

    private func historyFailureDropsUnrunBookmarkUntilLaterExplicitAdd() async throws {
        let database = root.appendingPathComponent("history-blocks-bookmark.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let holdWrite = makeGate()
        let writeEntered = expectation(description: "history write entered")
        var visitAttempts = 0
        var addAttempts = 0
        let controller = BrowserLibraryController {
            self.operations(store: store, recordVisit: { url, title, date, profileID in
                visitAttempts += 1
                if visitAttempts == 1 {
                    writeEntered.fulfill()
                    await holdWrite.wait()
                    throw BrowserLibraryStore.LibraryError.writeFailed
                }
                try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
            }, bookmarks: self.bookmarkOperations(store: store, add: { url, title, profileID in
                addAttempts += 1
                return try await store.addBookmark(url: url, title: title, privacy: .normal, profileID: profileID)
            }))
        }
        await controller.start()

        let page = URL(string: "https://history.example.invalid/once")!
        let queuedMark = URL(string: "https://queued-mark.example.invalid/")!
        let rejectedMark = URL(string: "https://rejected-mark.example.invalid/")!
        let explicitMark = URL(string: "https://explicit-mark.example.invalid/")!
        controller.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: page,
            date: Date(timeIntervalSince1970: 8),
            privacy: .normal
        )
        await fulfillment(of: [writeEntered], timeout: 1)
        XCTAssertEqual(addAttempts, 0)

        let bookmarkFinished = expectation(description: "queued bookmark finished")
        let bookmarkAdmitted = expectation(description: "queued bookmark admitted")
        var queuedError: Error?
        let bookmarkTask = Task { @MainActor in
            bookmarkAdmitted.fulfill()
            do {
                _ = try await controller.addBookmark(url: queuedMark, title: "Queued", privacy: .normal)
                XCTFail("expected writeFailed")
            } catch {
                queuedError = error
            }
            bookmarkFinished.fulfill()
        }
        tasks.append(bookmarkTask)
        await fulfillment(of: [bookmarkAdmitted], timeout: 1)
        XCTAssertEqual(addAttempts, 0)
        holdWrite.open()
        await fulfillment(of: [bookmarkFinished], timeout: 1)
        XCTAssertEqual(queuedError as? BrowserLibraryStore.LibraryError, .writeFailed)
        XCTAssertEqual(addAttempts, 0)
        XCTAssertEqual(controller.errorMessage, "Couldn't update history.")

        await expectLibrary(.writeFailed) {
            _ = try await controller.addBookmark(url: rejectedMark, title: "Blocked", privacy: .normal)
        }
        XCTAssertEqual(addAttempts, 0)
        let marksWhileBlocked = try await store.bookmarks()
        XCTAssertEqual(marksWhileBlocked, [])

        try await controller.retry()
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(visitAttempts, 2)
        let rows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rows.map(\.url), [page])
        XCTAssertEqual(rows.map(\.visitCount), [1])
        let storedRows = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(storedRows, rows)
        let listedMarks = try await controller.bookmarks()
        XCTAssertEqual(listedMarks, [])
        let storedMarks = try await store.bookmarks()
        XCTAssertEqual(storedMarks, [])

        let saved = try await controller.addBookmark(url: explicitMark, title: "Later", privacy: .normal)
        XCTAssertEqual(addAttempts, 1)
        let marksAfterExplicit = try await store.bookmarks()
        XCTAssertEqual(marksAfterExplicit, [saved])
        let listedAfterExplicit = try await controller.bookmarks()
        XCTAssertEqual(listedAfterExplicit, [saved])
    }

    func testParkedBookmarkListFailsStaleAfterCommittedMutation() async throws {
        let database = root.appendingPathComponent("stale-bookmarks.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let releaseList = makeGate()
        let listParked = expectation(description: "bookmark list parked")
        var didPark = false
        var captured: [BrowserLibraryStore.Bookmark] = []
        let controller = BrowserLibraryController {
            self.operations(store: store, bookmarks: self.bookmarkOperations(store: store, list: { profileID in
                let rows = try await store.bookmarks(profileID: profileID)
                if !didPark {
                    didPark = true
                    captured = rows
                    listParked.fulfill()
                    await releaseList.wait()
                }
                return rows
            }))
        }
        await controller.start()
        let original = try await controller.addBookmark(
            url: URL(string: "https://old.example.invalid/")!,
            title: "Old",
            privacy: .normal
        )
        let revisionBefore = controller.bookmarkRevision

        let readSettled = expectation(description: "stale list settled")
        var listError: Error?
        let listTask = Task { @MainActor in
            do {
                _ = try await controller.bookmarks()
                XCTFail("expected staleQuery")
            } catch {
                listError = error
            }
            readSettled.fulfill()
        }
        tasks.append(listTask)
        await fulfillment(of: [listParked], timeout: 1)
        XCTAssertEqual(captured, [original])

        let added = try await controller.addBookmark(
            url: URL(string: "https://new.example.invalid/")!,
            title: "New",
            privacy: .normal
        )
        XCTAssertGreaterThan(controller.bookmarkRevision, revisionBefore)
        releaseList.open()
        await fulfillment(of: [readSettled], timeout: 1)
        listTask.cancel()
        XCTAssertEqual(listError as? BrowserLibraryController.Failure, .staleQuery)

        let current = try await controller.bookmarks()
        XCTAssertEqual(current.map(\.id), [original.id, added.id])
        XCTAssertEqual(current.map(\.title), ["Old", "New"])
        let storedCurrent = try await store.bookmarks()
        XCTAssertEqual(storedCurrent, current)
        XCTAssertNotEqual(current, captured)
        try await clearMakesParkedHistoryReadStale()
    }

    private func clearMakesParkedHistoryReadStale() async throws {
        let database = root.appendingPathComponent("stale.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let page = URL(string: "https://stale.example.invalid/")!
        try await store.recordVisit(
            url: page,
            title: "Visible",
            date: Date(timeIntervalSince1970: 5),
            privacy: .normal
        )
        let releaseRead = makeGate()
        let readParked = expectation(description: "history read parked")
        var didParkRead = false
        let controller = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { url, title, date, profileID in
                    try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
                },
                updateTitle: { url, title, profileID in
                    try await store.updateHistoryTitle(url: url, title: title, privacy: .normal, profileID: profileID)
                },
                history: { matching, limit, profileID in
                    let rows = try await store.history(matching: matching, limit: limit, profileID: profileID)
                    if !didParkRead {
                        didParkRead = true
                        readParked.fulfill()
                        await releaseRead.wait()
                    }
                    return rows
                },
                clearHistory: { profileID in
                    try await store.clearHistory(privacy: .normal, profileID: profileID)
                }
            )
        }
        await controller.start()

        let readSettled = expectation(description: "stale read settled")
        let readTask = Task { @MainActor in
            do {
                _ = try await controller.history(matching: "", limit: 10)
                XCTFail("expected staleQuery")
            } catch let error as BrowserLibraryController.Failure {
                XCTAssertEqual(error, .staleQuery)
            } catch {
                XCTFail("expected staleQuery, got \(error)")
            }
            readSettled.fulfill()
        }
        tasks.append(readTask)
        await fulfillment(of: [readParked], timeout: 1)
        try await controller.clearHistory()
        releaseRead.open()
        await fulfillment(of: [readSettled], timeout: 1)
        readTask.cancel()

        let rows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rows, [])
        let disk = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(disk, [])
    }

    func testBeginAddAcceptedBeforeImmediateSuspendSurvivesDrain() async throws {
        let database = root.appendingPathComponent("begin-add-freeze.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let holdAdd = makeGate()
        let addEntered = expectation(description: "accepted add entered")
        var addEntries = 0
        let controller = BrowserLibraryController {
            self.operations(store: store, bookmarks: self.bookmarkOperations(store: store, add: { url, title, profileID in
                addEntries += 1
                addEntered.fulfill()
                await holdAdd.wait()
                return try await store.addBookmark(url: url, title: title, privacy: .normal, profileID: profileID)
            }))
        }
        await controller.start()

        let kept = URL(string: "https://accepted.example.invalid/bookmark")!
        let frozen = URL(string: "https://frozen.example.invalid/bookmark")!
        let ticket = try controller.beginAddBookmark(url: kept, title: "Accepted", privacy: .normal)
        controller.suspend()

        let drainFinished = expectation(description: "drain finished")
        let drainEntered = expectation(description: "drain entered")
        var drainError: Error?
        let drainTask = Task { @MainActor in
            drainEntered.fulfill()
            do {
                try await controller.suspendAndDrain()
            } catch {
                drainError = error
            }
            drainFinished.fulfill()
        }
        tasks.append(drainTask)
        await fulfillment(of: [addEntered, drainEntered], timeout: 1)
        let parkedMarks = try await store.bookmarks()
        XCTAssertEqual(parkedMarks, [])
        let parkedHistory = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(parkedHistory, [])
        XCTAssertEqual(addEntries, 1)

        let ticketFinished = expectation(description: "ticket finished")
        var ticketBookmark: BrowserLibraryStore.Bookmark?
        var ticketError: Error?
        let ticketObserver = Task { @MainActor in
            do {
                ticketBookmark = try await ticket.value
            } catch {
                ticketError = error
            }
            ticketFinished.fulfill()
        }
        tasks.append(ticketObserver)
        ticket.cancel()
        holdAdd.open()
        await fulfillment(of: [ticketFinished, drainFinished], timeout: 1)
        XCTAssertNil(ticketError)
        XCTAssertNil(drainError)
        let saved = ticketBookmark
        let persisted = try await store.bookmarks()
        XCTAssertEqual(persisted, saved.map { [$0] } ?? [])
        XCTAssertEqual(persisted.map(\.url), [kept])
        XCTAssertEqual(persisted.map(\.title), ["Accepted"])
        let historyAfter = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(historyAfter, [])
        XCTAssertEqual(addEntries, 1)

        var suspendedError: Error?
        do {
            _ = try controller.beginAddBookmark(url: frozen, title: "Frozen", privacy: .normal)
        } catch {
            suspendedError = error
        }
        XCTAssertEqual(suspendedError as? BrowserLibraryController.Failure, .suspended)
        XCTAssertEqual(addEntries, 1)
        let afterRejectedAdd = try await store.bookmarks()
        XCTAssertEqual(afterRejectedAdd, persisted)

        var privateError: Error?
        do {
            _ = try controller.beginAddBookmark(url: frozen, title: "Private", privacy: .privateBrowsing)
        } catch {
            privateError = error
        }
        XCTAssertEqual(privateError as? BrowserLibraryStore.LibraryError, .privateBrowsingRejected)
        XCTAssertEqual(addEntries, 1)
        let afterPrivate = try await store.bookmarks()
        XCTAssertEqual(afterPrivate, persisted)

        controller.resume()
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func operations(
        store: BrowserLibraryStore,
        recordVisit providedVisit: (@MainActor (URL, String, Date, UUID) async throws -> Void)? = nil,
        bookmarks: BrowserLibraryController.BookmarkOperations
    ) -> BrowserLibraryController.Operations {
        let recordVisit: @MainActor (URL, String, Date, UUID) async throws -> Void = providedVisit ?? { url, title, date, profileID in
            try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
        }
        return BrowserLibraryController.Operations(
            recordVisit: recordVisit,
            updateTitle: { url, title, profileID in
                try await store.updateHistoryTitle(url: url, title: title, privacy: .normal, profileID: profileID)
            },
            history: { matching, limit, profileID in
                try await store.history(matching: matching, limit: limit, profileID: profileID)
            },
            clearHistory: { profileID in
                try await store.clearHistory(privacy: .normal, profileID: profileID)
            },
            bookmarks: bookmarks
        )
    }

    private func bookmarkOperations(
        store: BrowserLibraryStore,
        list providedList: (@MainActor (UUID) async throws -> [BrowserLibraryStore.Bookmark])? = nil,
        add providedAdd: (@MainActor (URL, String, UUID) async throws -> BrowserLibraryStore.Bookmark)? = nil,
        rename providedRename: (@MainActor (UUID, String, UUID) async throws -> BrowserLibraryStore.Bookmark)? = nil,
        remove providedRemove: (@MainActor (UUID, UUID) async throws -> Void)? = nil,
        reorder providedReorder: (@MainActor ([UUID], UUID) async throws -> Void)? = nil
    ) -> BrowserLibraryController.BookmarkOperations {
        let list: @MainActor (UUID) async throws -> [BrowserLibraryStore.Bookmark] = providedList ?? { profileID in
            try await store.bookmarks(profileID: profileID)
        }
        let add: @MainActor (URL, String, UUID) async throws -> BrowserLibraryStore.Bookmark = providedAdd ?? { url, title, profileID in
            try await store.addBookmark(url: url, title: title, privacy: .normal, profileID: profileID)
        }
        let rename: @MainActor (UUID, String, UUID) async throws -> BrowserLibraryStore.Bookmark = providedRename ?? { id, title, profileID in
            try await store.renameBookmark(id: id, title: title, privacy: .normal, profileID: profileID)
        }
        let remove: @MainActor (UUID, UUID) async throws -> Void = providedRemove ?? { id, profileID in
            try await store.removeBookmark(id: id, privacy: .normal, profileID: profileID)
        }
        let reorder: @MainActor ([UUID], UUID) async throws -> Void = providedReorder ?? { ids, profileID in
            try await store.reorderBookmarks(ids: ids, privacy: .normal, profileID: profileID)
        }
        return BrowserLibraryController.BookmarkOperations(
            list: list,
            add: add,
            rename: rename,
            remove: remove,
            reorder: reorder
        )
    }

    private func expectLibrary(
        _ expected: BrowserLibraryStore.LibraryError,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)")
        } catch let error as BrowserLibraryStore.LibraryError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("expected \(expected), got \(error)")
        }
    }

    private func expectFailure(
        _ expected: BrowserLibraryController.Failure,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)")
        } catch let error as BrowserLibraryController.Failure {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("expected \(expected), got \(error)")
        }
    }

    private func makeGate() -> Gate {
        let gate = Gate()
        gates.append(gate)
        return gate
    }

    @MainActor
    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if isOpen {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }

        func open() {
            guard !isOpen else { return }
            isOpen = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume()
            }
        }
    }
}
