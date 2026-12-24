// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// F3 and F4. History drain and website-data clear order the quit. A slow or unreadable
/// library still leaves the session file alone. Web views never load a network URL.
/// Each test deletes only its own temp directory.
@MainActor
final class LibraryQuitTests: XCTestCase {
    private final class QuietWebView: WKWebView {
        override func load(_ request: URLRequest) -> WKNavigation? { nil }
    }

    @MainActor
    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false

        func park() async {
            await withCheckedContinuation { continuation in
                if opened {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }
        }

        func release() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    @MainActor
    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @MainActor
    private final class BridgeHolder {
        weak var bridge: AppSessionController?
    }

    private struct LibraryProbeError: Error, Equatable {
        let code: Int
    }

    private var savedTabbing = false
    private var root: URL?
    private var workspaces: [BrowserWorkspace] = []
    private var gates: [Gate] = []
    private var tasks: [Task<Void, Never>] = []

    override func setUp() async throws {
        savedTabbing = NSWindow.allowsAutomaticWindowTabbing
        NSWindow.allowsAutomaticWindowTabbing = false
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-quit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory
    }

    override func tearDown() async throws {
        let pendingGates = gates
        gates = []
        pendingGates.forEach { $0.release() }
        let pendingTasks = tasks
        tasks = []
        pendingTasks.forEach { $0.cancel() }
        for workspace in workspaces {
            workspace.closeAll(recordClosedTabs: false)
        }
        workspaces = []
        await Task.yield()
        NSWindow.allowsAutomaticWindowTabbing = savedTabbing
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
    }

    /// A drain that fails without reentry reports code 7 and writes nothing. The same queued
    /// visit then fails again from the refusal callback, and that reentry saves it once.
    /// A fresh bridge then coalesces a website-data clear and waits for one before capture.
    func testLibraryDrainThenWebsiteDataOrdersQuit() async throws {
        try await refuseThenReentrantLibraryDrain()
        try await coalescedClearFinishesAfterCancel()
        try await quitWaitsForAdmittedClear()
    }

    /// Open can be slow or broken. The session stays usable, a corrupt library file is left
    /// byte-identical, and an unread catalog is not folded or saved.
    func testLibraryUnavailableOrSlowAtLaunch() async throws {
        try await quitDuringDelayedLibraryOpen()
        try await openFailureKeepsSessionUsable()
        try await corruptLibraryAndCoalescedStart()
        try await unavailableCatalogSkipsFoldAndPresentCatalogFolds()
    }

    private func refuseThenReentrantLibraryDrain() async throws {
        let failGate = makeGate()
        let secondFail = makeGate()
        let retryGate = makeGate()
        let calls = Box<[URL]>([])
        let written = Box<[URL]>([])
        let submits = Box(0)
        let flushes = Box(0)
        let libraryCodes = Box<[Int]>([])
        let saveFailures = Box<[SessionStoreError]>([])
        let replies = Box<[Bool]>([])
        let page = URL(string: "https://visit.example.invalid/one")!
        let sneak = URL(string: "https://sneak.example.invalid/dropped")!
        let quitWriteEntered = expectation(description: "first quit entered record")
        let secondQuitEntered = expectation(description: "reentrant quit entered record")
        let retrying = expectation(description: "retained history retried")
        let library = libraryController(record: { url, _, _, _ in
            calls.value.append(url)
            switch calls.value.count {
            case 1:
                throw LibraryProbeError(code: 7)
            case 2:
                quitWriteEntered.fulfill()
                await failGate.park()
                throw LibraryProbeError(code: 7)
            case 3:
                secondQuitEntered.fulfill()
                await secondFail.park()
                throw LibraryProbeError(code: 7)
            case 4:
                retrying.fulfill()
                await retryGate.park()
                written.value.append(url)
            default:
                XCTFail("unexpected history record \(calls.value.count)")
            }
        })
        await library.start()
        let workspace = ownedWorkspace(library: library)
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing)
        let bridge = AppSessionController(
            workspace: workspace,
            load: { nil },
            pipeline: pipeline(
                submit: { _ in submits.value += 1 },
                flush: { flushes.value += 1 }
            ),
            privateWorkspace: privateWorkspace
        )
        bridge.onLibraryFailure = { error in
            libraryCodes.value.append((error as? LibraryProbeError)?.code ?? -1)
        }
        bridge.onSaveFailure = { error in
            saveFailures.value.append(error)
        }
        await bridge.start()
        let normal = try XCTUnwrap(workspace.controllers.first)
        let privateWindow = try privateWorkspace.newWindow()
        let normalID = normal.session.id
        let privateID = privateWindow.session.id
        let normalRuntime = normal.session.runtime
        let privateRuntime = privateWindow.session.runtime
        var seedCode: Int?
        do {
            admit(library, sessionID: normalID, url: page)
            try await library.retry()
            seedCode = 0
        } catch let error as LibraryProbeError {
            seedCode = error.code
        } catch {
            seedCode = -1
        }
        XCTAssertEqual(seedCode, 7)
        XCTAssertEqual(calls.value, [page])
        XCTAssertEqual(libraryCodes.value, [])
        XCTAssertEqual(submits.value, 0)
        XCTAssertEqual(flushes.value, 0)

        let refused = expectation(description: "library drain refusal")
        let reported = expectation(description: "library failure")
        bridge.onLibraryFailure = { error in
            libraryCodes.value.append((error as? LibraryProbeError)?.code ?? -1)
            reported.fulfill()
        }
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
            refused.fulfill()
        }
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
        }
        XCTAssertTrue(workspace.commandsSuspended)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
        XCTAssertTrue(bridge.isQuitting)
        admit(library, sessionID: normalID, url: sneak)
        await fulfillment(of: [quitWriteEntered], timeout: 2)
        failGate.release()
        await fulfillment(of: [refused, reported], timeout: 2)
        XCTAssertEqual(replies.value, [false])
        XCTAssertEqual(libraryCodes.value, [7])
        XCTAssertEqual(saveFailures.value, [])
        XCTAssertEqual(calls.value, [page, page])
        XCTAssertFalse(calls.value.contains(sneak))
        XCTAssertEqual(submits.value, 0)
        XCTAssertEqual(flushes.value, 0)
        XCTAssertFalse(bridge.isQuitting)
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertFalse(privateWorkspace.commandsSuspended)
        XCTAssertTrue(bridge.canMutate)
        XCTAssertEqual(bridge.phase, .writable)
        XCTAssertEqual(workspace.controllers.map(\.session.id), [normalID])
        XCTAssertEqual(privateWorkspace.controllers.map(\.session.id), [privateID])
        XCTAssertTrue(normal.session.runtime === normalRuntime)
        XCTAssertTrue(privateWindow.session.runtime === privateRuntime)

        let sawUnfrozen = Box(false)
        let reentered = expectation(description: "refusal reentered quit")
        let finished = expectation(description: "reentrant quit reply")
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
            if shouldTerminate {
                finished.fulfill()
                return
            }
            sawUnfrozen.value = !bridge.isQuitting
                && !workspace.commandsSuspended
                && !privateWorkspace.commandsSuspended
                && bridge.canMutate
            bridge.requestTermination { retry in
                replies.value.append(retry)
                finished.fulfill()
            }
            reentered.fulfill()
        }
        await fulfillment(of: [secondQuitEntered], timeout: 2)
        XCTAssertTrue(bridge.isQuitting)
        XCTAssertTrue(workspace.commandsSuspended)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
        XCTAssertEqual(submits.value, 0)
        secondFail.release()
        await fulfillment(of: [reentered], timeout: 2)
        XCTAssertTrue(sawUnfrozen.value)
        XCTAssertEqual(libraryCodes.value, [7])
        XCTAssertEqual(saveFailures.value, [])
        XCTAssertEqual(replies.value, [false, false])
        XCTAssertTrue(bridge.isQuitting)
        XCTAssertFalse(bridge.canMutate)
        XCTAssertEqual(workspace.controllers.map(\.session.id), [normalID])
        XCTAssertEqual(privateWorkspace.controllers.map(\.session.id), [privateID])
        XCTAssertTrue(normal.session.runtime === normalRuntime)
        XCTAssertTrue(privateWindow.session.runtime === privateRuntime)

        await fulfillment(of: [retrying], timeout: 2)
        let repliesBeforeDuplicate = replies.value
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
        }
        XCTAssertEqual(replies.value, repliesBeforeDuplicate)
        XCTAssertEqual(calls.value, [page, page, page, page])
        XCTAssertEqual(written.value, [])
        retryGate.release()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(replies.value, [false, false, true])
        XCTAssertEqual(libraryCodes.value, [7])
        XCTAssertEqual(saveFailures.value, [])
        XCTAssertEqual(calls.value, [page, page, page, page])
        XCTAssertEqual(written.value, [page])
        XCTAssertFalse(calls.value.contains(sneak))
        XCTAssertEqual(submits.value, 1)
        XCTAssertEqual(flushes.value, 1)
        XCTAssertEqual(workspace.controllers.count, 0)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        XCTAssertNil(normal.session.runtime)
        XCTAssertNil(privateWindow.session.runtime)
        XCTAssertTrue(bridge.isQuitting)
    }

    private func coalescedClearFinishesAfterCancel() async throws {
        let gate = makeGate()
        let calls = Box(0)
        let entry = Box<XCTestExpectation?>(nil)
        let released = Box(false)
        let firstEntry = expectation(description: "first remove entered")
        entry.value = firstEntry
        let controller = WebsiteDataController {
            calls.value += 1
            entry.value?.fulfill()
            await gate.park()
        }
        let first = try controller.beginClear()
        let second = try controller.beginClear()
        XCTAssertTrue(controller.isClearing)
        controller.suspend()
        XCTAssertTrue(controller.isSuspended)
        let callsBeforeReject = calls.value
        var rejected = false
        do {
            _ = try controller.beginClear()
        } catch WebsiteDataController.Failure.suspended {
            rejected = true
        }
        XCTAssertTrue(rejected)
        XCTAssertEqual(calls.value, callsBeforeReject)
        let premature = expectation(description: "waiter finished while remove was gated")
        premature.isInverted = true
        let firstDone = expectation(description: "cancelled ticket finished")
        let secondDone = expectation(description: "second ticket finished")
        let drainDone = expectation(description: "suspendAndDrain finished")
        tasks.append(Task { @MainActor in
            await controller.suspendAndDrain()
            if !released.value { premature.fulfill() }
            drainDone.fulfill()
        })
        first.cancel()
        tasks.append(Task { @MainActor in
            await first.value
            if !released.value { premature.fulfill() }
            firstDone.fulfill()
        })
        tasks.append(Task { @MainActor in
            await second.value
            if !released.value { premature.fulfill() }
            secondDone.fulfill()
        })
        await fulfillment(of: [firstEntry], timeout: 2)
        XCTAssertEqual(calls.value, 1)
        await fulfillment(of: [premature], timeout: 0.4)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(controller.completedRevision, 0)
        XCTAssertTrue(controller.isClearing)
        released.value = true
        gate.release()
        await fulfillment(of: [firstDone, secondDone, drainDone], timeout: 2)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(controller.completedRevision, 1)
        XCTAssertFalse(controller.isClearing)
        XCTAssertTrue(controller.isSuspended)
        controller.resume()
        XCTAssertFalse(controller.isSuspended)
        let secondEntry = expectation(description: "second remove entered")
        entry.value = secondEntry
        let againDone = expectation(description: "second clear finished")
        let again = try controller.beginClear()
        tasks.append(Task { @MainActor in
            await again.value
            againDone.fulfill()
        })
        await fulfillment(of: [secondEntry, againDone], timeout: 2)
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(controller.completedRevision, 2)
        XCTAssertFalse(controller.isClearing)
    }

    private func quitWaitsForAdmittedClear() async throws {
        let gate = makeGate()
        let calls = Box(0)
        let events = Box<[String]>([])
        let flushes = Box(0)
        let replies = Box<[Bool]>([])
        let released = Box(false)
        let quitArmed = Box(false)
        let entered = expectation(description: "quit clear entered")
        let premature = expectation(description: "flush or reply while clear gate held")
        premature.isInverted = true
        let controller = WebsiteDataController {
            calls.value += 1
            entered.fulfill()
            await gate.park()
            events.value.append("clearFinished")
        }
        let workspace = ownedWorkspace()
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing)
        let bridge = AppSessionController(
            workspace: workspace,
            load: { nil },
            pipeline: pipeline(
                submit: { _ in events.value.append("submit") },
                flush: {
                    flushes.value += 1
                    events.value.append("flush")
                    if quitArmed.value && !released.value { premature.fulfill() }
                }
            ),
            privateWorkspace: privateWorkspace,
            websiteData: controller
        )
        await bridge.start()
        let normal = try XCTUnwrap(workspace.controllers.first)
        let privateWindow = try privateWorkspace.newWindow()
        let normalID = normal.session.id
        let privateID = privateWindow.session.id
        let baseline = events.value
        let baselineFlushes = flushes.value
        XCTAssertFalse(bridge.websiteData.isSuspended)
        let clear = try bridge.websiteData.beginClear()
        tasks.append(Task { @MainActor in
            await clear.value
        })
        let finished = expectation(description: "quit reply")
        quitArmed.value = true
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
            events.value.append("reply")
            if quitArmed.value && !released.value { premature.fulfill() }
            finished.fulfill()
        }
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
            if quitArmed.value && !released.value { premature.fulfill() }
        }
        XCTAssertTrue(bridge.isQuitting)
        XCTAssertTrue(workspace.commandsSuspended)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
        XCTAssertTrue(bridge.websiteData.isSuspended)
        XCTAssertTrue(bridge.websiteData.isClearing)
        await fulfillment(of: [entered], timeout: 2)
        await fulfillment(of: [premature], timeout: 0.4)
        XCTAssertEqual(replies.value, [])
        XCTAssertEqual(events.value, baseline)
        XCTAssertEqual(flushes.value, baselineFlushes)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(workspace.controllers.map(\.session.id), [normalID])
        XCTAssertEqual(privateWorkspace.controllers.map(\.session.id), [privateID])
        released.value = true
        gate.release()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(replies.value, [true])
        XCTAssertEqual(Array(events.value.dropFirst(baseline.count)), ["clearFinished", "submit", "flush", "reply"])
        XCTAssertEqual(flushes.value, baselineFlushes + 1)
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(workspace.controllers.count, 0)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        XCTAssertTrue(workspace.commandsSuspended && privateWorkspace.commandsSuspended)
        XCTAssertTrue(bridge.isQuitting)
    }

    private func quitDuringDelayedLibraryOpen() async throws {
        let openGate = makeGate()
        let opened = Box(false)
        let loads = Box(0)
        let calls = Box<[URL]>([])
        let submits = Box(0)
        let flushes = Box(0)
        let submitPhase = Box<SessionLifecycleCoordinatorOf<SessionSnapshot2>.Phase?>(nil)
        let submitMutable = Box<Bool?>(nil)
        let submitSuspended = Box<Bool?>(nil)
        let submitGroups = Box(0)
        let replies = Box<[Bool]>([])
        let libraryCodes = Box<[Int]>([])
        let page = URL(string: "https://startup.example.invalid/page")!
        let opening = expectation(description: "library open entered")
        let library = BrowserLibraryController {
            opening.fulfill()
            await openGate.park()
            opened.value = true
            return self.operations { url, _, _, _ in
                calls.value.append(url)
            }
        }
        let workspace = ownedWorkspace(library: library)
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing)
        let holder = BridgeHolder()
        let bridge = AppSessionController(
            workspace: workspace,
            load: {
                loads.value += 1
                self.admit(library, sessionID: UUID(), url: page)
                return nil
            },
            pipeline: pipeline(
                submit: { snapshot in
                    let current = holder.bridge
                    submits.value += 1
                    submitPhase.value = current?.phase
                    submitMutable.value = current?.canMutate
                    submitSuspended.value = workspace.commandsSuspended && privateWorkspace.commandsSuspended
                    submitGroups.value = snapshot.windows.count
                },
                flush: { flushes.value += 1 }
            ),
            privateWorkspace: privateWorkspace
        )
        holder.bridge = bridge
        bridge.onLibraryFailure = { error in
            libraryCodes.value.append((error as NSError).code)
        }
        let starter = Task { await bridge.start() }
        tasks.append(starter)
        await fulfillment(of: [opening], timeout: 2)
        XCTAssertEqual(loads.value, 0)
        XCTAssertEqual(workspace.controllers.count, 0)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        XCTAssertEqual(bridge.phase, .loading)
        let finished = expectation(description: "quit after delayed open")
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
            finished.fulfill()
        }
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
        }
        XCTAssertTrue(workspace.commandsSuspended)
        XCTAssertTrue(privateWorkspace.commandsSuspended)
        XCTAssertTrue(bridge.isQuitting)
        admit(library, sessionID: UUID(), url: page)
        XCTAssertEqual(loads.value, 0)
        openGate.release()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(replies.value, [true])
        XCTAssertEqual(loads.value, 1)
        XCTAssertTrue(opened.value)
        XCTAssertEqual(calls.value, [])
        XCTAssertEqual(submits.value, 1)
        XCTAssertEqual(flushes.value, 1)
        XCTAssertEqual(submitPhase.value, .terminating)
        XCTAssertEqual(submitMutable.value, false)
        XCTAssertEqual(submitSuspended.value, true)
        XCTAssertEqual(submitGroups.value, 1)
        XCTAssertEqual(libraryCodes.value, [])
        XCTAssertEqual(workspace.controllers.count, 0)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        XCTAssertFalse(bridge.canMutate)
        XCTAssertEqual(bridge.phase, .terminating)
        XCTAssertTrue(bridge.isQuitting)
    }

    private func openFailureKeepsSessionUsable() async throws {
        let submits = Box(0)
        let flushes = Box(0)
        let libraryCodes = Box<[Int]>([])
        let saveFailures = Box<[SessionStoreError]>([])
        let replies = Box<[Bool]>([])
        let library = BrowserLibraryController {
            throw LibraryProbeError(code: 11)
        }
        let workspace = ownedWorkspace(library: library)
        let privateWorkspace = ownedWorkspace(mode: .privateBrowsing)
        let bridge = AppSessionController(
            workspace: workspace,
            load: { nil },
            pipeline: pipeline(
                submit: { _ in submits.value += 1 },
                flush: { flushes.value += 1 }
            ),
            privateWorkspace: privateWorkspace
        )
        bridge.onLibraryFailure = { error in
            libraryCodes.value.append((error as? LibraryProbeError)?.code ?? -1)
        }
        bridge.onSaveFailure = { error in
            saveFailures.value.append(error)
        }
        await bridge.start()
        let normal = try XCTUnwrap(workspace.controllers.first)
        XCTAssertTrue(bridge.canMutate)
        XCTAssertFalse(workspace.commandsSuspended)
        XCTAssertFalse(library.isAvailable)
        XCTAssertFalse(library.isSpaceCatalogReady)
        XCTAssertEqual(bridge.phase, .writable)
        XCTAssertNotNil(normal.session.runtime)
        let privateWindow = try privateWorkspace.newWindow()
        let privateID = privateWindow.session.id
        XCTAssertNotNil(privateWindow.session.runtime)
        admit(library, sessionID: normal.session.id, url: URL(string: "https://unavailable.example.invalid/none")!)
        var historyFailure: BrowserLibraryController.Failure?
        do {
            _ = try await library.history(matching: "", limit: 1)
        } catch let error as BrowserLibraryController.Failure {
            historyFailure = error
        }
        XCTAssertEqual(historyFailure, .unavailable)
        let finished = expectation(description: "quit without history")
        bridge.requestTermination { shouldTerminate in
            replies.value.append(shouldTerminate)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(replies.value, [true])
        XCTAssertEqual(libraryCodes.value, [])
        XCTAssertEqual(saveFailures.value, [])
        XCTAssertEqual(submits.value, 1)
        XCTAssertEqual(flushes.value, 1)
        XCTAssertEqual(workspace.controllers.count, 0)
        XCTAssertEqual(privateWorkspace.controllers.count, 0)
        XCTAssertEqual(privateWindow.session.id, privateID)
        XCTAssertNil(normal.session.runtime)
        XCTAssertNil(privateWindow.session.runtime)
        XCTAssertTrue(bridge.isQuitting)
    }

    private func corruptLibraryAndCoalescedStart() async throws {
        let corrupt = try fileURL("corrupt.sqlite")
        let original = Data(repeating: 0xFF, count: 64)
        try original.write(to: corrupt)
        let controller = BrowserLibraryController(fileURL: corrupt)
        XCTAssertFalse(controller.isAvailable)
        XCTAssertFalse(controller.isSpaceCatalogReady)
        controller.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: URL(string: "https://closed.example.invalid/")!,
            date: Date(timeIntervalSince1970: 1),
            privacy: .normal
        )
        controller.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: URL(string: "https://private.example.invalid/")!,
            date: Date(timeIntervalSince1970: 2),
            privacy: .privateBrowsing
        )
        do {
            _ = try await controller.history(matching: "", limit: 10)
            XCTFail("expected unavailable")
        } catch let error as BrowserLibraryController.Failure {
            XCTAssertEqual(error, .unavailable)
        }
        await controller.start()
        let again = Task { @MainActor in
            await controller.start()
        }
        tasks.append(again)
        await again.value
        XCTAssertFalse(controller.isLoading)
        XCTAssertFalse(controller.isAvailable)
        XCTAssertFalse(controller.isSpaceCatalogReady)
        XCTAssertEqual(controller.errorMessage, "History is unavailable.")
        XCTAssertEqual(try Data(contentsOf: corrupt), original)
        do {
            _ = try await controller.history(matching: "", limit: 10)
            XCTFail("expected unavailable")
        } catch let error as BrowserLibraryController.Failure {
            XCTAssertEqual(error, .unavailable)
        }
        do {
            try await controller.clearHistory()
            XCTFail("expected unavailable")
        } catch let error as BrowserLibraryController.Failure {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertEqual(try Data(contentsOf: corrupt), original)

        let good = try fileURL("coalesce.sqlite")
        let store = try await BrowserLibraryStore.open(at: good)
        let holdOpen = makeGate()
        let openStarted = expectation(description: "open started")
        var opens = 0
        var operations = 0
        let coalesced = BrowserLibraryController {
            opens += 1
            openStarted.fulfill()
            await holdOpen.park()
            return BrowserLibraryController.Operations(
                recordVisit: { url, title, date, profileID in
                    operations += 1
                    try await store.recordVisit(
                        url: url,
                        title: title,
                        date: date,
                        privacy: .normal,
                        profileID: profileID
                    )
                },
                updateTitle: { url, title, profileID in
                    operations += 1
                    try await store.updateHistoryTitle(
                        url: url,
                        title: title,
                        privacy: .normal,
                        profileID: profileID
                    )
                },
                history: { matching, limit, profileID in
                    operations += 1
                    return try await store.history(matching: matching, limit: limit, profileID: profileID)
                },
                clearHistory: { profileID in
                    operations += 1
                    try await store.clearHistory(privacy: .normal, profileID: profileID)
                }
            )
        }
        let firstStart = Task { @MainActor in
            await coalesced.start()
        }
        tasks.append(firstStart)
        await fulfillment(of: [openStarted], timeout: 2)
        let secondAttached = expectation(description: "second start attached")
        let secondStart = Task { @MainActor in
            secondAttached.fulfill()
            await coalesced.start()
        }
        tasks.append(secondStart)
        await fulfillment(of: [secondAttached], timeout: 2)
        XCTAssertEqual(opens, 1)
        holdOpen.release()
        await firstStart.value
        await secondStart.value
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(coalesced.isAvailable)
        XCTAssertTrue(coalesced.isSpaceCatalogReady)
        coalesced.recordCommitted(
            sessionID: UUID(),
            navigationID: UUID(),
            url: URL(string: "https://nope.example.invalid/")!,
            date: Date(timeIntervalSince1970: 1),
            privacy: .privateBrowsing
        )
        coalesced.updateTitle(
            sessionID: UUID(),
            navigationID: UUID(),
            url: URL(string: "https://nope.example.invalid/")!,
            title: "Hidden",
            privacy: .privateBrowsing
        )
        try await coalesced.suspendAndDrain()
        XCTAssertEqual(operations, 0)
        let rows = try await store.history(matching: "", limit: 10)
        XCTAssertEqual(rows, [])
    }

    private func unavailableCatalogSkipsFoldAndPresentCatalogFolds() async throws {
        let workID = UUID()
        let essentialID = UUID()
        let personalURL = URL(string: "https://personal.example.invalid/home")!
        let workURL = URL(string: "https://work.example.invalid/home")!
        let essentialURL = URL(string: "https://essential.example.invalid/home")!
        let personal = Session2SpaceRef.default(profileID: BrowserProfile.personalID)
        let work = Session2SpaceRef.default(profileID: workID)
        let personalTab = UUID()
        let workTab = UUID()
        let snapshot = try SessionSnapshot2(
            windows: [
                Session2Window(id: UUID(), frame: nil, space: personal),
                Session2Window(id: UUID(), frame: nil, space: work, selectedEssentialID: essentialID),
            ],
            spaces: [
                try Session2SpaceState(
                    space: personal,
                    tabs: [try Session2Tab(id: personalTab, url: personalURL)],
                    pinnedTabs: [],
                    selectedTabID: personalTab,
                    splits: []
                ),
                try Session2SpaceState(
                    space: work,
                    tabs: [try Session2Tab(id: workTab, url: workURL)],
                    pinnedTabs: [],
                    selectedTabID: workTab,
                    splits: []
                ),
            ],
            essentials: [
                try Session2ProfileEssentials(
                    profileID: workID,
                    essentials: [try Session2Essential(id: essentialID, pinnedURL: essentialURL, url: essentialURL)]
                ),
            ]
        )
        let url = try fileURL("held-session.json")
        let original = try snapshot.encodedData()
        try original.write(to: url)
        let heldLibrary = stubLibrary {
            throw BrowserLibraryController.Failure.unavailable
        }
        let workspace = ownedWorkspace(library: heldLibrary)
        let bridge = AppSessionController(
            workspace: workspace,
            store: SessionStoreOf<SessionSnapshot2>(fileURL: url)
        )
        var libraryFailures: [Error] = []
        var restoreFailures: [SessionStoreError] = []
        bridge.onLibraryFailure = { libraryFailures.append($0) }
        bridge.onRestoreFailure = { restoreFailures.append($0) }
        await bridge.start()
        XCTAssertEqual(libraryFailures.count, 1)
        XCTAssertEqual(libraryFailures.first as? BrowserLibraryController.Failure, .unavailable)
        XCTAssertTrue(restoreFailures.isEmpty)
        XCTAssertEqual(bridge.phase, .preservingOriginal)
        XCTAssertTrue(workspace.holdsSessionForCatalog)
        XCTAssertTrue(heldLibrary.isAvailable)
        XCTAssertFalse(heldLibrary.isSpaceCatalogReady)
        XCTAssertEqual(workspace.controllers.count, 2)
        let live = try workspace.captureSnapshot()
        XCTAssertEqual(Set(live.windows.map(\.space.profileID)), [BrowserProfile.personalID, workID])
        XCTAssertEqual(live.essentials.map(\.profileID), [workID])
        XCTAssertEqual(live.essentials.flatMap { $0.essentials.map(\.id) }, [essentialID])
        XCTAssertEqual(try Data(contentsOf: url), original)
        let finished = expectation(description: "quit leaves the unread session")
        var reply = false
        bridge.requestTermination { shouldTerminate in
            reply = shouldTerminate
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertTrue(reply)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(libraryFailures.count, 1)
        XCTAssertTrue(restoreFailures.isEmpty)

        var foldedAlerts = 0
        let foldingLibrary = stubLibrary { LibrarySpaceCatalog.personalOnly }
        let foldingWorkspace = ownedWorkspace(library: foldingLibrary)
        let folding = AppSessionController(
            workspace: foldingWorkspace,
            load: { snapshot },
            pipeline: pipeline()
        )
        folding.onLibraryFailure = { _ in foldedAlerts += 1 }
        folding.onRestoreFailure = { _ in foldedAlerts += 1 }
        await folding.start()
        XCTAssertEqual(foldedAlerts, 0)
        XCTAssertEqual(folding.phase, .writable)
        XCTAssertFalse(foldingWorkspace.holdsSessionForCatalog)
        XCTAssertTrue(foldingLibrary.isAvailable)
        XCTAssertTrue(foldingLibrary.isSpaceCatalogReady)
        let folded = try foldingWorkspace.captureSnapshot()
        XCTAssertEqual(folded.windows.count, 1)
        XCTAssertTrue(folded.windows.allSatisfy { $0.space.profileID == BrowserProfile.personalID })
        XCTAssertTrue(folded.spaces.allSatisfy { $0.space.profileID == BrowserProfile.personalID })
        XCTAssertTrue(folded.essentials.isEmpty)
    }

    private func fileURL(_ name: String) throws -> URL {
        try XCTUnwrap(root).appendingPathComponent(name)
    }

    private func stubLibrary(
        catalog: @escaping @MainActor () async throws -> any SpaceLibraryCatalog
    ) -> BrowserLibraryController {
        BrowserLibraryController(loadSpaceLibrary: catalog) {
            self.operations { _, _, _, _ in }
        }
    }

    private func makeGate() -> Gate {
        let gate = Gate()
        gates.append(gate)
        return gate
    }

    private func ownedWorkspace(
        library: BrowserLibraryController? = nil,
        mode: BrowsingMode = .normal
    ) -> BrowserWorkspace {
        let context = BrowsingContext(mode: mode)
        let workspace = BrowserWorkspace(mode: mode, library: library) { id, url in
            BrowserSession(
                id: id,
                committedURL: url,
                browsingContext: context,
                rulesLoader: { _ in [] },
                webViewFactory: { configuration in
                    QuietWebView(frame: .zero, configuration: configuration)
                }
            )
        }
        workspaces.append(workspace)
        return workspace
    }

    private func libraryController(
        record: @escaping @MainActor (URL, String, Date, UUID) async throws -> Void
    ) -> BrowserLibraryController {
        BrowserLibraryController {
            self.operations(record: record)
        }
    }

    private func operations(
        record: @escaping @MainActor (URL, String, Date, UUID) async throws -> Void
    ) -> BrowserLibraryController.Operations {
        BrowserLibraryController.Operations(
            recordVisit: record,
            updateTitle: { _, _, _ in },
            history: { _, _, _ in [] },
            clearHistory: { _ in }
        )
    }

    private func pipeline(
        submit: @escaping @MainActor (SessionSnapshot2) async throws -> Void = { _ in },
        flush: @escaping @MainActor () async throws -> Void = {}
    ) -> SessionSavePipelineOf<SessionSnapshot2> {
        SessionSavePipelineOf<SessionSnapshot2>(submit: submit, flush: flush)
    }

    private func admit(_ library: BrowserLibraryController, sessionID: UUID, url: URL) {
        library.recordCommitted(
            sessionID: sessionID,
            navigationID: UUID(),
            url: url,
            date: Date(timeIntervalSince1970: 1_700_000_100),
            privacy: .normal
        )
    }
}
