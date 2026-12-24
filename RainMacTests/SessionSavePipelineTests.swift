// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import RainMac

@MainActor
final class SessionSavePipelineTests: XCTestCase {
    func testSubmitFailureKeepsNewestRetryableWithoutSpinning() async throws {
        let hold = Hold()
        var log: [SessionSnapshot] = []
        var failures: [SessionStoreError] = []
        let sawFirst = expectation(description: "failed submit")
        let sawBothFailures = expectation(description: "both submits failed")
        let sawRetry = expectation(description: "retry")
        let pipeline = SessionSavePipeline(submit: { snapshot in
            log.append(snapshot)
            if log.count == 1 {
                sawFirst.fulfill()
                try await hold.park()
                return
            }
            if log.count == 2 {
                throw SessionStoreError.writeFailed(code: 2)
            }
            sawRetry.fulfill()
        }, flush: {})
        pipeline.onFailure = { failure in
            failures.append(failure)
            if failures.count == 2 {
                sawBothFailures.fulfill()
            }
        }
        let failed = try snapshot("failed")
        let newest = try snapshot("newest")
        pipeline.enqueue(failed)
        await fulfillment(of: [sawFirst], timeout: 1)
        pipeline.enqueue(newest)
        hold.fail(SessionStoreError.writeFailed(code: 1))
        await fulfillment(of: [sawBothFailures], timeout: 1)
        let attemptsAfterFailure = log.count
        for _ in 0..<8 {
            await Task.yield()
        }
        XCTAssertEqual(log.count, attemptsAfterFailure)
        XCTAssertEqual(attemptsAfterFailure, 2)
        XCTAssertEqual(log, [failed, newest])
        XCTAssertEqual(failures, [.writeFailed(code: 1), .writeFailed(code: 2)])
        XCTAssertEqual(pipeline.lastFailure, .writeFailed(code: 2))
        pipeline.enqueue(newest)
        await fulfillment(of: [sawRetry], timeout: 1)
        XCTAssertEqual(log, [failed, newest, newest])
        XCTAssertNil(pipeline.lastFailure)
    }

    /// Failed submit used to sample `revision` before `onFailure`. A synchronous enqueue from that
    /// callback left the replacement pending after the worker cleared itself.
    func testFailureCallbackEnqueueSubmitsReplacementWithoutAnotherKick() async throws {
        let failed = try snapshot("failed")
        let replacement = try snapshot("replacement")
        var log: [SessionSnapshot] = []
        let sawReplacement = expectation(description: "replacement submitted")
        let pipeline = SessionSavePipeline(submit: { snapshot in
            log.append(snapshot)
            if log.count == 1 {
                throw SessionStoreError.writeFailed(code: 1)
            }
            sawReplacement.fulfill()
        }, flush: {})
        pipeline.onFailure = { [weak pipeline] _ in
            if log.count == 1 {
                pipeline?.enqueue(replacement)
            }
        }
        pipeline.enqueue(failed)
        await fulfillment(of: [sawReplacement], timeout: 1)
        for _ in 0..<8 {
            await Task.yield()
        }
        XCTAssertEqual(log, [failed, replacement])
        XCTAssertNil(pipeline.lastFailure)
        XCTAssertFalse(pipeline.isFinishing)
    }

    /// The joiner observes the shared failure and must be able to `resume` as soon as that
    /// attempt has resolved. A later finish is a new attempt; `resume` during it stays refused.
    func testDuplicateFinishFailureLetsJoinerResumeAndStartNextAttempt() async throws {
        let firstHold = Hold()
        let nextHold = Hold()
        defer {
            firstHold.release()
            nextHold.release()
        }
        var submits = 0
        let firstParked = expectation(description: "first finish parked")
        let nextParked = expectation(description: "resumed finish parked")
        let pipeline = SessionSavePipeline(submit: { _ in
            submits += 1
            if submits == 1 {
                firstParked.fulfill()
                try await firstHold.park()
            } else if submits == 2 {
                nextParked.fulfill()
                try await nextHold.park()
            }
        }, flush: {})
        let starter = Task { try await pipeline.finish(with: try snapshot("starter")) }
        await fulfillment(of: [firstParked], timeout: 1)
        pipeline.enqueue(try snapshot("ignored-while-finishing"))
        XCTAssertTrue(pipeline.isFinishing)

        let joinerAttached = expectation(description: "joiner attached")
        let joiner = Task { () -> SessionStoreError? in
            joinerAttached.fulfill()
            do {
                try await pipeline.finish(with: try snapshot("joiner"))
                return nil
            } catch let error as SessionStoreError {
                pipeline.resume()
                return error
            }
        }
        await fulfillment(of: [joinerAttached], timeout: 1)
        for _ in 0..<16 {
            await Task.yield()
        }
        firstHold.fail(SessionStoreError.writeFailed(code: 7))

        let joinerError = try await joiner.value
        XCTAssertEqual(joinerError, .writeFailed(code: 7))
        XCTAssertFalse(pipeline.isFinishing)

        let resumed = Task { try await pipeline.finish(with: try snapshot("after-resume")) }
        await fulfillment(of: [nextParked], timeout: 1)
        XCTAssertTrue(pipeline.isFinishing)
        pipeline.resume()
        XCTAssertTrue(pipeline.isFinishing)

        do {
            try await starter.value
            XCTFail("expected shared finish failure")
        } catch let error as SessionStoreError {
            XCTAssertEqual(error, .writeFailed(code: 7))
        }
        XCTAssertTrue(pipeline.isFinishing)

        nextHold.release()
        try await resumed.value
        XCTAssertEqual(submits, 2)
        XCTAssertNil(pipeline.lastFailure)
        XCTAssertTrue(pipeline.isFinishing)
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

    func fail(_ error: Error) {
        let resume = self.resume
        self.resume = nil
        resume?(.failure(error))
    }
}
