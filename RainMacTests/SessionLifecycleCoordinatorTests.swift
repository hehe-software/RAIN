// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

/// Lines the app bridge cannot reach: a second `start` joins inside the coordinator,
/// an edit during a parked load is not the quit snapshot, `stateChanged` during apply
/// and a same-turn burst collapse, a second `prepareToQuit` joins one finish, and a
/// throwing capture cancels the quit without a write. The bridge drops a second
/// `requestTermination` before any of those calls.
@MainActor
final class SessionLifecycleCoordinatorTests: XCTestCase {
    func testBridgeUnreachableLaunchAndQuitJoins() async throws {
        let loadHold = Hold()
        let flushHold = Hold()
        defer {
            loadHold.release()
            flushHold.release()
        }
        let initial = try snapshot("initial")
        var workspace = try snapshot("unsaved")
        var submits: [SessionSnapshot] = []
        var loads = 0
        let loadParked = expectation(description: "load parked")
        let flushParked = expectation(description: "flush parked")
        let pipeline = SessionSavePipeline(submit: { snapshot in
            submits.append(snapshot)
        }, flush: {
            flushParked.fulfill()
            try await flushHold.park()
        })
        let coordinator = SessionLifecycleCoordinator(
            load: {
                loads += 1
                loadParked.fulfill()
                try await loadHold.park()
                return initial
            },
            pipeline: pipeline,
            applyInitial: { snapshot in
                if let snapshot {
                    workspace = snapshot
                }
            },
            capture: { workspace }
        )
        let firstStart = Task { await coordinator.start() }
        let secondStart = Task { await coordinator.start() }
        await fulfillment(of: [loadParked], timeout: 1)
        XCTAssertEqual(loads, 1)
        XCTAssertFalse(coordinator.canMutate)
        workspace = try snapshot("while-loading")
        coordinator.stateChanged()
        let quitting = Task { try await coordinator.prepareToQuit() }
        for _ in 0..<8 {
            await Task.yield()
        }
        XCTAssertTrue(submits.isEmpty)
        XCTAssertEqual(coordinator.phase, .loading)
        loadHold.release()
        await fulfillment(of: [flushParked], timeout: 1)
        XCTAssertEqual(submits, [initial])
        flushHold.release()
        await firstStart.value
        await secondStart.value
        try await quitting.value
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(submits, [initial])
        XCTAssertEqual(coordinator.phase, .terminating)
        XCTAssertFalse(coordinator.canMutate)

        let restored = try snapshot("restored")
        let later = try snapshot("later")
        var applied = restored
        var applySubmits: [SessionSnapshot] = []
        let sawLater = expectation(description: "edit after apply")
        let applyPipeline = SessionSavePipeline(submit: { snapshot in
            applySubmits.append(snapshot)
            if snapshot == later {
                sawLater.fulfill()
            }
        }, flush: {})
        var applying: SessionLifecycleCoordinator!
        applying = SessionLifecycleCoordinator(
            load: { restored },
            pipeline: applyPipeline,
            applyInitial: { _ in
                applying.stateChanged()
                applying.stateChanged()
            },
            capture: { applied }
        )
        await applying.start()
        XCTAssertTrue(applying.canMutate)
        for _ in 0..<8 {
            await Task.yield()
        }
        XCTAssertTrue(applySubmits.isEmpty)
        applied = later
        applying.stateChanged()
        await fulfillment(of: [sawLater], timeout: 1)
        XCTAssertEqual(applySubmits, [later])

        let first = try snapshot("a")
        let middle = try snapshot("b")
        let latest = try snapshot("c")
        var burst = first
        var burstSubmits: [SessionSnapshot] = []
        let sawBurst = expectation(description: "latest of the burst")
        let burstPipeline = SessionSavePipeline(submit: { snapshot in
            burstSubmits.append(snapshot)
            sawBurst.fulfill()
        }, flush: {})
        let burstCoordinator = SessionLifecycleCoordinator(
            load: { nil },
            pipeline: burstPipeline,
            applyInitial: { _ in },
            capture: { burst }
        )
        await burstCoordinator.start()
        burst = first
        burstCoordinator.stateChanged()
        burst = middle
        burstCoordinator.stateChanged()
        burst = latest
        burstCoordinator.stateChanged()
        await fulfillment(of: [sawBurst], timeout: 1)
        for _ in 0..<8 {
            await Task.yield()
        }
        XCTAssertEqual(burstSubmits, [latest])

        let joinFlush = Hold()
        defer { joinFlush.release() }
        let before = try snapshot("before")
        let finalSnapshot = try snapshot("final")
        var joinedWorkspace = before
        var joinedSubmits: [SessionSnapshot] = []
        var joinedFlushes = 0
        let joinedFlushParked = expectation(description: "joined flush parked")
        let joinPipeline = SessionSavePipeline(submit: { snapshot in
            joinedSubmits.append(snapshot)
        }, flush: {
            joinedFlushes += 1
            joinedFlushParked.fulfill()
            try await joinFlush.park()
        })
        let joinCoordinator = SessionLifecycleCoordinator(
            load: { before },
            pipeline: joinPipeline,
            applyInitial: { _ in },
            capture: { joinedWorkspace }
        )
        await joinCoordinator.start()
        joinedWorkspace = finalSnapshot
        let leading = Task { try await joinCoordinator.prepareToQuit() }
        await fulfillment(of: [joinedFlushParked], timeout: 1)
        joinedWorkspace = try snapshot("during-quit")
        joinCoordinator.stateChanged()
        let joining = Task { try await joinCoordinator.prepareToQuit() }
        for _ in 0..<8 {
            await Task.yield()
        }
        XCTAssertEqual(joinedSubmits, [finalSnapshot])
        XCTAssertEqual(joinedFlushes, 1)
        joinFlush.release()
        try await leading.value
        try await joining.value
        XCTAssertEqual(joinedSubmits, [finalSnapshot])
        XCTAssertEqual(joinedFlushes, 1)
        XCTAssertTrue(joinPipeline.isFinishing)

        let good = try snapshot("kept")
        var failCapture = true
        var captureSubmits: [SessionSnapshot] = []
        var captureFlushes = 0
        let capturePipeline = SessionSavePipeline(submit: { snapshot in
            captureSubmits.append(snapshot)
        }, flush: {
            captureFlushes += 1
        })
        let captureCoordinator = SessionLifecycleCoordinator(
            load: { good },
            pipeline: capturePipeline,
            applyInitial: { _ in },
            capture: {
                if failCapture {
                    throw SessionStoreError.invalidSnapshot(.emptyGroup)
                }
                return good
            }
        )
        await captureCoordinator.start()
        do {
            try await captureCoordinator.prepareToQuit()
            XCTFail("expected capture failure")
        } catch let error as SessionStoreError {
            XCTAssertEqual(error, .invalidSnapshot(.emptyGroup))
        }
        XCTAssertTrue(captureSubmits.isEmpty)
        XCTAssertEqual(captureFlushes, 0)
        XCTAssertEqual(captureCoordinator.phase, .writable)
        XCTAssertFalse(capturePipeline.isFinishing)
        failCapture = false
        try await captureCoordinator.prepareToQuit()
        XCTAssertEqual(captureSubmits, [good])
        XCTAssertEqual(captureFlushes, 1)
        XCTAssertNil(captureCoordinator.lastFailure)
        XCTAssertEqual(captureCoordinator.phase, .terminating)

        let coerced = SessionLifecycleCoordinator(
            load: { throw SessionStoreError.writeFailed(code: 13) },
            pipeline: SessionSavePipeline(submit: { _ in }, flush: {}),
            applyInitial: { _ in },
            capture: { try self.snapshot("unread") }
        )
        await coerced.start()
        XCTAssertEqual(coerced.lastFailure, .readFailed(code: 13))
        XCTAssertEqual(coerced.phase, .preservingOriginal)
        XCTAssertTrue(coerced.canMutate)
        try await coerced.prepareToQuit()
        XCTAssertEqual(coerced.phase, .terminating)
        XCTAssertFalse(coerced.canMutate)

        let unknown = SessionLifecycleCoordinator(
            load: { throw NSError(domain: NSCocoaErrorDomain, code: 257, userInfo: nil) },
            pipeline: SessionSavePipeline(submit: { _ in }, flush: {}),
            applyInitial: { _ in },
            capture: { try self.snapshot("unread") }
        )
        await unknown.start()
        XCTAssertEqual(unknown.lastFailure, .readFailed(code: 257))
        XCTAssertEqual(unknown.phase, .preservingOriginal)
        XCTAssertTrue(unknown.canMutate)

        let recovered = try snapshot("recovered")
        var failScheduled = true
        var scheduledSubmits: [SessionSnapshot] = []
        let savedAgain = expectation(description: "rearmed capture")
        var scheduled: SessionLifecycleCoordinator!
        scheduled = SessionLifecycleCoordinator(
            load: { recovered },
            pipeline: SessionSavePipeline(submit: { snapshot in
                scheduledSubmits.append(snapshot)
                savedAgain.fulfill()
            }, flush: {}),
            applyInitial: { _ in },
            capture: {
                if failScheduled {
                    failScheduled = false
                    scheduled.stateChanged()
                    throw SessionStoreError.invalidSnapshot(.emptyGroup)
                }
                return recovered
            }
        )
        await scheduled.start()
        let captureFailed = expectation(description: "scheduled capture failed")
        scheduled.onFailure = { error in
            XCTAssertEqual(error, .invalidSnapshot(.emptyGroup))
            captureFailed.fulfill()
        }
        scheduled.stateChanged()
        await fulfillment(of: [captureFailed, savedAgain], timeout: 1)
        XCTAssertEqual(scheduledSubmits, [recovered])
        XCTAssertEqual(scheduled.lastFailure, .invalidSnapshot(.emptyGroup))
        XCTAssertTrue(scheduled.canMutate)
    }

    private func snapshot(_ host: String) throws -> SessionSnapshot {
        let tabID = UUID()
        let tab = try SessionTab(id: tabID, url: URL(string: "https://\(host).example.invalid/")!)
        let group = try SessionGroup(id: UUID(), tabs: [tab], selectedTabID: tabID)
        return try SessionSnapshot(groups: [group])
    }
}

@MainActor
private final class Hold {
    private var resume: ((Result<Void, Error>) -> Void)?

    func park() async throws {
        try await withCheckedThrowingContinuation { continuation in
            resume = { continuation.resume(with: $0) }
        }
    }

    func release() {
        let resume = self.resume
        self.resume = nil
        resume?(.success(()))
    }
}
