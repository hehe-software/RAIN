// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

@MainActor
final class BrowserLibraryControllerTests: XCTestCase {
    private var root: URL!
    private var gates: [Gate] = []
    private var tasks: [Task<Void, Never>] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("browser-library-controller-\(UUID().uuidString)", isDirectory: true)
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

    func testCommittedVisitsTitlesAndForget() async throws {
        let database = root.appendingPathComponent("visits.sqlite")
        let controller = BrowserLibraryController(fileURL: database)
        await controller.start()
        XCTAssertTrue(controller.isAvailable)

        let sessionA = UUID()
        let sessionB = UUID()
        let sessionC = UUID()
        let firstNavigation = UUID()
        let secondNavigation = UUID()
        let laterNavigation = UUID()
        let otherNavigation = UUID()
        let page = URL(string: "https://page.example.invalid/a")!
        let other = URL(string: "https://other.example.invalid/b")!
        let third = URL(string: "https://third.example.invalid/c")!

        controller.recordCommitted(
            sessionID: sessionA,
            navigationID: firstNavigation,
            url: page,
            date: Date(timeIntervalSince1970: 10),
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: sessionA,
            navigationID: secondNavigation,
            url: page,
            date: Date(timeIntervalSince1970: 20),
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: sessionA,
            navigationID: secondNavigation,
            url: page,
            date: Date(timeIntervalSince1970: 30),
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: page,
            date: Date(timeIntervalSince1970: 35),
            privacy: .privateBrowsing
        )
        controller.updateTitle(
            sessionID: UUID(),
            navigationID: UUID(),
            url: page,
            title: "Private title",
            privacy: .privateBrowsing
        )

        let afterDuplicate = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(afterDuplicate.count, 1)
        XCTAssertEqual(afterDuplicate[0].url, page)
        XCTAssertEqual(afterDuplicate[0].visitCount, 2)
        XCTAssertEqual(afterDuplicate[0].title, "page.example.invalid")
        XCTAssertEqual(afterDuplicate[0].lastVisit, Date(timeIntervalSince1970: 20))

        controller.updateTitle(
            sessionID: sessionA,
            navigationID: secondNavigation,
            url: page,
            title: "Kept",
            privacy: .normal
        )
        controller.updateTitle(
            sessionID: sessionA,
            navigationID: firstNavigation,
            url: page,
            title: "Wrong navigation",
            privacy: .normal
        )
        let named = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(named.map(\.title), ["Kept"])
        XCTAssertEqual(named.map(\.visitCount), [2])

        controller.recordCommitted(
            sessionID: sessionB,
            navigationID: laterNavigation,
            url: page,
            date: Date(timeIntervalSince1970: 50),
            privacy: .normal
        )
        controller.updateTitle(
            sessionID: sessionA,
            navigationID: secondNavigation,
            url: page,
            title: "Older tab",
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: sessionA,
            navigationID: otherNavigation,
            url: other,
            date: Date(timeIntervalSince1970: 60),
            privacy: .normal
        )
        controller.updateTitle(
            sessionID: sessionA,
            navigationID: otherNavigation,
            url: other,
            title: "Other title",
            privacy: .normal
        )
        controller.updateTitle(
            sessionID: sessionA,
            navigationID: secondNavigation,
            url: page,
            title: "Former owner",
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: sessionC,
            navigationID: UUID(),
            url: third,
            date: Date(timeIntervalSince1970: 70),
            privacy: .normal
        )
        try await controller.suspendAndDrain()
        controller.forgetSession(sessionC)
        controller.resume()
        controller.updateTitle(
            sessionID: sessionC,
            navigationID: UUID(),
            url: third,
            title: "Forgotten",
            privacy: .normal
        )
        try await controller.suspendAndDrain()

        let rows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rows.map(\.url), [third, other, page])
        XCTAssertEqual(rows.map(\.title), ["third.example.invalid", "Other title", "page.example.invalid"])
        XCTAssertEqual(rows.map(\.visitCount), [1, 1, 3])
        XCTAssertEqual(rows.map(\.lastVisit), [
            Date(timeIntervalSince1970: 70),
            Date(timeIntervalSince1970: 60),
            Date(timeIntervalSince1970: 50),
        ])
        XCTAssertNil(controller.errorMessage)

        let reopened = try await BrowserLibraryStore.open(at: database)
        let reopenedRows = try await reopened.history(matching: "", limit: 10)
        XCTAssertEqual(reopenedRows, rows)

        controller.resume()
        let work = try await controller.createProfile(name: "Work", symbol: "briefcase.fill", color: "purple")
        let shared = URL(string: "https://shared.example.invalid/page")!
        let workSession = UUID()
        let workNavigation = UUID()
        controller.recordCommitted(
            sessionID: workSession,
            navigationID: workNavigation,
            url: shared,
            date: Date(timeIntervalSince1970: 80),
            privacy: .normal,
            profileID: work.id
        )
        controller.updateTitle(
            sessionID: workSession,
            navigationID: workNavigation,
            url: shared,
            title: "Work title",
            privacy: .normal,
            profileID: work.id
        )
        let personalSession = UUID()
        let personalNavigation = UUID()
        controller.recordCommitted(
            sessionID: personalSession,
            navigationID: personalNavigation,
            url: shared,
            date: Date(timeIntervalSince1970: 81),
            privacy: .normal
        )
        try await controller.suspendAndDrain()
        let workRows = try await controller.history(matching: "", limit: 10, profileID: work.id)
        let personalRows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(workRows.map(\.url), [shared])
        XCTAssertEqual(workRows.map(\.title), ["Work title"])
        XCTAssertEqual(personalRows.first { $0.url == shared }?.title, "shared.example.invalid")
    }

    func testRejectedInputDoesNotBlockAndWriteFailureRetries() async throws {
        let database = root.appendingPathComponent("reject.sqlite")
        let controller = BrowserLibraryController(fileURL: database)
        await controller.start()
        let session = UUID()
        let page = URL(string: "https://kept.example.invalid/first")!
        let follow = URL(string: "https://follow.example.invalid/second")!
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: page,
            date: Date(timeIntervalSince1970: 1),
            privacy: .normal
        )
        let navigation = UUID()
        controller.recordCommitted(
            sessionID: session,
            navigationID: navigation,
            url: page,
            date: Date(timeIntervalSince1970: 2),
            privacy: .normal
        )
        let rowsBeforeTitle = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rowsBeforeTitle.map(\.visitCount), [2])
        controller.updateTitle(
            sessionID: session,
            navigationID: navigation,
            url: page,
            title: "Fallback",
            privacy: .normal
        )
        let overlong = String(repeating: "t", count: BrowserLibraryStore.maximumTitleLength + 1)
        controller.updateTitle(
            sessionID: session,
            navigationID: navigation,
            url: page,
            title: overlong,
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: follow,
            date: Date(timeIntervalSince1970: 3),
            privacy: .normal
        )
        try await controller.suspendAndDrain()
        let afterTitle = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(afterTitle.map(\.url), [follow, page])
        XCTAssertEqual(afterTitle.map(\.title), ["follow.example.invalid", "Fallback"])
        XCTAssertEqual(afterTitle.map(\.visitCount), [1, 2])

        let oversizedPath = String(repeating: "a", count: BrowserLibraryStore.maximumURLLength)
        let oversized = URL(string: "https://wide.example.invalid/\(oversizedPath)")!
        XCTAssertGreaterThan(oversized.absoluteString.count, BrowserLibraryStore.maximumURLLength)
        controller.resume()
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: oversized,
            date: Date(timeIntervalSince1970: 4),
            privacy: .normal
        )
        let afterPoison = URL(string: "https://after.example.invalid/")!
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: afterPoison,
            date: Date(timeIntervalSince1970: 5),
            privacy: .normal
        )
        try await controller.suspendAndDrain()
        let afterURL = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(afterURL.map(\.url), [afterPoison, follow, page])
        XCTAssertFalse(afterURL.contains { $0.url.absoluteString.count > BrowserLibraryStore.maximumURLLength })

        controller.suspend()
        let frozen = URL(string: "https://frozen.example.invalid/")!
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: frozen,
            date: Date(timeIntervalSince1970: 6),
            privacy: .normal
        )
        controller.resume()
        try await controller.suspendAndDrain()
        let unfrozen = try await controller.history(matching: "", limit: 10)
        XCTAssertFalse(unfrozen.map(\.url).contains(frozen))

        try await assertWriteFailureRetriesOnce()
    }

    private func assertWriteFailureRetriesOnce() async throws {
        let database = root.appendingPathComponent("retry.sqlite")
        let store = try await BrowserLibraryStore.open(at: database)
        let holdWrite = makeGate()
        let writeStarted = expectation(description: "failing write started")
        var attempts = 0
        let controller = BrowserLibraryController {
            BrowserLibraryController.Operations(
                recordVisit: { url, title, date, profileID in
                    attempts += 1
                    if attempts == 1 {
                        writeStarted.fulfill()
                        await holdWrite.wait()
                        throw BrowserLibraryStore.LibraryError.writeFailed
                    }
                    try await store.recordVisit(url: url, title: title, date: date, privacy: .normal, profileID: profileID)
                },
                updateTitle: { url, title, profileID in
                    try await store.updateHistoryTitle(url: url, title: title, privacy: .normal, profileID: profileID)
                },
                history: { matching, limit, profileID in
                    try await store.history(matching: matching, limit: limit, profileID: profileID)
                },
                clearHistory: { profileID in
                    try await store.clearHistory(privacy: .normal, profileID: profileID)
                }
            )
        }
        await controller.start()
        let session = UUID()
        let first = URL(string: "https://retry-one.example.invalid/")!
        let second = URL(string: "https://retry-two.example.invalid/")!
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: first,
            date: Date(timeIntervalSince1970: 1),
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: session,
            navigationID: UUID(),
            url: second,
            date: Date(timeIntervalSince1970: 2),
            privacy: .normal
        )
        await fulfillment(of: [writeStarted], timeout: 1)
        let beforeRetry = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(beforeRetry, [])

        let entered = expectation(description: "retry entered")
        let settled = expectation(description: "reentrant retry settled")
        let retryTask = Task { @MainActor in
            entered.fulfill()
            do {
                try await controller.retry()
                XCTFail("first drain should fail")
            } catch let error as BrowserLibraryStore.LibraryError {
                XCTAssertEqual(error, .writeFailed)
                XCTAssertEqual(controller.errorMessage, "Couldn't update history.")
                controller.suspend()
                controller.recordCommitted(
                    sessionID: session,
                    navigationID: UUID(),
                    url: URL(string: "https://during-failure.example.invalid/")!,
                    date: Date(timeIntervalSince1970: 9),
                    privacy: .normal
                )
                controller.resume()
                do {
                    try await controller.retry()
                } catch {
                    XCTFail("retry failed: \(error)")
                }
            } catch {
                XCTFail("expected writeFailed, got \(error)")
            }
            settled.fulfill()
        }
        tasks.append(retryTask)
        await fulfillment(of: [entered], timeout: 1)
        holdWrite.open()
        await fulfillment(of: [settled], timeout: 2)

        let rows = try await controller.history(matching: "", limit: 10)
        XCTAssertEqual(rows.map(\.url), [second, first])
        XCTAssertEqual(rows.map(\.visitCount), [1, 1])
        let disk = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(disk, rows)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(attempts, 3)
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
